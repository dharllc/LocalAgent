"""Runs the reference on a released Z-Image model, and sets the app's port beside it.

The small random model of `make_fixtures.py` cannot stand in for a released one: MLX runs
other kernels at a real model's sizes, and a model with a wrong term in it still makes a
plausible picture (docs/decisions.md, 0006). This script makes one image with mflux's modules
(github.com/filipstrand/mflux, MIT: `ZImageTransformer`, `TextEncoder`, `VAEBlockDecoder`)
through the steps of diffusers' `ZImagePipeline`, from the weights in a model folder as the
app reads it: `Tongyi-MAI/Z-Image-Turbo` as it is published, or a fine-tune with its
transformer in ComfyUI's layout (whose keys are taken to diffusers' here, independently of
the port). It keeps every stage: the prompt's tokens and features, the noise, the velocity
and the latents of every step, the decoded image and its pixels.

It needs an environment with mflux installed and the model on disk; it downloads nothing:

    python -I make_released_reference.py --model FOLDER --out DIR
    python -I make_released_reference.py --model FOLDER --out DIR --compare PORT.safetensors

The second form also sets the port's stages (written by the opt-in `ZImageModelTests` when
`LOCALAGENT_ZIMAGE_OUTPUT` names a folder) beside the reference's, whole, and prints how far
apart each is. `float32` does the same with every activation in 32-bit floats (the weights stay
the bfloat16 numbers they are), which is what bfloat16 arithmetic costs: the yardstick.
"""

from __future__ import annotations

import argparse
import json
import sys
from pathlib import Path

import mlx.core as mx
import numpy as np
from mlx.utils import tree_flatten
from PIL import Image

from mflux.models.common.config.model_config import ModelConfig
from mflux.models.common.vae.block_decoder import VAEBlockDecoder
from mflux.models.common.weights.mapping.weight_mapper import WeightMapper
from mflux.models.z_image.model.z_image_text_encoder.prompt_encoder import PromptEncoder
from mflux.models.z_image.model.z_image_text_encoder.text_encoder import TextEncoder
from mflux.models.z_image.model.z_image_transformer.transformer import ZImageTransformer
from mflux.models.z_image.model.z_image_vae.vae import VAE
from mflux.models.z_image.weights.z_image_weight_mapping import ZImageWeightMapping

sys.path.insert(0, str(Path(__file__).resolve().parent))
from make_fixtures import diffusers_schedule, language_tokenizer  # noqa: E402

PROMPT = "A red fox sitting in fresh snow at sunrise, soft golden light, shallow depth of field"
SEED, WIDTH, HEIGHT, STEPS, SHIFT = 42, 1024, 1024, 8, 3.0


def diffusers_names(tensors: dict[str, mx.array], dim: int) -> dict[str, mx.array]:
    """A transformer's tensors under diffusers' names, from either layout."""
    out = {}
    for key, value in tensors.items():
        key = key.removeprefix("model.diffusion_model.")
        key = key.replace("x_embedder.", "all_x_embedder.2-1.", 1) if key.startswith("x_embedder.") else key
        key = key.replace("final_layer.", "all_final_layer.2-1.", 1) if key.startswith("final_layer.") else key
        if key.endswith("attention.qkv.weight"):
            block = key.removesuffix("attention.qkv.weight")
            for index, name in enumerate(("to_q", "to_k", "to_v")):
                out[f"{block}attention.{name}.weight"] = value[index * dim : (index + 1) * dim]
            continue
        for comfy, diffusers in (
            ("attention.out.weight", "attention.to_out.0.weight"),
            ("attention.q_norm.weight", "attention.norm_q.weight"),
            ("attention.k_norm.weight", "attention.norm_k.weight"),
        ):
            if key.endswith(comfy):
                key = key.removesuffix(comfy) + diffusers
        out[key] = value
    return out


def load(folder: Path):
    config = json.loads((folder / "transformer" / "config.json").read_text())
    transformer = ZImageTransformer(axes_lens=config["axes_lens"])
    vae = VAE()
    vae.decode_mode = VAEBlockDecoder.LOW_MEMORY
    text_encoder = TextEncoder()
    for layer in text_encoder.layers:  # the checkpoint's epsilon, as the port uses
        layer.self_attn.q_norm.eps = 1e-6
        layer.self_attn.k_norm.eps = 1e-6
    for name, module, mapping in (
        ("transformer", transformer, ZImageWeightMapping.get_transformer_mapping()),
        ("vae", vae, ZImageWeightMapping.get_vae_mapping()),
        ("text_encoder", text_encoder, ZImageWeightMapping.get_text_encoder_mapping()),
    ):
        raw = {}
        for shard in sorted((folder / name).glob("*.safetensors")):
            raw.update(mx.load(str(shard)))
        raw = {k: v.astype(mx.bfloat16) for k, v in raw.items()}
        # The mapper counts `model.layers.N` to know how many layers to map, and assumes 28
        # where there are none, as in a transformer: it is told the number, as mflux's loader
        # tells it.
        layers = None
        if name == "transformer":
            raw = diffusers_names(raw, config["dim"])
            layers = config["n_layers"]
        before = dict(tree_flatten(module.parameters()))
        module.update(WeightMapper.apply_mapping(hf_weights=raw, mapping=mapping, num_layers=layers), strict=False)
        after = dict(tree_flatten(module.parameters()))
        untouched = [k for k in after if after[k] is before[k] and not k.startswith(("encoder.", "rotary_emb."))]
        assert not untouched, f"{name}: not loaded from the file: {untouched[:5]}"
    mx.eval(transformer.parameters(), vae.decoder.parameters(), text_encoder.parameters())
    return transformer, vae, text_encoder


