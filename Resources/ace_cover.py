#!/usr/bin/env python3
"""ACE-Step 1.5 "cover" for StemDJ's 改風格: the same song re-made in another style.

    python ace_cover.py <in.wav> <out.wav> <caption> <strength 0..1> <lyrics file or -> [language] [device] [seed] [mix|vocals]

caption:  the new style in words ("bossa nova, nylon guitar, soft female vocals")
strength: how closely it follows the song (1 = melody, chords and structure kept;
          0.2 = loose, mostly the style). It sets two ACE-Step knobs together:
          audio_cover_strength (structure, 0.3..0.7) and cover_noise_strength (melody
          retention: how much of the song the generation starts from, 0..0.5). The latter
          defaults to 0 in ACE-Step = melody not kept at all, which is why covers came out
          as a different song.
lyrics:   a text file with the words to sing (the song's own lyrics), or "-" for an
          instrumental
language: vocal language ("zh", "ja", "en", … or "unknown")
device:   auto (mps / mlx on Apple Silicon, else cpu) / mps / cpu
seed:     -1 = random

Runs the official ACE-Step code (MIT) with its turbo DiT; the 5 Hz LM is not used for
covers. Models go to $ACESTEP_CHECKPOINTS_DIR (downloaded on first use). Prints
"P <0..1>" progress and "S <text>" status lines on stdout; writes a 48 kHz stereo WAV
and <out>.json: {"seconds", "device", "seed"}.
"""
import json
import os
import shutil
import sys
import tempfile
import time


def say(*a):
    print(*a, flush=True)


LM_DIR = "acestep-5Hz-lm-1.7B"


def ensure_models():
    """The main model without its 1.7B LM (≈3.5 GB), which covers never load.

    ACE-Step's own check wants every main component, LM included, before it will start;
    a small stand-in index in the LM folder satisfies it (it is never opened, as no LLM
    handler is made here)."""
    from acestep.model_downloader import MAIN_MODEL_REPO, check_main_model_exists, get_checkpoints_dir
    ckpt = get_checkpoints_dir()
    ckpt.mkdir(parents=True, exist_ok=True)
    lm = ckpt / LM_DIR
    marker = lm / "model.safetensors.index.json"
    if check_main_model_exists(ckpt):
        return
    say("S downloading models")
    from huggingface_hub import snapshot_download
    snapshot_download(repo_id=MAIN_MODEL_REPO, local_dir=str(ckpt), ignore_patterns=[f"{LM_DIR}/*"])
    if not check_main_model_exists(ckpt):
        lm.mkdir(parents=True, exist_ok=True)
        if not marker.exists():
            marker.write_text(json.dumps({"metadata": {"stemdj": "stand-in: the LM is not used for covers"},
                                          "weight_map": {}}))


def main():
    src, out, caption = sys.argv[1], sys.argv[2], sys.argv[3]
    strength = max(0.0, min(1.0, float(sys.argv[4])))
    lyrics_path = sys.argv[5]
    language = sys.argv[6] if len(sys.argv) > 6 else "unknown"
    device = sys.argv[7] if len(sys.argv) > 7 else "auto"
    seed = int(sys.argv[8]) if len(sys.argv) > 8 else -1
    vocals_only = (sys.argv[9] if len(sys.argv) > 9 else "mix") == "vocals"

    lyrics = ""
    if lyrics_path != "-" and os.path.exists(lyrics_path):
        with open(lyrics_path, encoding="utf-8") as f:
            lyrics = f.read().strip()
    instrumental = not lyrics

    say("S loading")
    ensure_models()
    from acestep.handler import AceStepHandler
    from acestep.inference import GenerationConfig, GenerationParams, generate_music

    dit = AceStepHandler()
    root = os.path.dirname(os.path.abspath(__import__("acestep").__file__))
    msg, ok = dit.initialize_service(
        project_root=os.path.dirname(root),
        config_path="acestep-v15-turbo",
        device=device,
        # PyTorch (MPS), not ACE-Step's MLX DiT: its MLX sampler ignores cover_noise_strength
        # (checked at ca1e85f: _mlx_run_diffusion has no such argument), so on MLX the cover
        # never starts from the song and keeps none of its melody.
        use_mlx_dit=False,
    )
    if not ok:
        say(f"S {msg}")
        sys.exit(2)
    say(f"S device {dit.device}")

    params = GenerationParams(
        task_type="cover",
        src_audio=src,
        caption=caption,
        lyrics=lyrics if lyrics else "[Instrumental]",
        instrumental=instrumental,
        vocal_language=language if not instrumental else "unknown",
        # lower = the song's codes steer only the first steps and the caption the rest.
        # With only the vocals as reference, the start is pure noise (all 8 steps to build a
        # full band: starting from the bare vocals left the backing thin).
        # The vocals' codes also carry "no instruments": if they steer most steps the result
        # stays a cappella, so with vocals only they steer the early steps (melody, phrasing)
        # and the caption has the later half to bring in the band.
        audio_cover_strength=(0.25 + 0.35 * strength) if vocals_only else (0.3 + 0.4 * strength),
        # turbo has 8 fixed steps (t = 1 … 0.3 or 0.125): starting at t <= 0.3 leaves one
        # step and the song comes back unchanged, so the top of the range is t = 0.5
        cover_noise_strength=0.0 if vocals_only else max(0.0, min(0.5, (strength - 0.2) / 0.8 * 0.5)),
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
        if not result.success or not result.audios or not result.audios[0].get("path"):
            say(f"S failed: {result.error or result.status_message}")
            sys.exit(3)
        shutil.move(result.audios[0]["path"], out)
        used_seed = result.audios[0].get("params", {}).get("seed", seed)
    with open(out + ".json", "w", encoding="utf-8") as f:
        json.dump({"seconds": time.time() - t0, "device": str(dit.device), "seed": used_seed}, f)
    say("P 1")


if __name__ == "__main__":
    main()
