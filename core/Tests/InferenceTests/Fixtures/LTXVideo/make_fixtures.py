"""Small random LTX-2.3 models with the reference port's own answers (decision 0006, point 2).

Builds a small transformer, the prompt's projection and connectors, and the latent upscaler
with ltx-2-mlx's own classes (github.com/dgrauet/ltx-2-mlx, MIT), fills them with random
weights, runs them in 32 bits on inputs drawn here, and writes:

- `tiny.safetensors`: the weights as the released checkpoint stores them (its names, PyTorch's
  layout for convolutions, the second transformer block's matrices as 8-bit floats with a
  scale each, as 44 of the released 48 are), and the upscaler's weights under `upscaler.`.
- `expected.safetensors`: the inputs, and what the reference made of them.

`LTXVideoReferenceTests` loads the weights through the app's own loader and compares.

Run with the ltx-2-mlx packages importable (`pip install mlx mlx-arsenal numpy`):

    python make_fixtures.py
"""

import sys
from pathlib import Path

import mlx.core as mx
import numpy as np
from mlx.utils import tree_flatten, tree_map

REFERENCE = Path(__file__).resolve().parents[5] / ".context/refs/ltx-2-mlx/packages/ltx-core-mlx/src"
sys.path.insert(0, str(REFERENCE))

from ltx_core_mlx.model.transformer.model import LTXModel, LTXModelConfig  # noqa: E402
from ltx_core_mlx.model.upsampler.model import LatentUpsampler  # noqa: E402
from ltx_core_mlx.text_encoders.gemma.feature_extractor import GemmaFeaturesExtractorV2  # noqa: E402
from ltx_core_mlx.utils.positions import compute_audio_positions, compute_video_positions  # noqa: E402

here = Path(__file__).resolve().parent
rng = np.random.RandomState(6)


def normal(*shape, scale=1.0):
    return mx.array((rng.standard_normal(shape) * scale).astype(np.float32))


def randomize(module, scale):
    """Every parameter random, norms near one, in bfloat16 as the checkpoint stores them."""
    weights = []
    for name, value in tree_flatten(module.parameters()):
        if name.endswith("norm.weight") or name.endswith("_norm.weight"):
            weights.append((name, (1 + normal(*value.shape, scale=0.1)).astype(mx.bfloat16)))
        else:
            weights.append((name, normal(*value.shape, scale=scale).astype(mx.bfloat16)))
    module.load_weights(weights, strict=True)
    return dict(weights)


checkpoint = {}
expected = {}

# The transformer: two blocks, the second stored in 8 bits.
config = LTXModelConfig(
    num_layers=2,
    video_dim=64,
    audio_dim=32,
    video_num_heads=2,
    audio_num_heads=2,
    video_head_dim=32,
    audio_head_dim=16,
    av_cross_num_heads=2,
    av_cross_head_dim=16,
    av_ca_timestep_scale_multiplier=1000,
    double_precision_rope=True,
)
transformer = LTXModel(config)
weights = randomize(transformer, 0.08)
renames = [
    (".audio_ff.proj_in.", ".audio_ff.net.0.proj."),
    (".audio_ff.proj_out.", ".audio_ff.net.2."),
    (".ff.proj_in.", ".ff.net.0.proj."),
    (".ff.proj_out.", ".ff.net.2."),
    (".to_out.", ".to_out.0."),
    (".linear1.", ".linear_1."),
    (".linear2.", ".linear_2."),
]
quantized = []
for name, value in weights.items():
    stored = name
    for new, old in renames:
        stored = stored.replace(new, old)
    key = "model.diffusion_model." + stored
    eight_bit = name.startswith("transformer_blocks.1.") and name.endswith(".weight") and value.ndim == 2
    eight_bit = eight_bit and "to_gate_logits" not in name
    if eight_bit:
        scale = mx.abs(value.astype(mx.float32)).max() / 448
        codes = mx.to_fp8(value.astype(mx.float32) / scale)
        checkpoint[key] = codes
        checkpoint[key + "_scale"] = scale.astype(mx.float32)
        quantized.append((name, mx.from_fp8(codes, mx.bfloat16) * scale.astype(mx.bfloat16)))
    else:
        checkpoint[key] = value
