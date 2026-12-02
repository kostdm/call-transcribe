# Call Transcribe

Transcribe Russian phone-call recordings into a timestamped operator/client
dialogue — entirely on your machine. Audio never leaves the computer; the
internet is only used to download public model weights (no account or token
required).

- **Distinct stereo channels** (each participant on their own track) are
  transcribed separately.
- **Mono or dual-mono recordings** are split by voice and pauses: the first
  speaker heard is labeled *operator*, the second *client*. You can swap the
  roles in the UI with one click.
- Segments stream in as they are recognized, with progress, queueing,
  cancellation, and retry on error. Drag & drop a file, pick the audio mode
  (and the operator channel for `stereo-split`) in the UI, and click any
  segment to jump to that moment in the audio player.

The primary supported path is **native macOS on Apple Silicon** (MLX Whisper,
`large-v3-turbo` by default). The same installer also sets up **Linux**
(CPU or NVIDIA CUDA) and a **Docker** deployment (faster-whisper on CPU,
tuned for small servers) — see [Linux deployment](#linux-deployment-docker).

## 💸 Support development

If Call Transcribe is useful to you, you can support its development with a crypto donation. Donations are optional and do not unlock features.

<details>
<summary>Donation addresses and QR codes</summary>

**Check the asset and network before sending.** Each QR code contains only the receiving address; it does not select a network, token, or amount in your wallet.

### Bitcoin (BTC) — Bitcoin mainnet

<img src="https://raw.githubusercontent.com/kostdm/call-transcribe/main/.github/qr-codes/btc.png" alt="QR code for the Bitcoin donation address" width="200" height="200">

```text
bc1qfnrnx0kkj8x8v95fhm9cuwg5yykteflgauy8kq
```

### Ethereum (ETH) — Ethereum mainnet

<img src="https://raw.githubusercontent.com/kostdm/call-transcribe/main/.github/qr-codes/eth.png" alt="QR code for the Ethereum donation address" width="200" height="200">

```text
0x700685c497c85802B40f0aF083153834bC2e2E8B
```

### USD Coin (USDC) — Ethereum mainnet (ERC-20)

Use **USDC on Ethereum**, not USDC on Base, Arbitrum, Polygon, or another network. The receiving address is the same as for ETH above.

<img src="https://raw.githubusercontent.com/kostdm/call-transcribe/main/.github/qr-codes/usdc.png" alt="QR code for the USDC donation address on Ethereum" width="200" height="200">

```text
0x700685c497c85802B40f0aF083153834bC2e2E8B
```

### Toncoin (TON) — TON mainnet

<img src="https://raw.githubusercontent.com/kostdm/call-transcribe/main/.github/qr-codes/ton.png" alt="QR code for the Toncoin donation address" width="200" height="200">

```text
UQCOHpvKe6N04kkNf6af0gnEIjr0kdFUcPT1b-wx0imiQtYA
```

</details>

## Quick start

One installer for every path — clone, run, answer the questions, get a
working service:

```bash
git clone https://github.com/kostdm/call-transcribe.git
cd call-transcribe
./setup.sh
```

The installer first asks for its own language (**Russian or English**), then:

1. **Run mode** — `local` (native processes) or `docker` (Linux containers).
2. **Local only:** it detects your platform (macOS Apple Silicon / macOS
   Intel / Linux). On Apple Silicon and Linux it asks **use GPU?**; macOS
   Intel always gets the CPU engine without asking (MLX requires Apple
   Silicon).
   - macOS Apple Silicon + GPU → MLX Whisper on Metal (recommended).
   - macOS Apple Silicon without GPU, Linux without NVIDIA → faster-whisper
     on CPU.
   - Linux + NVIDIA GPU → faster-whisper on CUDA (driver required; cuBLAS /
     cuDNN are installed into the venv automatically). AMD/Intel GPUs are not
     supported.
3. **Recognition language** — `ru`, `en`, or `ru+en` (mixed speech; Whisper
   auto-detects the language per audio window — less stable on short
   phrases).
4. Model size, ports, whether to pre-download weights (MLX engine only), and
   whether to start the service. Docker mode asks only the web port here;
   weights are downloaded on first use into the `model-cache` volume.

The script checks and installs everything it needs with your consent:
Homebrew/ffmpeg/Python/Node/corepack on macOS, distro packages on Linux,
Docker Desktop or the Docker engine for the Docker mode. When it finishes,
open **http://127.0.0.1:3000** — the service is running.

Models are **never stored in git** — only download references. Weights are
fetched at runtime from Hugging Face (`mlx-community/whisper-*` for MLX,
`Systran/faster-whisper-*` for CPU/CUDA, WeSpeaker for diarization) and cached
in `~/.cache/huggingface` / `~/.wespeaker` (Docker: the `model-cache` volume).
First download is ~1.6 GB for `large-v3-turbo`, ~460 MB for `small`.

Non-interactive install (all questions have env overrides):

```bash
./setup.sh --yes                                   # defaults: local, GPU if possible, ru
SCRIPT_LANG=ru RUN_MODE=local USE_GPU=1 ./setup.sh --yes
RUN_MODE=local USE_GPU=0 MODEL_SIZE=small WHISPER_LANGUAGE=en ./setup.sh --yes
RUN_MODE=docker ./setup.sh --yes
```

Day-to-day:

```bash
./start.sh   # local: worker + api + web; docker: compose up -d
./stop.sh    # stop everything (docker: compose down, model cache preserved)
```

`setup.sh` is idempotent — re-run it to change configuration or rebuild.

## Configuration

Setup writes a gitignored `.env` at the repository root (template:
[`.env.example`](.env.example)). Main variables:

| Variable | Default | Meaning |
| --- | --- | --- |
| `RUN_MODE` | `local` | `local` (native processes) or `docker` |
| `ENGINE` | `mlx` on Apple Silicon, `cpu` elsewhere | `mlx` (Metal), `cpu` (int8), `cuda` (NVIDIA, float16) |
| `MODEL_SIZE` | `large-v3-turbo` (mlx) / `small` (cpu/cuda) | Whisper model size: `tiny`, `base`, `small`, `medium`, `large-v3`, `large-v3-turbo` |
| `WHISPER_LANGUAGE` | `ru` | Recognition language: `ru`, `en`, or `auto` (= `ru+en` mixed, auto-detect) |
| `WEB_PORT` / `API_PORT` / `WORKER_PORT` | `3000` / `3001` / `8765` | Service ports |
| `WORK_DIR` | `.data/jobs` | Ephemeral upload/work files |
| `CPU_THREADS` | `2` | faster-whisper threads (CPU engine only, 1–8). Optional: add it to `.env` manually — the installer does not prompt it; Docker always uses 2 |

On an M-series Mac with 16 GB+ RAM, `large-v3-turbo` is the recommended
default: markedly better Russian accuracy than `small`, and many times
faster than real-time. Use `small` or `medium` on memory-constrained machines.

## How it works

```
browser → web (Next.js + MUI, :3000) → api (NestJS proxy, :3001) → worker (FastAPI, :8765)
```

- **web** — single-page English UI. Uploads the raw file, then polls for new
  transcript events every 1.5 s.
- **api** — thin validating proxy: headers, ids, cursors, the 250 MiB cap.
  No business logic.
- **worker** — bounded job queue (one concurrent upload, one running
  inference, three unfinished jobs total; `429` when full). Inference runs in
  a spawned child process so the API parent never loads ML/torch.
  Mono/dual-mono audio is diarized with a WeSpeaker ONNX model (downloaded on
  first use, SHA256-verified, cached in `~/.wespeaker`) before transcription;
  words are assigned to the speaker with the greatest time overlap.

### Audio modes

| Mode | Behavior |
| --- | --- |
| `auto` (default) | Mono and detected dual-mono stereo → diarization; distinct stereo → per-channel transcription |
| `mono` | Requires exactly one channel; diarization |
| `stereo-mono` | Requires two channels; uses the left channel only, then diarization |
| `stereo-split` | Requires two channels; transcribes each separately even if they are duplicates. `X-Operator-Channel: left\|right` selects the operator side |

Speaker assignment in diarization mode is a positional heuristic, not voice
identification — expect imperfections near interruptions and speaker changes.

### Limits

- Upload: **250 MiB**; duration: **2 hours**; **1–2 audio channels**.
- **3** unfinished jobs max, **1** running inference, **1** concurrent upload.
- Results live in memory for **1 hour**; temporary audio is deleted after
  completion or cancellation. History keeps the **32** most recent finished
  jobs.
- Each job retains its latest **2000** events; event pages return up to
  **100** events — poll regularly so slow clients do not lose events.
- **Restarting the worker loses the queue and results** — resubmit recordings.

## HTTP API

The web UI uses these endpoints (worker equivalents live under `/jobs`):

```bash
# Submit a recording (raw bytes, not multipart)
curl -X POST http://127.0.0.1:3000/api/transcriptions \
  -H 'Content-Type: application/octet-stream' \
  -H 'X-Audio-Mode: auto' \
  --data-binary @recording.wav
# → 202 {"id":"<uuid>","status":"queued"}

# Poll events (segments / progress / done / error)
curl 'http://127.0.0.1:3000/api/transcriptions/<id>?after=0'
# → {"status":"running","events":[...],"nextCursor":N,"hasMore":false,...}

# Cancel a queued or running job
curl -X DELETE http://127.0.0.1:3000/api/transcriptions/<id>
```

Optional headers: `X-Audio-Mode` (`auto|mono|stereo-mono|stereo-split`),
`X-Operator-Channel` (`left|right`), `X-Filename` (URL-encoded name; forwarded
as metadata, currently unused by the worker).

## Linux deployment (Docker)

Optional secondary path for a Linux x86-64 server (tuned for **2 vCPU / 4 GB
RAM, no GPU**): faster-whisper `small`, int8. Images target `linux/amd64`; on
ARM Docker hosts they run under emulation and are noticeably slower. Requires
Docker with Compose —
`./setup.sh` → `docker` mode checks and installs it for you, or do it manually:

```bash
docker compose up --build -d
curl http://127.0.0.1:3000/api/health
```

Four containers: nginx (gateway, **request buffering off**), Next.js web,
NestJS api, Python worker. Only the loopback web port (`127.0.0.1:3000` by
default, `WEB_PORT`) is published. Reach it through an SSH tunnel:
`ssh -L 3000:127.0.0.1:3000 user@server`. Model weights
persist in the `model-cache` volume — do not `docker compose down -v` if you
want to keep them. Logs: `docker compose logs -f worker`.

**Security:** there is no authentication. Do not expose this directly to the
internet. For external access put a reverse proxy with HTTPS and auth in
front of `127.0.0.1:3000`, allow uploads up to 250 MiB, and disable request
body buffering. Keep internal ports closed. On a 4 GB VDS, validate memory
and speed with real 5/30/120-minute Russian calls — mono diarization analyzes
the whole recording before the first segments appear.

## Development

```bash
# Worker tests (mock MLX/ffmpeg; no model downloads, any host)
worker/.venv/bin/python -m pytest worker/ -q

# API tests + build
npm --prefix api test
npm --prefix api run build

# Web build (includes typecheck)
corepack pnpm@10.18.1 --dir web build
```

Manual service runs (after `setup.sh`): see `start.sh` for the exact
commands/env. A legacy NDJSON endpoint `POST /transcribe` is provided by the
separate `worker.app:app` entry point — the running job-API worker
(`worker.server:app`) does not serve it. See
[`worker/README.md`](worker/README.md).

## Privacy

Recordings are processed locally and deleted after processing; no audio or
transcript data leaves the machine. Runtime network traffic is downloading
public model weights from Hugging Face on first use (Whisper and the WeSpeaker
diarization model; the Silero VAD model ships inside the `diarize` wheel).
The Hugging Face client may send anonymous telemetry — set
`HF_HUB_DISABLE_TELEMETRY=1` to opt out; Next.js build telemetry is disabled
with `NEXT_TELEMETRY_DISABLED=1`.

## License

[MIT](LICENSE)