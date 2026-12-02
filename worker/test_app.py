import json
import hashlib
import struct
import sys
import tempfile
from types import SimpleNamespace

from fastapi.testclient import TestClient
import huggingface_hub

from worker import app as worker


def test_health():
    response = TestClient(worker.app).get("/health")
    assert response.status_code == 200
    assert response.json() == {"status": "ok"}


def test_transcribe_streams_both_channels_and_progress(monkeypatch):
    def fake_run(command, **kwargs):
        if command[0] == "ffprobe":
            class Result:
                stdout = json.dumps({"streams": [{"channels": 2, "duration": "31"}]})
            return Result()
        return None

    def fake_transcribe(path, **kwargs):
        assert kwargs == {
            "path_or_hf_repo": "mlx-community/whisper-large-v3-turbo",
            "language": "ru",
            "task": "transcribe",
        }
        start, end = (0.0, 0.5) if "chunk-30-" in path else (1.0, 2.0)
        return {"segments": [{"start": start, "end": end, "text": " речь"}]}

    monkeypatch.setenv("ENGINE", "mlx")
    monkeypatch.delenv("MODEL_SIZE", raising=False)
    monkeypatch.delenv("WHISPER_LANGUAGE", raising=False)
    monkeypatch.setattr(worker.subprocess, "run", fake_run)
    monkeypatch.setattr(worker, "_stereo_is_duplicate", lambda source: False)
    monkeypatch.setattr(worker, "mlx_whisper", SimpleNamespace(transcribe=fake_transcribe))
    monkeypatch.setattr(worker, "_decode_chunk", lambda *args: None)

    response = TestClient(worker.app).post("/transcribe", content=b"audio")
    assert response.status_code == 200
    events = [json.loads(line) for line in response.text.splitlines()]
    assert [event["type"] for event in events] == [
        "segment", "segment", "progress", "segment", "segment", "progress", "done",
    ]
    assert events[0] == {
        "type": "segment", "channel": "operator", "start": 1.0, "end": 2.0, "text": " речь",
    }
    assert events[1]["channel"] == "client"
    assert events[2] == {"type": "progress", "processedSeconds": 30, "totalSeconds": 31.0}
    assert events[5] == {"type": "progress", "processedSeconds": 31.0, "totalSeconds": 31.0}


def test_mono_word_timestamps_group_by_first_encountered_speaker(monkeypatch, tmp_path):
    def fake_run(command, **kwargs):
        class Result:
            stdout = json.dumps({"streams": [{"channels": 1, "duration": "4"}]})
        return Result()

    turns = [
        SimpleNamespace(start=0.0, end=2.0, speaker="later-sort"),
        SimpleNamespace(start=2.0, end=4.0, speaker="second"),
    ]
    diarize_calls = []

    def fake_diarize(path, num_speakers):
        diarize_calls.append((path, num_speakers))
        return SimpleNamespace(segments=turns)

    def fake_transcribe(path, **kwargs):
        assert kwargs["word_timestamps"] is True
        return {"segments": [{"start": 0, "end": 4, "text": "first words second words", "words": [
            {"start": 0.1, "end": 0.4, "word": "First "},
            {"start": 0.5, "end": 0.8, "word": "words "},
            {"start": 2.1, "end": 2.4, "word": "Second "},
            {"start": 2.5, "end": 2.8, "word": "words"},
        ]}]}

    monkeypatch.setenv("ENGINE", "mlx")
    monkeypatch.setattr(worker.subprocess, "run", fake_run)
    monkeypatch.setattr(worker, "diarize", fake_diarize)
    monkeypatch.setattr(worker, "_ensure_diarizer_model", lambda: None)
    monkeypatch.setattr(worker, "mlx_whisper", SimpleNamespace(transcribe=fake_transcribe))
    monkeypatch.setattr(worker, "_decode_mono", lambda *args: None)
    monkeypatch.setattr(worker, "_decode_chunk", lambda *args: None)

    response = TestClient(worker.app).post("/transcribe", content=b"audio")
    events = [json.loads(line) for line in response.text.splitlines()]
    segments = [event for event in events if event["type"] == "segment"]
    assert [(event["channel"], event["text"]) for event in segments] == [
        ("operator", "First words"), ("client", "Second words"),
    ]
    assert len(diarize_calls) == 1 and diarize_calls[0][1] == 2
    assert events[-2] == {"type": "progress", "processedSeconds": 4.0, "totalSeconds": 4.0}


