"""Spawn target: keep inference imports out of the API parent process.

ENGINE is deliberately not forced here or in worker.server: worker.app resolves
it inside this child process (default mlx on Apple Silicon macOS, cpu
elsewhere; Docker images set ENGINE=cpu explicitly).
"""
import json
import os
import queue
import shutil
import tempfile
import time


def run_job(job_id: str, upload_path: str, audio_mode: str, operator_channel: str, events) -> None:
    from worker.app import _probe, _transcription_events

    temp_dir = tempfile.mkdtemp(prefix=f"{job_id}-", dir=os.path.dirname(upload_path))
    try:
        try:
            duration, channels = _probe(upload_path)
            expected = {"mono": 1, "stereo-mono": 2, "stereo-split": 2}.get(audio_mode)
            if expected is not None and channels != expected:
                raise ValueError(f"Audio mode {audio_mode} requires {expected} channel(s); found {channels}")
            for line in _transcription_events(upload_path, temp_dir, duration, channels, audio_mode, operator_channel):
                payload = json.loads(line)
                while True:
                    try:
                        events.put(payload, timeout=0.25)
                        break
                    except queue.Full:
                        time.sleep(0.05)
                if payload["type"] in ("done", "error"):
                    break
        except Exception as exc:
            events.put({"type": "error", "message": str(exc) or "Transcription failed"})
    finally:
        shutil.rmtree(temp_dir, ignore_errors=True)
