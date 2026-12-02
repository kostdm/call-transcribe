"""Transcription core for all engines: MLX Whisper (Apple Silicon macOS) and faster-whisper (CPU, or CUDA GPU on Linux).

Also exposes the legacy streaming NDJSON /transcribe endpoint; the job API in
worker.server reuses _probe and _transcription_events from this module. ENGINE,
MODEL_SIZE, and WHISPER_LANGUAGE are resolved here, in the process that actually
transcribes (the spawned child for jobs), never forced by the API parent.
"""

import json
import hashlib
import math
import os
import platform
import select
import shutil
import subprocess
import tempfile
import time
from pathlib import Path
from typing import Iterator

from fastapi import FastAPI, HTTPException, Request
from fastapi.responses import StreamingResponse

try:
    import mlx_whisper
except ImportError:  # Allows API/tests to load on non-Apple hosts; required for real transcription.
    mlx_whisper = None

try:
    from diarize import diarize
except ImportError:  # Allows stereo transcription/tests without installing the CPU diarizer.
    diarize = None

MAX_UPLOAD_BYTES = 250 * 1024 * 1024
MAX_DURATION_SECONDS = 2 * 60 * 60
CHUNK_SECONDS = 30
MODEL_SIZES = frozenset(("tiny", "base", "small", "medium", "large-v3", "large-v3-turbo"))
MLX_REPO_TEMPLATE = "mlx-community/whisper-{size}"
DEFAULT_MODEL_SIZES = {"mlx": "large-v3-turbo", "cpu": "small", "cuda": "small"}
CHANNELS = (("operator", 0), ("client", 1))
DIARIZER_REPO = "Wespeaker/wespeaker-voxceleb-resnet34-LM"
DIARIZER_FILENAME = "voxceleb_resnet34_LM.onnx"
DIARIZER_SHA256 = "7bb2f06e9df17cdf1ef14ee8a15ab08ed28e8d0ef5054ee135741560df2ec068"

app = FastAPI(title="Whisper transcription worker")
_cpu_model = None


def _default_engine() -> str:
    """Engine used when ENGINE is unset: MLX on Apple Silicon macOS, faster-whisper elsewhere."""
    if platform.system() == "Darwin" and platform.machine() == "arm64":
        return "mlx"
    return "cpu"


def _engine() -> str:
    """Resolve the transcription engine for this process (case-insensitive)."""
    configured = os.environ.get("ENGINE", "").strip().lower()
    if not configured:
        return _default_engine()
    if configured not in ("mlx", "cpu", "cuda"):
        raise ValueError(f"ENGINE must be 'mlx', 'cpu', or 'cuda', got: {os.environ['ENGINE']!r}")
    return configured


def _resolved_model_size(engine: str) -> str:
    model_size = os.environ.get("MODEL_SIZE", DEFAULT_MODEL_SIZES[engine])
    if model_size not in MODEL_SIZES:
        raise ValueError(f"MODEL_SIZE must be one of: {', '.join(sorted(MODEL_SIZES))}")
    return model_size


