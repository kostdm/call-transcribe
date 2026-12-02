import { createServer, request as httpRequest, type Server } from 'node:http';
import { AddressInfo } from 'node:net';
import { Readable } from 'node:stream';
import type { IncomingMessage, ServerResponse } from 'node:http';
import { proxyAudio, proxyJob, MAX_UPLOAD_BYTES } from './proxy';

const ID = '123e4567-e89b-42d3-a456-426614174000';
describe('async transcription proxy', () => {
  let worker: Server;
  let url: string;
  beforeEach(async () => {
    worker = createServer();
    await new Promise<void>((resolve) => worker.listen(0, '127.0.0.1', resolve));
    url = `http://127.0.0.1:${(worker.address() as AddressInfo).port}`;
    process.env.WORKER_URL = url;
  });
  afterEach(async () => { delete process.env.WORKER_URL; await new Promise<void>((resolve) => worker.close(() => resolve())); });

  it('streams upload and returns accepted queued job', async () => {
    worker.on('request', (req, res) => {
      expect(req.url).toBe('/jobs'); expect(req.headers['x-audio-mode']).toBe('stereo-split');
      req.resume(); req.on('end', () => { res.writeHead(202, { 'content-type': 'application/json' }); res.end(JSON.stringify({ id: ID, status: 'queued' })); });
    });
    const req = Readable.from(['audio']) as Readable & { headers: Record<string, string> };
    req.headers = { 'content-type': 'application/octet-stream', 'x-audio-mode': 'stereo-split' };
    const { status, body } = await invoke((incoming, outgoing) => proxyAudio(incoming, outgoing), req);
    expect(status).toBe(202); expect(JSON.parse(body)).toEqual({ id: ID, status: 'queued' });
  });

  it('rejects invalid headers and relays worker 429 safely', async () => {
    const req = Readable.from(['a']) as Readable & { headers: Record<string, string> };
    req.headers = { 'content-type': 'text/plain' };
    expect(await invoke((i, o) => proxyAudio(i, o), req)).toMatchObject({ status: 415 });
    worker.on('request', (request, response) => { request.resume(); request.on('end', () => {
      const status = request.headers['x-audio-mode'] === 'mono' ? 400 : 429;
      response.writeHead(status); response.end(JSON.stringify({ detail: status === 400 ? 'Invalid audio' : 'Job capacity reached' }));
    }); });
    const valid = Readable.from(['audio']) as Readable & { headers: Record<string, string> };
    valid.headers = { 'content-type': 'application/octet-stream' };
    const result = await invoke((i, o) => proxyAudio(i, o), valid);
    expect(result.status).toBe(429); expect(JSON.parse(result.body)).toEqual({ error: 'Job capacity reached' });
    const invalidMode = Readable.from(['audio']) as Readable & { headers: Record<string, string> };
    invalidMode.headers = { 'content-type': 'application/octet-stream', 'x-audio-mode': 'mono' };
    const badRequest = await invoke((i, o) => proxyAudio(i, o), invalidMode);
    expect(badRequest.status).toBe(400); expect(JSON.parse(badRequest.body)).toEqual({ error: 'Invalid audio' });
  });

  it('forwards incremental cursor, deletes jobs, and rejects unknown ids', async () => {
    worker.on('request', (req, res) => {
      expect(req.url).toBe(req.method === 'GET' ? `/jobs/${ID}?after=7` : `/jobs/${ID}`);
      req.resume(); req.on('end', () => { if (req.method === 'DELETE') { res.writeHead(204); res.end(); } else { res.writeHead(200); res.end(JSON.stringify({ id: ID, status: 'running', phase: 'transcribing', queuePosition: null, events: [], nextCursor: 8, hasMore: false, error: null, secret: 'hidden' })); } });
    });
    const get = await invoke((_i, o) => proxyJob('GET', ID, o, '7'));
    expect(get.status).toBe(200); expect(JSON.parse(get.body).nextCursor).toBe(8); expect(get.body).not.toContain('secret');
    expect((await invoke((_i, o) => proxyJob('GET', 'bad', o))).status).toBe(400);
    expect((await invoke((_i, o) => proxyJob('DELETE', ID, o))).status).toBe(204);
  });

  it('accepts all worker lifecycle statuses and large event pages', async () => {
    let currentStatus = 'running';
    let largeEvents = false;
    worker.on('request', (_req, res) => {
      const payload = { id: ID, status: currentStatus, phase: 'transcribing', queuePosition: null, events: largeEvents ? Array.from({ length: 100 }, (_, index) => ({ cursor: index, text: 'transcript segment '.repeat(20) })) : [], nextCursor: 100, hasMore: false, error: null };
      res.writeHead(200, { 'content-type': 'application/json' }); res.end(JSON.stringify(payload));
    });
    for (const status of ['running', 'succeeded', 'cancelled']) {
      currentStatus = status;
      expect((await invoke((_i, o) => proxyJob('GET', ID, o))).status).toBe(200);
    }
    largeEvents = true;
    const largeResult = await invoke((_i, o) => proxyJob('GET', ID, o));
    expect(largeResult.status).toBe(200);
    expect(largeResult.body.length).toBeGreaterThan(16 * 1024);
  });

  it('returns 413 when streamed bytes exceed the cap', async () => {
    const req = Readable.from((async function* () { yield Buffer.alloc(MAX_UPLOAD_BYTES); yield Buffer.from('x'); })()) as Readable & { headers: Record<string, string> };
    req.headers = { 'content-type': 'application/octet-stream' };
    const result = await invoke((i, o) => proxyAudio(i, o), req);
    expect(result.status).toBe(413);
  });
});

function invoke(run: (incoming: IncomingMessage, outgoing: ServerResponse) => Promise<void>, source?: Readable): Promise<{ status: number; body: string }> {
  return new Promise((resolve, reject) => {
    const api = createServer((req, res) => { void run((source ?? req) as IncomingMessage, res).catch(reject); });
    api.listen(0, '127.0.0.1', () => {
      const port = (api.address() as AddressInfo).port;
      const client = httpRequest({ host: '127.0.0.1', port, path: '/transcriptions', method: 'GET' }, (res) => {
        const chunks: Buffer[] = []; res.on('data', (chunk: Buffer) => chunks.push(chunk));
        res.on('end', () => { api.close(); resolve({ status: res.statusCode ?? 0, body: Buffer.concat(chunks).toString() }); });
      });
      client.on('error', reject); client.end();
    });
  });
}
