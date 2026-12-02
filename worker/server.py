"""Bounded asynchronous job API for both macOS-native (MLX) and Linux (CPU) workers.

Inference runs only in the spawned child; the engine and model environment
(ENGINE, MODEL_SIZE, WHISPER_LANGUAGE) is resolved there by worker.app, never
forced by this parent process. Docker images set WORK_DIR=/jobs explicitly;
local runs default to the repository-local .data/jobs directory.
"""
import asyncio
import multiprocessing as mp
import os
import shutil
import time
import uuid
from collections import deque
from contextlib import asynccontextmanager
from pathlib import Path

from fastapi import FastAPI, HTTPException, Request

MAX_UPLOAD_BYTES = 250 * 1024 * 1024
MAX_JOBS = 3
HISTORY_TTL = 3600
MAX_EVENTS = 2000
MAX_HISTORY_JOBS = 32
CHILD_EXIT_GRACE_SECONDS = 0.5
ROOT = Path(os.environ.get("WORK_DIR", os.environ.get("JOBS_DIR", str(Path.cwd() / ".data" / "jobs"))))
jobs: dict[str, dict] = {}
waiting: deque[str] = deque()
active: str | None = None
uploading = False
lock = asyncio.Lock()


def _cleanup_directory() -> None:
    ROOT.mkdir(parents=True, exist_ok=True)
    for entry in ROOT.iterdir():
        if entry.is_dir():
            shutil.rmtree(entry, ignore_errors=True)
        else:
            entry.unlink(missing_ok=True)


def _position(job_id: str) -> int | None:
    try:
        return list(waiting).index(job_id) + 1
    except ValueError:
        return None


def _finalize(job: dict, status: str) -> None:
    if job.get("process") is not None:
        process = job["process"]
        if process.is_alive():
            process.terminate()
            process.join(timeout=1)
            if process.is_alive():
                process.kill()
        process.join(timeout=1)
        job["process"] = None
    if job.get("queue") is not None:
        job["queue"].close()
        job["queue"] = None
    shutil.rmtree(job["directory"], ignore_errors=True)
    job["status"] = status
    job["finished"] = time.monotonic()


def _child_exit_expired(job: dict, now: float) -> bool:
    """Allow the multiprocessing queue feeder to flush after child exit."""
    if job["process"].is_alive():
        job.pop("exit_observed_at", None)
        return False
    observed = job.setdefault("exit_observed_at", now)
    return now - observed >= CHILD_EXIT_GRACE_SECONDS


async def _manager() -> None:
    global active
    context = mp.get_context("spawn")
    while True:
        async with lock:
            now = time.monotonic()
            for key, job in list(jobs.items()):
                if job.get("finished") and now - job["finished"] > HISTORY_TTL:
                    del jobs[key]
            terminal = sorted(
                ((job["finished"], key) for key, job in jobs.items() if job.get("finished")),
            )
            for _finished, key in terminal[:-MAX_HISTORY_JOBS]:
                jobs.pop(key, None)
            if active:
                job = jobs.get(active)
                if job and job["status"] == "running":
                    try:
                        while True:
                            event = job["queue"].get_nowait()
                            if len(job["events"]) >= MAX_EVENTS:
                                job["events"].popleft()
                                job["base_cursor"] += 1
                            job["events"].append(event)
                            if event["type"] in ("done", "error"):
                                job["error"] = event.get("message") if event["type"] == "error" else None
                                _finalize(job, "succeeded" if event["type"] == "done" else "failed")
                                active = None
                                break
                    except Exception:
                        pass
                    if active and job["process"] is not None and _child_exit_expired(job, now):
                        job["error"] = "Transcription process exited unexpectedly"
                        _finalize(job, "failed")
                        active = None
            if active is None and waiting:
                next_id = waiting.popleft()
                job = jobs.get(next_id)
                if job and job["status"] == "queued":
                    q = context.Queue(maxsize=64)
                    from worker.runner import run_job
                    process = context.Process(target=run_job, args=(next_id, job["upload"], job["mode"], job["operator"], q))
                    job.update(status="running", phase="transcribing", queue=q, process=process)
                    active = next_id
                    process.start()
        await asyncio.sleep(0.05)


