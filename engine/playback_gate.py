#!/usr/bin/env python3
from __future__ import annotations

import subprocess
import threading
from collections import deque
from pathlib import Path

import numpy as np


SAMPLE_RATE = 16000
HERE = Path(__file__).resolve().parent
HELPER = HERE / "playback-ref-probe"


def playback_score(mic: np.ndarray, reference: np.ndarray, max_lag: int = 8000) -> dict:
    mic = np.asarray(mic, dtype=np.float32)
    ref = np.asarray(reference, dtype=np.float32)
    if len(mic) < 1600 or len(ref) < len(mic):
        return {"reject": False, "correlation": 0.0, "residual_ratio": 1.0}

    mic = mic - mic.mean()
    mic_energy = float(np.dot(mic, mic)) + 1e-12
    best_corr, best_residual = 0.0, 1.0
    start = max(0, len(ref) - len(mic) - max_lag)
    stop = len(ref) - len(mic) + 1
    for offset in range(start, stop, 160):
        candidate = ref[offset : offset + len(mic)].astype(np.float32)
        candidate -= candidate.mean()
        ref_energy = float(np.dot(candidate, candidate)) + 1e-12
        corr = float(np.dot(mic, candidate) / np.sqrt(mic_energy * ref_energy))
        if abs(corr) <= abs(best_corr):
            continue
        gain = float(np.dot(mic, candidate) / ref_energy)
        residual = mic - gain * candidate
        best_corr = corr
        best_residual = float(np.dot(residual, residual) / mic_energy)

    reject = abs(best_corr) >= 0.78 and best_residual <= 0.38
    return {
        "reject": reject,
        "correlation": round(abs(best_corr), 4),
        "residual_ratio": round(best_residual, 4),
    }


class PlaybackReference:
    def __init__(self, seconds: int = 35):
        self.samples = deque(maxlen=seconds * SAMPLE_RATE)
        self.lock = threading.Lock()
        self.process: subprocess.Popen | None = None

    def start(self) -> None:
        if self.process and self.process.poll() is None:
            return
        self.process = subprocess.Popen(
            [str(HELPER), "--stream-raw"],
            stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
            bufsize=0,
        )
        threading.Thread(target=self._read, daemon=True).start()

    def _read(self) -> None:
        assert self.process and self.process.stdout
        while True:
            data = self.process.stdout.read(4096)
            if not data:
                return
            chunk = np.frombuffer(data, dtype="<f4")
            with self.lock:
                self.samples.extend(chunk.tolist())

    def score(self, mic: np.ndarray) -> dict:
        with self.lock:
            reference = np.asarray(self.samples, dtype=np.float32)
        return playback_score(mic, reference)

    def stop(self) -> None:
        if self.process and self.process.poll() is None:
            self.process.terminate()
        self.process = None
