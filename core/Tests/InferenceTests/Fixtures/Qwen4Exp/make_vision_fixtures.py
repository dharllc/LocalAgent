"""Makes the Qwen4-Exp vision fixtures: small random models with a vision tower, a few small
images, and what the reference makes of them at every step of the image path.

The reference is oMLX's `qwen4_exp` (github.com/jundot/omlx, Apache-2.0), which runs the
model's images through mlx-vlm's Qwen3-VL image processor and vision tower. This script needs
an environment with oMLX on the path (the fixtures here were made with oMLX at commit ade9f20,
MLX 0.32.4, mlx-vlm 0.7.11 at 138d761, transformers 5.22.2, Pillow 13.0.0, numpy 2.3.5, on the
GPU):

    python -I make_vision_fixtures.py              # the images, both models, the answers
    python -I make_vision_fixtures.py --out DIR    # somewhere other than beside this script

It writes:

  images/        The images (PNG) and expected.safetensors: for each image the pixels
                 Pillow's bicubic resize makes at the size the reference's processor gives
                 it; for four of them the pixels as Pillow reads them; and for the two the
                 models are shown the processor's whole output. Also a table of sizes under the released
                 model's limits. `Qwen4ExpImageTests` reads it.
  vision-f32/    A model folder and expected.safetensors, which `Qwen4ExpVisionReferenceTests`
  vision-quant/  reads. The language model is that of `dense-f32` and `quant`: its weight
                 file is copied byte for byte. The tower is new, in `model-vision.safetensors`:
                 two layers, patches of 16 pixels merged two by two, a position table of 4 by
                 4. In `vision-f32` it is float32, 72 wide with two heads. In `vision-quant` it
                 is bfloat16 and not quantized, as released, and 144 wide with two heads, so
                 that a head is 72 wide as in the released model: MLX picks its attention
                 kernel by that width.

The prompt is 40 tokens: 3 of text, image A (6 tokens), 5 of text, image B (12 tokens, resized
by the processor), 10 of text, with end-of-document tokens among them; then 6 of text fed one
at a time. Attention goes sparse after 12 tokens, so blocks of image tokens are selected among.

Each model is loaded for its answers in a fresh process, through the reference's own loader,
so the answers are computed from exactly the bytes in the folder.
"""

from __future__ import annotations

import argparse
import json
import shutil
import subprocess
import sys
from pathlib import Path

sys.dont_write_bytecode = True

import mlx.core as mx  # noqa: E402
import numpy as np  # noqa: E402
from PIL import Image  # noqa: E402

HERE = Path(__file__).resolve().parent

# The fixture folder, the text fixture whose language model it has, and its tower.
VARIANTS = {
    "vision-f32": dict(text="dense-f32", dtype="float32", hidden_size=72, num_heads=2, intermediate_size=96),
    "vision-quant": dict(text="quant", dtype="bfloat16", hidden_size=144, num_heads=2, intermediate_size=160),
}

VISION_START, VISION_END, IMAGE_TOKEN = 94, 95, 96
EOS = 3

# The image processor's settings. The limits are small so that small images cross them.
PROCESSOR = {
    "size": {"longest_edge": 16384, "shortest_edge": 1024},
    "patch_size": 16,
    "temporal_patch_size": 2,
    "merge_size": 2,
    "image_mean": [0.5, 0.5, 0.5],
    "image_std": [0.5, 0.5, 0.5],
    "processor_class": "Qwen3VLProcessor",
    "image_processor_type": "Qwen2VLImageProcessorFast",
}

# The released model's limits (its preprocessor_config.json), for the table of sizes.
RELEASED_MIN_PIXELS, RELEASED_MAX_PIXELS = 65536, 16777216

