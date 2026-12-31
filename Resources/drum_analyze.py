#!/usr/bin/env python3
"""Drum-only audio -> model stems + shared onset detector + portable 8-lane chart.

Usage: python drum_analyze.py spec.json
Spec: engine, input, output (new directory), home, sourceSHA256.
CPU is deliberate: the pinned MDX wrapper does not support MPS, and both
engines must use the same device for a meaningful runtime comparison.
No audio or telemetry is uploaded. Downloads are code and model weights only.
"""
import hashlib
import json
import math
import os
from pathlib import Path
import shutil
import sys
import tempfile
import time
import urllib.request
import zipfile
from collections import Counter

MDX_REVISION = "1afae58e3c64ba86c3ec20c44826a142fc889e8f"
LARS_REVISION = "17d631fd18e77ee2f1d23ee7b3fc0fb46ae629e2"
PIPELINE_VERSION = 5
SR = 44100
MDX_MIRROR = ("https://huggingface.co/Politrees/UVR_resources/resolve/"
              "83719e1e624d07842f914d856722af6f463e88cb/models/MDX23C/"
              "MDX23C-DrumSep-aufr33-jarredou.ckpt?download=true")


def say(message):
    print("S " + message, flush=True)


def sha256(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for block in iter(lambda: f.read(1024 * 1024), b""):
            h.update(block)
    return h.hexdigest()


def download_verified(target, urls, expected):
    """A mirror is accepted only when it matches the pinned upstream digest."""
    if target.is_file() and sha256(target) == expected:
        return
    target.parent.mkdir(parents=True, exist_ok=True)
    errors = []
    for url in urls:
        temp = None
        try:
            with tempfile.NamedTemporaryFile(dir=target.parent, suffix=".part", delete=False) as f:
                temp = Path(f.name)
                request = urllib.request.Request(url, headers={"User-Agent": "StemDJ/0.2"})
                with urllib.request.urlopen(request, timeout=45) as response:
                    total = int(response.headers.get("Content-Length", 0))
                    received, reported = 0, -1
                    for block in iter(lambda: response.read(1024 * 1024), b""):
                        f.write(block)
                        received += len(block)
                        percent = int(received * 100 / total) if total else -1
                        if percent >= reported + 5:
                            say(f"下載 MDX23C 權重：{min(100, percent)}%")
                            reported = percent
            if sha256(temp) != expected:
                raise RuntimeError("下載檔案的 SHA-256 不符")
            os.replace(temp, target)
            return
        except Exception as error:
            errors.append(str(error))
            say("下載來源失敗，嘗試備援來源…")
        finally:
            if temp is not None:
                temp.unlink(missing_ok=True)
    raise RuntimeError("模型下載失敗：" + " / ".join(errors))


def prepare_lars(home):
    """Download only the three upstream source/config files at a fixed commit.
    Extract only the five expected weight files, never archive-supplied paths.
    """
    import gdown
    import yaml

    src = home / "larsnet" / LARS_REVISION
    src.mkdir(parents=True, exist_ok=True)
    for name in ("larsnet.py", "unet.py", "config.yaml"):
        target = src / name
        if not target.exists():
            say("下載 LarsNet 程式：" + name)
            url = f"https://raw.githubusercontent.com/polimi-ispl/larsnet/{LARS_REVISION}/{name}"
            with urllib.request.urlopen(url, timeout=120) as response:
                data = response.read()
            temp = target.with_suffix(target.suffix + ".part")
            temp.write_bytes(data)
            os.replace(temp, target)
    with open(src / "config.yaml") as f:
        config = yaml.safe_load(f)
    expected = config["inference_models"]
    if not all((src / p).is_file() for p in expected.values()):
        say("下載 LarsNet 五個權重（約 562 MB，CC BY-NC 4.0）…")
        archive = src / "weights.zip"
        if not archive.exists():
            part = archive.with_suffix(".part")
            try:
                if not gdown.download(id="1U8-5924B1ii1cjv9p0MTPzayb00P4qoL", output=str(part), quiet=False):
                    raise RuntimeError("LarsNet 權重下載失敗")
                os.replace(part, archive)
            finally:
                part.unlink(missing_ok=True)
        with zipfile.ZipFile(archive) as z:
            for relative in expected.values():
                name = Path(relative).name
                candidates = [i for i in z.infolist() if Path(i.filename).name == name and not i.is_dir()]
                if len(candidates) != 1 or candidates[0].file_size > 1024**3:
                    raise RuntimeError("LarsNet 權重壓縮檔內容不符：" + name)
                target = src / relative
                target.parent.mkdir(parents=True, exist_ok=True)
                part = target.with_suffix(".part")
                with z.open(candidates[0]) as incoming, open(part, "wb") as outgoing:
                    shutil.copyfileobj(incoming, outgoing)
                os.replace(part, target)
        archive.unlink(missing_ok=True)
    for stem, relative in list(expected.items()):
        expected[stem] = str(src / relative)
    runtime = src / "runtime.yaml"
    runtime.write_text(yaml.safe_dump(config))
    return src, runtime


def run_mdx(audio, home):
    from mdxnet_infer import MDX23CInference
    say("MDX23C：載入六軌模型（首次會下載權重）…")
    metadata = MDX23CInference.KNOWN_MODELS["drumsep-6stem"]
    cache = home / "mdx23c"
    from urllib.parse import urlparse
    checkpoint = cache / Path(urlparse(metadata["ckpt_url"]).path).name
    # The original bytes are available on both hosts. The pinned package
    # rechecks this digest again before loading the checkpoint.
    download_verified(checkpoint, [MDX_MIRROR, metadata["ckpt_url"]], metadata["ckpt_sha256"])
    model = MDX23CInference.from_pretrained("drumsep-6stem", cache_dir=home / "mdx23c", device="cpu")
    say("MDX23C：分離底鼓、小鼓、Tom、Hi-hat、Ride、Crash…")
    start = time.perf_counter()
    stems = model.separate(audio, sample_rate=SR, batch_size=1, progress=True)
    return stems, time.perf_counter() - start


def run_lars(audio, home):
    import numpy as np
    import torch
    src, config = prepare_lars(home)
    sys.path.insert(0, str(src))
    from larsnet import LarsNet
    say("LarsNet：載入五軌模型…")
    model = LarsNet(config=config, device="cpu")
    # Bound activation memory. Overlapping context is discarded at each seam,
    # so every sample retains its original timeline (including the final tail).
    n = len(audio)
    chunk, context = SR * 8, SR
    stems = {s: np.zeros((n, 2), np.float32) for s in model.stems}
    start_time = time.perf_counter()
    with torch.inference_mode():
        for start in range(0, n, chunk):
            end = min(n, start + chunk)
            a, b = max(0, start - context), min(n, end + context)
            segment = audio[a:b]
            if len(segment) < 4096:
                segment = np.pad(segment, ((0, 4096 - len(segment)), (0, 0)))
            output = model(torch.from_numpy(segment.T.copy()))
            for name, tensor in output.items():
                stems[name][start:end] = tensor.cpu().numpy().T[start - a:end - a]
            print(f"P {end / n:.5f}", flush=True)
    return stems, time.perf_counter() - start_time


def detect_onsets(audio, sr=SR):
    """Spectral candidates confirmed by a real energy attack, not tail shimmer.
    Refine times against a millisecond RMS envelope rather than backtracking
    through the look-ahead of a centered STFT. No ground-truth accuracy claim.
    """
    import numpy as np
    from scipy.ndimage import median_filter
    from scipy.signal import find_peaks
    x = np.asarray(audio, dtype=np.float32)
    if x.ndim == 1:
        x = x[:, None]
    if len(x) < 32 or not np.isfinite(x).all():
        return []
    # Per-channel magnitudes keep anti-phase stereo hits from cancelling out.
    hop, frame = 256, 1024
    padded = np.pad(x, ((frame // 2, frame // 2), (0, 0)))
    frames = np.lib.stride_tricks.sliding_window_view(padded, frame, axis=0)[::hop]
    # Batch the STFT so a long song does not allocate its full spectrogram.
    flux = np.zeros(len(frames), dtype=np.float32)
    level = np.zeros(len(frames), dtype=np.float32)
    window = np.hanning(frame).astype(np.float32)
    previous = None
    for start in range(0, len(frames), 64):
        block = frames[start:start + 64]
        magnitude = np.abs(np.fft.rfft(block * window, axis=-1)).mean(axis=1)
        logged = np.log1p(magnitude * 10)
        before = logged[:1] if previous is None else previous
        flux[start:start + len(block)] = np.maximum(0, np.diff(np.concatenate((before, logged)), axis=0)).mean(axis=1)
        level[start:start + len(block)] = np.sqrt(np.mean(block * block, axis=(1, 2)))
        previous = logged[-1:]
    scale = float(np.percentile(flux, 95))
    # Sparse recordings can have >95% silence; preserve isolated hits too.
    scale = max(scale, float(flux.max(initial=0)) * 0.12)
    if scale < 1e-8 or float(level.max(initial=0)) < 1e-5:
        return []
    flux /= scale
    baseline = median_filter(flux, size=33, mode="nearest")
    peaks, _ = find_peaks(flux, height=baseline + 0.16, prominence=0.18,
                          distance=max(1, int(0.055 * sr / hop)))
    max_level = float(level.max())
    events = []
    for p in peaks:
        before = float(np.median(level[max(0, p - 8):max(1, p - 3)]))
        peak_level = float(level[p:min(len(level), p + 7)].max())
        # Spectral fluctuations on a ringing cymbal or sustained leakage are
        # not new strikes. Keep softer attacks while still requiring an
        # energy rise rather than filling gaps with guessed beat-grid notes.
        if peak_level < max_level * 0.015 or peak_level < max(before * 1.45, 1e-6):
            continue
        # A newly admitted soft event still needs transient evidence: a
        # quiet sustained noise floor switching on is not a drum strike.
        if peak_level < max_level * 0.045:
            tail = level[p + 10:min(len(level), p + 28)]
            if len(tail) and peak_level < float(np.median(tail)) * 1.20:
                continue
        start = max(0, p * hop - int(0.040 * sr))
        end = min(len(x), p * hop + int(0.040 * sr))
        step = max(1, int(sr * 0.001))
        count = (end - start) // step
        if count < 4:
            continue
        segment = x[start:start + count * step].reshape(count, step, x.shape[1])
        energy = np.sqrt(np.mean(segment * segment, axis=(1, 2)))
        energy = np.convolve(energy, np.ones(3) / 3, mode="same")
        baseline = float(np.median(energy[:min(10, count)]))
        threshold = baseline + 0.22 * max(0.0, float(energy.max()) - baseline)
        candidates = np.flatnonzero(energy >= max(threshold, 1e-6))
        onset = next((int(i) for i in candidates if i + 2 < count and
                      np.count_nonzero(energy[i:i + 3] >= threshold) >= 2), None)
        if onset is None:
            continue
        t = (start + onset * step) / sr
        if t >= len(x) / sr:
            continue
        velocity = float(min(1.0, peak_level / max_level))
        if events and t - events[-1][0] < 0.055:
            if velocity > events[-1][1]:
                events[-1] = (t, velocity)
        else:
            events.append((t, velocity))
    return events


def event_evidence(stem, reference, time, sr=SR):
    """Check a candidate against the mixture, not a residual's own maximum.
    Band-wise attacks permit overlapping families, unlike a whole-mixture
    amplitude-rise gate. Ratios are diagnostics, not class confidence.
    """
    import numpy as np
    stem = np.asarray(stem, dtype=np.float32)
    reference = np.asarray(reference, dtype=np.float32)
    if stem.ndim == 1:
        stem = stem[:, None]
    if reference.ndim == 1:
        reference = reference[:, None]
    start = max(0, int((time - 0.010) * sr))
    end = min(len(reference), int((time + 0.050) * sr))
    source_power = float(np.mean(reference[start:end] ** 2)) if end > start else 0
    stem_power = float(np.mean(stem[start:end] ** 2)) if end > start else 0
    contribution = float(np.sqrt(stem_power / max(source_power, 1e-16)))
    if contribution < 0.035:
        return False, "weak-contribution", contribution, 0

    size = int(0.032 * sr)
    window = np.hanning(size).astype(np.float32)
    frequencies = np.fft.rfftfreq(size, 1 / sr)

    def band_power(position):
        start = int(position * sr)
        end = start + size
        segment = np.zeros((size, reference.shape[1]), dtype=np.float32)
        first, last = max(0, start), min(len(reference), end)
        if last > first:
            segment[first - start:last - start] = reference[first:last]
        power = np.mean(np.abs(np.fft.rfft(segment * window[:, None], axis=0)) ** 2, axis=1)
        return np.array([power[(frequencies >= low) & (frequencies < high)].sum()
                         for low, high in [(20, 180), (180, 1500), (1500, 6000), (6000, sr / 2 + 1)]])

    before = band_power(time - 0.045)
    after = band_power(time - 0.004)
    significant = after >= max(float(after.sum()) * 0.01, 1e-12)
    rise = np.divide(after, np.maximum(before, 1e-12))
    accepted = bool(np.any(significant & (rise >= 1.35)))
    reason = "pass" if accepted else "no-reference-attack"
    return accepted, reason, contribution, float(rise[significant].max(initial=0))


def drum_attack_shape(audio, time, sr=SR):
    """Short RMS envelope and low/mid-band fraction, without stereo cancellation."""
    import numpy as np
    x = np.asarray(audio, dtype=np.float32)
    if x.ndim == 1:
        x = x[:, None]
    start = max(0, int((time - 0.004) * sr))
    end = min(len(x), int((time + 0.080) * sr))
    segment = x[start:end]
    hop = max(1, int(sr * 0.005))
    count = len(segment) // hop
    if count < 8:
        return None
    rms = np.sqrt(np.mean(segment[:count * hop].reshape(count, hop, x.shape[1]) ** 2, axis=(1, 2)))
    power = np.mean(np.abs(np.fft.rfft(segment * np.hanning(len(segment))[:, None], axis=0)) ** 2, axis=1)
    frequencies = np.fft.rfftfreq(len(segment), 1 / sr)
    body = float(power[frequencies < 4000].sum() / max(float(power.sum()), 1e-20))
    return rms, body


def remove_snare_hat_duplicates(notes):
    """Suppress a broadband snare component falsely emitted as a second hat.
    Mere simultaneity is insufficient: require the same attack, appreciable
    low/mid body in the hat, and nearly identical envelope decay. Independent
    hat spectra/decays and isolated hats remain. This is a conservative heuristic.
    """
    import numpy as np
    snares = sorted((note for note in notes if note["_stem"] == "snare" and note.get("_shape") is not None),
                    key=lambda note: note["time"])
    kept, removed = [], 0
    cursor = 0
    for note in sorted(notes, key=lambda note: (note["time"], note["lane"])):
        while cursor < len(snares) and snares[cursor]["time"] < note["time"] - 0.010:
            cursor += 1
        duplicate = False
        shape = note.get("_shape")
        if note["_stem"] in ("hh", "hihat") and shape is not None and shape[1] >= 0.03:
            for snare in snares[cursor:]:
                if snare["time"] > note["time"] + 0.010:
                    break
                a, b = shape[0], snare["_shape"][0]
                count = min(len(a), len(b))
                a, b = a[:count] - a[:count].mean(), b[:count] - b[:count].mean()
                norm = float(np.linalg.norm(a) * np.linalg.norm(b))
                if norm > 1e-12 and float(np.dot(a, b)) / norm >= 0.95:
                    duplicate = True
                    break
        if duplicate:
            removed += 1
        else:
            kept.append(note)
    return kept, removed


def prune_notes(notes, reference, sr=SR):
    """Coverage-oriented cleanup, retaining softer attacks and cymbals.
    Confirm audibility in the original drum mixture. Suppress a much weaker
    cymbal prediction near the same attack, while retaining similarly strong
    simultaneous cymbals and never merging kick/snare/tom combinations.
    """
    import numpy as np
    if not notes:
        return []
    hop = max(1, int(sr * 0.005))
    x = np.asarray(reference, dtype=np.float32)
    if x.ndim == 1:
        x = x[:, None]
    count = len(x) // hop
    if count == 0:
        return []
    energy = np.sqrt(np.mean(x[:count * hop].reshape(count, hop, x.shape[1]) ** 2, axis=(1, 2)))
    scale = max(float(np.percentile(energy, 99)), float(energy.max()) * 0.25)
    floor = max(1e-5, scale * 0.035)
    audible = []
    for note in notes:
        a = max(0, int((note["time"] - 0.010) * sr / hop))
        b = min(count, int((note["time"] + 0.035) * sr / hop) + 1)
        if b > a and float(energy[a:b].max()) >= floor:
            audible.append(note)
    cymbals = sorted((i for i, n in enumerate(audible) if n["lane"] in (2, 3, 6, 7)),
                     key=lambda i: audible[i]["time"])
    removed = set()
    start = 0
    while start < len(cymbals):
        end = start + 1
        first = audible[cymbals[start]]["time"]
        while end < len(cymbals) and audible[cymbals[end]]["time"] - first <= 0.020:
            end += 1
        group = cymbals[start:end]
        strongest = max(audible[i]["_strength"] for i in group)
        for i in group:
            if audible[i]["_strength"] < strongest * 0.25:
                removed.add(i)
        start = end
    return [n for i, n in enumerate(audible) if i not in removed]


def classify(stem, audio, t, sr=SR):
    """Heuristics only for distinctions absent from model outputs.
    lane, inferred; lane ordering matches StemCore.DrumLane.
    """
    import numpy as np
    fixed = {"kick": 0, "snare": 1, "ride": 7, "crash": 6}
    if stem in fixed:
        return fixed[stem], False
    start = int(t * sr)
    segment = np.asarray(audio[start:start + int(0.25 * sr)])
    if segment.ndim > 1:
        segment = segment.mean(axis=1)
    if stem == "toms":
        if len(segment) < 128:
            return 5, True
        spectrum = np.abs(np.fft.rfft(segment * np.hanning(len(segment))))
        freqs = np.fft.rfftfreq(len(segment), 1 / sr)
        band = (freqs >= 60) & (freqs <= 500)
        peak = freqs[band][int(np.argmax(spectrum[band]))]
        return (4 if peak >= 165 else 5), True
    attack = segment[:max(1, int(sr * 0.04))]
    tail = segment[int(sr * 0.12):]
    early = float(np.mean(attack**2)) if len(attack) else 0
    late = float(np.mean(tail**2)) if len(tail) else 0
    decay = late / max(early, 1e-12)
    if stem in ("hh", "hihat"):
        return (3 if decay > 0.20 else 2), True
    if stem == "cymbals":
        # A rough playing-lane assignment, not a recognised crash/ride label.
        return (6 if decay > 0.35 else 7), True
    raise ValueError("Unknown model output stem: " + stem)


def analyse(spec):
    import numpy as np
    import soundfile as sf
    from scipy.signal import resample_poly
    source, target = Path(spec["input"]), Path(spec["output"])
    home = Path(spec["home"])
    engine = spec["engine"]
    if engine not in ("mdx23c", "larsnet"):
        raise ValueError("Unknown engine")
    actual_hash = sha256(source)
    if actual_hash != spec["sourceSHA256"]:
        raise RuntimeError("鼓軌已變更，請重新分析")
    if target.exists():
        raise FileExistsError("Output directory already exists")
    say("讀取鼓軌…")
    audio, sr = sf.read(source, dtype="float32", always_2d=True)
    if len(audio) == 0 or not np.isfinite(audio).all():
        raise ValueError("鼓軌為空或含無效音訊")
    audio = audio[:, :2] if audio.shape[1] >= 2 else np.repeat(audio, 2, axis=1)
    if sr != SR:
        divisor = math.gcd(sr, SR)
        audio = resample_poly(audio, SR // divisor, sr // divisor).astype(np.float32)
    expected = {"kick", "snare", "toms", "hh", "ride", "crash"} if engine == "mdx23c" else {"kick", "snare", "toms", "hihat", "cymbals"}
    reuse = Path(spec["reuseDirectory"]) if spec.get("reuseDirectory") else None
    old_files = {}
    if reuse is not None:
        previous = json.loads((reuse / "result.json").read_text())
        revision = MDX_REVISION if engine == "mdx23c" else LARS_REVISION
        if (previous.get("engine") != engine or previous.get("revision") != revision or
                previous.get("sourceSHA256") != actual_hash):
            raise RuntimeError("舊分軌與目前歌曲／模型不符，不能沿用")
        for stem in previous["stems"]:
            name = stem["name"]
            if name not in expected or stem["file"] != name + ".wav":
                raise RuntimeError("舊分軌檔名不符")
            old_files[name] = reuse / stem["file"]
        if set(old_files) != expected:
            raise RuntimeError("舊分軌不完整")
        seconds = float(previous["seconds"])
        say("沿用已有分軌，核對起音與重複鼓點；不重跑模型…")

        def cached_items():
            for name, file in old_files.items():
                samples, rate = sf.read(file, dtype="float32", always_2d=True)
                if rate != SR:
                    raise RuntimeError("舊分軌取樣率不符")
                yield name, samples
        items = cached_items()
    else:
        import torch
        torch.set_num_threads(max(1, min(8, os.cpu_count() or 1)))
        stems, seconds = run_mdx(audio, home) if engine == "mdx23c" else run_lars(audio, home)
        if set(stems) != expected:
            raise RuntimeError("模型輸出鼓種不符：" + str(sorted(stems)))
        items = stems.items()
    target.parent.mkdir(parents=True, exist_ok=True)
    # A cancelled/failed process must not publish a partial result as a cache hit.
    work = Path(tempfile.mkdtemp(prefix=".drum-part-", dir=target.parent))
    try:
        notes, stem_info = [], []
        rejected = Counter()
        onset_start = time.perf_counter()
        for stem, samples in items:
            say("偵測鼓點：" + stem)
            if samples.shape != audio.shape or not np.isfinite(samples).all():
                raise RuntimeError("模型輸出長度或數值無效：" + stem)
            file = stem + ".wav"
            if stem in old_files:
                try:
                    os.link(old_files[stem], work / file)
                except OSError:
                    shutil.copy2(old_files[stem], work / file)
            else:
                sf.write(work / file, samples, SR, subtype="FLOAT")
            events = detect_onsets(samples)
            for t, velocity in events:
                accepted, reason, _, _ = event_evidence(samples, audio, t)
                if not accepted:
                    rejected[reason] += 1
                    continue
                lane, inferred = classify(stem, samples, t)
                attack = samples[int(t * SR):min(len(samples), int((t + 0.030) * SR))]
                strength = float(np.sqrt(np.mean(attack * attack))) if len(attack) else 0
                shape = drum_attack_shape(samples, t) if stem in ("snare", "hh", "hihat") else None
                notes.append(dict(time=t, lane=lane, velocity=velocity, inferred=inferred,
                                  _strength=strength, _stem=stem, _shape=shape))
            stem_info.append(dict(name=stem, file=file, noteCount=len(events)))
        notes = prune_notes(notes, audio)
        notes, duplicates = remove_snare_hat_duplicates(notes)
        if duplicates:
            rejected["snare-hat-duplicate"] += duplicates
        counts = Counter(n["_stem"] for n in notes)
        for stem in stem_info:
            stem["noteCount"] = counts[stem["name"]]
        for note in notes:
            note.pop("_strength")
            note.pop("_stem")
            note.pop("_shape", None)
        notes.sort(key=lambda n: (n["time"], n["lane"]))
        warnings = ["重複檢查 v5：核對起音、能量及衰減形狀，排除小鼓被重複判成 Hi-hat 的候選；鼓種仍屬估算。",
                    "開閉 Hi-hat、高低 Tom 為後處理估算，並非模型直接辨識。"]
        if engine == "larsnet":
            warnings.append("LarsNet 的 Crash／Ride 共用 cymbals 音軌；遊戲軌道以啟發式分配。")
        result = dict(version=PIPELINE_VERSION, engine=engine,
                      revision=MDX_REVISION if engine == "mdx23c" else LARS_REVISION,
                      sourceSHA256=actual_hash, device="cpu", seconds=seconds,
                      onsetSeconds=time.perf_counter() - onset_start, reusedStems=reuse is not None,
                      duration=len(audio) / SR, notes=notes, stems=stem_info, warnings=warnings,
                      rejectedCandidates=dict(rejected))
        (work / "result.json").write_text(json.dumps(result, ensure_ascii=False, allow_nan=False))
        # Keep model identities for later A/B listening and provenance.
        if reuse is not None and (reuse / "weights.json").is_file():
            shutil.copy2(reuse / "weights.json", work / "weights.json")
        else:
            weight_root = home / ("larsnet" if engine == "larsnet" else "mdx23c")
            (work / "weights.json").write_text(json.dumps({"engine": engine, "revision": result["revision"],
                "files": {str(p.relative_to(home)): sha256(p) for p in weight_root.rglob("*")
                          if p.suffix in (".pth", ".ckpt") and p.is_file()}}))
        os.replace(work, target)
    finally:
        if work.exists():
            shutil.rmtree(work)
    say("完成")


if __name__ == "__main__":
    try:
        analyse(json.loads(Path(sys.argv[1]).read_text()))
    except Exception as error:
        say("failed: " + str(error))
        raise
