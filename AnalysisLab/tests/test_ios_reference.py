"""Yksikkötestit iOS-viiteportille (ios-android-lab-10-v2)."""
import unittest

import numpy as np

from fixtures import choir, RATE
from ios_reference import (Config, IOSPitchAnalysis, Projection, analyze,
                           analysis_circle)


def tone(seconds=20, cents=0.0, harmonics=5, rate=RATE):
    t = np.arange(int(rate * seconds)) / rate
    frequency = 440 * 2 ** (cents / 1200)
    signal = np.zeros_like(t)
    for h in range(1, harmonics + 1):
        signal += np.sin(h * 2 * np.pi * frequency * t) / h ** 1.4 / 8
    return signal


class CircleTests(unittest.TestCase):
    def test_circle_wraps_to_signed_50(self):
        self.assertAlmostEqual(analysis_circle(30, -30), -40.0)  # 60 -> -40
        self.assertAlmostEqual(analysis_circle(-49, 49), 2.0)
        self.assertAlmostEqual(analysis_circle(0, 0), 0.0)


class DetectionTests(unittest.TestCase):
    def test_a4_tone_detected_near_zero(self):
        points = analyze(tone(cents=0), RATE)
        good = [p for p in points if p.cents is not None]
        self.assertTrue(good)
        self.assertTrue(all(abs(p.cents) < 2 for p in good))
        self.assertTrue(all(p.reason == "OK" for p in good))
        self.assertTrue(all(p.evidence >= Config().min_reliability for p in good))

    def test_detuned_tone_detected(self):
        points = analyze(tone(cents=30), RATE)
        good = [p for p in points if p.cents is not None]
        self.assertTrue(good)
        self.assertTrue(all(abs(p.cents - 30) < 2 for p in good))

    def test_silence_rejected(self):
        points = analyze(np.zeros(int(RATE * 20)), RATE)
        self.assertTrue(points)
        self.assertTrue(all(p.cents is None and p.reason == "SILENCE" for p in points))

    def test_clipping_rejected(self):
        points = analyze(np.sign(tone()), RATE)
        self.assertTrue(any(p.reason == "CLIPPED" for p in points))
        self.assertTrue(all(p.cents is None for p in points if p.reason == "CLIPPED"))

    def test_out_of_range_support(self):
        t = np.arange(int(RATE * 20)) / RATE
        points = analyze(np.sin(2 * np.pi * 50 * t), RATE)  # alle min_hz
        self.assertTrue(all(p.cents is None for p in points))


class ContinuityTests(unittest.TestCase):
    def _gapped(self, gap):
        # Lohko on 15 s leveä, joten vasta yli 2*blockSeconds katkos nollaa
        # jatkuvuuden (v2-sääntö: time - lastReliable > blockSeconds).
        silence = np.zeros(int(RATE * gap))
        return np.concatenate((choir(seconds=12, drift=-60), silence, choir(seconds=12)))

    def test_long_gap_resets_segment(self):
        points = analyze(self._gapped(32), RATE)
        segments = {p.segment for p in points if p.cents is not None}
        self.assertEqual(len(segments), 2)
        post = [p for p in points if p.cents is not None and p.frame / RATE >= 36]
        self.assertTrue(post)
        self.assertTrue(all(abs(p.cents) < 5 for p in post))

    def test_short_gap_keeps_continuity_and_clamps(self):
        points = analyze(self._gapped(5), RATE)
        good = [p for p in points if p.cents is not None]
        self.assertEqual(len({p.segment for p in good}), 1)
        post = [p for p in good if p.frame / RATE >= 17]
        self.assertTrue(post)
        # Jatkuvuus säilyy: ensimmäinen katkon jälkeinen piste on clampattu
        # maxContinuousCents-askeleella kohti 0, ei hypännyt suoraan 0:aan.
        self.assertGreater(abs(post[0].cents), 20)

    def test_practice_exclusion_marks_windows(self):
        # Poissuljettu alue pitää olla leveämpi kuin analyysilohko, jotta
        # pisteistä tulee PRACTICE-ei-arvoja (kuten Swiftissä: chosen < 5).
        points = analyze(choir(seconds=30), RATE, Config(), excluded=((10.0, 40.0),))
        marked = [p for p in points if p.reason == "PRACTICE"]
        self.assertGreaterEqual(len(marked), 2)
        self.assertTrue(all(p.cents is None for p in marked))
        self.assertTrue(all(p.frame / RATE >= 15 for p in marked))


class StereoTests(unittest.TestCase):
    def test_antiphase_stereo_uses_one_channel(self):
        mono = analyze(choir(seconds=30), RATE)
        stereo = analyze(np.column_stack((choir(seconds=30), -choir(seconds=30))), RATE)
        good_mono = [p.cents for p in mono if p.cents is not None]
        good_stereo = [p.cents for p in stereo if p.cents is not None]
        self.assertTrue(good_stereo)
        for a, b in zip(good_mono, good_stereo):
            self.assertAlmostEqual(a, b, delta=0.5)


class ProjectionTests(unittest.TestCase):
    def test_projection_preserves_gaps_and_segments(self):
        from ios_reference import Point
        frames = int(RATE * 40)
        proj = Projection(frames, RATE, Config())
        for i in range(20):
            proj.add(Point(frame=i * 1000, cents=None if i in (3, 12) else 1.0,
                           evidence=0.5, segment=0 if i < 10 else 1, reason="OK"))
        proj.flush()
        kinds = [(p.cents is None, p.reason) for p in proj.points]
        self.assertIn((True, "OK"), kinds)  # alkuperäinen nil säilyy
        self.assertTrue(any(p.cents is not None for p in proj.points))
        self.assertEqual(proj.valid, 18)
        self.assertEqual(proj.segments, 2)


class ConfigTests(unittest.TestCase):
    def test_invalid_window_rejected(self):
        with self.assertRaises(ValueError):
            Config(window=1000)

    def test_count_requires_full_block(self):
        cfg = Config()
        self.assertEqual(cfg.count(cfg.block(RATE) - 1, RATE), 0)
        self.assertEqual(cfg.count(cfg.block(RATE), RATE), 1)


if __name__ == "__main__":
    unittest.main()