# Name, width, height, mode. `a` and `b` are the ones the models are shown.
IMAGES = [
    ("a", 96, 64, "RGB"),  # already a size the tower takes: not resized
    ("b", 100, 130, "RGB"),  # a little smaller both ways: 96 by 128
    ("small", 20, 12, "RGB"),  # under the lower limit: scaled up to 64 by 32
    ("large", 200, 150, "RGB"),  # over the upper limit: 128 by 96
    ("tall", 34, 300, "RGB"),  # the height shrinks far more than the width: columns first
    ("half", 80, 48, "RGB"),  # 2.5 and 1.5 blocks: rounded to the even number of blocks
    ("alpha", 64, 64, "RGBA"),  # transparency is dropped, colours kept
    ("grey", 70, 40, "L"),  # one channel becomes three
]


# The images whose pixels, as Pillow reads them, are saved for the test of reading an image.
READ_BACK = ("a", "small", "alpha", "grey")


def make_image(name: str, width: int, height: int, mode: str) -> Image.Image:
    """A picture with gradients, sharp edges and some noise, the same every time."""
    rng = np.random.default_rng(sum(name.encode()) * 7919 + width * 31 + height)
    ys, xs = np.mgrid[0:height, 0:width]
    channels = [
        255 * xs / max(width - 1, 1),
        255 * ys / max(height - 1, 1),
        127 + 127 * np.sin(xs / 5.0) * np.cos(ys / 7.0),
    ]
    pixels = np.stack(channels, axis=-1) + rng.normal(0, 12, (height, width, 3))
    for _ in range(4):
        x0, y0 = int(rng.integers(0, width)), int(rng.integers(0, height))
        x1, y1 = x0 + int(rng.integers(2, max(3, width // 3))), y0 + int(rng.integers(2, max(3, height // 3)))
        pixels[y0:y1, x0:x1] = rng.integers(0, 256, 3)
    pixels = np.clip(pixels, 0, 255).astype(np.uint8)
    if mode == "L":
        return Image.fromarray(pixels[..., 0], "L")
    if mode == "RGBA":
        alpha = np.clip(255 * (xs + ys) / (width + height - 2), 0, 255).astype(np.uint8)
        alpha[: height // 4] = 0  # fully transparent pixels keep their colours
        return Image.fromarray(np.dstack([pixels, alpha]), "RGBA")
    return Image.fromarray(pixels, "RGB")


def image_processor(folder: Path):
    """The reference's image processor, set up from a folder the way its processor does."""
    from mlx_vlm.models.qwen3_vl.processing_qwen3_vl import Qwen3VLImageProcessor, _qwen_vl_image_kwargs

    return Qwen3VLImageProcessor(**_qwen_vl_image_kwargs(str(folder), default_patch_size=16))


def load_rgb(path: Path) -> Image.Image:
    """An image as the reference's server hands it to the processor."""
    return Image.open(path).convert("RGB")


def make_images(out: Path, settings_folder: Path) -> None:
    from mlx_vlm.models.qwen3_vl.processing_qwen3_vl import _resize_video_frames, _smart_resize_image

    folder = out / "images"
    folder.mkdir(parents=True, exist_ok=True)
    processor = image_processor(settings_folder)
    expected: dict[str, mx.array] = {}
    for name, width, height, mode in IMAGES:
        make_image(name, width, height, mode).save(folder / f"{name}.png")
        image = load_rgb(folder / f"{name}.png")
        pixels = np.array(image)
        chw = np.transpose(pixels, (2, 0, 1))
        size = processor._resolved_size(height, width)
        resized = np.transpose(_resize_video_frames(chw[None], *size)[0], (1, 2, 0))
        if name in READ_BACK:
            expected[f"{name}.rgb"] = mx.array(pixels)
        expected[f"{name}.resized"] = mx.array(np.ascontiguousarray(resized))
        if name in ("a", "b"):
            output = processor(images=[image])
            expected[f"{name}.pixel_values"] = mx.array(output["pixel_values"])
            expected[f"{name}.grid_thw"] = mx.array(output["image_grid_thw"][0].astype(np.int32))
            assert output["image_grid_thw"][0].tolist() == [1, size[0] // 16, size[1] // 16]

    # Sizes under the released model's limits: height, width, and what they are resized to.
    rng = np.random.default_rng(20261121)
    cases = [(h, w) for h in (16, 48, 80, 112, 256, 272, 1024, 2048) for w in (16, 48, 80, 255, 257, 2048)]
    cases += [(int(h), int(w)) for h, w in rng.integers(1, 2049, (60, 2))]
    cases += [(4096, 4096), (4000, 6000), (5000, 5000), (3, 500), (2048, 11)]
    table = []
    for h, w in cases:
        if max(h, w) / min(h, w) > 200:
            continue
        table.append([h, w, *_smart_resize_image(h, w, 32, RELEASED_MIN_PIXELS, RELEASED_MAX_PIXELS)])
    expected["released_sizes"] = mx.array(np.array(table, dtype=np.int32))
    mx.save_safetensors(str(folder / "expected.safetensors"), expected)
    print(f"built images: {len(IMAGES)} images, {len(table)} sizes")


def vision_config(variant: dict) -> dict:
    return {
        "model_type": "qwen4_exp",
        "deepstack_visual_indexes": [],
        "depth": 2,
        "hidden_act": "gelu_pytorch_tanh",
        "hidden_size": variant["hidden_size"],
        "in_channels": 3,
        "intermediate_size": variant["intermediate_size"],
        "num_heads": variant["num_heads"],
        "num_position_embeddings": 16,
        "out_hidden_size": 64,
        "patch_size": 16,
        "spatial_merge_size": 2,
        "temporal_patch_size": 2,
    }


def tower_weights(config: dict, dtype: str, seed: int) -> dict[str, mx.array]:
    """Random weights for the tower, under the checkpoint's names and in MLX's layouts."""
    rng = np.random.default_rng(seed)
    hidden, inner, out = config["hidden_size"], config["intermediate_size"], config["out_hidden_size"]
    merged = hidden * config["spatial_merge_size"] ** 2
    patch, frames = config["patch_size"], config["temporal_patch_size"]
    weights: dict[str, np.ndarray] = {}

    def linear(name: str, outputs: int, inputs: int) -> None:
        weights[f"{name}.weight"] = rng.normal(0, 1.2 / np.sqrt(inputs), (outputs, inputs))
        weights[f"{name}.bias"] = rng.normal(0, 0.1, (outputs,))

    def norm(name: str, size: int) -> None:
        weights[f"{name}.weight"] = 1 + rng.normal(0, 0.1, (size,))
        weights[f"{name}.bias"] = rng.normal(0, 0.1, (size,))

    fan_in = config["in_channels"] * frames * patch * patch
    weights["patch_embed.proj.weight"] = rng.normal(
        0, 2.0 / np.sqrt(fan_in), (hidden, frames, patch, patch, config["in_channels"])
    )
    weights["patch_embed.proj.bias"] = rng.normal(0, 0.1, (hidden,))
    weights["pos_embed.weight"] = rng.normal(0, 0.5, (config["num_position_embeddings"], hidden))
    for index in range(config["depth"]):
        block = f"blocks.{index}"
        norm(f"{block}.norm1", hidden)
        norm(f"{block}.norm2", hidden)
        linear(f"{block}.attn.qkv", hidden * 3, hidden)
        linear(f"{block}.attn.proj", hidden, hidden)
        linear(f"{block}.mlp.linear_fc1", inner, hidden)
        linear(f"{block}.mlp.linear_fc2", hidden, inner)
    norm("merger.norm", hidden)
    linear("merger.linear_fc1", merged, merged)
    linear("merger.linear_fc2", out, merged)
    target = mx.bfloat16 if dtype == "bfloat16" else mx.float32
    return {f"vision_tower.{k}": mx.array(v.astype(np.float32)).astype(target) for k, v in weights.items()}


def make_model(out: Path, name: str) -> None:
    variant = VARIANTS[name]
    source = HERE / variant["text"]
    folder = out / name
    folder.mkdir(parents=True, exist_ok=True)
    shutil.copyfile(source / "model.safetensors", folder / "model.safetensors")

    config = json.loads((source / "config.json").read_text())
    config["vision_config"] = vision_config(variant)
    (folder / "config.json").write_text(json.dumps(config, indent=4) + "\n")
    (folder / "preprocessor_config.json").write_text(json.dumps(PROCESSOR, indent=4) + "\n")

    tower = tower_weights(config["vision_config"], variant["dtype"], seed=4 if name == "vision-f32" else 5)
    mx.save_safetensors(str(folder / "model-vision.safetensors"), tower, metadata={"format": "mlx"})

    index = json.loads((source / "model.safetensors.index.json").read_text())
    index["weight_map"].update({key: "model-vision.safetensors" for key in sorted(tower)})
    index["metadata"]["total_size"] += sum(v.nbytes for v in tower.values())
    (folder / "model.safetensors.index.json").write_text(json.dumps(index, indent=4) + "\n")
    print(f"built {name}: tower of {sum(v.size for v in tower.values())} parameters")


def prompt_tokens(counts: list[int]) -> list[int]:
    """The 40 tokens of the prompt and the 6 fed after it."""
    a, b = counts
    tokens = [11, 12, 13, VISION_START] + [IMAGE_TOKEN] * a + [VISION_END]
    tokens += [21, EOS, 22, 23, EOS]
    tokens += [VISION_START] + [IMAGE_TOKEN] * b + [VISION_END]
    tokens += [EOS, 31, 32, 33, 34, 35, 7, 36, 37, 38]
    assert len(tokens) == 40, len(tokens)
    return tokens + [41, 42, EOS, 43, 44, 45]


def make_answers(out: Path, name: str) -> None:
    """Runs in a fresh process: loads the folder with the reference and saves its answers."""
    from omlx.patches.mlx_vlm_qwen4_exp_compat import (
        apply_mlx_vlm_qwen4_exp_compat_patch,
        configure_qwen4_exp_runtime,
    )

    assert apply_mlx_vlm_qwen4_exp_compat_patch()
    folder = out / name
    configure_qwen4_exp_runtime(folder)
    from mlx_vlm.utils import load_model

    stale = folder / "expected.safetensors"
    stale.unlink(missing_ok=True)
    model = load_model(folder)
    model.eval()
    language = model.language_model
    assert model.vision_tower is not None

    # The images, through the reference's processor, as its server prepares a request.
    processor = image_processor(folder)
    images = [load_rgb(out / "images" / f"{n}.png") for n in ("a", "b")]
    processed = processor(images=images)
    pixel_values = mx.array(processed["pixel_values"])
    grid = mx.array(processed["image_grid_thw"])
    merge = processor.merge_size**2
    counts = [int(np.prod(row)) // merge for row in processed["image_grid_thw"]]
    tokens = prompt_tokens(counts)
    prompt_length = 40
    ids = mx.array([tokens], dtype=mx.int32)
    prompt = ids[:, :prompt_length]

    # The tower's features, merged into the token embeddings, and the tokens' positions.
    features = model.get_input_embeddings(
        prompt, pixel_values, image_grid_thw=grid, mask=mx.ones_like(prompt)
    )
    tower_dtype = model.vision_tower.patch_embed.proj.weight.dtype
    vision_features, _ = model.vision_tower(pixel_values.astype(tower_dtype), grid)
    tower = model.vision_tower
    embedded = tower.patch_embed(pixel_values.astype(tower_dtype)) + tower.fast_pos_embed_interpolate(grid)
    token_embeddings = language.model.embed_tokens(prompt)
    mx.eval(features.inputs_embeds, features.position_ids, features.rope_deltas, vision_features, embedded)

    def run(prefill: list[int], embeddings=None, positions=None, deltas=None) -> mx.array:
        """The outputs for every token: the prompt in calls of the given lengths, as the
        server prefills it, and then one token at a time, as it decodes."""
        embeddings = features.inputs_embeds if embeddings is None else embeddings
        positions = features.position_ids if positions is None else positions
        deltas = features.rope_deltas if deltas is None else deltas
        language._position_ids = None
        language._rope_deltas = None
        cache = language.make_cache()
        outputs = []
        start = 0
        for length in prefill:
            output = language(
                prompt[:, start : start + length],
                inputs_embeds=embeddings[:, start : start + length],
                cache=cache,
                position_ids=positions,
            ).logits
            mx.eval(output, [c.state for c in cache])
            outputs.append(output[0])
            start += length
        assert start == prompt_length
        for index in range(prompt_length, len(tokens)):
            output = language(ids[:, index : index + 1], cache=cache, rope_deltas=deltas).logits
            mx.eval(output, [c.state for c in cache])
            outputs.append(output[0])
        return mx.concatenate(outputs, axis=0).astype(mx.float32)

    flat = mx.arange(prompt_length, dtype=mx.int32)[None]
    expected = {
        "input_ids": ids[0],
        "image_grid_thw": grid.astype(mx.int32),
        "vision_embedded": embedded.astype(mx.float32),
        "vision_features": vision_features.astype(mx.float32),
        "inputs_embeds": features.inputs_embeds[0].astype(mx.float32),
        "position_ids": features.position_ids[:, 0].astype(mx.int32),
        "rope_delta": features.rope_deltas.reshape(-1).astype(mx.int32),
        "logits_single": run([prompt_length]),
        # Cut where a conversation's turns would be: after image A's turn.
        "logits_chunked": run([16, 16, 8]),
        # Cut inside both images.
        "logits_chunked_inside_images": run([8, 14, 18]),
        "logits_stepwise": run([1] * prompt_length),
        # What the comparison is sensitive to: the same prompt with every token's position
        # its index, and with the image tokens' own embeddings in place of the features.
        "logits_flat_positions_diagnostic": run(
            [prompt_length], positions=flat, deltas=mx.zeros_like(features.rope_deltas)
        ),
        "logits_no_features_diagnostic": run([prompt_length], embeddings=token_embeddings),
    }

    # The table rows the n-gram layer looks up: image tokens are hashed like any others.
    for layer in language.model.layers:
        if "ple" not in layer:
            continue
        embedding = layer["ple"].ple_embedding
        history = mx.concatenate(
            [mx.full((1, embedding.context_len), embedding.eos_token_id, dtype=mx.int64), ids.astype(mx.int64)],
            axis=-1,
        )
        expected["ngram_indices"] = embedding._ngram_indices(history, len(tokens))[0].astype(mx.int64)

    mx.eval(expected)
    mx.save_safetensors(str(stale), expected)
    spans = {k: float(mx.abs(v).max()) for k, v in expected.items() if k.startswith("logits_single")}
    print(f"answers for {name}: {len(tokens)} tokens, image tokens {counts}, rope delta "
          f"{expected['rope_delta'].tolist()}, largest output {spans}")
    for key in ("chunked", "chunked_inside_images", "stepwise", "flat_positions_diagnostic", "no_features_diagnostic"):
        difference = mx.abs(expected[f"logits_{key}"] - expected["logits_single"]).max(axis=-1)
        print(f"  {key} against single: largest {float(difference.max()):.6f}, mean {float(difference.mean()):.6f}")


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--out", type=Path, default=HERE)
    parser.add_argument("--answers", help="internal: compute one model's answers")
    arguments = parser.parse_args()
    out = arguments.out.resolve()
    if arguments.answers:
        make_answers(out, arguments.answers)
        return
    for name in VARIANTS:
        make_model(out, name)
    make_images(out, out / "vision-f32")
    for name in VARIANTS:
        subprocess.run(
            [sys.executable, "-I", str(Path(__file__).resolve()), "--out", str(out), "--answers", name], check=True
        )


if __name__ == "__main__":
    main()