def _transcribe_audio(path: str, *, word_timestamps: bool = False) -> dict:
    """Transcribe one decoded chunk with the engine selected for this process."""
    global _cpu_model
    engine = _engine()
    configured_language = (os.environ.get("WHISPER_LANGUAGE") or "").strip()
    # "auto" enables Whisper's built-in per-window language detection (mixed ru+en speech);
    # any other non-empty value is passed through unchanged, empty/unset defaults to Russian.
    language = None if configured_language.lower() == "auto" else configured_language or "ru"
    if engine in ("cpu", "cuda"):
        if _cpu_model is None:
            model_size = _resolved_model_size(engine)
            from faster_whisper import WhisperModel

            if engine == "cuda":
                # CPU_THREADS applies to the cpu engine only; CUDA workers use the GPU.
                _cpu_model = WhisperModel(model_size, device="cuda", compute_type="float16", num_workers=1)
            else:
                try:
                    cpu_threads = int(os.environ.get("CPU_THREADS", "2"))
                except ValueError as exc:
                    raise ValueError("CPU_THREADS must be an integer from 1 to 8") from exc
                if not 1 <= cpu_threads <= 8:
                    raise ValueError("CPU_THREADS must be an integer from 1 to 8")
                _cpu_model = WhisperModel(model_size, device="cpu", compute_type="int8", cpu_threads=cpu_threads, num_workers=1)
        segments, _info = _cpu_model.transcribe(
            path, language=language, beam_size=1, condition_on_previous_text=False,
            word_timestamps=word_timestamps,
        )
        return {"segments": [{
            "start": segment.start, "end": segment.end, "text": segment.text,
            **({"words": [{"start": word.start, "end": word.end, "word": word.word} for word in (segment.words or [])]} if word_timestamps else {}),
        } for segment in segments]}
    model_size = _resolved_model_size("mlx")
    if mlx_whisper is None:
        raise RuntimeError("mlx-whisper is required for ENGINE=mlx; run on Apple Silicon macOS or set ENGINE=cpu")
    return mlx_whisper.transcribe(path, path_or_hf_repo=MLX_REPO_TEMPLATE.format(size=model_size), language=language,
                                  task="transcribe",
                                  **({"word_timestamps": True} if word_timestamps else {}))


def _probe(path: str) -> tuple[float, int]:
    result = subprocess.run(
        [
            "ffprobe", "-v", "error", "-select_streams", "a:0",
            "-show_entries", "stream=channels,duration:format=duration",
            "-of", "json", path,
        ],
        check=True,
        capture_output=True,
        text=True,
        timeout=60,
    )
    try:
        metadata = json.loads(result.stdout)
        streams = metadata["streams"]
        if not streams:
            raise ValueError("Audio must contain one or two channels")
        channels = int(streams[0]["channels"])
        if channels not in (1, 2):
            raise ValueError("Audio must contain exactly one or two channels")
        duration_value = streams[0].get("duration") or metadata.get("format", {}).get("duration")
        duration = float(duration_value)
        if duration <= 0 or duration > MAX_DURATION_SECONDS:
            raise ValueError("Audio duration must be greater than zero and no more than 2 hours")
        return duration, channels
    except (KeyError, TypeError, ValueError, IndexError) as exc:
        raise ValueError(str(exc) or "Invalid audio file") from exc


def _decode_chunk(source: str, destination: str, channel: int, start: float, duration: float) -> None:
    # pan explicitly extracts one input channel while ensuring a mono 16 kHz output.
    subprocess.run(
        [
            "ffmpeg", "-nostdin", "-v", "error", "-y", "-ss", f"{start:.3f}",
            "-i", source, "-t", f"{duration:.3f}", "-vn", "-af",
            f"pan=mono|c0=c{channel}", "-ar", "16000", "-ac", "1",
            "-c:a", "pcm_s16le", destination,
        ],
        check=True,
        capture_output=True,
        timeout=max(120, int(duration * 4)),
    )


def _decode_mono(source: str, destination: str) -> None:
    subprocess.run(
        ["ffmpeg", "-nostdin", "-v", "error", "-y", "-i", source, "-vn", "-ac", "1",
         "-ar", "16000", "-c:a", "pcm_s16le", destination],
        check=True,
        capture_output=True,
        timeout=MAX_DURATION_SECONDS * 4,
    )


def _decode_left_channel(source: str, destination: str) -> None:
    """Extract the complete left channel as mono without mixing the channels."""
    subprocess.run(
        ["ffmpeg", "-nostdin", "-v", "error", "-y", "-i", source, "-vn", "-af",
         "pan=mono|c0=c0", "-ac", "1", "-ar", "16000", "-c:a", "pcm_s16le", destination],
        check=True,
        capture_output=True,
        timeout=MAX_DURATION_SECONDS * 4,
    )


