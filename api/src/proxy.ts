import { request as httpRequest } from 'node:http';
import { request as httpsRequest } from 'node:https';
import type { IncomingMessage, ServerResponse, ClientRequest } from 'node:http';
import { Transform } from 'node:stream';
import { pipeline } from 'node:stream/promises';

export const MAX_UPLOAD_BYTES = 250 * 1024 * 1024;
const MAX_JSON_BYTES = 16 * 1024;
const MAX_JOB_RESPONSE_BYTES = 256 * 1024;
const AUDIO_MODES = new Set(['auto', 'mono', 'stereo-mono', 'stereo-split']);
const OPERATOR_CHANNELS = new Set(['left', 'right']);
const ID_PATTERN = /^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i;

function sendError(response: ServerResponse, status: number, message: string): void {
  if (response.headersSent || response.destroyed) return;
  response.statusCode = status;
  response.setHeader('content-type', 'application/json; charset=utf-8');
  response.end(JSON.stringify({ error: message }));
}

function workerBase(): URL {
  const url = new URL(process.env.WORKER_URL ?? 'http://worker:8765');
  if (!['http:', 'https:'].includes(url.protocol)) throw new Error('Invalid worker URL');
  return url;
}

function openWorker(method: string, path: string, headers: Record<string, string>, base: URL): ClientRequest {
  const request = base.protocol === 'https:' ? httpsRequest : httpRequest;
  return request(new URL(path, base), { method, headers });
}

async function boundedJson(response: IncomingMessage, maxBytes = MAX_JSON_BYTES): Promise<unknown> {
  const chunks: Buffer[] = [];
  let size = 0;
  for await (const part of response) {
    const chunk = Buffer.isBuffer(part) ? part : Buffer.from(part);
    size += chunk.length;
    if (size > maxBytes) throw new Error('Worker response too large');
    chunks.push(chunk);
  }
  return JSON.parse(Buffer.concat(chunks).toString('utf8')) as unknown;
}

function validJob(payload: unknown): payload is Record<string, unknown> {
  if (typeof payload !== 'object' || payload === null || Array.isArray(payload)) return false;
  const value = payload as Record<string, unknown>;
  return typeof value.id === 'string' && ID_PATTERN.test(value.id) && value.status === 'queued';
}

export async function proxyAudio(incoming: IncomingMessage, outgoing: ServerResponse): Promise<void> {
  const mode = incoming.headers['x-audio-mode'] ?? 'auto';
  const channel = incoming.headers['x-operator-channel'] ?? 'left';
  const type = incoming.headers['content-type']?.split(';', 1)[0].trim().toLowerCase();
  if (type !== 'application/octet-stream') { sendError(outgoing, 415, 'Content-Type must be application/octet-stream'); incoming.resume(); return; }
  if (typeof mode !== 'string' || !AUDIO_MODES.has(mode)) { sendError(outgoing, 400, 'Invalid X-Audio-Mode'); incoming.resume(); return; }
  if (typeof channel !== 'string' || !OPERATOR_CHANNELS.has(channel)) { sendError(outgoing, 400, 'Invalid X-Operator-Channel'); incoming.resume(); return; }
  const length = incoming.headers['content-length'];
  if (length !== undefined && !/^\d+$/.test(length)) { sendError(outgoing, 400, 'Invalid Content-Length'); incoming.resume(); return; }
  if (length !== undefined && (!Number.isSafeInteger(Number(length)) || Number(length) > MAX_UPLOAD_BYTES)) { sendError(outgoing, 413, 'Audio upload exceeds 250 MB limit'); incoming.resume(); return; }

  let worker: ClientRequest;
  try {
    const base = workerBase();
    worker = openWorker('POST', '/jobs', {
      'content-type': 'application/octet-stream', accept: 'application/json',
      'x-audio-mode': mode, 'x-operator-channel': channel,
      ...(incoming.headers['x-filename'] ? { 'x-filename': incoming.headers['x-filename'] as string } : {}),
      ...(length ? { 'content-length': length } : {}),
    }, base);
  } catch { sendError(outgoing, 502, 'Transcription worker is unavailable'); incoming.resume(); return; }

  let settled = false;
  let uploaded = 0;
  const limit = new Transform({ transform(chunk: Buffer, _encoding, callback) {
    uploaded += chunk.length;
    callback(uploaded > MAX_UPLOAD_BYTES ? new Error('UPLOAD_TOO_LARGE') : null, uploaded > MAX_UPLOAD_BYTES ? undefined : chunk);
  } });
  const abort = (): void => { if (!outgoing.writableFinished) worker.destroy(); };
  outgoing.once('close', abort);
  incoming.once('aborted', abort);

  const result = new Promise<void>((resolve) => {
    worker.once('response', (response) => {
      void (async () => {
        const status = response.statusCode ?? 502;
        try {
          const payload = await boundedJson(response);
          if (status === 202 && validJob(payload)) {
            outgoing.statusCode = 202;
            outgoing.setHeader('content-type', 'application/json; charset=utf-8');
            outgoing.end(JSON.stringify(payload));
          } else if ([400, 413, 429].includes(status) && typeof payload === 'object' && payload !== null) {
            const value = payload as Record<string, unknown>;
            const message = typeof value.error === 'string' ? value.error : value.detail;
            if (typeof message === 'string' && message.trim()) sendError(outgoing, status, message.replace(/[\r\n\t]+/g, ' ').trim().slice(0, 300));
            else sendError(outgoing, 502, 'Worker returned an invalid response');
          } else sendError(outgoing, 502, 'Worker returned an invalid response');
        } catch { sendError(outgoing, 502, 'Worker returned an invalid response'); }
        settled = true;
        resolve();
      })();
    });
    worker.once('error', () => { if (!settled) { settled = true; sendError(outgoing, 502, 'Transcription worker is unavailable'); } resolve(); });
  });
  try { await pipeline(incoming, limit, worker); }
  catch (error) {
    worker.destroy();
    if (!settled) { settled = true; sendError(outgoing, error instanceof Error && error.message === 'UPLOAD_TOO_LARGE' ? 413 : 400, error instanceof Error && error.message === 'UPLOAD_TOO_LARGE' ? 'Audio upload exceeds 250 MB limit' : 'Audio upload failed'); }
  }
  await result;
  outgoing.removeListener('close', abort);
  incoming.removeListener('aborted', abort);
}