def run(folder: Path, transformer, vae, text_encoder, float32: bool) -> dict[str, mx.array]:
    ModelConfig.precision = mx.float32 if float32 else mx.bfloat16
    tokenizer = language_tokenizer(folder / "tokenizer")
    tokens = tokenizer.tokenize(prompt=PROMPT, max_length=512)
    caption = PromptEncoder.encode_prompt(prompt=PROMPT, tokenizer=tokenizer, text_encoder=text_encoder)
    noise = mx.random.normal(shape=[16, 1, HEIGHT // 8, WIDTH // 8], key=mx.random.key(SEED))
    sigmas, timesteps = diffusers_schedule(STEPS, SHIFT)
    count = int(mx.sum(tokens.attention_mask).item())
    out = {"input_ids": tokens.input_ids[0, :count].astype(mx.int32), "prompt_embeds": caption, "noise": noise[:, 0]}
    latents = noise
    for step in range(STEPS):
        time = mx.array((np.float32(1000) - timesteps[step : step + 1]) / np.float32(1000))
        model_input = latents if float32 else latents.astype(mx.bfloat16)
        velocity = transformer(x=model_input, timestep=time, sigmas=None, cap_feats=caption)
        latents = latents + velocity.astype(mx.float32) * float(sigmas[step + 1] - sigmas[step])
        mx.eval(latents)
        out[f"velocity_{step}"] = velocity[:, 0].astype(mx.float32)
        out[f"latents_{step}"] = latents[:, 0]
    decoded = VAEBlockDecoder.decode(vae=vae, latent=latents[:, 0][None], strips=True, resnet_norm_fp32=False)
    out["decoded"] = decoded.transpose(0, 2, 3, 1).astype(mx.float32)
    pixels = mx.clip(decoded / 2 + 0.5, 0, 1).astype(mx.float32)
    out["image"] = mx.array((np.array(pixels[0].transpose(1, 2, 0)) * 255).round().astype(np.uint8))
    mx.eval(out)
    return out


def compare(ours: dict[str, mx.array], theirs: dict[str, mx.array]) -> None:
    for key in sorted(theirs, key=lambda k: (k.split("_")[0], int(k.split("_")[-1]) if k[-1].isdigit() else -1)):
        if key not in ours:
            continue
        def numbers(x: mx.array) -> np.ndarray:
            return np.array(x.astype(mx.float32) if x.dtype == mx.bfloat16 else x).astype(np.float64)

        a, b = numbers(ours[key]), numbers(theirs[key])
        if a.shape != b.shape:
            print(f"{key:16} shapes {a.shape} {b.shape}")
            continue
        if key == "input_ids":
            print(f"{key:16} {'same' if np.array_equal(a, b) else 'DIFFERENT'}")
            continue
        difference = np.abs(a - b)
        line = f"{key:16} largest {difference.max():.4g}  mean {difference.mean():.4g}  (values to {np.abs(b).max():.3g})"
        if key == "image":
            mse = (difference**2).mean()
            line += f"  PSNR {10 * np.log10(255 * 255 / mse) if mse else float('inf'):.1f} dB"
        print(line)


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--model", type=Path, required=True)
    parser.add_argument("--out", type=Path, required=True)
    parser.add_argument("--compare", type=Path, default=None)
    args = parser.parse_args()
    args.out.mkdir(parents=True, exist_ok=True)

    transformer, vae, text_encoder = load(args.model)
    for name, float32 in (("reference", False), ("float32", True)):
        stages = run(args.model, transformer, vae, text_encoder, float32)
        mx.save_safetensors(str(args.out / f"{name}.safetensors"), stages)
        Image.fromarray(np.array(stages["image"])).save(args.out / f"{name}.png")
    reference = mx.load(str(args.out / "reference.safetensors"))
    print("float32 against reference (the yardstick):")
    compare(mx.load(str(args.out / "float32.safetensors")), reference)
    if args.compare is not None:
        print("port against reference:")
        compare(mx.load(str(args.compare)), reference)
        print("port against float32:")
        compare(mx.load(str(args.compare)), mx.load(str(args.out / "float32.safetensors")))


if __name__ == "__main__":
    main()