def _stereo_is_duplicate(source: str) -> bool:
    """Return whether stereo channels contain the same non-silent signal.

    Decode in fixed-size blocks so even the maximum-length upload never has to
    fit in memory. Correlation tolerates small gain/codec differences, while a
    high threshold avoids treating ordinary stereo material as dual-mono.
    """
    import numpy as np

    process = None
    try:
        process = subprocess.Popen(
            [
                "ffmpeg", "-nostdin", "-v", "error", "-i", source, "-vn",
                "-ar", "16000", "-ac", "2", "-f", "s16le", "pipe:1",
            ],
            stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
        )
        assert process.stdout is not None
        count = 0
        sums = np.zeros(2, dtype=np.float64)
        squares = np.zeros(2, dtype=np.float64)
        cross = 0.0
        deadline = time.monotonic() + MAX_DURATION_SECONDS * 4
        pending = b""
        while True:
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                raise subprocess.TimeoutExpired("ffmpeg", MAX_DURATION_SECONDS * 4)
            readable, _, _ = select.select([process.stdout], [], [], remaining)
            if not readable:
                raise subprocess.TimeoutExpired("ffmpeg", MAX_DURATION_SECONDS * 4)
            block = os.read(process.stdout.fileno(), 64 * 1024)
            if not block:
                break
            block = pending + block
            usable_length = len(block) - len(block) % 4
            pending = block[usable_length:]
            if not usable_length:
                continue
            samples = np.frombuffer(block[:usable_length], dtype="<i2").reshape(-1, 2).astype(np.float64)
            count += len(samples)
            sums += samples.sum(axis=0)
            squares += np.square(samples).sum(axis=0)
            cross += float(np.dot(samples[:, 0], samples[:, 1]))

        return_code = process.wait(timeout=max(1, deadline - time.monotonic()))
        if return_code != 0 or pending or count < 16000:
            return False
        centered_squares = squares - np.square(sums) / count
        left_energy, right_energy = centered_squares
        if left_energy / count < 128**2 or right_energy / count < 128**2:
            return False
        centered_cross = cross - sums[0] * sums[1] / count
        correlation = centered_cross / math.sqrt(left_energy * right_energy)
        return bool(math.isfinite(correlation) and correlation >= 0.995)
    except (OSError, ValueError, subprocess.SubprocessError, ArithmeticError):
        return False
    finally:
        if process is not None:
            if process.poll() is None:
                process.kill()
            try:
                process.wait(timeout=5)
            except subprocess.SubprocessError:
                pass
            if process.stdout is not None:
                process.stdout.close()