transformer.load_weights(quantized, strict=False)

frames, height, width, sound = 2, 2, 3, 5
inputs = {
    "video": normal(1, frames * height * width, 128),
    "audio": normal(1, sound, 128),
    "video_text": normal(1, 7, 64),
    "audio_text": normal(1, 7, 32),
}
video_positions = compute_video_positions(frames, height, width, frame_rate=24.0)
audio_positions = compute_audio_positions(sound)
for name, value in inputs.items():
    expected["transformer_" + name] = value
for label, extra in [
    ("joint", {}),
    ("kept_sound", {"audio_timesteps": mx.zeros((1, sound)), "audio_sigma": mx.array([0.0])}),
]:
    v, a = transformer(
        inputs["video"],
        inputs["audio"],
        mx.array([0.6]),
        video_text_embeds=inputs["video_text"],
        audio_text_embeds=inputs["audio_text"],
        video_positions=video_positions,
        audio_positions=audio_positions,
        **extra,
    )
    expected[f"transformer_{label}_video_velocity"] = v.astype(mx.float32)
    expected[f"transformer_{label}_audio_velocity"] = a.astype(mx.float32)

# The prompt's projection and connectors: 3 Gemma layers of 16, a window of 16 tokens.
extractor = GemmaFeaturesExtractorV2(
    caption_channels=16,
    num_gemma_layers=3,
    video_dim=64,
    audio_dim=32,
    num_heads=2,
    video_head_dim=32,
    audio_head_dim=16,
    num_connector_layers=2,
    num_registers=4,
    double_precision_rope=True,
)
weights = randomize(extractor, 0.1)
for name, value in weights.items():
    stored = name[len("connector."):]
    if not stored.startswith("text_embedding_projection."):
        stored = "model.diffusion_model." + stored
    checkpoint[stored] = value
extractor.update(tree_map(lambda p: p.astype(mx.float32), extractor.parameters()))
real, window = 5, 16
states = [normal(1, real, 16, scale=3.0).astype(mx.bfloat16).astype(mx.float32) for _ in range(3)]
padded = [mx.concatenate([normal(1, window - real, 16), s], axis=1) for s in states]
mask = mx.concatenate([mx.zeros((1, window - real), dtype=mx.bool_), mx.ones((1, real), dtype=mx.bool_)], axis=1)
prompt_video, prompt_audio = extractor(padded, mask)
expected.update(
    connector_states=mx.stack([s[0] for s in states]),
    connector_video=prompt_video.astype(mx.float32),
    connector_audio=prompt_audio.astype(mx.float32),
)

# The latent upscaler, with 32 channels inside.
upscaler = LatentUpsampler(in_channels=128, mid_channels=32, num_blocks_per_stage=4)
weights = randomize(upscaler, 0.03)
upscaler.update(tree_map(lambda p: p.astype(mx.float32), upscaler.parameters()))
for name, value in weights.items():
    if value.ndim == 5:
        value = value.transpose(0, 4, 1, 2, 3)
    elif value.ndim == 4:
        value = value.transpose(0, 3, 1, 2)
    checkpoint["upscaler." + name] = value
latent = normal(1, 128, 2, 3, 2)
expected.update(upscaler_latent=latent, upscaler_output=upscaler(latent).astype(mx.float32))

mx.eval(checkpoint, expected)
mx.save_safetensors(str(here / "tiny.safetensors"), checkpoint)
mx.save_safetensors(str(here / "expected.safetensors"), expected)
print(len(checkpoint), "weights;", ", ".join(f"{k} {v.shape}" for k, v in sorted(expected.items())))
