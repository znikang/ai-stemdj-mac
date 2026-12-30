"""Offline tests: synthetic impulses/noise only; no songs or checkpoints."""
import importlib.util
from pathlib import Path
import unittest
import io
import hashlib
import tempfile
from unittest.mock import patch
import numpy as np

ROOT = Path(__file__).resolve().parents[2]
spec = importlib.util.spec_from_file_location("drum_analyze", ROOT / "Resources/drum_analyze.py")
drums = importlib.util.module_from_spec(spec)
spec.loader.exec_module(drums)


class DrumAnalysisTests(unittest.TestCase):
    def test_mirror_download_is_verified_and_atomic(self):
        payload = b"test checkpoint bytes, not music"
        expected = hashlib.sha256(payload).hexdigest()
        class Response(io.BytesIO):
            headers = {"Content-Length": str(len(payload))}
        with tempfile.TemporaryDirectory() as temp:
            target = Path(temp) / "checkpoint.ckpt"
            with patch.object(drums.urllib.request, "urlopen", return_value=Response(payload)):
                drums.download_verified(target, ["https://example.test/model"], expected)
            self.assertEqual(target.read_bytes(), payload)
            # A valid cached checkpoint must not touch the network.
            with patch.object(drums.urllib.request, "urlopen", side_effect=AssertionError("network")):
                drums.download_verified(target, ["https://example.test/model"], expected)
            target.unlink()
            with patch.object(drums.urllib.request, "urlopen", return_value=Response(b"corrupt")):
                with self.assertRaises(RuntimeError):
                    drums.download_verified(target, ["https://example.test/model"], expected)
            self.assertFalse(target.exists())
            self.assertEqual(list(Path(temp).iterdir()), [])

    def pulse(self, antiphase=False):
        sr = drums.SR
        x = np.zeros((sr * 3, 2), np.float32)
        rng = np.random.default_rng(42)
        for t in (0.5, 1.5, 2.5):
            n = int(0.08 * sr)
            transient = rng.uniform(-1, 1, n) * np.exp(-np.arange(n) / (sr * 0.012))
            start = int(t * sr)
            x[start:start+n, 0] = transient
            x[start:start+n, 1] = transient * (-1 if antiphase else 1)
        return x

    def test_silence_and_nonfinite_have_no_hits(self):
        self.assertEqual(drums.detect_onsets(np.zeros((44100, 2))), [])
        self.assertEqual(drums.detect_onsets(np.array([[np.nan, 0]])), [])

    def test_attack_times_and_no_duplicate_hits(self):
        events = drums.detect_onsets(self.pulse())
        self.assertEqual(len(events), 3)
        for (actual, velocity), expected in zip(events, (0.5, 1.5, 2.5)):
            self.assertLess(abs(actual - expected), 0.025)
            self.assertGreater(velocity, 0)
            self.assertLessEqual(velocity, 1)

    def test_antiphase_stereo_does_not_cancel(self):
        self.assertEqual(len(drums.detect_onsets(self.pulse(antiphase=True))), 3)

    def test_model_classes_and_inferred_classes_are_distinct(self):
        x = self.pulse()
        for stem, lane in (("kick", 0), ("snare", 1), ("ride", 7), ("crash", 6)):
            self.assertEqual(drums.classify(stem, x, 0.5), (lane, False))
        for stem in ("toms", "hh", "hihat", "cymbals"):
            lane, inferred = drums.classify(stem, x, 0.5)
            self.assertTrue(inferred)
            self.assertIn(lane, range(8))
        with self.assertRaises(ValueError):
            drums.classify("vocals", x, 0.5)


if __name__ == "__main__":
    unittest.main()