def test_duplicate_stereo_uses_full_recording_mono_diarization(monkeypatch, tmp_path):
    monkeypatch.setenv("ENGINE", "mlx")
    monkeypatch.setattr(worker, "_stereo_is_duplicate", lambda source: True)
    monkeypatch.setattr(worker, "_decode_mono", lambda *args: None)
    monkeypatch.setattr(worker, "_decode_chunk", lambda *args: None)
    turns = [SimpleNamespace(start=0.0, end=4.0, speaker="speaker")]
    diarize_calls = []
    monkeypatch.setattr(worker, "diarize", lambda path, num_speakers: (
        diarize_calls.append((path, num_speakers)) or SimpleNamespace(segments=turns)
    ))
    monkeypatch.setattr(worker, "_ensure_diarizer_model", lambda: None)
    transcribe_calls = []

    def fake_transcribe(path, **kwargs):
        transcribe_calls.append(kwargs)
        return {"segments": [{"start": 0.1, "end": 0.5, "text": "Hello", "words": [
            {"start": 0.1, "end": 0.5, "word": "Hello"},
        ]}]}

    monkeypatch.setattr(worker, "mlx_whisper", SimpleNamespace(transcribe=fake_transcribe))
    temp_dir = tmp_path / "duplicate-stereo"
    temp_dir.mkdir()
    events = [json.loads(event) for event in worker._transcription_events("stereo.wav", str(temp_dir), 4, 2)]

    assert len(diarize_calls) == 1 and diarize_calls[0][1] == 2
    assert len(transcribe_calls) == 1 and transcribe_calls[0]["word_timestamps"] is True
    assert [event["channel"] for event in events if event["type"] == "segment"] == ["operator"]
    assert events[-1] == {"type": "done"}


def test_stereo_mono_extracts_left_channel_and_diarizes(monkeypatch):
    commands = []
    def fake_run(command, **kwargs):
        if command[0] == "ffprobe":
            return SimpleNamespace(stdout=json.dumps({"streams": [{"channels": 2, "duration": "2"}]}))
        commands.append(command)
    monkeypatch.setenv("ENGINE", "mlx")
    monkeypatch.setattr(worker.subprocess, "run", fake_run)
    monkeypatch.setattr(worker, "_ensure_diarizer_model", lambda: None)
    monkeypatch.setattr(worker, "diarize", lambda *args, **kwargs: SimpleNamespace(segments=[]))
    monkeypatch.setattr(worker, "_decode_chunk", lambda *args: None)
    monkeypatch.setattr(worker, "mlx_whisper", SimpleNamespace(transcribe=lambda *args, **kwargs: {"segments": []}))
    monkeypatch.setattr(worker, "_decode_left_channel", lambda source, destination: commands.append(
        ["extract-left", source, destination]
    ))
    response = TestClient(worker.app).post("/transcribe", content=b"audio", headers={"X-Audio-Mode": "stereo-mono"})
    assert response.status_code == 200
    assert any(command[0] == "extract-left" for command in commands)


def test_manual_mono_does_not_run_duplicate_detection(monkeypatch):
    def fake_run(command, **kwargs):
        return SimpleNamespace(stdout=json.dumps({"streams": [{"channels": 1, "duration": "2"}]}))
    monkeypatch.setenv("ENGINE", "mlx")
    monkeypatch.setattr(worker.subprocess, "run", fake_run)
    monkeypatch.setattr(worker, "_stereo_is_duplicate", lambda source: (_ for _ in ()).throw(AssertionError()))
    monkeypatch.setattr(worker, "_decode_mono", lambda *args: None)
    monkeypatch.setattr(worker, "_decode_chunk", lambda *args: None)
    monkeypatch.setattr(worker, "diarize", lambda *args, **kwargs: SimpleNamespace(segments=[]))
    monkeypatch.setattr(worker, "_ensure_diarizer_model", lambda: None)
    monkeypatch.setattr(worker, "mlx_whisper", SimpleNamespace(transcribe=lambda *args, **kwargs: {"segments": []}))
    response = TestClient(worker.app).post("/transcribe", content=b"audio", headers={"X-Audio-Mode": "mono"})
    assert response.status_code == 200
    assert json.loads(response.text.splitlines()[-1]) == {"type": "done"}


