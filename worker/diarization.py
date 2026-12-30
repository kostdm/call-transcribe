"""Two-speaker diarization of the worker's mono 16 kHz PCM stream."""

import wave
from dataclasses import dataclass
from pathlib import Path

import numpy as np

RATE = 16_000
BLOCK = 120 * RATE
WINDOW = 19_200  # 1.2 seconds of speech per WeSpeaker embedding
STEP = WINDOW // 2


@dataclass(frozen=True)
class Turn:
    start: float
    end: float
    speaker: int


def _embedding(session, samples: np.ndarray) -> np.ndarray:
    """WeSpeaker expects mean-normalized Kaldi features on the int16 scale."""
    import kaldi_native_fbank as knf

    options = knf.FbankOptions()
    options.frame_opts.dither = 0
    options.frame_opts.window_type = "hamming"
    options.mel_opts.num_bins = 80
    bank = knf.OnlineFbank(options)
    bank.accept_waveform(RATE, samples)
    features = np.stack([bank.get_frame(i) for i in range(bank.num_frames_ready)])
    features -= features.mean(axis=0)
    return session.run(["embs"], {"feats": features[None, :, :]})[0][0]


def _windows(start: int, end: int):
    """Use overlapping audio for identification, with disjoint output intervals."""
    if end - start <= WINDOW + STEP:
        yield start, end, start, end
        return

    left = start
    for pos in range(start, end - STEP, STEP):
        right = end if pos + WINDOW >= end else pos + (WINDOW + STEP) // 2
        yield pos, min(pos + WINDOW, end), left, right
        left = right


def _speakers(embeddings: list[np.ndarray]) -> np.ndarray:
    from sklearn.cluster import KMeans
    from sklearn.preprocessing import normalize

    vectors = normalize(np.stack(embeddings))
    if np.allclose(vectors, vectors[0]):
        return np.zeros(len(vectors), dtype=int)
    # Cluster once across the call without materializing a quadratic affinity matrix.
    return KMeans(n_clusters=2, n_init=10, random_state=42).fit_predict(vectors)


def diarize(path: str, model_path: Path) -> list[Turn]:
    import onnxruntime as ort
    from faster_whisper.vad import get_speech_timestamps

    options = ort.SessionOptions()
    options.intra_op_num_threads = 1
    session = ort.InferenceSession(str(model_path), options, providers=["CPUExecutionProvider"])
    embeddings = []
    intervals = []
    with wave.open(path, "rb") as audio:
        if (audio.getframerate(), audio.getnchannels(), audio.getsampwidth()) != (RATE, 1, 2):
            raise ValueError("Diarization requires mono 16 kHz signed 16-bit PCM")

        # Bound Silero's scratch space even for a two-hour call. Keep short
        # utterances at block edges together by reading one extra window.
        offset = 0
        while offset < audio.getnframes():
            audio.setpos(offset)
            pcm = np.frombuffer(audio.readframes(BLOCK + WINDOW), dtype="<i2").astype(np.float32)
            speech = get_speech_timestamps(
                pcm / 32768, sampling_rate=RATE, threshold=0.45,
                min_speech_duration_ms=200, min_silence_duration_ms=50, speech_pad_ms=20,
            )
            consumed = BLOCK
            for segment in speech:
                if segment["start"] >= BLOCK:
                    break
                consumed = max(consumed, segment["end"])
                for start, end, left, right in _windows(segment["start"], segment["end"]):
                    embeddings.append(_embedding(session, pcm[start:end]))
                    intervals.append(((offset + left) / RATE, (offset + right) / RATE))
            offset += consumed

    if not embeddings:
        return []
    labels = _speakers(embeddings)
    turns = []
    for (start, end), label in zip(intervals, labels, strict=True):
        if turns and turns[-1].speaker == label and start - turns[-1].end < 0.7:
            start = turns.pop().start
        turns.append(Turn(start, end, int(label)))
    return turns
