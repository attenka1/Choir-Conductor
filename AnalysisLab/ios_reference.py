"""Python/NumPy-portti iOS-sovelluksen RecordingPitchAnalysis-luokasta.

Tämä vastaa Swift-toteutusta Choir Master/RecordingPitchAnalysis.swift
(versio ios-android-lab-11-v2, v2 nollaa jatkuvuuden yli blockSeconds-pituisten
katkosten yli). Kokeellinen laboratoriotyökalu: ei validoitu oikealla kuoroaineistolla,
ei yksittäisten laulajien päätelmiä. NumPy on vain laboratorio riippuvuus.
"""
from dataclasses import dataclass, field
from math import atan2, ceil, cos, floor, hypot, log2, pi, sin, sqrt
from typing import Callable, Optional

import numpy as np

VERSION = "ios-android-lab-11-v2"


@dataclass(frozen=True)
class Config:
    window: int = 8192
    hop_seconds: float = 0.02
    block_seconds: float = 15.0
    step_seconds: float = 2.0
    a4: float = 440.0
    min_hz: float = 80.0
    max_hz: float = 600.0
    min_reliability: float = 0.2
    max_step_cents: float = 45.0
    max_continuous_cents: float = 12.0

    def __post_init__(self):
        if not 1024 <= self.window <= 65536 or self.window & (self.window - 1):
            raise ValueError("window must be a power of two in [1024, 65536]")
        if not (300 <= self.a4 <= 500) or not (0 < self.hop_seconds <= 1):
            raise ValueError("invalid a4 or hop")
        if not (1 <= self.block_seconds and 0 < self.step_seconds <= self.block_seconds):
            raise ValueError("invalid block/step")

    def hop(self, rate: int) -> int:
        return max(1, int(round(rate * self.hop_seconds)))

    def block(self, rate: int) -> int:
        return max(self.hop(rate), int(round(rate * self.block_seconds)))

    def step(self, rate: int) -> int:
        return max(self.hop(rate), int(round(rate * self.step_seconds)))

    def count(self, frames: int, rate: int) -> int:
        block = self.block(rate)
        return 0 if frames < block else (frames - block) // self.step(rate) + 1


@dataclass(frozen=True)
class Point:
    frame: int
    cents: Optional[float]
    evidence: float
    segment: int
    reason: str


def analysis_circle(a: float, b: float) -> float:
    return (a - b + 50.0) % 100.0 - 50.0