def test_stereo_split_forces_split_and_maps_right_as_operator(monkeypatch):
    def fake_run(command, **kwargs):
        return SimpleNamespace(stdout=json.dumps({"streams": [{"channels": 2, "duration": "2"}]}))
    decoded_channels = []
    monkeypatch.setenv("ENGINE", "mlx")
    monkeypatch.setattr(worker.subprocess, "run", fake_run)
    monkeypatch.setattr(worker, "_stereo_is_duplicate", lambda source: (_ for _ in ()).throw(AssertionError()))
    monkeypatch.setattr(worker, "_decode_chunk", lambda source, path, channel, *args: decoded_channels.append(channel))
    monkeypatch.setattr(worker, "mlx_whisper", SimpleNamespace(transcribe=lambda *args, **kwargs: {
        "segments": [{"start": 0, "end": 1, "text": "speech"}],
    }))
    response = TestClient(worker.app).post(
        "/transcribe", content=b"audio", headers={"X-Audio-Mode": "stereo-split", "X-Operator-Channel": "right"},
    )
    events = [json.loads(line) for line in response.text.splitlines()]
    assert response.status_code == 200
    assert decoded_channels == [1, 0]
    assert [event["channel"] for event in events if event["type"] == "segment"] == ["operator", "client"]


def test_invalid_modes_and_channel_mismatch_rejected_before_streaming(monkeypatch):
    def fake_run(command, **kwargs):
        return SimpleNamespace(stdout=json.dumps({"streams": [{"channels": 1, "duration": "2"}]}))
    monkeypatch.setattr(worker.subprocess, "run", fake_run)
    client = TestClient(worker.app)
    for headers in (
        {"X-Audio-Mode": "unknown"},
        {"X-Operator-Channel": "center"},
        {"X-Audio-Mode": "stereo-mono"},
        {"X-Audio-Mode": "stereo-split"},
    ):
        response = client.post("/transcribe", content=b"audio", headers=headers)
        assert response.status_code == 400
        assert "application/x-ndjson" not in response.headers.get("content-type", "")


def test_stereo_duplicate_classifier_accepts_near_identical_non_silent_channels(monkeypatch):
    pcm = b"".join(struct.pack("<hh", value, value + 3) for value in range(-8000, 8000))
    monkeypatch.setattr(worker.select, "select", lambda *args: ([args[0][0]], [], []))

    class FakeProcess:
        def __init__(self):
            self.stdout = tempfile.TemporaryFile()
            self.stdout.write(pcm)
            self.stdout.seek(0)
            self.returncode = 0

        def wait(self, **kwargs):
            return self.returncode

        def poll(self):
            return self.returncode

    process = FakeProcess()
    monkeypatch.setattr(worker.subprocess, "Popen", lambda *args, **kwargs: process)
    assert worker._stereo_is_duplicate("stereo.wav") is True


def test_stereo_duplicate_classifier_conservatively_rejects_silent_audio(monkeypatch):
    pcm = b"\0" * (16000 * 4)
    monkeypatch.setattr(worker.select, "select", lambda *args: ([args[0][0]], [], []))

    class FakeProcess:
        def __init__(self):
            self.stdout = tempfile.TemporaryFile()
            self.stdout.write(pcm)
            self.stdout.seek(0)

        def wait(self, **kwargs):
            return 0

        def poll(self):
            return 0

    process = FakeProcess()
    monkeypatch.setattr(worker.subprocess, "Popen", lambda *args, **kwargs: process)
    assert worker._stereo_is_duplicate("silent.wav") is False


def test_ensure_diarizer_model_downloads_verifies_and_caches(monkeypatch, tmp_path):
    payload = b"test onnx model bytes"
    source_path = tmp_path / "downloaded.onnx"
    source_path.write_bytes(payload)
    monkeypatch.setattr(worker.Path, "home", lambda: tmp_path / "home")
    monkeypatch.setattr(worker, "DIARIZER_SHA256", hashlib.sha256(payload).hexdigest())
    calls = []

    def fake_hf_hub_download(**kwargs):
        calls.append(kwargs)
        return str(source_path)

    monkeypatch.setattr(huggingface_hub, "hf_hub_download", fake_hf_hub_download)
    destination = worker._ensure_diarizer_model()

    assert destination == tmp_path / "home" / ".wespeaker" / "en" / "model.onnx"
    assert destination.read_bytes() == payload
    assert calls == [{
        "repo_id": worker.DIARIZER_REPO,
        "filename": worker.DIARIZER_FILENAME,
        "token": False,
    }]

    def unexpected_download(**kwargs):
        raise AssertionError("valid cached model should be reused")

    monkeypatch.setattr(huggingface_hub, "hf_hub_download", unexpected_download)
    assert worker._ensure_diarizer_model() == destination


