from fastapi.testclient import TestClient
import importlib
import uuid

from worker import server


def test_job_queue_cancel_and_unknown_job(monkeypatch, tmp_path):
    async def idle_manager():
        import asyncio
        await asyncio.Event().wait()

    monkeypatch.setattr(server, "ROOT", tmp_path)
    monkeypatch.setattr(server, "_manager", idle_manager)
    with TestClient(server.app) as client:
        assert client.get("/health").json() == {"status": "ok"}
        created = client.post("/jobs", content=b"synthetic audio")
        assert created.status_code == 202
        job_id = created.json()["id"]
        assert str(uuid.UUID(job_id)) == job_id
        status = client.get(f"/jobs/{job_id}").json()
        assert status["status"] == "queued"
        assert status["queuePosition"] == 1
        assert status["events"] == []
        assert client.delete(f"/jobs/{job_id}").json() == {"id": job_id, "status": "cancelled"}
        assert client.delete(f"/jobs/{job_id}").json()["status"] == "cancelled"
        assert client.get("/jobs/missing").status_code == 404


def test_rejects_invalid_headers_before_upload(monkeypatch, tmp_path):
    async def idle_manager():
        import asyncio
        await asyncio.Event().wait()

    monkeypatch.setattr(server, "ROOT", tmp_path)
    monkeypatch.setattr(server, "_manager", idle_manager)
    with TestClient(server.app) as client:
        response = client.post("/jobs", content=b"", headers={"X-Audio-Mode": "invalid"})
        assert response.status_code == 400


def test_child_exit_has_bounded_queue_drain_grace():
    class ExitedProcess:
        def is_alive(self):
            return False

    job = {"process": ExitedProcess()}
    now = 10.0
    assert server._child_exit_expired(job, now) is False
    assert server._child_exit_expired(job, now + server.CHILD_EXIT_GRACE_SECONDS - 0.01) is False
    assert server._child_exit_expired(job, now + server.CHILD_EXIT_GRACE_SECONDS) is True


def test_queue_capacity_and_event_cursor_contract(monkeypatch, tmp_path):
    async def idle_manager():
        import asyncio
        await asyncio.Event().wait()

    monkeypatch.setattr(server, "ROOT", tmp_path)
    monkeypatch.setattr(server, "_manager", idle_manager)
    with TestClient(server.app) as client:
        jobs = [client.post("/jobs", content=b"synthetic audio").json() for _ in range(3)]
        assert all(job["status"] == "queued" for job in jobs)
        assert client.post("/jobs", content=b"another audio").status_code == 429

        first_id = jobs[0]["id"]
        server.jobs[first_id]["events"].extend([
            {"type": "progress", "processedSeconds": 1, "totalSeconds": 2},
            {"type": "segment", "channel": "operator", "start": 0, "end": 1, "text": "тест"},
        ])
        first_page = client.get(f"/jobs/{first_id}?after=0").json()
        assert first_page["nextCursor"] == 2
        assert first_page["hasMore"] is False
        assert [event["type"] for event in first_page["events"]] == ["progress", "segment"]
        assert client.get(f"/jobs/{first_id}?after=-1").status_code == 400

        assert client.delete(f"/jobs/{first_id}").json()["status"] == "cancelled"
        replacement = client.post("/jobs", content=b"replacement audio")
        assert replacement.status_code == 202
        assert replacement.json()["status"] == "queued"


def test_jobs_root_env_precedence_and_repo_local_fallback(monkeypatch, tmp_path):
    work_dir = tmp_path / "work"
    jobs_dir = tmp_path / "jobs"
    repo_dir = tmp_path / "repo"
    repo_dir.mkdir()

    monkeypatch.setenv("WORK_DIR", str(work_dir))
    monkeypatch.setenv("JOBS_DIR", str(jobs_dir))
    assert importlib.reload(server).ROOT == work_dir

    monkeypatch.delenv("WORK_DIR")
    assert importlib.reload(server).ROOT == jobs_dir

    monkeypatch.delenv("JOBS_DIR")
    monkeypatch.chdir(repo_dir)
    assert importlib.reload(server).ROOT == repo_dir / ".data" / "jobs"
