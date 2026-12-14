#!/usr/bin/env python3
"""How close does an ACE-Step cover stay to the song? Loads the model once and makes a
cover of in.wav for several settings, then scores each by chroma similarity to the input
(per 0.5 s frame, cosine of the 12 pitch classes, averaged; ~0.35 = unrelated, 1 = same
notes). Run from ACE-Step's src dir with its venv (see acestep-smoke.yml)."""
import os, sys, json, tempfile, shutil
import numpy as np
import soundfile as sf

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "Resources"))
import ace_cover  # noqa: E402


def chroma(path, hop_s=0.5):
    y, sr = sf.read(path, dtype="float32")
    if y.ndim > 1:
        y = y.mean(1)
    n = 8192
    hop = int(sr * hop_s)
    win = np.hanning(n)
    freqs = np.fft.rfftfreq(n, 1 / sr)
    ok = (freqs > 60) & (freqs < 2000)
    pc = (np.round(12 * np.log2(freqs[ok] / 440.0)) + 9) % 12
    out = []
    for s in range(0, max(1, len(y) - n), hop):
        m = np.abs(np.fft.rfft(y[s:s + n] * win))[ok] ** 2
        c = np.bincount(pc.astype(int), weights=m, minlength=12)
        out.append(c / (np.linalg.norm(c) + 1e-9))
    return np.array(out)


def score(a, b):
    ca, cb = chroma(a), chroma(b)
    k = min(len(ca), len(cb))
    return float(np.mean(np.sum(ca[:k] * cb[:k], 1)))


def main():
    src = sys.argv[1]
    caption = sys.argv[2]
    ace_cover.ensure_models()
    from acestep.handler import AceStepHandler
    from acestep.inference import GenerationConfig, GenerationParams, generate_music
    dit = AceStepHandler()
    root = os.path.dirname(os.path.abspath(__import__("acestep").__file__))
    msg, ok = dit.initialize_service(project_root=os.path.dirname(root), config_path="acestep-v15-turbo",
                                     device="cpu", use_mlx_dit=False)
    assert ok, msg
    configs = [
        ("cover", 0.7, 0.0),
        ("cover", 1.0, 0.0),
        ("cover", 1.0, 0.3),
        ("cover", 1.0, 0.5),
        ("cover", 1.0, 0.7),
        ("cover-nofsq", 1.0, 0.0),
        ("cover-nofsq", 1.0, 0.5),
    ]
    rows = []
    for task, s, n in configs:
        p = GenerationParams(task_type=task, src_audio=src, caption=caption, lyrics="[Instrumental]",
                             instrumental=True, audio_cover_strength=s, cover_noise_strength=n,
                             thinking=False, use_cot_metas=False, use_cot_caption=False,
                             use_cot_language=False, seed=42)
        cfg = GenerationConfig(batch_size=1, use_random_seed=False, seeds=[42], audio_format="wav")
        with tempfile.TemporaryDirectory() as tmp:
            r = generate_music(dit, None, p, cfg, save_dir=tmp)
            assert r.success, r.error
            out = f"out-{task}-{s}-{n}.wav"
            shutil.move(r.audios[0]["path"], out)
        sc = score(src, out)
        rows.append({"task": task, "audio_cover_strength": s, "cover_noise_strength": n, "chroma": round(sc, 3)})
        print("RESULT", json.dumps(rows[-1]), flush=True)
    # reference points: the input against itself shifted by a fourth (different chords)
    y, sr = sf.read(src, dtype="float32")
    print("REF self", round(score(src, src), 3), flush=True)


if __name__ == "__main__":
    main()
