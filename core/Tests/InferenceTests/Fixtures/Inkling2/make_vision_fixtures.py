"""Makes the Inkling 2 vision fixtures: small random models with a vision tower, three small
images, and what the reference makes of them at every step of the image path.

The reference is oMLX's `inkling2` (github.com/jundot/omlx, Apache-2.0), as for
`make_fixtures.py`, whose language-model weights and helpers this script reuses. It needs an
environment with oMLX installed (the fixtures here were made with commit ade9f20, MLX 0.32.4,
mlx-vlm 0.7.11, transformers 5.22.2, Pillow 13.0.0, numpy 2.3.5, on the GPU):

    python -I make_vision_fixtures.py              # the images, both models, the answers
    python -I make_vision_fixtures.py --out DIR    # somewhere other than beside this script

It writes:

  images/        a.png, b.png, c.png: the three images the models are shown, and
                 expected.safetensors: their pixels, what the reference's image processor
                 makes of them, and what the reference's server makes of images larger than
                 its limit (`Inkling2ImageTests`).
  vision-f32/    A model folder (config.json, processor_config.json, model.safetensors,
  vision-quant/  model.safetensors.index.json) and expected.safetensors, which
                 `Inkling2VisionReferenceTests` reads. The language model is the one of
                 `make_fixtures.py` with 16 experts; the tower has three layers, 32 wide, two
                 heads, patches of 4 pixels merged two by two, and a position table of 6 by 6.
                 In `vision-f32` everything is float32; in `vision-quant` the language model
                 is in the released conversions' formats and the tower in bfloat16, as
                 released.

The prompt is 50 tokens: 7 of text, image A (6 tokens), 9 of text, image B (6 tokens, with
transparency), 6 of text; then 8 of text fed one at a time, and a later turn of 8: image C (2
tokens) and 6 of text. The tokens come from the reference's own processor
(`Inkling2Processor`), which expands one placeholder per image.

Each model is loaded for its answers in a fresh process, through the reference's own loader,
so the answers are computed from exactly the bytes in model.safetensors.
"""

from __future__ import annotations

import argparse
import json
import subprocess
import sys
from pathlib import Path

sys.dont_write_bytecode = True  # no __pycache__ beside the fixtures
sys.path.insert(0, str(Path(__file__).resolve().parent))

import make_fixtures as base  # noqa: E402  (the language model's weights and helpers)
import mlx.core as mx  # noqa: E402
import numpy as np  # noqa: E402
from mlx.utils import tree_flatten  # noqa: E402
from PIL import Image  # noqa: E402

# The fixture folder and the language-model variant of make_fixtures.py it is built like.
VARIANTS = {"vision-f32": "f32", "vision-quant": "quant"}

EXPERTS = 16
IMAGE_TOKEN = "<|img|>"
IMAGE_TOKEN_ID = 118
END_TOKEN_ID = 119

VISION = dict(
    model_type="inkling2_vision",
    text_hidden_size=64,
    temporal_patch_size=2,
    native_patch_size=4,
    adapter_merge_size=2,
    projection_hidden_dim=96,
    projector_bias=False,
    hidden_size=32,
    num_hidden_layers=3,
    num_attention_heads=2,
    mlp_ratio=4.0,
    # Smaller than one image's patch grid along one side and larger along the other, so the
    # position table is resampled both ways.
    posemb_grid_size=6,
    layer_norm_eps=1e-5,
)

# One block of 8 by 8 pixels per image token: a patch of 4, merged two by two.
PROCESSOR = {
    "image_processor": {
        "do_convert_rgb": True,
        "do_normalize": True,
        "do_rescale": True,
        "image_mean": [0.5, 0.5, 0.5],
        "image_processor_type": "Inkling2ImageProcessor",
        "image_std": [0.5, 0.5, 0.5],
        "rescale_factor": 0.00392156862745098,
        "size": {"height": 8, "width": 8},
    },
    "image_token": IMAGE_TOKEN,
    "processor_class": "Inkling2Processor",
}

# Width and height in pixels. A needs padding on both sides (3 by 2 blocks), B is exact (2 by
# 3 blocks) and has transparency, C is one block wide and two high.
IMAGE_SIZES = {"a": (19, 13), "b": (16, 24), "c": (5, 12)}

