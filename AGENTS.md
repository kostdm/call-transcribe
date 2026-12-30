# AGENTS.md

Guidance for AI coding agents working in this repository.

## Project

`call-transcribe` transcribes Russian phone-call recordings into a timestamped
operator/client transcript. Audio never leaves the machine; the internet is
only used to download public model weights.

Architecture (three services, one request path):

```
browser → web (Next.js, :3000) → api (NestJS, :3001) → worker (Python/FastAPI, :8765)
```

- `web/` — Next.js App Router + MUI single-page UI (English). Client-side job
  polling; no server actions.
- `api/` — thin NestJS proxy: validates headers/ids/cursors, enforces the
  250 MiB upload cap, forwards to the worker job API. No business logic.
- `worker/` — FastAPI job manager (`worker/server.py`) with a bounded queue
  (1 upload, 1 running job, 3 unfinished jobs total). Inference runs in a
  spawned child (`worker/runner.py` → `worker/app.py`). Three engines:
  - `mlx` (default on Apple Silicon macOS): MLX Whisper,
    `mlx-community/whisper-<MODEL_SIZE>`, default `large-v3-turbo`.
  - `cpu` (default elsewhere / Docker): faster-whisper int8, default `small`.
  - `cuda` (Linux + NVIDIA): faster-whisper float16; cuBLAS/cuDNN come from
    pip wheels in the venv (`LD_LIBRARY_PATH` set by `start.sh`).
  `WHISPER_LANGUAGE=auto` means mixed-language auto-detection (ru+en mode).
  Mono/dual-mono audio is diarized with Silero and WeSpeaker ONNX in
  `worker/diarization.py` before transcription. Distinct stereo channels
  are transcribed separately.
- `nginx/`, `compose.yaml`, `*/Dockerfile` — Docker deployment (CPU engine),
  usable on any Docker host; `setup.sh` offers it as a run mode. The primary
  supported path is native macOS Apple Silicon.

## Commands

Run from the repository root unless stated otherwise.

| Task | Command |
| --- | --- |
| First-time setup (interactive, ru/en prompts) | `./setup.sh` |
| Non-interactive setup (local, GPU if possible) | `./setup.sh --yes` |
| Non-interactive variants | `SCRIPT_LANG=ru RUN_MODE=local USE_GPU=0 MODEL_SIZE=small PRECACHE_MODEL=0 ./setup.sh --yes` · `RUN_MODE=docker ./setup.sh --yes` |
| Start / stop all services | `./start.sh` / `./stop.sh` (both honor `RUN_MODE` in `.env`) |
| Worker tests | `worker/.venv/bin/python -m pytest worker/ -q` |
| API tests | `npm --prefix api test` |
| API build | `npm --prefix api run build` |
| Web build (typecheck included) | `pnpm --dir web build` |
| Linux deployment | `docker compose up --build -d` |

Runtime state lives in `.data/` (jobs, logs, pidfiles) and is gitignored.
Local config is `.env` (see `.env.example`); models cache in
`~/.cache/huggingface`.

## Conventions and invariants

- Docs, comments, UI copy, and error messages are English. Transcription
  language defaults to Russian (`WHISPER_LANGUAGE` env).
- Do not break the HTTP contract between the layers:
  `POST /api/transcriptions` (octet-stream, `X-Audio-Mode`,
  `X-Operator-Channel`, `X-Filename`) → `202 {id,status}`;
  `GET /api/transcriptions/{id}?after=N` → event page with `nextCursor` /
  `hasMore`; `DELETE` cancels. Worker equivalents live under `/jobs`.
- Limits are intentional and mirrored in all three layers: 250 MiB upload,
  2 h duration, 1–2 channels, 3 unfinished jobs, 1 h result TTL. Change them
  only everywhere at once, with tests.
- Inference imports must stay out of the worker API parent process
  (spawned-child pattern in `runner.py`).
- Tests must run on any host without downloading models: mock MLX /
  faster-whisper / ffmpeg as the existing tests do. Keep arrange/act/assert
  explicit; do not add custom render/setup helper factories.
- Never commit recordings, `.env`, `.data/`, or model weights (see
  `.gitignore`). Audio fixtures in tests are synthesized/mocked.
- No authentication exists. Services bind `127.0.0.1` by default; keep it
  that way unless explicitly asked. Do not widen exposure silently.

## Verification expectations

- Worker changes → `pytest worker/` green.
- API changes → `npm --prefix api test` and `npm --prefix api run build` green.
- Web changes → `pnpm --dir web build` green (Next build typechecks).
- Script changes → `bash -n`, then a real `setup.sh --yes` / `start.sh` /
  `curl /api/health` / `stop.sh` cycle when feasible.