@asynccontextmanager
async def lifespan(_app):
    global active, uploading
    _cleanup_directory()
    jobs.clear(); waiting.clear(); active = None; uploading = False
    task = asyncio.create_task(_manager())
    yield
    task.cancel()
    try:
        await task
    except asyncio.CancelledError:
        pass
    for job in jobs.values():
        if job["status"] == "running":
            _finalize(job, "cancelled")


app = FastAPI(title="Whisper job manager", lifespan=lifespan)


@app.get("/health")
async def health() -> dict:
    return {"status": "ok"}


@app.post("/jobs", status_code=202)
async def create_job(request: Request) -> dict:
    global uploading
    mode = request.headers.get("x-audio-mode", "auto")
    operator = request.headers.get("x-operator-channel", "left")
    if mode not in ("auto", "mono", "stereo-mono", "stereo-split"):
        raise HTTPException(400, "Invalid X-Audio-Mode")
    if operator not in ("left", "right"):
        raise HTTPException(400, "Invalid X-Operator-Channel")
    length = request.headers.get("content-length")
    if length:
        try:
            if int(length) < 0:
                raise ValueError()
            if int(length) > MAX_UPLOAD_BYTES:
                raise HTTPException(413, "Audio exceeds 250 MiB")
        except ValueError as exc:
            raise HTTPException(400, "Invalid Content-Length") from exc
    async with lock:
        if uploading or sum(j["status"] in ("uploading", "queued", "running") for j in jobs.values()) >= MAX_JOBS:
            raise HTTPException(429, "Job capacity reached")
        uploading = True
        job_id = str(uuid.uuid4())
        directory = ROOT / job_id
        directory.mkdir(parents=True, exist_ok=True)
        upload_path = directory / "upload"
        jobs[job_id] = {"id": job_id, "status": "uploading", "phase": "uploading", "directory": str(directory),
                        "upload": str(upload_path), "mode": mode, "operator": operator, "events": deque(), "base_cursor": 0}
    size = 0
    try:
        with upload_path.open("wb") as stream:
            async for block in request.stream():
                size += len(block)
                if size > MAX_UPLOAD_BYTES:
                    raise HTTPException(413, "Audio exceeds 250 MiB")
                await asyncio.to_thread(stream.write, block)
        if not size:
            raise HTTPException(400, "Request body is empty")
        async with lock:
            job = jobs[job_id]
            job.update(status="queued", phase="queued")
            waiting.append(job_id)
    except BaseException:
        async with lock:
            jobs.pop(job_id, None)
            shutil.rmtree(directory, ignore_errors=True)
        raise
    finally:
        async with lock:
            uploading = False
    return {"id": job_id, "status": "queued"}


@app.get("/jobs/{job_id}")
async def get_job(job_id: str, after: int = 0) -> dict:
    if after < 0:
        raise HTTPException(400, "after must be nonnegative")
    async with lock:
        job = jobs.get(job_id)
        if not job:
            raise HTTPException(404, "Unknown job")
        events = list(job["events"])
        base = job["base_cursor"]
        cursor = max(after, base)
        offset = cursor - base
        page = events[offset:offset + 100]
        next_cursor = cursor + len(page)
        result = {"id": job_id, "status": job["status"], "phase": job.get("phase"),
                  "queuePosition": _position(job_id) if job["status"] == "queued" else None,
                  "events": page, "nextCursor": next_cursor,
                  "hasMore": offset + len(page) < len(events), "error": job.get("error")}
        return result


@app.delete("/jobs/{job_id}")
async def cancel_job(job_id: str) -> dict:
    global active
    async with lock:
        job = jobs.get(job_id)
        if not job:
            raise HTTPException(404, "Unknown job")
        if job["status"] in ("queued", "running", "uploading"):
            try:
                waiting.remove(job_id)
            except ValueError:
                pass
            if active == job_id:
                active = None
            _finalize(job, "cancelled")
        return {"id": job_id, "status": job["status"]}
