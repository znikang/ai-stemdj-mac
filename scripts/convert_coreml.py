#!/usr/bin/env python3
"""
Converts BS-RoFormer SW (ZFTurbo Music-Source-Separation-Training checkpoint)
to one Core ML program for the Mac app.

The STFT / iSTFT and the complex mask multiply stay in Swift (Accelerate), so
the model maps

    x    (1, T, F*S*2)   float32   STFT of one chunk, layout per frame:
                                   for f in 0..F-1, for s in 0..S-1, (re, im)
 -> mask (1, N, T, F*S*2) float32  complex mask per stem, same layout

with T = frames per chunk (static; 1151 = the 588800-sample chunk the model
was trained with). Stem order is the checkpoint's (bass drums other vocals
guitar piano); it is written to the model metadata.

fp16: L2 normalisation of 256-wide vectors can overflow fp16 (sum of squares
> 65504 when |x| > 16), so RMSNorm is rewritten to normalise by max|x| first.
"""
import argparse
import json
import os
import sys

import torch
import torch.nn.functional as F
from torch import nn

sys.path.insert(0, os.path.dirname(__file__))
import export_roformer as er  # noqa: E402


def safe_normalize(x, eps=1e-6):
    """F.normalize(x, dim=-1) without overflowing in fp16."""
    m = x.abs().amax(dim=-1, keepdim=True).clamp_min(eps)
    y = x / m
    return y / y.pow(2).sum(dim=-1, keepdim=True).sqrt().clamp_min(eps)


def patch_rmsnorm(msst_dir):
    sys.path.insert(0, msst_dir)
    from models.bs_roformer import bs_roformer as bsr

    def forward(self, x):
        return safe_normalize(x) * self.scale * self.gamma

    bsr.RMSNorm.forward = forward
    er.rms = lambda x, norm: safe_normalize(x) * norm.scale * norm.gamma


class FullNet(nn.Module):
    def __init__(self, model, T, groups):
        super().__init__()
        bands = len(model.band_split.dim_inputs)
        self.bs = er.BandSplitPart(model)
        self.layers = nn.ModuleList([er.LayerPart(b, T, bands, groups) for b in model.layers])
        self.heads = nn.ModuleList([er.HeadPart(model, s) for s in range(len(model.mask_estimators))])

    def forward(self, x):
        h = self.bs(x)
        for layer in self.layers:
            h = layer(h)
        return torch.stack([head(h) for head in self.heads], dim=1)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--msst", required=True)
    ap.add_argument("--config")
    ap.add_argument("--ckpt")
    ap.add_argument("--out", required=True, help="output .mlpackage")
    ap.add_argument("--frames", type=int, default=1151)
    ap.add_argument("--groups", type=int, default=1, help="band groups in the time attention")
    ap.add_argument("--precision", choices=["fp16", "fp32"], default="fp16")
    ap.add_argument("--random-small", action="store_true")
    ap.add_argument("--depth", type=int, default=0)
    ap.add_argument("--torchscript-out", help="also save the traced model (for verification)")
    args = ap.parse_args()

    import coremltools as ct

    patch_rmsnorm(args.msst)
    model, stems, audio = er.load_model(args)
    model.eval()
    T = args.frames
    fin = sum(model.band_split.dim_inputs)
    net = FullNet(model, T, args.groups).eval()
    x = torch.randn(1, T, fin) * 0.1
    with torch.no_grad():
        traced = torch.jit.trace(net, x)
    if args.torchscript_out:
        traced.save(args.torchscript_out)

    mlmodel = ct.convert(
        traced,
        inputs=[ct.TensorType(name="x", shape=(1, T, fin))],
        outputs=[ct.TensorType(name="mask")],
        convert_to="mlprogram",
        compute_precision=ct.precision.FLOAT16 if args.precision == "fp16" else ct.precision.FLOAT32,
        minimum_deployment_target=ct.target.macOS14,
    )
    meta = {
        "stems": stems,
        "frames": T,
        "n_fft": model.stft_kwargs["n_fft"],
        "hop": model.stft_kwargs["hop_length"],
        "channels": model.audio_channels,
        "zero_dc": bool(model.zero_dc),
        "sample_rate": int(audio.get("sample_rate", 44100)) if isinstance(audio, dict) else 44100,
    }
    mlmodel.user_defined_metadata["stemdj"] = json.dumps(meta)
    mlmodel.short_description = "BS-RoFormer SW (jarredou), CC-BY-NC-SA-4.0 — complex masks for 6 stems"
    mlmodel.save(args.out)
    with open(os.path.splitext(args.out)[0] + ".json", "w") as f:
        json.dump(meta, f)
    print("saved", args.out, meta)


if __name__ == "__main__":
    main()
