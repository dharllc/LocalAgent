"""The reference answers the app's LTX-2.3 port is compared with on the released weights.

Runs each part of the model in ltx-2-mlx (github.com/dgrauet/ltx-2-mlx, MIT), the Python
port of Lightricks' LTX-2 the app's port follows, on LTX-2.3 weights (an fp8mixed
checkpoint and the x2 latent upscaler), on small inputs drawn here, and writes the inputs and its outputs to
`released.safetensors` beside this script. `LTXVideoReleasedTests` (opt-in, needs the weights)
runs the app's port on the same inputs and compares.

The checkpoint is stored as ComfyUI publishes it; ltx-2-mlx reads weights converted by
mlx-forge. This script does that conversion in memory, as the app's loader does: 8-bit
matrices widened to bfloat16 and scaled, names mapped, convolutions turned into MLX's layout.

Run with the ltx-2-mlx packages importable (`pip install mlx mlx-arsenal numpy`):

    python make_released_reference.py <snapshot folder of the video model> <checkpoint filename>
"""

import json
import sys
from pathlib import Path

import mlx.core as mx
import numpy as np

REFERENCE = Path(__file__).resolve().parents[5] / ".context/refs/ltx-2-mlx/packages/ltx-core-mlx/src"
sys.path.insert(0, str(REFERENCE))

from ltx_core_mlx.model.audio_vae.audio_vae import AudioVAEDecoder  # noqa: E402
from ltx_core_mlx.model.audio_vae.bwe import VocoderWithBWE  # noqa: E402
from ltx_core_mlx.model.transformer.model import LTXModel, LTXModelConfig  # noqa: E402
from ltx_core_mlx.model.upsampler.model import LatentUpsampler  # noqa: E402
from ltx_core_mlx.model.video_vae.video_vae import VideoDecoder  # noqa: E402
from ltx_core_mlx.text_encoders.gemma.feature_extractor import GemmaFeaturesExtractorV2  # noqa: E402
from ltx_core_mlx.utils.positions import compute_audio_positions, compute_video_positions  # noqa: E402

snapshot = Path(sys.argv[1])
checkpoint = snapshot / "split/diffusion_models" / sys.argv[2]
upscaler_file = snapshot / "split/latent_upscale_models/ltx-2.3-spatial-upscaler-x2-1.1.safetensors"
weights, metadata = mx.load(str(checkpoint), return_metadata=True)
config = json.loads(metadata["config"])
rng = np.random.RandomState(23)


def normal(*shape, scale=1.0):
    return mx.array((rng.standard_normal(shape) * scale).astype(np.float32))


def widened(key):
    """A weight of the checkpoint, an 8-bit one widened to bfloat16 and scaled."""
    value = weights[key]
    scale = weights.get(key + "_scale")
    if scale is not None:
        value = mx.from_fp8(value, mx.bfloat16) * scale.astype(mx.bfloat16)
    return value


def load(module, pairs, dtype=None):
    """Loads `pairs` into `module`, every parameter present, in `dtype` when given."""
    if dtype is not None:
        pairs = [(name, value.astype(dtype)) for name, value in pairs]
    module.load_weights(pairs, strict=True)
    mx.eval(module.parameters())


outputs = {}

# The transformer, in 32 bits, as ltx-2-mlx computes it by default.
model_prefix = "model.diffusion_model."
renames = [
    (".audio_ff.net.0.proj.", ".audio_ff.proj_in."),
    (".audio_ff.net.2.", ".audio_ff.proj_out."),
    (".ff.net.0.proj.", ".ff.proj_in."),
    (".ff.net.2.", ".ff.proj_out."),
    (".to_out.0.", ".to_out."),
    (".linear_1.", ".linear1."),
    (".linear_2.", ".linear2."),
]
pairs = []
for key in weights:
    if not key.startswith(model_prefix) or key.endswith((".weight_scale", ".comfy_quant")):
        continue
    name = key[len(model_prefix):]
    if name.startswith(("video_embeddings_connector.", "audio_embeddings_connector.")):
        continue
    for old, new in renames:
        name = name.replace(old, new)
    pairs.append((name, widened(key)))
transformer = LTXModel(LTXModelConfig.from_checkpoint_config(config))
load(transformer, pairs)
frames, height, width, sound = 2, 2, 3, 6
video = normal(1, frames * height * width, 128)
audio = normal(1, sound, 128)
video_text = normal(1, 16, 4096)
audio_text = normal(1, 16, 2048)
video_positions = compute_video_positions(frames, height, width, frame_rate=24.0)
audio_positions = compute_audio_positions(sound)
outputs.update(
    transformer_video=video,
    transformer_audio=audio,
    transformer_video_text=video_text,
    transformer_audio_text=audio_text,
)
for label, extra in [
    ("joint", {}),
    ("kept_sound", {"audio_timesteps": mx.zeros((1, sound)), "audio_sigma": mx.array([0.0])}),
]:
    v, a = transformer(
        video,
        audio,
        mx.array([0.6]),
        video_text_embeds=video_text,
        audio_text_embeds=audio_text,
        video_positions=video_positions,
        audio_positions=audio_positions,
        **extra,
    )
    outputs[f"transformer_{label}_video_velocity"] = v.astype(mx.float32)
    outputs[f"transformer_{label}_audio_velocity"] = a.astype(mx.float32)
