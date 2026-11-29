#!/usr/bin/env python3
"""
End-to-end check of the converted model against the PyTorch checkpoint:
numpy STFT -> model (Core ML on macOS, or the traced TorchScript anywhere)
-> complex mask -> numpy iSTFT, compared with model(raw_audio).
Also writes test fixtures for the Swift pipeline test (input chunk + reference stems).
"""
import argparse
import json
import os
import sys
import time

import numpy as np
import torch

sys.path.insert(0, os.path.dirname(__file__))
import export_roformer as er  # noqa: E402
from convert_coreml import patch_rmsnorm  # noqa: E402
from stft_ref import stft, istft  # noqa: E402


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--msst", required=True)
    ap.add_argument("--config")
    ap.add_argument("--ckpt")
    ap.add_argument("--random-small", action="store_true")
    ap.add_argument("--depth", type=int, default=0)
    ap.add_argument("--model", help=".mlpackage (Core ML) or .pt (TorchScript)")
    ap.add_argument("--meta", required=True)
    ap.add_argument("--tol", type=float, default=2e-2, help="max error relative to the stem's peak")
    ap.add_argument("--fixtures", help="write fixtures for the Swift test here")
    ap.add_argument("--compute", default="ALL", help="Core ML compute units: ALL, CPU_ONLY, CPU_AND_GPU")
    args = ap.parse_args()

    meta = json.load(open(args.meta))
    T, n_fft, hop = meta["frames"], meta["n_fft"], meta["hop"]
    L = (T - 1) * hop
    rng = np.random.default_rng(1)
    # Noise is a poor stand-in for music but exercises every frequency band.
    audio = (rng.standard_normal((2, L)) * 0.1).astype(np.float32)

    model, stems, _ = er.load_model(args)
    model.eval()
    t0 = time.time()
    with torch.no_grad():
        ref = model(torch.from_numpy(audio)[None]).numpy()[0]
    print(f"pytorch: {time.time() - t0:.1f} s")
    del model

    S = [stft(audio[c].astype(np.float64), n_fft, hop) for c in range(2)]
    Fq = S[0].shape[0]
    spec = np.stack(S, axis=1)
    x = np.stack([spec.real, spec.imag], axis=-1).transpose(2, 0, 1, 3).reshape(1, T, Fq * 4).astype(np.float32)

    if args.model.endswith(".pt"):
        patch_rmsnorm(args.msst)
        net = torch.jit.load(args.model)
        t0 = time.time()
        with torch.no_grad():
            mask = net(torch.from_numpy(x)).numpy()
    else:
        import coremltools as ct
        ml = ct.models.MLModel(args.model, compute_units=getattr(ct.ComputeUnit, args.compute))
        ml.predict({"x": x})  # warm-up (compiles for the device)
        t0 = time.time()
        mask = ml.predict({"x": x})["mask"]
    dt = time.time() - t0
    print(f"model: {dt:.2f} s for {L / 44100:.2f} s of audio ({L / 44100 / dt:.1f}x realtime, one chunk)")

    worst = 0.0
    outs = np.zeros_like(ref)
    for si, s in enumerate(stems):
        m = mask[0, si].reshape(T, Fq, 2, 2).astype(np.float64)
        m = m[..., 0] + 1j * m[..., 1]
        for c in range(2):
            Y = S[c] * m[:, :, c].T
            if meta.get("zero_dc", True):
                Y[0, :] = 0
            outs[si, c] = istft(Y, n_fft, hop, L)
            d = np.abs(outs[si, c] - ref[si, c]).max() / (np.abs(ref[si, c]).max() + 1e-9)
            worst = max(worst, d)
        snr = 10 * np.log10((ref[si] ** 2).sum() / (((outs[si] - ref[si]) ** 2).sum() + 1e-20))
        print(f"  {s}: SNR vs PyTorch {snr:.1f} dB")
    print(f"worst error relative to peak: {worst:.2e}")
    if args.fixtures:
        os.makedirs(args.fixtures, exist_ok=True)
        audio.T.astype("<f4").tofile(os.path.join(args.fixtures, "input_f32le_stereo.raw"))
        for si, s in enumerate(stems):
            ref[si].T.astype("<f4").tofile(os.path.join(args.fixtures, f"ref_{s}_f32le_stereo.raw"))
        json.dump({"samples": L, "stems": stems}, open(os.path.join(args.fixtures, "fixtures.json"), "w"))
    if worst > args.tol:
        raise SystemExit("MISMATCH")
    print("OK")


if __name__ == "__main__":
    main()
