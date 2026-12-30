# Transcription worker

FastAPI service with two entry points:

- **`worker.server:app`** — the bounded asynchronous **job API** used by the
  NestJS proxy. Runs on macOS (MLX on Apple Silicon) and Linux (CPU or CUDA).
  Inference runs only in a spawned child process (`worker/runner.py` →
  `worker/app.py`); the API parent never imports inference libraries.
- **`worker.app:app`** — a legacy/manual **NDJSON streaming** endpoint
  (`POST /transcribe`), kept for direct experimentation. Same transcription
  pipeline, no job queue.

## Engines and configuration

| Env | Default | Meaning |
| --- | --- | --- |
| `ENGINE` | `mlx` on Apple Silicon macOS, `cpu` elsewhere | `mlx` = MLX Whisper (Metal); `cpu` = faster-whisper int8; `cuda` = faster-whisper float16 (Linux + NVIDIA driver; cuBLAS/cuDNN from pip wheels, `LD_LIBRARY_PATH` must include the venv `nvidia/*/lib` dirs — `start.sh` does this) |
| `MODEL_SIZE` | `large-v3-turbo` (mlx) / `small` (cpu/cuda) | One of `tiny`, `base`, `small`, `medium`, `large-v3`, `large-v3-turbo`. MLX loads `mlx-community/whisper-<MODEL_SIZE>`; faster-whisper loads `Systran/faster-whisper-<MODEL_SIZE>` |
| `WHISPER_LANGUAGE` | `ru` | Whisper language code, or `auto` for per-window language detection (mixed ru+en speech) |
| `CPU_THREADS` | `2` | faster-whisper CPU threads, 1–8 (cpu engine only) |
| `WORK_DIR` (or `JOBS_DIR`) | `<cwd>/.data/jobs` | Ephemeral upload/work directory; Docker sets `/jobs` |

The first use downloads public weights without a token: Whisper from Hugging
Face (cached under `~/.cache/huggingface`), and for mono diarization the
ungated WeSpeaker ONNX model from `Wespeaker/wespeaker-voxceleb-resnet34-LM`
(SHA256-verified, cached at `~/.wespeaker/en/model.onnx`). Model weights are
never committed to git — only these download references.

Only MLX Whisper on Apple Silicon needs PyTorch. Intel Macs use the CPU
engine and Python 3.11–3.13 for ONNX Runtime. Linux CPU and Docker installs
use the same requirements file. Linux CUDA also needs the
`nvidia-cublas-cu12` and `nvidia-cudnn-cu12` wheels installed by `setup.sh`.

For mono and dual-mono calls, `worker/diarization.py` detects speech with
the Silero ONNX model bundled with faster-whisper. It extracts WeSpeaker
embeddings from overlapping speech windows using Kaldi filter banks and
clusters them into two speakers across the whole recording. Audio is read
in blocks to limit memory use. No extra model download is needed for Silero.

Pre-cache the MLX model (optional):

```sh
HF_HUB_DISABLE_TELEMETRY=1 python -c 'from huggingface_hub import snapshot_download; snapshot_download(repo_id="mlx-community/whisper-large-v3-turbo")'
```

## Running

Native macOS (from the repository root, after `./setup.sh` or manual venv
setup with `requirements.txt` and `brew install ffmpeg`):

```sh
worker/.venv/bin/python -m uvicorn worker.server:app --host 127.0.0.1 --port 8765
```

Linux image (keep the API on a private network):

```sh
docker build --platform linux/amd64 -t call-transcribe-worker ./worker
docker run --rm -p 8765:8765 -v worker-jobs:/jobs -v worker-models:/models call-transcribe-worker
```

Docker defaults to `ENGINE=cpu`, faster-whisper `small` int8, two CPU threads.
Mount persistent `/models` for caches; `/jobs` holds ephemeral files.

## Job API (`worker.server:app`)

`GET /health` → `{"status":"ok"}`.

- `POST /jobs` — raw audio body (`application/octet-stream`). Returns
  `202 {id,status:"queued"}`. Capacity: three unfinished jobs including the
  upload, one concurrent upload, one running inference, up to two waiting;
  `429` when full, `413` over 250 MiB, `400` for invalid headers/body.
- `GET /jobs/{id}?after=N` — event page:
  `{id,status,phase,queuePosition,events,nextCursor,hasMore,error}`. Events are
  `segment` (`channel: operator|client`, `start`, `end`, `text`), `progress`
  (`processedSeconds`, `totalSeconds`), `done`, `error`. Statuses: `queued`,
  `running`, `succeeded`, `failed`, `cancelled`.
- `DELETE /jobs/{id}` — cancel a queued/running job.

Completed job data expires after one hour; in-memory history is lost on
restart.

Request headers:

| Header | Values | Behavior |
| --- | --- | --- |
| `X-Audio-Mode` | `auto` (default) | Mono and detected dual-mono stereo use diarization; distinct stereo is transcribed channel-by-channel |
| `X-Audio-Mode` | `mono` | Require exactly one channel; mono diarization |
| `X-Audio-Mode` | `stereo-mono` | Require two channels; extract the left channel only (no mixing), then diarization |
| `X-Audio-Mode` | `stereo-split` | Require two channels; transcribe separately even if duplicate detection would classify them as dual-mono |
| `X-Operator-Channel` | `left` (default) / `right` | For `stereo-split`, which input side is labeled `operator` |

Invalid header values return `400` before any events. A mode/channel-count
mismatch fails the job with an `error` event (the legacy `/transcribe`
endpoint rejects it with `400` before streaming). In mono diarization the
first speaker encountered is `operator`, the
second `client` — a positional heuristic, not voice identification.
Diarization runs on the full recording before any text is streamed so speaker
labels stay stable; this startup delay can be substantial for long recordings.
Words are assigned to the diarization turn with the greatest time overlap, so
attribution near speaker changes is approximate.

## Legacy NDJSON endpoint (`worker.app:app`)

```sh
curl --data-binary @recording.wav -H 'Content-Type: application/octet-stream' \
  http://127.0.0.1:8765/transcribe
```

Same headers/limits as above. The response is newline-delimited JSON: one
`segment`, `progress`, `done`, or (after streaming has begun) `error` event
per line.

## Limits and tests

Uploads stream to temporary disk, capped at 250 MiB, removed after completion
or disconnect. Audio must have exactly one or two channels and be at most two
hours long; validity is checked with `ffprobe` before streaming. Distinct
stereo channels are decoded separately; mono/dual-mono is converted to a
temporary 16 kHz WAV for one full-recording diarization pass, then transcribed
in 30-second chunks.

```sh
worker/.venv/bin/python -m pytest worker/ -q
```

Tests mock MLX Whisper, faster-whisper, and ffmpeg/ffprobe, so they run on any
host without downloading models.