export async function proxyJob(method: 'GET' | 'DELETE', id: string, outgoing: ServerResponse, after?: string): Promise<void> {
  if (!ID_PATTERN.test(id)) { sendError(outgoing, 400, 'Invalid transcription id'); return; }
  if (method === 'GET' && after !== undefined && (!/^\d{1,16}$/.test(after) || !Number.isSafeInteger(Number(after)))) { sendError(outgoing, 400, 'Invalid cursor'); return; }
  let worker: ClientRequest;
  try {
    const base = workerBase();
    worker = openWorker(method, `/jobs/${id}${method === 'GET' && after !== undefined ? `?after=${after}` : ''}`, { accept: 'application/json' }, base);
  } catch { sendError(outgoing, 502, 'Transcription worker is unavailable'); return; }
  worker.once('error', () => sendError(outgoing, 502, 'Transcription worker is unavailable'));
  worker.once('response', (response) => {
    void (async () => {
      const status = response.statusCode ?? 502;
      if (method === 'DELETE' && status >= 200 && status < 300) { response.resume(); outgoing.statusCode = status; outgoing.end(); return; }
      try {
        const payload = await boundedJson(response, method === 'GET' ? MAX_JOB_RESPONSE_BYTES : MAX_JSON_BYTES);
        if (status === 404) { sendError(outgoing, 404, 'Transcription not found'); return; }
        if (status < 200 || status >= 300) {
          const error = typeof payload === 'object' && payload !== null && typeof (payload as Record<string, unknown>).error === 'string' ? (payload as Record<string, string>).error : 'Worker request failed';
          sendError(outgoing, [400, 413, 429].includes(status) ? status : 502, error.slice(0, 300)); return;
        }
        if (method === 'GET') {
          if (typeof payload !== 'object' || payload === null || Array.isArray(payload) || (payload as Record<string, unknown>).id !== id || !['queued', 'running', 'succeeded', 'failed', 'cancelled'].includes(String((payload as Record<string, unknown>).status)) || !Array.isArray((payload as Record<string, unknown>).events)) throw new Error();
          const fields = ['id', 'status', 'phase', 'queuePosition', 'events', 'nextCursor', 'hasMore', 'error'];
          const safe = Object.fromEntries(fields.filter((key) => key in (payload as object)).map((key) => [key, (payload as Record<string, unknown>)[key]]));
          outgoing.statusCode = 200; outgoing.setHeader('content-type', 'application/json; charset=utf-8'); outgoing.end(JSON.stringify(safe));
        } else { outgoing.statusCode = status; outgoing.end(); }
      } catch { sendError(outgoing, 502, 'Worker returned an invalid response'); }
    })();
  });
  worker.end();
}
