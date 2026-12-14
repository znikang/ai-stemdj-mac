#!/usr/bin/env python3
"""ACE-Step 1.5 "complete" for StemDJ's 改風格: keep the original singer, re-make the band.

    python ace_cover.py <spec.json>

spec.json:
  src       the song's vocals stem (any rate)
  out       where to write the result (48 kHz stereo WAV) + <out>.json
  caption   the new style ("acoustic guitar only, fingerstyle, no drums")
  tracks    instruments to add, ACE-Step track names (guitar, keyboard, bass, drums,
            strings, brass, woodwinds, synth, percussion); empty = the model decides
  lyrics    the song's words (helps it follow the phrasing), "" = none
  language  vocal language ("zh", "ja", "en", … "unknown")
  bpm, key  from StemDJ's beat / chord analysis (optional; key like "C major", "A minor")
  steps     diffusion steps (base model: 32 default)
  seed      -1 = random
  device    auto / mps / cpu

Earlier this was a "cover" (whole song re-made by the turbo model); it never sounded
like the song, because the singer was re-generated too. "complete" needs the base model
(downloaded on first use, ≈4.5 GB) and PyTorch (ACE-Step's MLX sampler is turbo-only).
Prints "P <0..1>" progress and "S <text>" status lines on stdout.
"""
import json
import os
import shutil
import sys
import tempfile
import time

TRACKS = {"woodwinds", "brass", "fx", "synth", "strings", "percussion",
          "keyboard", "guitar", "bass", "drums", "backing_vocals"}
LM_DIR = "acestep-5Hz-lm-1.7B"


def say(*a):
    print(*a, flush=True)


def ensure_models():
    """The main model without its 1.7B LM (≈3.5 GB), which is never loaded here.

    ACE-Step's own check wants every main component, LM included, before it will start;
    a small stand-in index in the LM folder satisfies it (it is never opened, as no LLM
    handler is made here)."""
    from acestep.model_downloader import MAIN_MODEL_REPO, check_main_model_exists, get_checkpoints_dir
    ckpt = get_checkpoints_dir()
    ckpt.mkdir(parents=True, exist_ok=True)
    if check_main_model_exists(ckpt):
        return
    say("S downloading models")
    from huggingface_hub import snapshot_download
    snapshot_download(repo_id=MAIN_MODEL_REPO, local_dir=str(ckpt), ignore_patterns=[f"{LM_DIR}/*"])
    if not check_main_model_exists(ckpt):
        lm = ckpt / LM_DIR
        lm.mkdir(parents=True, exist_ok=True)
        marker = lm / "model.safetensors.index.json"
        if not marker.exists():
            marker.write_text(json.dumps({"metadata": {"stemdj": "stand-in: the LM is not used here"},
                                          "weight_map": {}}))


def segments(pcm, sr, max_sec=40.0, overlap=1.0):
    """(start, end) seconds of pieces of at most max_sec, each ending at the quietest
    200 ms of the vocals in its last third (between sung lines), extended by `overlap`
    into the next for a crossfade. A whole song in one go needs too much memory (the
    attention grows with the square of its length: a 4-minute song filled 64 GB)."""
    import numpy as np
    hop = int(sr * 0.1)
    nb = len(pcm) // hop + 1
    rms = np.array([float(np.sqrt(np.mean(pcm[b * hop:(b + 1) * hop] ** 2))) if len(pcm[b * hop:(b + 1) * hop]) else 0.0
                    for b in range(nb)])
    max_b = int(max_sec * 10)
    cuts, start = [], 0
    while start < nb:
        end = min(nb, start + max_b)
        if end < nb:
            lo = start + max_b * 2 // 3
            best, level = end, float("inf")
            for b in range(lo, end - 1):
                l = rms[b] + rms[b + 1]
                if l < level:
                    level, best = l, b + 1
            end = best
        cuts.append((start / 10.0, end / 10.0))
        start = end
    total = len(pcm) / sr
    return [(a, min(total, b + overlap)) for a, b in cuts]


def force_eager(dit):
    """Every loaded transformer -> eager attention (float32 softmax). On Apple's MPS the
    SDPA path failed inside transformers' sdpa_attention; eager is what ACE-Step itself
    falls back to where SDPA is unreliable."""
    import torch
    n = 0
    for name in dir(dit):
        m = getattr(dit, name, None)
        if isinstance(m, torch.nn.Module):
            for sub in m.modules():
                cfg = getattr(sub, "config", None)
                if cfg is not None and getattr(cfg, "_attn_implementation", None) not in (None, "eager"):
                    cfg._attn_implementation = "eager"
                    n += 1
    return n


