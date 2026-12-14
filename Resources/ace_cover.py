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

    t0 = time.time()
    with tempfile.TemporaryDirectory() as tmp:
        result = generate_music(dit, None, params, config, save_dir=tmp, progress=progress)
        failed = not result.success or not result.audios or not result.audios[0].get("path")
        if failed and "timed out" not in str(result.error):
            say(f"S retrying with eager attention ({result.error or result.status_message})")
            say(f"S switched {force_eager(dit)} configs to eager")
            result = generate_music(dit, None, params, config, save_dir=tmp, progress=progress)
            failed = not result.success or not result.audios or not result.audios[0].get("path")
        if failed:
            say(f"S failed: {result.error or result.status_message}")
            sys.exit(3)
        shutil.move(result.audios[0]["path"], out)
        used_seed = result.audios[0].get("params", {}).get("seed", seed)
    with open(out + ".json", "w", encoding="utf-8") as f:
        json.dump({"seconds": time.time() - t0, "device": str(dit.device), "seed": used_seed}, f)
    say("P 1")


if __name__ == "__main__":
    main()
