"""Offline tests: synthetic impulses/noise only; no songs or checkpoints."""
import importlib.util
from pathlib import Path
import unittest
import io
import hashlib
import tempfile
import json
from unittest.mock import patch
import numpy as np

ROOT = Path(__file__).resolve().parents[2]
spec = importlib.util.spec_from_file_location("drum_analyze", ROOT / "Resources/drum_analyze.py")
drums = importlib.util.module_from_spec(spec)
spec.loader.exec_module(drums)


class DrumAnalysisTests(unittest.TestCase):
    def test_cleanup_confirms_source_audio_and_only_removes_weak_cymbal_bleed(self):
        x = self.pulse()
        def note(t, lane, strength):
            return dict(time=t, lane=lane, velocity=1, inferred=False, _strength=strength, _stem="test")
        notes = [note(0.1, 0, 1), note(0.5, 2, 1), note(0.501, 7, 0.1),
                 note(0.502, 0, 0.1), note(1.5, 6, 1), note(1.501, 7, 0.35)]
        result = drums.prune_notes(notes, x)
        self.assertNotIn(notes[0], result)  # no sound in the reference
        self.assertNotIn(notes[2], result)  # weak cymbal bleed
        for index in (1, 3, 4, 5):
            self.assertIn(notes[index], result)  # softer simultaneous cymbals and other families stay

    def test_snare_duplicate_hat_is_removed_but_independent_hat_is_kept(self):
        sr = drums.SR
        t = np.arange(sr) / sr
        elapsed = np.maximum(0, t - 0.5)
        rng = np.random.default_rng(72)
        snare = ((t >= 0.5) * rng.uniform(-1, 1, sr) * np.exp(-elapsed * 30)).astype(np.float32)
        bleed = snare * 0.3
        bright_hat = ((t >= 0.5) * np.sin(2 * np.pi * 7000 * elapsed) * np.exp(-elapsed * 30)).astype(np.float32)
        independent = ((t >= 0.5) * rng.uniform(-1, 1, sr) * (1 - np.exp(-elapsed * 100)) * np.exp(-elapsed * 8)).astype(np.float32)
        def note(name, samples, time=0.5):
            return dict(time=time, lane=1 if name == "snare" else 2, _stem=name,
                        _shape=drums.drum_attack_shape(samples, time))
        sn = note("snare", snare)
        for name in ("hh", "hihat"):
            duplicate = note(name, bleed)
            self.assertEqual(drums.remove_snare_hat_duplicates([sn, duplicate]), ([sn], 1))
            for samples in (bright_hat, independent):
                hat = note(name, samples)
                kept, removed = drums.remove_snare_hat_duplicates([sn, hat])
                self.assertEqual(removed, 0)
                self.assertEqual(len(kept), 2)
            # Isolated hats and a separate attack must not be deleted.
            self.assertEqual(drums.remove_snare_hat_duplicates([duplicate])[1], 0)
            later = note(name, bleed, time=0.52)
            self.assertEqual(drums.remove_snare_hat_duplicates([sn, later])[1], 0)

    def test_tiny_tom_and_ride_residuals_are_not_promoted_by_normalization(self):
        reference = self.pulse()
        for name, gain in (("toms", 0.005), ("ride", 0.02)):
            with self.subTest(stem=name):
                ok, reason, _, _ = drums.event_evidence(reference * gain, reference, 0.5)
                self.assertFalse(ok)
                self.assertEqual(reason, "weak-contribution")

    def test_real_tom_and_ride_attacks_are_kept_including_antiphase(self):
        for anti in (False, True):
            reference = self.pulse(antiphase=anti)
            for t in (0.5, 1.5, 2.5):
                self.assertTrue(drums.event_evidence(reference * 0.5, reference, t)[0])

    def test_reference_windows_handle_attacks_at_recording_boundaries(self):
        sr = drums.SR
        for time in (0, 0.001, 0.005, 0.01, 0.999):
            with self.subTest(time=time):
                x = np.zeros((sr, 2), np.float32)
                start = int(time * sr)
                size = min(sr // 20, len(x) - start)
                x[start:start + size] = 0.5
                self.assertTrue(drums.event_evidence(x, x, time)[0])

    def test_tail_fluctuation_needs_a_new_attack_in_the_original_audio(self):
        reference = self.pulse()
        ok, reason, _, _ = drums.event_evidence(reference * 0.4, reference, 0.55)
        self.assertFalse(ok)
        self.assertEqual(reason, "no-reference-attack")

    def test_quiet_high_band_attack_survives_overlapping_low_band_decay(self):
        sr = drums.SR
        t = np.arange(sr * 2) / sr
        low = (0.8 * np.sin(2 * np.pi * 80 * t) * np.exp(-t * 0.7)).astype(np.float32)
        high = np.zeros_like(low)
        start = sr // 2
        elapsed = np.arange(sr // 8) / sr
        high[start:start + len(elapsed)] = 0.10 * np.sin(2 * np.pi * 7000 * elapsed) * np.exp(-elapsed * 40)
        self.assertTrue(drums.event_evidence(high, low + high, 0.5)[0])

    def test_ringing_decay_does_not_create_repeated_strikes(self):
        sr = drums.SR
        t = np.arange(sr * 3) / sr
        rng = np.random.default_rng(73)
        elapsed = np.maximum(0, t - 0.5)
        envelope = (t >= 0.5) * np.exp(-elapsed * 5) * (1 + 0.12 * np.sin(2 * np.pi * 14 * elapsed))
        x = (rng.uniform(-1, 1, len(t)) * envelope).astype(np.float32)
        events = drums.detect_onsets(x)
        self.assertEqual(len(events), 1)
        self.assertLess(abs(events[0][0] - 0.5), 0.008)

    def test_quiet_background_does_not_fill_intro_with_notes(self):
        sr = drums.SR
        rng = np.random.default_rng(9)
        x = rng.uniform(-0.01, 0.01, sr * 4).astype(np.float32)
        x[:int(sr * 0.2)] = 0
        start = int(2.5 * sr)
        n = int(0.1 * sr)
        x[start:start + n] += rng.uniform(-0.8, 0.8, n) * np.exp(-np.arange(n) / (sr * 0.015))
        events = drums.detect_onsets(x)
        self.assertEqual(len(events), 1)
        self.assertLess(abs(events[0][0] - 2.5), 0.008)

    def test_clear_quiet_strike_is_not_blanket_removed(self):
        x = self.pulse()
        x[drums.SR:drums.SR * 2] *= 0.08
        events = drums.detect_onsets(x)
        self.assertEqual(len(events), 3)
        self.assertLess(abs(events[1][0] - 1.5), 0.008)

    def test_very_soft_transient_survives_detection_and_reference_cleanup(self):
        x = self.pulse()
        x[drums.SR:drums.SR * 2] *= 0.025
        events = drums.detect_onsets(x)
        self.assertEqual(len(events), 3)
        self.assertLess(abs(events[1][0] - 1.5), 0.008)
        notes = [dict(time=t, lane=0, _strength=v, _stem="kick") for t, v in events]
        self.assertEqual(drums.prune_notes(notes, x), notes)

    @unittest.skipUnless(importlib.util.find_spec("soundfile"), "needs soundfile for cache integration")
    def test_reuse_existing_stems_without_loading_model(self):
        import soundfile as sf
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            source = root / "drums.wav"
            sf.write(source, self.pulse(), drums.SR, subtype="FLOAT")
            old = root / "old"
            old.mkdir()
            names = ["kick", "snare", "toms", "hh", "ride", "crash"]
            for name in names:
                (old / (name + ".wav")).write_bytes(source.read_bytes())
            manifest = dict(version=1, engine="mdx23c", revision=drums.MDX_REVISION,
                            sourceSHA256=drums.sha256(source), seconds=123.4,
                            stems=[dict(name=n, file=n + ".wav", noteCount=0) for n in names])
            (old / "result.json").write_text(json.dumps(manifest))
            out = root / "new"
            settings = dict(engine="mdx23c", input=str(source), output=str(out), home=str(root / "models"),
                            sourceSHA256=manifest["sourceSHA256"], reuseDirectory=str(old))
            with patch.object(drums, "run_mdx", side_effect=AssertionError("model must not run")):
                drums.analyse(settings)
            result = json.loads((out / "result.json").read_text())
            self.assertEqual(result["version"], 5)
            self.assertTrue(result["reusedStems"])
            self.assertEqual(result["seconds"], 123.4)
            self.assertEqual(len(result["stems"]), 6)
            self.assertGreater(len(result["notes"]), 0)
            self.assertTrue((old / "result.json").exists())
            # Refuse a mismatched reference rather than running a model or
            # silently attaching another song's stems to this chart.
            manifest["sourceSHA256"] = "wrong-song"
            (old / "result.json").write_text(json.dumps(manifest))
            settings["output"] = str(root / "bad")
            with self.assertRaisesRegex(RuntimeError, "不能沿用"):
                drums.analyse(settings)
            self.assertFalse((root / "bad").exists())

    @unittest.skipUnless(importlib.util.find_spec("soundfile"), "needs soundfile")
    def test_cached_full_pipeline_rejects_faint_tom_ride_without_disabling_classes(self):
        import soundfile as sf
        # Two different references exercise real selected classes, rather than
        # accepting a fix which simply hides all Tom/Ride lanes.
        for primary in (("kick", "snare"), ("toms", "ride")):
            with self.subTest(primary=primary), tempfile.TemporaryDirectory() as temp:
                root = Path(temp)
                source = root / "drums.wav"
                reference = self.pulse(antiphase=True)
                sf.write(source, reference, drums.SR, subtype="FLOAT")
                first = reference.copy(); first[drums.SR:drums.SR * 2] = 0
                second = reference.copy(); second[:drums.SR] = 0; second[drums.SR * 2:] = 0
                names = ["kick", "snare", "toms", "hh", "ride", "crash"]
                old = root / "old"; old.mkdir()
                for name in names:
                    samples = reference * 0.005
                    if name == primary[0]: samples = first
                    if name == primary[1]: samples = second
                    sf.write(old / (name + ".wav"), samples, drums.SR, subtype="FLOAT")
                manifest = dict(version=3, engine="mdx23c", revision=drums.MDX_REVISION,
                                sourceSHA256=drums.sha256(source), seconds=25.1,
                                stems=[dict(name=n, file=n + ".wav", noteCount=0) for n in names])
                (old / "result.json").write_text(json.dumps(manifest))
                out = root / "new"
                with patch.object(drums, "run_mdx", side_effect=AssertionError("no new separation")):
                    drums.analyse(dict(engine="mdx23c", input=str(source), output=str(out),
                                       home=str(root), sourceSHA256=manifest["sourceSHA256"], reuseDirectory=str(old)))
                result = json.loads((out / "result.json").read_text())
                self.assertEqual(len(result["notes"]), 3)
                self.assertEqual([s["name"] for s in result["stems"] if s["noteCount"]], list(primary))
                self.assertGreater(result["rejectedCandidates"]["weak-contribution"], 0)
                self.assertTrue((old / "result.json").exists())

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