def test_rejects_more_than_two_channels_before_streaming(monkeypatch):
    def fake_run(command, **kwargs):
        class Result:
            stdout = json.dumps({"streams": [{"channels": 3, "duration": "10"}]})
        return Result()

    monkeypatch.setattr(worker.subprocess, "run", fake_run)
    response = TestClient(worker.app).post("/transcribe", content=b"audio")
    assert response.status_code == 400
    assert "one or two channels" in response.json()["detail"]


def test_timestamps_are_clipped_to_short_recording(monkeypatch, tmp_path):
    monkeypatch.setenv("ENGINE", "mlx")
    monkeypatch.setattr(worker, "_decode_chunk", lambda *args: None)
    monkeypatch.setattr(worker, "mlx_whisper", SimpleNamespace(transcribe=lambda *args, **kwargs: {
        "segments": [{"start": 0.0, "end": 29.98, "text": "Фраза"}],
    }))
    temp_dir = tmp_path / "chunks"
    temp_dir.mkdir()
    events = [json.loads(event) for event in worker._transcription_events("audio.wav", str(temp_dir), 2.0)]
    assert [event["end"] for event in events if event["type"] == "segment"] == [2.0, 2.0]


def test_rejects_oversized_content_length(monkeypatch):
    response = TestClient(worker.app).post(
        "/transcribe", content=b"", headers={"content-length": str(worker.MAX_UPLOAD_BYTES + 1)},
    )
    assert response.status_code == 413


def test_cpu_engine_maps_faster_whisper_segments_and_words(monkeypatch):
    class Model:
        def transcribe(self, path, **kwargs):
            assert kwargs == {"language": "ru", "beam_size": 1, "condition_on_previous_text": False,
                             "word_timestamps": True}
            word = SimpleNamespace(start=0.1, end=0.4, word=" привет")
            segment = SimpleNamespace(start=0.0, end=1.0, text=" привет", words=[word])
            return iter([segment]), SimpleNamespace(language="ru")

    class WhisperModel:
        def __init__(self, *args, **kwargs):
            assert args == ("small",)
            assert kwargs == {"device": "cpu", "compute_type": "int8", "cpu_threads": 2, "num_workers": 1}

        def transcribe(self, *args, **kwargs):
            return Model().transcribe(*args, **kwargs)

    monkeypatch.setenv("ENGINE", "cpu")
    monkeypatch.setenv("MODEL_SIZE", "small")
    monkeypatch.setenv("CPU_THREADS", "2")
    monkeypatch.delenv("WHISPER_LANGUAGE", raising=False)
    monkeypatch.setattr(worker, "_cpu_model", None)
    monkeypatch.setitem(sys.modules, "faster_whisper", SimpleNamespace(WhisperModel=WhisperModel))
    result = worker._transcribe_audio("chunk.wav", word_timestamps=True)
    assert result == {"segments": [{"start": 0.0, "end": 1.0, "text": " привет",
                                    "words": [{"start": 0.1, "end": 0.4, "word": " привет"}]}]}


def test_cpu_engine_rejects_invalid_model_size_before_loading(monkeypatch):
    monkeypatch.setenv("ENGINE", "cpu")
    monkeypatch.setenv("MODEL_SIZE", "not-a-model")
    monkeypatch.setattr(worker, "_cpu_model", None)
    try:
        worker._transcribe_audio("chunk.wav")
    except ValueError as error:
        assert "MODEL_SIZE" in str(error)
    else:
        raise AssertionError("invalid model size was accepted")


def test_default_engine_is_mlx_only_on_apple_silicon(monkeypatch):
    monkeypatch.delenv("ENGINE", raising=False)

    monkeypatch.setattr(worker.platform, "system", lambda: "Darwin")
    monkeypatch.setattr(worker.platform, "machine", lambda: "arm64")
    assert worker._engine() == "mlx"

    monkeypatch.setattr(worker.platform, "machine", lambda: "x86_64")
    assert worker._engine() == "cpu"

    monkeypatch.setattr(worker.platform, "system", lambda: "Linux")
    monkeypatch.setattr(worker.platform, "machine", lambda: "x86_64")
    assert worker._engine() == "cpu"

    monkeypatch.setattr(worker.platform, "machine", lambda: "aarch64")
    assert worker._engine() == "cpu"