def main():
    with open(sys.argv[1], encoding="utf-8") as f:
        spec = json.load(f)
    src, out = spec["src"], spec["out"]
    tracks = [t for t in spec.get("tracks") or [] if t in TRACKS]
    lyrics = (spec.get("lyrics") or "").strip()
    seed = int(spec.get("seed", -1))
    device = spec.get("device", "auto")

    say("S loading")
    ensure_models()
    from acestep.handler import AceStepHandler
    from acestep.inference import GenerationConfig, GenerationParams, generate_music

    dit = AceStepHandler()
    root = os.path.dirname(os.path.abspath(__import__("acestep").__file__))
    say("S loading base model")  # downloads acestep-v15-base on first use
    msg, ok = dit.initialize_service(project_root=os.path.dirname(root), config_path="acestep-v15-base",
                                     device=device, use_mlx_dit=False)
    if not ok:
        say(f"S {msg}")
        sys.exit(2)
    say(f"S device {dit.device}")

    instruction = ("Complete the input track with " + " | ".join(t.upper() for t in tracks) + ":"
                   if tracks else "Complete the input track:")
    params = GenerationParams(
        task_type="complete",
        instruction=instruction,
        src_audio=src,
        caption=spec.get("caption", ""),
        lyrics=lyrics if lyrics else "[Instrumental]",
        vocal_language=spec.get("language") or "unknown",
        bpm=int(round(spec["bpm"])) if spec.get("bpm") else None,
        keyscale=spec.get("key") or "",
        inference_steps=int(spec.get("steps", 32)),
        guidance_scale=7.0,
        shift=3.0,
        thinking=False,
        use_cot_metas=False,
        use_cot_caption=False,
        use_cot_language=False,
        seed=seed,
    )
    config = GenerationConfig(batch_size=1, use_random_seed=seed < 0,
                              seeds=None if seed < 0 else [seed], audio_format="wav")

    def progress(value=0.0, desc=None, *a, **k):
        try:
            say(f"P {float(value):.3f}")
        except (TypeError, ValueError):
            pass
        if desc:
            say(f"S {desc}")

    import dataclasses
    import numpy as np
    import soundfile as sf
    import gc
    t0 = time.time()
    if seed < 0:  # one seed for every piece, so they sound like one band
        seed = int(np.random.randint(0, 2**31 - 1))
        config = GenerationConfig(batch_size=1, use_random_seed=False, seeds=[seed], audio_format="wav")
    pcm, sr = sf.read(src, dtype="float32", always_2d=True)
    mono = pcm.mean(axis=1)
    parts = segments(mono, sr)
    say(f"S {len(parts)} pieces")
    out_sr, pieces = None, []
    eager = False
    with tempfile.TemporaryDirectory() as tmp:
        for i, (a, b) in enumerate(parts):
            piece = os.path.join(tmp, f"in{i}.wav")
            sf.write(piece, pcm[int(a * sr):int(b * sr)], sr)
            p = dataclasses.replace(params, src_audio=piece, duration=b - a)

            def prog(value=0.0, desc=None, *x, **k):
                try:
                    say(f"P {(i + float(value)) / len(parts):.3f}")
                except (TypeError, ValueError):
                    pass

            result = generate_music(dit, None, p, config, save_dir=tmp, progress=prog)
            failed = not result.success or not result.audios or not result.audios[0].get("path")
            if failed and not eager and "timed out" not in str(result.error):
                say(f"S retrying with eager attention ({result.error or result.status_message})")
                say(f"S switched {force_eager(dit)} configs to eager")
                eager = True
                result = generate_music(dit, None, p, config, save_dir=tmp, progress=prog)
                failed = not result.success or not result.audios or not result.audios[0].get("path")
            if failed:
                say(f"S failed: {result.error or result.status_message}")
                sys.exit(3)
            y, out_sr = sf.read(result.audios[0]["path"], dtype="float32", always_2d=True)
            pieces.append((a, y))
            os.remove(result.audios[0]["path"])
            gc.collect()
            try:
                import torch
                if torch.backends.mps.is_available():
                    torch.mps.empty_cache()
            except Exception:
                pass
        # stitch: each piece placed at its start, 1 s linear crossfade where they overlap
        total = int(round(len(mono) / sr * out_sr))
        mix = np.zeros((total, pieces[0][1].shape[1]), dtype=np.float32)
        weight = np.zeros(total, dtype=np.float32)
        fade = int(out_sr * 1.0)
        for k, (a, y) in enumerate(pieces):
            s0 = int(round(a * out_sr))
            n = min(len(y), total - s0)
            w = np.ones(n, dtype=np.float32)
            if k > 0:
                w[:min(fade, n)] = np.linspace(0, 1, min(fade, n), dtype=np.float32)
            if k < len(pieces) - 1:
                w[max(0, n - fade):] *= np.linspace(1, 0, n - max(0, n - fade), dtype=np.float32)
            mix[s0:s0 + n] += y[:n] * w[:, None]
            weight[s0:s0 + n] += w
        mix /= np.maximum(weight, 1e-3)[:, None]
        sf.write(out, mix, out_sr)
        used_seed = seed
    with open(out + ".json", "w", encoding="utf-8") as f:
        json.dump({"seconds": time.time() - t0, "device": str(dit.device), "seed": used_seed}, f)
    say("P 1")


if __name__ == "__main__":
    main()