mx.eval(outputs)
del transformer, pairs

# The prompt's projection and connectors, from Gemma's 49 layers for 7 real tokens, left-padded
# to the 1,024-token window as the reference reads them.
real, window = 7, 1024
# Gemma's outputs are bfloat16, and are given to both ports as such.
states = [normal(1, real, 3840, scale=4.0).astype(mx.bfloat16).astype(mx.float32) for _ in range(49)]
padded = [mx.concatenate([normal(1, window - real, 3840), s], axis=1) for s in states]
mask = mx.concatenate([mx.zeros((1, window - real), dtype=mx.bool_), mx.ones((1, real), dtype=mx.bool_)], axis=1)
pairs = []
for key in weights:
    if key.startswith("text_embedding_projection."):
        pairs.append(("connector." + key, weights[key]))
    elif key.startswith(model_prefix + "video_embeddings_connector.") or key.startswith(
        model_prefix + "audio_embeddings_connector."
    ):
        pairs.append(("connector." + key[len(model_prefix):], weights[key]))
extractor = GemmaFeaturesExtractorV2(double_precision_rope=True)
load(extractor, pairs, mx.float32)
prompt_video, prompt_audio = extractor(padded, mask)
rows = list(range(16)) + list(range(window - 16, window))
outputs.update(
    connector_states=mx.stack([s[0] for s in states]).astype(mx.bfloat16),
    connector_video_rows=prompt_video[0, rows].astype(mx.float32),
    connector_audio_rows=prompt_audio[0, rows].astype(mx.float32),
)
mx.eval(outputs)
del extractor, pairs


def mlx_layout(value):
    """A PyTorch convolution's weight in MLX's layout: output, kernel..., input."""
    if value.ndim == 5:
        return value.transpose(0, 2, 3, 4, 1)
    if value.ndim == 4:
        return value.transpose(0, 2, 3, 1)
    return value


# The x2 latent upscaler, in 32 bits.
upscaler_weights = mx.load(str(upscaler_file))
upscaler = LatentUpsampler(in_channels=128, mid_channels=1024, num_blocks_per_stage=4)
load(upscaler, [(k, mlx_layout(v)) for k, v in upscaler_weights.items()], mx.float32)
latent = normal(1, 128, 2, 3, 4)
outputs.update(upscaler_latent=latent, upscaler_output=upscaler(latent).astype(mx.float32))
mx.eval(outputs)
del upscaler

# The video autoencoder's decoder, in 32 bits.
pairs = []
for key in weights:
    if key.startswith("vae.decoder."):
        pairs.append((key[len("vae.decoder."):], mlx_layout(weights[key])))
pairs.append(("per_channel_statistics.mean", weights["vae.per_channel_statistics.mean-of-means"]))
pairs.append(("per_channel_statistics.std", weights["vae.per_channel_statistics.std-of-means"]))
decoder = VideoDecoder()
load(decoder, pairs, mx.float32)
latent = normal(1, 128, 2, 2, 2)
outputs.update(video_decoder_latent=latent, video_decoder_pixels=decoder.decode(latent).astype(mx.float32))
mx.eval(outputs)
del decoder

# The audio autoencoder's decoder and the vocoder with its bandwidth extension, in 32 bits.
pairs = []
for key in weights:
    if key.startswith("audio_vae.decoder."):
        pairs.append((key[len("audio_vae.decoder."):], mlx_layout(weights[key])))
pairs.append(("per_channel_statistics.mean_of_means", weights["audio_vae.per_channel_statistics.mean-of-means"]))
pairs.append(("per_channel_statistics.std_of_means", weights["audio_vae.per_channel_statistics.std-of-means"]))
audio_decoder = AudioVAEDecoder()
load(audio_decoder, pairs, mx.float32)
tokens = normal(1, 10, 128)
latent = tokens.reshape(1, 10, 8, 16).transpose(0, 2, 1, 3)
mel = audio_decoder.decode(latent)
outputs.update(audio_tokens=tokens, audio_mel=mel.astype(mx.float32))


def vocoder_layout(name, value):
    if value.ndim != 3:
        return value
    if ".ups." in "." + name and name.endswith(".weight"):
        return value.transpose(1, 2, 0)
    return value.transpose(0, 2, 1)


pairs = []
for key in weights:
    if key.startswith("vocoder.vocoder."):
        name = key[len("vocoder.vocoder."):]
    elif key.startswith("vocoder."):
        # The inverse STFT is a parameter of ltx-2-mlx's MelSTFT, though nothing uses it.
        name = key[len("vocoder."):]
    else:
        continue
    pairs.append((name, vocoder_layout(name, weights[key])))
vocoder = VocoderWithBWE()
load(vocoder, pairs, mx.float32)
outputs.update(audio_waveform=vocoder(mel).astype(mx.float32))
mx.eval(outputs)

mx.save_safetensors(str(Path(__file__).with_name("released.safetensors")), outputs)
for name, value in sorted(outputs.items()):
    print(name, value.shape, value.dtype)