# The prompt, in tokens. "T" is that many text tokens.
SEGMENTS = [("T", 7), ("a", 0), ("T", 9), ("b", 0), ("T", 6), ("T", 8), ("c", 0), ("T", 6)]
PROMPT = 34  # ends after the text that follows image B
STEPS = 8
LATER = 8  # image C and the text after it
CHUNKS = [10, 14, 10]  # the first two calls end inside image A and inside image B

# Standard deviations of the tower's random weights, by the end of a tensor's name. The
# values make every part matter to the features (see the diagnostics below).
VISION_SIGMA = {
    "class_embedding": 1.0,
    "cls_position_embedding": 0.5,
    "position_embedding": 0.7,
    "gamma": 0.2,  # around 0.6
    "bias": 0.1,
}

# Images larger than the server's limit: (width, height, limit). The limit is the server's
# setting `max_image_side_length`, 2048 by default; here it is small so the images are.
# Between them they take every path of the reduction: width or height the longer side, the
# box reduction that comes first when an image is more than four times the limit, the
# vertical pass first when the height shrinks far more than the width, and an image one
# pixel wide or high, which only one pass changes.
LARGE = [
    (100, 64, 40), (23, 90, 24), (100, 70, 16), (61, 37, 8), (33, 200, 20), (41, 40, 40), (130, 3, 32),
    (1, 100, 20), (100, 1, 20),
]

# Sizes at the server's own limit: what an image of each size becomes.
SIZES = [
    (2048, 2048), (2049, 2048), (2048, 2049), (4032, 3024), (3024, 4032), (5000, 37), (37, 5000), (2049, 1),
    (8192, 4096), (9000, 6000), (3000, 2999), (2500, 2500), (6000, 4000), (1179, 2556), (12000, 9000),
]


# MARK: - The images


def images(rng: np.random.Generator) -> dict[str, np.ndarray]:
    out: dict[str, np.ndarray] = {}
    for name, (width, height) in IMAGE_SIZES.items():
        # Smooth shapes with noise on top: neither flat nor white noise.
        ys, xs = np.mgrid[0:height, 0:width]
        planes = [
            127.5 + 100 * np.sin(xs / (2.0 + c) + ys / (3.0 - c * 0.5) + c) + rng.normal(0, 25, (height, width))
            for c in range(3)
        ]
        rgb = np.clip(np.stack(planes, axis=-1), 0, 255).astype(np.uint8)
        if name == "b":
            # Every kind of alpha: none, full, and all values between, in runs and at random.
            alpha = rng.integers(0, 256, (height, width)).astype(np.uint8)
            alpha[:6] = 255
            alpha[6:10, :8] = 0
            out[name] = np.concatenate([rgb, alpha[..., None]], axis=-1)
        else:
            out[name] = rgb
    return out


def as_pil(pixels: np.ndarray) -> Image.Image:
    return Image.fromarray(pixels, "RGBA" if pixels.shape[-1] == 4 else "RGB")