class IOSPitchAnalysis:
    """Suora portti Swift-luokasta: rengaspuskuri, vaiheääni (phase vocoder)
    taajuusinstanssit, painotettu ympyräkeskiarvo, segmentointi."""

    def __init__(self, rate: int, config: Config = Config(),
                 excluded: tuple = (), emit: Optional[Callable[[Point], None]] = None):
        if not 8000 <= rate <= 192000:
            raise ValueError("unsupported sample rate")
        self.rate = rate
        self.config = config
        self.excluded = sorted((float(lo), float(hi)) for lo, hi in excluded)
        self.points: list = []
        self._emit = emit or self.points.append
        size = config.window
        self._hann = np.array([0.5 - 0.5 * cos(2 * pi * k / (size - 1)) for k in range(size)])
        self._prev_phase = np.zeros(size // 2 + 1)
        self._have_previous = False
        self._mix_source = -1
        self._frames = 0
        self._next_end = size
        self._partials: list = []  # (time, offset, weight)
        self._marks: list = []     # (time, reason)
        self._previous: Optional[float] = None
        self._last_reliable = -float("inf")
        self._segment = -1
        self._next_index = 0
        self._next_exclusion = 0
        self._buf = np.zeros((0, 1))
        self._base = 0

    def accept(self, samples) -> None:
        """Noninterleaved PCM lohkoina; kanavat pidetään erillään."""
        x = np.asarray(samples, dtype=float)
        if x.ndim == 1:
            x = x[:, None]
        if x.ndim != 2 or not 1 <= x.shape[1] <= 2 or not np.all(np.isfinite(x)):
            raise ValueError("expected finite mono/stereo PCM")
        if self._buf.shape[1] != x.shape[1] and self._frames:
            raise ValueError("channel count changed")
        self._buf = np.concatenate((self._buf, x)) if self._frames else x.copy()
        self._frames += len(x)
        hop = self.config.hop(self.rate)
        while self._frames >= self._next_end:
            start = self._next_end - self.config.window
            segment = self._buf[start - self._base: start - self._base + self.config.window]
            time = (start + self.config.window / 2) / self.rate
            start_time = start / self.rate
            end_time = self._next_end / self.rate
            while (self._next_exclusion < len(self.excluded)
                   and self.excluded[self._next_exclusion][1] < start_time):
                self._next_exclusion += 1
            if (self._next_exclusion < len(self.excluded)
                    and self.excluded[self._next_exclusion][0] <= end_time):
                self._have_previous = False
                reason = "PRACTICE"
            else:
                reason = self._observe(start, time, stereo=x.shape[1] == 2)
            self._marks.append((time, reason))
            self._emit_due()
            self._next_end += hop
            keep = self._next_end - self.config.window - self._base
            if keep > 0:
                self._buf = self._buf[keep:]
                self._base += keep

    def finish(self) -> None:
        self._emit_due()

    def _observe(self, start: int, time: float, stereo: bool) -> str:
        cfg = self.config
        size = cfg.window
        seg = self._buf[start - self._base: start - self._base + size]
        left, right = seg[:, 0], seg[:, -1]
        left_energy = float(np.dot(left, left))
        right_energy = float(np.dot(right, right))
        dot = float(np.dot(left, right))
        clipped = int(np.count_nonzero((np.abs(left) >= 0.999) | (np.abs(right) >= 0.999)))
        if clipped / size > 0.01:
            self._have_previous = False
            return "CLIPPED"
        denominator = sqrt(left_energy * right_energy)
        cancel = stereo and denominator > 1e-8 and dot / denominator < -0.5
        use_right = cancel and right_energy > left_energy
        source = 0 if not cancel else (2 if use_right else 1)
        if source != self._mix_source:
            self._mix_source = source
            self._have_previous = False
        if cancel:
            sample = right if use_right else left
        else:
            sample = (left + right) / 2
        power = float(np.dot(sample, sample))
        if sqrt(power / size) < 0.002:
            self._have_previous = False
            return "SILENCE"
        real = (sample - float(np.mean(sample))) * self._hann
        spectrum = np.fft.rfft(real)
        magnitude = np.abs(spectrum)
        phase = np.angle(spectrum)
        lo = max(1, int(ceil(cfg.min_hz * size / self.rate)))
        hi = min(len(magnitude) - 2, int(floor(cfg.max_hz * size / self.rate)))
        if hi - lo < 4:
            self._have_previous = False
            return "SUPPORT"
        band = magnitude[lo:hi + 1]
        ordered = np.sort(band)
        threshold = max(float(ordered[-1]) * 0.05, float(ordered[len(ordered) // 2]) * 8)
        if self._have_previous:
            for k in range(lo + 1, hi):
                if not (magnitude[k] > magnitude[k - 1] and magnitude[k] >= magnitude[k + 1]
                        and magnitude[k] >= threshold):
                    continue
                frequency = self._instantaneous(k, phase)
                if not cfg.min_hz <= frequency <= cfg.max_hz:
                    continue
                if abs(1200 * log2(max(self._instantaneous(k - 1, phase), 1) / frequency)) >= 8:  # lab-11: 8 c
                    continue
                if abs(1200 * log2(max(self._instantaneous(k + 1, phase), 1) / frequency)) >= 8:  # lab-11: 8 c
                    continue
                self._partials.append((time, analysis_circle(1200 * log2(frequency / cfg.a4), 0.0),
                                       sqrt(float(magnitude[k]))))
        self._prev_phase[lo:hi + 1] = phase[lo:hi + 1]
        self._have_previous = True
        return "OK"

    def _instantaneous(self, k: int, phase: np.ndarray) -> float:
        cfg = self.config
        size = cfg.window
        hop = cfg.hop(self.rate)
        expected = 2 * pi * k * hop / size
        delta = (phase[k] - self._prev_phase[k] - expected + pi) % (2 * pi) - pi
        return (k + delta * size / (2 * pi * hop)) * self.rate / size

    def _emit_due(self) -> None:
        cfg = self.config
        count = cfg.count(self._frames, self.rate)
        block = cfg.block(self.rate)
        step = cfg.step(self.rate)
        while self._next_index < count:
            center = block // 2 + self._next_index * step
            half = (block / 2) / self.rate
            time = center / self.rate
            start, end = time - half, time + half
            self._partials = [p for p in self._partials if p[0] >= start]
            self._marks = [m for m in self._marks if m[0] >= start]
            self._emit(self._estimate(center, start, end))
            self._next_index += 1

    def _estimate(self, frame: int, start: float, end: float) -> Point:
        cfg = self.config
        chosen = [p for p in self._partials if start <= p[0] < end]
        window_marks = [m for m in self._marks if start <= m[0] < end]
        if len(chosen) < 5:
            if window_marks and all(m[1] == "SILENCE" for m in window_marks):
                reason = "SILENCE"
            elif any(m[1] == "CLIPPED" for m in window_marks):
                reason = "CLIPPED"
            elif any(m[1] == "PRACTICE" for m in window_marks):
                reason = "PRACTICE"
            else:
                reason = "SUPPORT"
            return Point(frame, None, 0.0, self._segment, reason)
        re = sum(w * cos(2 * pi * off / 100) for _, off, w in chosen)
        im = sum(w * sin(2 * pi * off / 100) for _, off, w in chosen)
        weight = sum(w for _, _, w in chosen)
        mean = atan2(im, re) * 50 / pi
        reliability = min(1.0, hypot(re, im) / weight) if weight > 0 else 0.0
        if reliability < cfg.min_reliability:
            return Point(frame, None, reliability, self._segment, "SUPPORT")
        time = (start + end) / 2
        if self._previous is None or time - self._last_reliable > cfg.block_seconds:
            self._segment += 1
            self._previous = None
        cents = mean
        if self._previous is not None:
            target = self._previous + analysis_circle(mean, self._previous)
            if target - self._previous > cfg.max_step_cents:
                target -= 100
            cents = self._previous + min(cfg.max_continuous_cents,
                                         max(-cfg.max_continuous_cents, target - self._previous))
        self._previous = cents
        self._last_reliable = time
        return Point(frame, cents, reliability, self._segment, "OK")


@dataclass
class Projection:
    """Rajoitettu kaavion projektio: säilyttää puuttuvat havainnot ja segmentit."""
    frames: int
    rate: int
    config: Config = field(default_factory=Config)
    points: list = field(default_factory=list)
    total: int = 0
    valid: int = 0
    segments: int = 0

    def __post_init__(self):
        self.width = max(1, (self.frames // self.config.step(self.rate) + 1199) // 1200)
        self._bucket: list = []

    def add(self, point: Point) -> None:
        self.total += 1
        if point.cents is not None:
            self.valid += 1
        self.segments = max(self.segments, point.segment + 1)
        self._bucket.append(point)
        if len(self._bucket) >= self.width:
            self.flush()

    def flush(self) -> None:
        if not self._bucket:
            return
        first = self._bucket[0]
        gap = next((p for p in self._bucket if p.cents is None), None)
        if gap is not None:
            self.points.append(gap)
        elif any(p.segment != first.segment for p in self._bucket):
            self.points.append(Point(first.frame, None, 0.0, first.segment, "SEGMENT"))
        else:
            cents = sum(p.cents for p in self._bucket) / len(self._bucket)
            evidence = min(p.evidence for p in self._bucket)
            self.points.append(Point(first.frame, cents, evidence, first.segment, first.reason))
        self._bucket.clear()


def analyze(signal, rate: int, config: Config = Config(), excluded: tuple = ()):
    """Kätevä generator: mono/stereo signaali -> Point-olioita (kuten Swift-emit)."""
    x = np.asarray(signal, dtype=float)
    if x.ndim == 1:
        x = x[:, None]
    analyzer = IOSPitchAnalysis(rate, config, excluded)
    for i in range(0, len(x), 32768):
        analyzer.accept(x[i:i + 32768])
    analyzer.finish()
    return analyzer.points


def with_time(points, rate: int):
    """Apufunktio: lisää time_seconds-arvon kuvaamaan Swift-laskennan aikaa."""
    return [dict(frame=p.frame, time_seconds=p.frame / rate, cents=p.cents,
                 evidence=p.evidence, segment=p.segment, reason=p.reason) for p in points]
