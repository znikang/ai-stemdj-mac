"""BTC (large vocabulary) -> Core ML program ChordModel.mlpackage for the Mac app.

Usage: python3 -I convert_btc_coreml.py <workdir>
  input  feature (1, 108, 144) float32: normalised log-CQT ((x - mean) / std)
  output logits  (1, 108, 170) float32
"""
import json
import sys

import numpy as np
import torch

work = sys.argv[1]
sys.path.insert(0, work + "/btcsrc")
from btc_model import BTC_model  # noqa: E402
from numpy._core.multiarray import scalar as _np_scalar  # noqa: E402

torch.serialization.add_safe_globals([
    (_np_scalar, "numpy.core.multiarray.scalar"), np.dtype, np.dtypes.Float64DType, np.dtypes.Float32DType,
])
ckpt = torch.load(work + "/btc_model_large_voca.pt", weights_only=True, map_location="cpu")
config = dict(feature_size=144, timestep=108, num_chords=170, input_dropout=0.2, layer_dropout=0.2,
              attention_dropout=0.2, relu_dropout=0.2, num_layers=8, num_heads=4, hidden_size=128,
              total_key_depth=128, total_value_depth=128, filter_size=128, loss="ce", probs_out=False)
model = BTC_model(config=config)
model.load_state_dict(ckpt["model"])
model.eval()


T, H, D = 108, 4, 32


class Logits(torch.nn.Module):
    """BTC's inference path with fixed shapes (no shape-derived ints, no list state):
    traces cleanly for Core ML. Same weights and maths as the original modules."""

    def __init__(self, m):
        super().__init__()
        self.m = m
        L = m.self_attn_layers
        self.register_buffer("timing", L.timing_signal[:, :T, :].clone().float())
        self.register_buffer("fwd_mask", L.self_attn_layers[0].attn_block.multi_head_attention.bias_mask[:, :, :T, :T].clone().float())
        self.register_buffer("bwd_mask", L.self_attn_layers[0].backward_attn_block.multi_head_attention.bias_mask[:, :, :T, :T].clone().float())

    @staticmethod
    def mha(a, x, mask):
        q = a.query_linear(x).reshape(1, T, H, D).permute(0, 2, 1, 3) * a.query_scale
        k = a.key_linear(x).reshape(1, T, H, D).permute(0, 2, 1, 3)
        v = a.value_linear(x).reshape(1, T, H, D).permute(0, 2, 1, 3)
        w = torch.softmax(torch.matmul(q, k.permute(0, 1, 3, 2)) + mask, dim=-1)
        ctx = torch.matmul(w, v).permute(0, 2, 1, 3).reshape(1, T, H * D)
        return a.output_linear(ctx)

    def block(self, b, x, mask):
        x = x + self.mha(b.multi_head_attention, b.layer_norm_mha(x), mask)
        return x + b.positionwise_convolution(b.layer_norm_ffn(x))

    def forward(self, x):  # (1, 108, 144) normalised log-CQT
        L = self.m.self_attn_layers
        h = L.embedding_proj(x) + self.timing
        for layer in L.self_attn_layers:
            h = layer.linear(torch.cat((self.block(layer.attn_block, h, self.fwd_mask),
                                        self.block(layer.backward_attn_block, h, self.bwd_mask)), dim=2))
        return self.m.output_layer.output_projection(L.layer_norm(h))


net = Logits(model).eval()
x = torch.randn(1, 108, 144)
with torch.no_grad():
    orig = model.output_layer.output_projection(model.self_attn_layers(x)[0])
    mine = net(x)
print("rewrite vs original max |diff|", float((orig - mine).abs().max()))
traced = torch.jit.trace(net, x)

import coremltools as ct  # noqa: E402

ml = ct.convert(traced, inputs=[ct.TensorType(name="feature", shape=(1, 108, 144), dtype=np.float32)],
                outputs=[ct.TensorType(name="logits", dtype=np.float32)],
                compute_precision=ct.precision.FLOAT32, minimum_deployment_target=ct.target.macOS14,
                convert_to="mlprogram")
norm = json.load(open(work + "/btc_norm.json"))
ml.short_description = "BTC chord recognition (Park et al., ISMIR 2019), 170 chords, MIT licence"
ml.user_defined_metadata["mean"] = str(norm["mean"])
ml.user_defined_metadata["std"] = str(norm["std"])
ml.save(work + "/ChordModel.mlpackage")
print("saved")