def build_images(out: Path) -> None:
    from omlx.patches.inkling2.processing import Inkling2ImageProcessor
    from omlx.utils import image as server

    rng = np.random.default_rng(20261121)
    directory = out / "images"
    directory.mkdir(parents=True, exist_ok=True)
    expected: dict[str, mx.array] = {}
    for name, pixels in images(rng).items():
        as_pil(pixels).save(directory / f"{name}.png")
        expected[f"image_{name}"] = mx.array(pixels)
        # What the reference's processor reads an image as: colours over a checkerboard
        # where it is transparent.
        expected[f"flattened_{name}"] = mx.array(Inkling2ImageProcessor._rgb(as_pil(pixels)).astype(np.uint8))

    # The server's reduction of an image larger than its limit, with the limit set low.
    original = server.get_max_image_side_length
    for index, (width, height, limit) in enumerate(LARGE):
        pixels = rng.integers(0, 256, (height // 3 + 1, width // 3 + 1, 3), dtype=np.uint8)
        pixels = np.repeat(np.repeat(pixels, 3, axis=0), 3, axis=1)[:height, :width]
        pixels = np.clip(pixels.astype(np.int32) + rng.integers(-20, 21, pixels.shape), 0, 255).astype(np.uint8)
        server.get_max_image_side_length = lambda limit=limit: limit
        reduced = np.asarray(server._decode_downscaled(Image.fromarray(pixels, "RGB")))
        expected[f"large_{index}"] = mx.array(pixels)
        expected[f"reduced_{index}"] = mx.array(reduced)
        print("large", (width, height), "limit", limit, "->", (reduced.shape[1], reduced.shape[0]))
    expected["large_limits"] = mx.array([limit for _, _, limit in LARGE], dtype=mx.int32)
    server.get_max_image_side_length = original

    # Sizes alone, at the server's own limit.
    assert server.get_max_image_side_length() == 2048
    sizes = []
    for width, height in SIZES:
        reduced = server._decode_downscaled(Image.new("L", (width, height)))
        sizes.append([width, height, reduced.width, reduced.height])
    expected["sizes"] = mx.array(sizes, dtype=mx.int32)

    mx.eval(expected)
    mx.save_safetensors(str(directory / "expected.safetensors"), expected)
    print("images built:", sorted(p.name for p in directory.iterdir()))


def load_images(out: Path) -> dict[str, Image.Image]:
    """The images as the reference is given them: decoded from the files."""
    loaded = {}
    for name in IMAGE_SIZES:
        image = Image.open(out / "images" / f"{name}.png")
        image.load()
        loaded[name] = image
    return loaded


# MARK: - The models


def config(variant: str) -> dict:
    cfg = base.config(VARIANTS[variant])
    cfg["text_config"] = dict(cfg["text_config"], n_routed_experts=EXPERTS)
    cfg["vision_config"] = VISION
    cfg["image_token_id"] = IMAGE_TOKEN_ID
    return cfg


def model_class():
    base.register()
    from omlx.patches.inkling2 import model as inkling2
    from omlx.patches.inkling2 import vlm

    return vlm.Model, inkling2.ModelArgs


def vision_weight(key: str, shape, rng: np.random.Generator) -> np.ndarray:
    last = key.rsplit(".", 1)[-1]
    noise = rng.standard_normal(shape)
    if last in ("class_embedding", "cls_position_embedding", "position_embedding"):
        return VISION_SIGMA[last] * noise
    if last == "gamma":
        return 0.6 + VISION_SIGMA["gamma"] * noise
    if last == "bias":
        return VISION_SIGMA["bias"] * noise
    assert last == "weight", key
    if len(shape) == 1:  # a layer norm
        return 1.0 + 0.1 * noise
    gain = 2.0 if key.endswith("patch_embedding.weight") else 1.2
    return gain / shape[-1] ** 0.5 * noise


def build(variant: str, out: Path) -> None:
    Model, ModelArgs = model_class()
    text_variant = VARIANTS[variant]
    cfg = config(variant)
    model = Model(ModelArgs.from_dict(cfg))
    rng = np.random.default_rng(20261121)
    dense_dtype = mx.float32 if text_variant == "f32" else mx.bfloat16
    weights: dict[str, mx.array] = {}
    params = dict(tree_flatten(model.parameters()))
    expert_bases = sorted({k.rsplit(".", 1)[0] for k in params if ".mlp.experts." in k})

    # The language model, exactly as make_fixtures.py makes it.
    for key, value in params.items():
        if ".mlp.experts." in key or key.startswith("vision_tower."):
            continue
        mean, std = base.sigma(key, value.shape, text_variant)
        array = mx.array((mean + std * rng.standard_normal(value.shape)).astype(np.float32))
        array = array if key.endswith(base.FP32_KEYS) else array.astype(dense_dtype)
        name = key.rsplit(".", 1)[0]
        if text_variant == "quant" and name in cfg["quantization"]:
            spec = cfg["quantization"][name]
            wq, scales, biases = mx.quantize(array, group_size=spec["group_size"], bits=spec["bits"])
            weights[f"{name}.weight"] = wq
            weights[f"{name}.scales"] = scales
            weights[f"{name}.biases"] = biases
        else:
            weights[key] = array

    default = {k: cfg["quantization"][k] for k in ("group_size", "bits", "mode")}
    for name in expert_bases:
        shape = params[f"{name}.weight"].shape  # [experts, outputs, packed inputs]
        spec = cfg["quantization"].get(name, default)
        experts, out_dims = shape[0], shape[1]
        in_dims = shape[2] * 32 // spec["bits"]
        std = base.knob("experts", text_variant) / in_dims**0.5 * (2.0 if name.endswith("w13") else 1.0)
        gains = 0.5 + rng.random((experts, 1, 1)).astype(np.float32)
        dense = mx.array((std * gains * rng.standard_normal((experts, out_dims, in_dims))).astype(np.float32))
        if spec["mode"] == "nvfp4":
            codes, scales, largest = [], [], []
            for e in range(experts):
                amax = mx.abs(dense[e]).max()
                wq, sc = mx.quantize(dense[e], group_size=16, bits=4, mode="nvfp4", global_scale=amax)
                codes.append(wq)
                scales.append(sc)
                largest.append(amax)
            weights[f"{name}.weight"] = mx.stack(codes)
            weights[f"{name}.scales"] = mx.stack(scales)
            weights[f"{name}.global_scale"] = mx.stack(largest).astype(mx.float32)
        elif spec["mode"] == "mxfp8":
            wq, scales = mx.quantize(dense, group_size=32, bits=8, mode="mxfp8")
            weights[f"{name}.weight"] = wq
            weights[f"{name}.scales"] = scales
        else:
            wq, scales, biases = mx.quantize(
                dense.astype(dense_dtype), group_size=spec["group_size"], bits=spec["bits"]
            )
            weights[f"{name}.weight"] = wq
            weights[f"{name}.scales"] = scales
            weights[f"{name}.biases"] = biases

    # The tower. The released conversions keep it in bfloat16.
    for key, value in params.items():
        if key.startswith("vision_tower."):
            array = mx.array(vision_weight(key, value.shape, rng).astype(np.float32))
            weights[key] = array.astype(dense_dtype)

    mx.eval(weights)
    directory = out / variant
    directory.mkdir(parents=True, exist_ok=True)
    mx.save_safetensors(str(directory / "model.safetensors"), weights, metadata={"format": "mlx"})
    (directory / "config.json").write_text(json.dumps(cfg, indent=2) + "\n")
    (directory / "processor_config.json").write_text(json.dumps(PROCESSOR, indent=2) + "\n")
    index = {"metadata": {"format": "mlx"}, "weight_map": {k: "model.safetensors" for k in sorted(weights)}}
    (directory / "model.safetensors.index.json").write_text(json.dumps(index, indent=2) + "\n")
    print(variant, "built:", len(weights), "tensors,", (directory / "model.safetensors").stat().st_size, "bytes")


def load(variant: str, out: Path):
    from mlx_lm.utils import load_model

    Model, ModelArgs = model_class()
    # As the reference's own `vlm.load` does, without the tokenizer it also loads.
    model, _ = load_model(out / variant, get_model_classes=lambda config: (Model, ModelArgs))
    assert type(model).__module__ == "omlx.patches.inkling2.vlm", type(model)
    assert model.args.image_token_id == IMAGE_TOKEN_ID
    model.eval()
    return model


# MARK: - The prompt


def processor(variant: str, out: Path):
    """The reference's processor, with a tokenizer of one token per word."""
    from omlx.patches.inkling2.processing import Inkling2ImageProcessor, Inkling2Processor
    from tokenizers import Tokenizer, models, pre_tokenizers
    from transformers import PreTrainedTokenizerFast

    vocabulary = {f"t{i}": i for i in range(IMAGE_TOKEN_ID)}
    vocabulary[IMAGE_TOKEN] = IMAGE_TOKEN_ID
    vocabulary["<|end|>"] = END_TOKEN_ID
    tokenizer = Tokenizer(models.WordLevel(vocabulary, unk_token="<|end|>"))
    tokenizer.pre_tokenizer = pre_tokenizers.WhitespaceSplit()
    tokenizer.add_special_tokens([IMAGE_TOKEN, "<|end|>"])
    fast = PreTrainedTokenizerFast(tokenizer_object=tokenizer, pad_token="<|end|>", eos_token="<|end|>")
    settings = json.loads((out / variant / "processor_config.json").read_text())
    return Inkling2Processor(
        fast, Inkling2ImageProcessor(**settings["image_processor"]), image_token=settings["image_token"]
    )


def prompt(rng: np.random.Generator) -> tuple[list[int], list[str]]:
    """The prompt before its placeholders are expanded, and the images in order."""
    ids: list[int] = []
    names: list[str] = []
    for kind, count in SEGMENTS:
        if kind == "T":
            ids += [int(t) for t in rng.integers(0, IMAGE_TOKEN_ID, count)]
        else:
            ids.append(IMAGE_TOKEN_ID)
            names.append(kind)
    return ids, names


def words(ids: list[int]) -> str:
    return " ".join(IMAGE_TOKEN if i == IMAGE_TOKEN_ID else f"t{i}" for i in ids)


# MARK: - The reference's answers


def feed(model, ids: list[int], embeddings: mx.array, lengths: list[int]) -> mx.array:
    """The model's output for every token, fed in calls of the given lengths and then one
    token at a time, continuing one cache throughout. Image tokens are given as their
    features."""
    cache = model.make_cache()
    outputs = []
    position = 0
    for length in lengths + [1] * (len(ids) - sum(lengths)):
        chunk = mx.array(ids[position : position + length])[None]
        logits = model(chunk, cache=cache, input_embeddings=embeddings[:, position : position + length])
        mx.eval(logits, [c.state for c in cache])
        outputs.append(logits[0])
        position += length
    return mx.concatenate(outputs, axis=0).astype(mx.float32)


def feed_as_turns(model, ids: list[int], pixels: mx.array, grids: np.ndarray, blocks: list[int]) -> mx.array:
    """As a conversation is fed: the prompt with its two images in one call, the tokens
    after it one at a time, and then a later turn with a third image, onto the same cache.
    Each call is given the pixels of its own images, and the reference embeds them."""
    cache = model.make_cache()
    first = blocks[0] + blocks[1]
    outputs = []

    def call(start: int, end: int, **images) -> None:
        logits = model(mx.array(ids[start:end])[None], cache=cache, **images)
        mx.eval(logits, [c.state for c in cache])
        outputs.append(logits[0])

    call(0, PROMPT, pixel_values=pixels[:first], image_grid_thw=grids[:2])
    for position in range(PROMPT, PROMPT + STEPS):
        call(position, position + 1)
    call(PROMPT + STEPS, len(ids), pixel_values=pixels[first:], image_grid_thw=grids[2:])
    return mx.concatenate(outputs, axis=0).astype(mx.float32)


def features_with(variant: str, out: Path, pixels: mx.array, grids: np.ndarray, change) -> mx.array:
    """The tower's features from a freshly loaded model with one part changed."""
    from omlx.patches.inkling2 import vision

    saved = {name: getattr(vision, name) for name in ("_rotate_pairs", "_grid_coords", "_axial_rope")}
    try:
        model = load(variant, out)
        change(model.vision_tower, vision)
        features = model.encode_image(pixels, grids).astype(mx.float32)
        mx.eval(features)
        return features
    finally:
        for name, value in saved.items():
            setattr(vision, name, value)


def no_rotation(tower, vision) -> None:
    vision._rotate_pairs = lambda x, cos, sin: x


def swapped_rotation_axes(tower, vision) -> None:
    """Rows where columns belong, and columns where rows do."""
    original = vision._axial_rope

    def swapped(rows, cols, args):
        cos, sin = original(rows, cols, args)
        half = cos.shape[-1] // 2
        return (
            mx.concatenate([cos[:, half:], cos[:, :half]], axis=-1),
            mx.concatenate([sin[:, half:], sin[:, :half]], axis=-1),
        )

    vision._axial_rope = swapped


def raster_order(tower, vision) -> None:
    """Positions as if the patches came row by row, not block by block."""
    vision._grid_coords = lambda rows, cols, merge: (np.arange(rows * cols) // cols, np.arange(rows * cols) % cols)


def no_position_table(tower, vision) -> None:
    table = tower.backbone.embeddings.position_embedding
    tower.backbone.embeddings.position_embedding = mx.zeros_like(table)


def no_class_token(tower, vision) -> None:
    embeddings = tower.backbone.embeddings
    embeddings.class_embedding = mx.zeros_like(embeddings.class_embedding)
    embeddings.cls_position_embedding = mx.zeros_like(embeddings.cls_position_embedding)


def no_layer_scale(tower, vision) -> None:
    for layer in tower.backbone.layers:
        layer.ls_1.gamma = mx.ones_like(layer.ls_1.gamma)
        layer.ls_2.gamma = mx.ones_like(layer.ls_2.gamma)


# The tower with one part changed. The port must NOT match these: they show that the fixture
# exercises the part, and by how much.
FEATURE_DIAGNOSTICS = (
    no_rotation, swapped_rotation_axes, raster_order, no_position_table, no_class_token, no_layer_scale,
)


def run(variant: str, out: Path) -> None:
    rng = np.random.default_rng(7)
    unexpanded, names = prompt(rng)
    pictures = load_images(out)
    reference = processor(variant, out)

    # The reference's own processor: pixels cut into blocks, and one placeholder per block.
    processed = reference(text=words(unexpanded), images=[pictures[name] for name in names])
    ids = [int(t) for t in processed["input_ids"][0]]
    grids = np.asarray(processed["image_grid_thw"])
    blocks = [int(rows * cols) for _, rows, cols in grids.tolist()]
    pixels = mx.array(processed["pixel_values"])
    assert len(ids) == PROMPT + STEPS + LATER == 50, len(ids)
    assert blocks == [6, 6, 2] and ids.count(IMAGE_TOKEN_ID) == sum(blocks)
    assert ids[7:13] == [IMAGE_TOKEN_ID] * 6 and ids[22:28] == [IMAGE_TOKEN_ID] * 6 and ids[42:44] == [IMAGE_TOKEN_ID] * 2

    model = load(variant, out)
    features = model.encode_image(pixels, grids)
    embeddings = model.embed_inputs(mx.array(ids)[None], pixels, grids)
    mx.eval(features, embeddings)
    assert features.shape == (sum(blocks), base.TEXT["hidden_size"])

    expected = {
        "prompt_ids": mx.array(unexpanded, dtype=mx.int32),
        "input_ids": mx.array(ids, dtype=mx.int32),
        "pixel_values": pixels,
        "image_grid_thw": mx.array(grids.astype(np.int32)),
        "image_features": features.astype(mx.float32),
        "input_embeddings": embeddings[0].astype(mx.float32),
        "logits_turns": feed_as_turns(model, ids, pixels, grids, blocks),
        "logits_single": feed(model, ids, embeddings, [PROMPT]),
        "logits_chunked": feed(model, ids, embeddings, CHUNKS),
        "logits_stepwise": feed(model, ids, embeddings, []),
    }

    # The language model without the images, and with their features normalized as token
    # embeddings are.
    plain = model.embed_inputs(mx.array(ids)[None])
    expected["logits_no_images_diagnostic"] = feed(model, ids, plain, [PROMPT])
    is_image = (mx.array(ids) == IMAGE_TOKEN_ID)[None, :, None]
    normalized = mx.where(is_image, model.model.embed_norm(embeddings), embeddings)
    expected["logits_normalized_features_diagnostic"] = feed(model, ids, normalized, [PROMPT])
    for change in FEATURE_DIAGNOSTICS:
        expected[f"features_{change.__name__}_diagnostic"] = features_with(variant, out, pixels, grids, change)

    mx.eval(expected)
    mx.save_safetensors(str(out / variant / "expected.safetensors"), expected)

    real = base.TEXT["unpadded_vocab_size"]
    single = expected["logits_single"]
    assert bool(mx.all(mx.isinf(single[:, real:])).item())
    kept = expected["image_features"]
    print(variant, "answers span", round(single[:, :real].min().item(), 2), "to", round(single[:, :real].max().item(), 2))
    print("  features span", round(kept.min().item(), 2), "to", round(kept.max().item(), 2),
          "rms", round(mx.sqrt(mx.mean(kept * kept)).item(), 3))
    for name, value in expected.items():
        if name.startswith("logits_") and name != "logits_single":
            print(f"  largest difference from logits_single: {name} {mx.abs(single[:, :real] - value[:, :real]).max().item():.3g}")
        if name.startswith("features_"):
            print(f"  largest difference from image_features: {name} {mx.abs(kept - value).max().item():.3g}")


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--out", type=Path, default=Path(__file__).resolve().parent)
    parser.add_argument("--images", action="store_true", help="only make the images")
    parser.add_argument("--build", choices=VARIANTS, help="only build this model's weights")
    parser.add_argument("--run", choices=VARIANTS, help="only compute this model's expected answers")
    args = parser.parse_args()
    if args.images:
        build_images(args.out)
    elif args.build:
        build(args.build, args.out)
    elif args.run:
        run(args.run, args.out)
    else:
        stages = [["--images"]] + [[stage, variant] for stage in ("--build", "--run") for variant in VARIANTS]
        for stage in stages:
            subprocess.run([sys.executable, "-I", __file__, "--out", str(args.out), *stage], check=True)


if __name__ == "__main__":
    main()
