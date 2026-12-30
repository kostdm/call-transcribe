import sys
import wave
from types import SimpleNamespace

import numpy as np
import pytest

from worker import diarization


def test_speakers_are_clustered_across_blocks_without_repeating_the_overlap(monkeypatch, tmp_path):
    rate = diarization.RATE
    path = tmp_path / "call.wav"
    samples = (3000 * np.sin(np.arange(rate * 6) * 0.1)).astype("<i2")
    with wave.open(str(path), "wb") as audio:
        audio.setparams((1, 2, rate, 0, "NONE", ""))
        audio.writeframes(samples.tobytes())

    blocks = []

    def speech(pcm, **kwargs):
        blocks.append(len(pcm))
        assert pcm.dtype == np.float32 and np.abs(pcm).max() < 1
        if len(blocks) == 1:
            return [{"start": 0, "end": rate}, {"start": rate * 2, "end": int(rate * 3.5)}]
        return [{"start": rate // 2, "end": rate * 2}]

    vectors = iter([[1, 0], [0, 1], [2, 0]])

    def run(outputs, inputs):
        features = inputs["feats"]
        assert outputs == ["embs"] and features.shape[::2] == (1, 80)
        assert np.isfinite(features).all()
        assert np.allclose(features.mean(axis=1), 0, atol=1e-4)
        return [np.array([next(vectors)], dtype=np.float32)]

    def session(model, options, providers):
        assert model == str(tmp_path / "verified.onnx") and providers == ["CPUExecutionProvider"]
        return SimpleNamespace(run=run)

    monkeypatch.setattr(diarization, "BLOCK", rate * 3)
    monkeypatch.setitem(sys.modules, "faster_whisper.vad", SimpleNamespace(get_speech_timestamps=speech))
    monkeypatch.setitem(sys.modules, "onnxruntime", SimpleNamespace(SessionOptions=SimpleNamespace, InferenceSession=session))

    turns = diarization.diarize(str(path), tmp_path / "verified.onnx")

    assert blocks == [rate * 3 + diarization.WINDOW, int(rate * 2.5)]
    assert [(t.start, t.end) for t in turns] == [(0, 1), (2, 3.5), (4, 5.5)]
    assert turns[0].speaker == turns[2].speaker != turns[1].speaker


def test_silence_has_no_turns(monkeypatch, tmp_path):
    path = tmp_path / "silence.wav"
    with wave.open(str(path), "wb") as audio:
        audio.setparams((1, 2, diarization.RATE, 0, "NONE", ""))
        audio.writeframes(bytes(diarization.RATE * 2))
    monkeypatch.setitem(sys.modules, "faster_whisper.vad", SimpleNamespace(get_speech_timestamps=lambda *a, **k: []))
    monkeypatch.setitem(sys.modules, "onnxruntime", SimpleNamespace(SessionOptions=SimpleNamespace,
                                                                  InferenceSession=lambda *a, **k: None))

    turns = diarization.diarize(str(path), tmp_path / "unused.onnx")

    assert turns == []


@pytest.mark.parametrize("duration", [4000, 28800, 28801, 48000, 72001])
def test_overlapping_windows_cover_speech_exactly_once(duration):
    windows = list(diarization._windows(100, 100 + duration))

    cursor = 100
    for start, end, left, right in windows:
        assert start <= left < right <= end
        assert left == cursor
        cursor = right
    assert cursor == 100 + duration


def test_one_embedding_does_not_require_two_clusters():
    labels = diarization._speakers([np.array([1.0, 0.0])])

    assert labels.tolist() == [0]