def test_explicit_engine_overrides_platform_default_case_insensitively(monkeypatch):
    monkeypatch.setattr(worker.platform, "system", lambda: "Darwin")
    monkeypatch.setattr(worker.platform, "machine", lambda: "arm64")

    monkeypatch.setenv("ENGINE", "cpu")
    assert worker._engine() == "cpu"

    monkeypatch.setenv("ENGINE", "CPU")
    assert worker._engine() == "cpu"

    monkeypatch.setattr(worker.platform, "system", lambda: "Linux")
    monkeypatch.setenv("ENGINE", "MLX")
    assert worker._engine() == "mlx"

    monkeypatch.setenv("ENGINE", "cuda")
    assert worker._engine() == "cuda"

    monkeypatch.setenv("ENGINE", "CUDA")
    assert worker._engine() == "cuda"


def test_unknown_engine_value_is_rejected(monkeypatch):
    monkeypatch.setenv("ENGINE", "gpu")
    try:
        worker._engine()
    except ValueError as error:
        assert "ENGINE" in str(error)
        assert "mlx" in str(error)
        assert "cpu" in str(error)
        assert "cuda" in str(error)
    else:
        raise AssertionError("unknown ENGINE value was accepted")


def test_mlx_engine_builds_repo_from_model_size(monkeypatch):
    calls = []

    def fake_transcribe(path, **kwargs):
        calls.append(kwargs)
        return {"segments": []}

    monkeypatch.setenv("ENGINE", "mlx")
    monkeypatch.setenv("MODEL_SIZE", "medium")
    monkeypatch.delenv("WHISPER_LANGUAGE", raising=False)
    monkeypatch.setattr(worker, "mlx_whisper", SimpleNamespace(transcribe=fake_transcribe))

    worker._transcribe_audio("chunk.wav")

    assert calls == [{"path_or_hf_repo": "mlx-community/whisper-medium", "language": "ru", "task": "transcribe"}]


def test_mlx_engine_rejects_invalid_model_size_before_transcribing(monkeypatch):
    def fail_transcribe(*args, **kwargs):
        raise AssertionError("transcribe must not run with an invalid MODEL_SIZE")

    monkeypatch.setenv("ENGINE", "mlx")
    monkeypatch.setenv("MODEL_SIZE", "not-a-model")
    monkeypatch.setattr(worker, "mlx_whisper", SimpleNamespace(transcribe=fail_transcribe))
    try:
        worker._transcribe_audio("chunk.wav")
    except ValueError as error:
        assert "MODEL_SIZE" in str(error)
    else:
        raise AssertionError("invalid model size was accepted")


def test_whisper_language_passes_through_to_mlx_engine(monkeypatch):
    calls = []

    def fake_transcribe(path, **kwargs):
        calls.append(kwargs)
        return {"segments": []}

    monkeypatch.setenv("ENGINE", "mlx")
    monkeypatch.setenv("MODEL_SIZE", "small")
    monkeypatch.setenv("WHISPER_LANGUAGE", "en")
    monkeypatch.setattr(worker, "mlx_whisper", SimpleNamespace(transcribe=fake_transcribe))

    worker._transcribe_audio("chunk.wav")

    assert calls[0]["language"] == "en"


def test_whisper_language_passes_through_to_cpu_engine(monkeypatch):
    transcribe_kwargs = []

    class WhisperModel:
        def __init__(self, *args, **kwargs):
            pass

        def transcribe(self, path, **kwargs):
            transcribe_kwargs.append(kwargs)
            return iter([]), SimpleNamespace(language="en")

    monkeypatch.setenv("ENGINE", "cpu")
    monkeypatch.setenv("MODEL_SIZE", "small")
    monkeypatch.setenv("WHISPER_LANGUAGE", "en")
    monkeypatch.setattr(worker, "_cpu_model", None)
    monkeypatch.setitem(sys.modules, "faster_whisper", SimpleNamespace(WhisperModel=WhisperModel))

    worker._transcribe_audio("chunk.wav")

    assert transcribe_kwargs[0]["language"] == "en"