def _file_sha256(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as model_file:
        for block in iter(lambda: model_file.read(1024 * 1024), b""):
            digest.update(block)
    return digest.hexdigest()


def _ensure_diarizer_model() -> Path:
    model_path = Path.home() / ".wespeaker" / "en" / "model.onnx"
    if model_path.is_file() and _file_sha256(model_path) == DIARIZER_SHA256:
        return model_path

    from huggingface_hub import hf_hub_download

    downloaded_path = Path(hf_hub_download(
        repo_id=DIARIZER_REPO,
        filename=DIARIZER_FILENAME,
        token=False,
    ))
    if _file_sha256(downloaded_path) != DIARIZER_SHA256:
        raise ValueError("Downloaded WeSpeaker model failed SHA256 verification")

    model_path.parent.mkdir(parents=True, exist_ok=True)
    file_descriptor, temporary_path = tempfile.mkstemp(prefix="model.onnx-", dir=model_path.parent)
    os.close(file_descriptor)
    try:
        shutil.copyfile(downloaded_path, temporary_path)
        os.replace(temporary_path, model_path)
    finally:
        Path(temporary_path).unlink(missing_ok=True)
    return model_path


def _speaker_channels(turns: list) -> dict:
    first_seen = {}
    for turn in turns:
        speaker = turn.speaker
        first_seen[speaker] = min(first_seen.get(speaker, float("inf")), float(turn.start))
    ordered = sorted(first_seen, key=lambda speaker: first_seen[speaker])
    return {speaker: CHANNELS[index][0] for index, speaker in enumerate(ordered[:2])}


def _overlap_speaker(start: float, end: float, turns: list, speaker_map: dict):
    overlaps = {}
    for turn in turns:
        overlap = max(0.0, min(end, float(turn.end)) - max(start, float(turn.start)))
        if overlap:
            overlaps[turn.speaker] = overlaps.get(turn.speaker, 0.0) + overlap
    if overlaps:
        return speaker_map.get(max(overlaps, key=lambda speaker: overlaps[speaker]))
    midpoint = (start + end) / 2
    for turn in turns:
        if float(turn.start) <= midpoint <= float(turn.end):
            return speaker_map.get(turn.speaker)
    return None


def _mono_segments(result: dict, turns: list, speaker_map: dict, start: float, duration: float):
    segments = result.get("segments", [])
    words_present = any(segment.get("words") for segment in segments)
    if not words_present:
        for segment in segments:
            segment_start = min(max(float(segment["start"]), 0.0), duration)
            segment_end = min(max(float(segment["end"]), segment_start), duration)
            text = str(segment.get("text", "")).strip()
            channel = _overlap_speaker(start + segment_start, start + segment_end, turns, speaker_map)
            if text and channel and segment_end > segment_start:
                yield {"type": "segment", "channel": channel, "start": start + segment_start,
                       "end": start + segment_end, "text": text}
        return

    current_channel = None
    current_start = current_end = None
    current_words = []
    for segment in segments:
        for word in segment.get("words", []):
            word_start = min(max(float(word.get("start", segment["start"])), 0.0), duration)
            word_end = min(max(float(word.get("end", word_start)), word_start), duration)
            text = str(word.get("word", ""))
            channel = _overlap_speaker(start + word_start, start + word_end, turns, speaker_map)
            if not text.strip() or not channel or word_end <= word_start:
                continue
            if channel != current_channel and current_words:
                assert current_start is not None and current_end is not None
                yield {"type": "segment", "channel": current_channel, "start": start + current_start,
                       "end": start + current_end, "text": "".join(current_words).strip()}
                current_words = []
            if not current_words:
                current_start, current_channel = word_start, channel
            current_end = word_end
            current_words.append(text)
    if current_words:
        assert current_start is not None and current_end is not None
        yield {"type": "segment", "channel": current_channel, "start": start + current_start,
               "end": start + current_end, "text": "".join(current_words).strip()}


def _ndjson(payload: dict) -> str:
    return json.dumps(payload, ensure_ascii=False, separators=(",", ":")) + "\n"


def _transcription_events(source: str, temp_dir: str, total: float, channels: int = 2,
                          audio_mode: str = "auto", operator_channel: str = "left") -> Iterator[str]:
    try:
        processed = 0.0
        turns = []
        speaker_map = {}
        mono_source = None
        mono_recording = audio_mode in ("mono", "stereo-mono") or (
            audio_mode == "auto" and (channels == 1 or (channels == 2 and _stereo_is_duplicate(source)))
        )
        if mono_recording:
            if diarize is None:
                raise RuntimeError("diarize is required for mono recordings")
            mono_source = os.path.join(temp_dir, "mono-16k.wav")
            if audio_mode == "stereo-mono":
                _decode_left_channel(source, mono_source)
            else:
                _decode_mono(source, mono_source)
            _ensure_diarizer_model()
            turns = list(diarize(mono_source, num_speakers=2).segments)
            speaker_map = _speaker_channels(turns)
        for start in range(0, math.ceil(total), CHUNK_SECONDS):
            chunk_duration = min(CHUNK_SECONDS, total - start)
            if not mono_recording and audio_mode == "stereo-split" and operator_channel == "right":
                chunk_channels = (("operator", 1), ("client", 0))
            else:
                chunk_channels = CHANNELS if not mono_recording else (("mono", 0),)
            for channel_name, channel_number in chunk_channels:
                wav_path = os.path.join(temp_dir, f"chunk-{start}-{channel_name}.wav")
                try:
                    if not mono_recording:
                        _decode_chunk(source, wav_path, channel_number, start, chunk_duration)
                    else:
                        assert mono_source is not None
                        _decode_chunk(mono_source, wav_path, 0, start, chunk_duration)
                    result = _transcribe_audio(wav_path, word_timestamps=mono_recording)
                    if mono_recording:
                        for event in _mono_segments(result, turns, speaker_map, start, chunk_duration):
                            yield _ndjson(event)
                        continue
                    for segment in result.get("segments", []):
                        # Whisper pads short audio to 30 seconds; keep the timeline inside the source chunk.
                        segment_start = min(max(float(segment["start"]), 0.0), chunk_duration)
                        segment_end = min(max(float(segment["end"]), segment_start), chunk_duration)
                        if segment_end <= segment_start or not str(segment.get("text", "")).strip():
                            continue
                        yield _ndjson({
                            "type": "segment",
                            "channel": channel_name,
                            "start": segment_start + start,
                            "end": segment_end + start,
                            "text": str(segment.get("text", "")),
                        })
                finally:
                    Path(wav_path).unlink(missing_ok=True)
            processed += chunk_duration
            yield _ndjson({"type": "progress", "processedSeconds": processed, "totalSeconds": total})
        yield _ndjson({"type": "done"})
    except GeneratorExit:
        raise
    except Exception as exc:  # Once headers are sent, report failures in-band.
        message = str(exc).strip() or "Transcription failed"
        yield _ndjson({"type": "error", "message": message})
    finally:
        # The upload and any transient decoded chunks are removed on completion or disconnect.
        import shutil

        shutil.rmtree(temp_dir, ignore_errors=True)


@app.get("/health")
def health() -> dict:
    return {"status": "ok"}


@app.post("/transcribe")
async def transcribe(request: Request) -> StreamingResponse:
    audio_mode = request.headers.get("x-audio-mode", "auto")
    operator_channel = request.headers.get("x-operator-channel", "left")
    if audio_mode not in ("auto", "mono", "stereo-mono", "stereo-split"):
        raise HTTPException(status_code=400, detail="X-Audio-Mode must be auto, mono, stereo-mono, or stereo-split")
    if operator_channel not in ("left", "right"):
        raise HTTPException(status_code=400, detail="X-Operator-Channel must be left or right")
    content_length = request.headers.get("content-length")
    if content_length:
        try:
            if int(content_length) > MAX_UPLOAD_BYTES:
                raise HTTPException(status_code=413, detail="Audio exceeds the 250 MB upload limit")
        except ValueError:
            raise HTTPException(status_code=400, detail="Invalid Content-Length")

    temp_dir = tempfile.mkdtemp(prefix="mlx-whisper-")
    upload_path = os.path.join(temp_dir, "upload")
    size = 0
    try:
        with open(upload_path, "wb") as upload:
            async for block in request.stream():
                size += len(block)
                if size > MAX_UPLOAD_BYTES:
                    raise HTTPException(status_code=413, detail="Audio exceeds the 250 MB upload limit")
                upload.write(block)
        if size == 0:
            raise HTTPException(status_code=400, detail="Request body is empty")
        try:
            duration, channels = _probe(upload_path)
        except (subprocess.SubprocessError, OSError, ValueError, json.JSONDecodeError) as exc:
            raise HTTPException(status_code=400, detail=f"Invalid or unsupported audio: {exc}") from exc
        expected_channels = {"mono": 1, "stereo-mono": 2, "stereo-split": 2}.get(audio_mode)
        if expected_channels is not None and channels != expected_channels:
            raise HTTPException(
                status_code=400,
                detail=(
                    f"Audio mode '{audio_mode}' requires a file with {expected_channels} channel(s); "
                    f"this file has {channels}."
                ),
            )
    except BaseException:
        import shutil

        shutil.rmtree(temp_dir, ignore_errors=True)
        raise

    return StreamingResponse(
        _transcription_events(upload_path, temp_dir, duration, channels, audio_mode, operator_channel),
        media_type="application/x-ndjson",
        headers={"Cache-Control": "no-cache", "X-Accel-Buffering": "no"},
    )