def test_cuda_engine_uses_faster_whisper_on_gpu_with_float16(monkeypatch):
    constructor_calls = []
    transcribe_kwargs = []

    class WhisperModel:
        def __init__(self, *args, **kwargs):
            constructor_calls.append((args, kwargs))

        def transcribe(self, path, **kwargs):
            transcribe_kwargs.append(kwargs)
            segment = SimpleNamespace(start=0.0, end=1.0, text=" hello", words=None)
            return iter([segment]), SimpleNamespace(language="ru")

    monkeypatch.setenv("ENGINE", "cuda")
    monkeypatch.delenv("MODEL_SIZE", raising=False)
    monkeypatch.delenv("WHISPER_LANGUAGE", raising=False)
    monkeypatch.setenv("CPU_THREADS", "99")  # cpu_threads applies to ENGINE=cpu only and must not be validated here
    monkeypatch.setattr(worker, "_cpu_model", None)
    monkeypatch.setitem(sys.modules, "faster_whisper", SimpleNamespace(WhisperModel=WhisperModel))

    result = worker._transcribe_audio("chunk.wav")

    assert constructor_calls == [
        (("small",), {"device": "cuda", "compute_type": "float16", "num_workers": 1}),
    ]
    assert transcribe_kwargs == [{"language": "ru", "beam_size": 1,
                                  "condition_on_previous_text": False, "word_timestamps": False}]
    assert result == {"segments": [{"start": 0.0, "end": 1.0, "text": " hello"}]}


def test_whisper_language_auto_disables_language_for_mlx_engine(monkeypatch):
    calls = []

    def fake_transcribe(path, **kwargs):
        calls.append(kwargs)
        return {"segments": []}

    monkeypatch.setenv("ENGINE", "mlx")
    monkeypatch.setenv("MODEL_SIZE", "small")
    monkeypatch.setenv("WHISPER_LANGUAGE", " Auto ")
    monkeypatch.setattr(worker, "mlx_whisper", SimpleNamespace(transcribe=fake_transcribe))

    worker._transcribe_audio("chunk.wav")

    assert calls == [{"path_or_hf_repo": "mlx-community/whisper-small", "language": None, "task": "transcribe"}]


def test_whisper_language_auto_disables_language_for_cpu_engine(monkeypatch):
    transcribe_kwargs = []

    class WhisperModel:
        def __init__(self, *args, **kwargs):
            pass

        def transcribe(self, path, **kwargs):
            transcribe_kwargs.append(kwargs)
            return iter([]), SimpleNamespace(language="en")

    monkeypatch.setenv("ENGINE", "cpu")
    monkeypatch.delenv("MODEL_SIZE", raising=False)
    monkeypatch.delenv("CPU_THREADS", raising=False)
    monkeypatch.setenv("WHISPER_LANGUAGE", "AUTO")
    monkeypatch.setattr(worker, "_cpu_model", None)
    monkeypatch.setitem(sys.modules, "faster_whisper", SimpleNamespace(WhisperModel=WhisperModel))

    worker._transcribe_audio("chunk.wav")

    assert transcribe_kwargs[0]["language"] is None


def test_whisper_language_non_auto_values_pass_through_verbatim(monkeypatch):
    calls = []

    def fake_transcribe(path, **kwargs):
        calls.append(kwargs)
        return {"segments": []}

    monkeypatch.setenv("ENGINE", "mlx")
    monkeypatch.setenv("MODEL_SIZE", "small")
    monkeypatch.setenv("WHISPER_LANGUAGE", "EN")
    monkeypatch.setattr(worker, "mlx_whisper", SimpleNamespace(transcribe=fake_transcribe))

    worker._transcribe_audio("chunk.wav")

    assert calls[0]["language"] == "EN"


def test_mode_channel_mismatch_detail_is_english(monkeypatch):
    def fake_run(command, **kwargs):
        return SimpleNamespace(stdout=json.dumps({"streams": [{"channels": 1, "duration": "2"}]}))

    monkeypatch.setattr(worker.subprocess, "run", fake_run)

    response = TestClient(worker.app).post(
        "/transcribe", content=b"audio", headers={"X-Audio-Mode": "stereo-split"},
    )

    assert response.status_code == 400
    assert response.json()["detail"] == (
        "Audio mode 'stereo-split' requires a file with 2 channel(s); this file has 1."
    )
    assert "application/x-ndjson" not in response.headers.get("content-type", "")
