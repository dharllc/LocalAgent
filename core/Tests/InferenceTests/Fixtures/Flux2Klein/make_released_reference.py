"""Runs the reference on the released FLUX.2 [klein] 4B, and sets the app's port beside it.

The small random model of `make_fixtures.py` cannot stand in for the released one: MLX runs
other kernels at a real model's sizes, and a model with a wrong term in it still makes a
plausible picture (docs/decisions.md, 0006). This script makes one image with the reference's
own pipeline (mflux, github.com/filipstrand/mflux, MIT: `Flux2Klein.generate_image`) from
the released weights, as they are published (bfloat16, not quantized), and keeps every stage
of it: the prompt's tokens and features, the noise, the velocity and the latents of every
step, the decoded image and its pixels.

It needs an environment with mflux installed and the 16 GB checkpoint on disk; it downloads
nothing (the numbers recorded here were made with mflux 0.24.0 at commit d39c963, MLX 0.32.2,
transformers 5.24.0, on an M3 Max, with `black-forest-labs/FLUX.2-klein-4B` at revision
e7b7dc2):

    HF_HUB_OFFLINE=1 python -I make_released_reference.py --model ~/.cache/huggingface/hub/models--black-forest-labs--FLUX.2-klein-4B/snapshots/<revision> --out DIR
    python -I make_released_reference.py --out DIR --compare PORT.safetensors [--against NAME]

**The reference, four ways.** The same image is made four times, and every stage of each
is written to DIR (outside the repository: 60 MB each), as NAME.safetensors and NAME.png:

  reference                  mflux as it runs on this Mac
  direct                     with its transformer called directly. On this Mac the pipeline
                             calls it through `mx.compile`, which fuses operations and so
                             rounds differently; on an M1 or M2 mflux itself calls it directly
  checkpoint-epsilon         with the epsilon of the checkpoint (below)
  direct-checkpoint-epsilon  both: the arithmetic the port is meant to have

**The epsilon.** mflux normalizes attention's queries and keys with an epsilon of 1e-5. The
checkpoint's config, Black Forest Labs' code and diffusers have 1e-6, which is what the port
uses (`Flux2KleinSettings.queryKeyNormEpsilon`). The comparison is made both ways.

**The yardstick.** The port cannot be closer to the reference than the reference is to
itself. `yardstick.json` (in DIR, and kept in `released/`) is how far `reference` is from:

  again                      itself, made a second time
  direct, checkpoint-epsilon, direct-checkpoint-epsilon   the three above
  float32                    itself with every activation in 32-bit floats (the weights stay
                             the bfloat16 numbers they are): what bfloat16 arithmetic costs

That last image is written to DIR too, as `float32`. It is the one the port can be held
closest to: in bfloat16 a rounding that falls the other way in one multiplication is spread
by the layers after it, and two builds of MLX do not round every multiplication alike; in
32-bit floats there is a hundred thousand times less of that, and what is left between the
port and the reference is the arithmetic.

**What is kept.** `released/expected.safetensors` beside this script holds the parts of the
stages small enough for the repository, which the opt-in `Flux2ModelTests` checks the port
against (`LOCALAGENT_FLUX2_TESTS=1`). For `reference`, for `direct-checkpoint-epsilon`
(under `direct.`) and for `float32` (under `float32.`):

  input_ids, attention_mask       the prompt's 512 tokens
  prompt_embeds_rows              the features of 8 of them (`rows`), all 7,680 numbers each
  noise, velocity_<n>, latents_<n>   every 61st number of each
  image_crop                      the middle 256 by 256 pixels of the picture
  sigmas, timesteps               the schedule

**The comparison.** The second form sets the port's stages beside one of the four, whole.
The Swift test writes the port's when `LOCALAGENT_FLUX2_OUTPUT` names DIR: `port.safetensors`
as the app runs it, and `port-reference-epsilon.safetensors` with mflux's epsilon. Each also
holds the port's transformer and decoder run alone on the inputs of the reference it is
closest to (`direct-checkpoint-epsilon` and `direct`), so that a difference is seen where
it starts and not after four steps have spread it.

**Starting from a picture.** `--edit` does the same for one image started from a picture,
through the reference's `Flux2KleinEdit.generate_image`: EDIT_PROMPT, seed 42, 1024 by 1024
in 4 steps, from `edit-picture.png`, a scene of 1024 by 1024 pixels (a megapixel, read as it
is) drawn with whole numbers by `edit_picture`, which `Flux2ModelTests` draws the same way,
so that no picture has to be kept. The four variants, the yardstick and `float32` are made
as above, as edit-NAME.safetensors and edit-NAME.png in DIR, and `yardstick_edit.json`.
`released/expected_edit.safetensors` keeps what is kept of an image, and of each variant the
pictures' tokens (`reference_tokens`, every 61st number), and every 61st number of the
picture as the encoder is given it (`picture`). The port writes `port-edit.safetensors`,
`port-edit-reference-epsilon.safetensors` and `port-edit-float32.safetensors`, and
`--edit --compare` sets one beside a variant.

    HF_HUB_OFFLINE=1 python -I make_released_reference.py --edit --model SNAPSHOT --out DIR
    python -I make_released_reference.py --edit --out DIR --compare PORT-EDIT.safetensors [--against NAME]
"""

from __future__ import annotations

import argparse
import json
import sys
import time
from pathlib import Path

import mlx.core as mx
import numpy as np

PROMPT = "A red fox sitting in fresh snow at sunrise, soft golden light, shallow depth of field"
SEED = 42
WIDTH = 1024
HEIGHT = 1024
STEPS = 4

MFLUX_EPSILON = 1e-5
CHECKPOINT_EPSILON = 1e-6

# name: (called through mx.compile, epsilon)
VARIANTS = {
    "reference": (True, MFLUX_EPSILON),
    "direct": (False, MFLUX_EPSILON),
    "checkpoint-epsilon": (True, CHECKPOINT_EPSILON),
    "direct-checkpoint-epsilon": (False, CHECKPOINT_EPSILON),
}

# The tokens whose features are kept: the first, some of the prompt's, its last, and padding.
ROWS = [0, 3, 8, 15, 22, 23, 200, 511]
STRIDE = 61
CROP = 256

EDIT_PROMPT = "Turn this drawing into a photograph of a red wooden cabin in a snowy meadow at sunset"


def edit_picture() -> np.ndarray:
    """The picture the edit starts from, 1024 by 1024 pixels: a sky, a sun, a field, a house
    and a tree, drawn with whole numbers. `Flux2ModelTests` draws it with the same arithmetic
    (`Flux2ModelFixture.editPicture`); the fixture keeps every 61st number of it, as the
    encoder is given it, to hold the two to the same pixels."""
    size = 1024
    y, x = np.mgrid[0:size, 0:size].astype(np.int64)
    rgb = np.zeros((size, size, 3), dtype=np.int64)
    sky = y < 600
    # Every number below is whole and not negative where it is used.
    rgb[..., 0] = np.where(sky, 40 + y * 80 // 600, 70 + np.maximum(y - 600, 0) * 40 // 424)
    rgb[..., 1] = np.where(sky, 90 + y * 100 // 600, 140 - np.maximum(y - 600, 0) * 50 // 424)
    rgb[..., 2] = np.where(sky, 200 - y * 60 // 600, 60)
    shapes = [
        ((x - 760) ** 2 + (y - 220) ** 2 < 90**2, (250, 200, 60)),  # the sun
        ((x >= 220) & (x < 520) & (y >= 430) & (y < 700), (180, 60, 50)),  # the walls
        ((y >= 300 + np.abs(x - 370) * 130 // 170) & (y < 430), (90, 50, 40)),  # the roof
        ((x >= 340) & (x < 400) & (y >= 590) & (y < 700), (70, 40, 30)),  # the door
        ((x >= 250) & (x < 310) & (y >= 480) & (y < 540), (230, 230, 150)),  # a window
        ((x >= 700) & (x < 730) & (y >= 520) & (y < 700), (100, 70, 40)),  # a trunk
        ((x - 715) ** 2 + (y - 480) ** 2 < 80**2, (40, 110, 50)),  # its crown
    ]
    for inside, colour in shapes:
        rgb[inside] = colour
    return rgb.astype(np.uint8)


def set_qk_epsilon(transformer, eps: float) -> None:
    for block in transformer.transformer_blocks:
        for norm in (block.attn.norm_q, block.attn.norm_k, block.attn.norm_added_q, block.attn.norm_added_k):
            norm.eps = eps
    for block in transformer.single_transformer_blocks:
        block.attn.norm_q.eps = eps
        block.attn.norm_k.eps = eps


def stages(model, compiled: bool = True, epsilon: float = MFLUX_EPSILON, prompt_embeds=None):
    """One image through the reference's `generate_image`, with every stage recorded.

    `prompt_embeds`, when given, takes the place of the text encoder's output."""
    from mflux.models.flux2.variants.txt2img.flux2_klein import Flux2Klein
    from mflux.utils.apple_silicon import AppleSiliconUtil

    class Recorder:
        def __init__(self):
            self.noise = None
            self.latents = []

        def call_before_loop(self, latents, **_):
            self.noise = latents

        def call_in_loop(self, latents, **_):
            mx.eval(latents)
            self.latents.append(latents)

    recorder = Recorder()
    model.callbacks.in_loop.clear()
    model.callbacks.before_loop.clear()
    model.callbacks.register(recorder)

    velocities = []
    original_predict = Flux2Klein._predict

    def recording_predict(transformer):
        predict = original_predict(transformer)

        def run(**kwargs):
            velocity = predict(**kwargs)
            mx.eval(velocity)
            velocities.append(velocity)
            return velocity

        return run

    encoded = {}
    bound_encode = Flux2Klein._encode_prompt_pair.__get__(model)

    def recording_encode(**kwargs):
        result = bound_encode(**kwargs)
        if prompt_embeds is not None:
            result = (prompt_embeds, *result[1:])
        encoded["prompt_embeds"] = result[0]
        return result

    # mflux compiles the transformer's call except on an M1 or M2.
    original_chip = AppleSiliconUtil.is_m1_or_m2
    AppleSiliconUtil.is_m1_or_m2 = staticmethod(lambda: not compiled)
    Flux2Klein._predict = staticmethod(recording_predict)
    model._encode_prompt_pair = recording_encode
    set_qk_epsilon(model.transformer, epsilon)
    started = time.perf_counter()
    try:
        image = model.generate_image(
            seed=SEED, prompt=PROMPT, num_inference_steps=STEPS, height=HEIGHT, width=WIDTH, guidance=1.0
        )
    finally:
        Flux2Klein._predict = original_predict
        AppleSiliconUtil.is_m1_or_m2 = original_chip
        del model._encode_prompt_pair
        set_qk_epsilon(model.transformer, MFLUX_EPSILON)
    elapsed = time.perf_counter() - started

    rows, cols = HEIGHT // 16, WIDTH // 16
    final = recorder.latents[-1]
    packed = final.reshape(1, rows, cols, final.shape[-1]).transpose(0, 3, 1, 2)
    out = {
        "prompt_embeds": encoded["prompt_embeds"],
        "noise": recorder.noise,
        "decoded": model.vae.decode_packed_latents(packed),
        "image": mx.array(np.asarray(image.image.convert("RGB"), dtype=np.uint8)),
    }
    for step in range(STEPS):
        out[f"velocity_{step}"] = velocities[step]
        out[f"latents_{step}"] = recorder.latents[step]
    mx.eval(out)
    out = {k: (v.astype(mx.float32) if v.dtype == mx.bfloat16 else v) for k, v in out.items()}
    print(f"  one image: {elapsed:.1f} s", file=sys.stderr)
    return out, image.image


def distance(a: np.ndarray, b: np.ndarray) -> dict[str, float]:
    """How far `a` is from `b`."""
    a = np.asarray(a, dtype=np.float64)
    b = np.asarray(b, dtype=np.float64)
    difference = np.abs(a - b)
    return {
        "largest": float(difference.max()),
        "mean": float(difference.mean()),
        # The size of the difference as a share of the size of what is compared.
        "relative": float(np.sqrt((difference**2).sum() / max((b**2).sum(), 1e-30))),
        "share_differing": float((difference > 0).mean()),
        "span": float(np.abs(b).max()),
    }


def picture_distance(a: np.ndarray, b: np.ndarray) -> dict[str, float]:
    a = np.asarray(a, dtype=np.float64)
    b = np.asarray(b, dtype=np.float64)
    difference = np.abs(a - b)
    mse = float((difference**2).mean())
    return {
        "psnr": 999.0 if mse == 0 else float(10 * np.log10(255.0**2 / mse)),
        "worst_level": float(difference.max()),
        "mean_level": float(difference.mean()),
        "share_differing": float((difference > 0).mean()),
    }


STAGES = ["prompt_embeds", "noise"]
STAGES += [f"{kind}_{step}" for step in range(STEPS) for kind in ("velocity", "latents")]
STAGES += ["decoded", "image"]


def compare(ours: dict, reference: dict, keys=None) -> dict[str, dict]:
    result = {}
    for key in keys or STAGES:
        if key not in ours or key not in reference:
            continue
        a, b = np.array(ours[key]), np.array(reference[key])
        if a.shape != b.shape and a.size == b.size:
            a = a.reshape(b.shape)
        result[key] = picture_distance(a, b) if key == "image" else distance(a, b)
    return result


def show(title: str, table: dict[str, dict]) -> None:
    print(title)
    for key, row in table.items():
        if "psnr" in row:
            psnr = "identical" if row["psnr"] == 999.0 else f"PSNR {row['psnr']:.2f} dB"
            print(
                f"  {key:16s} {psnr}   worst level {row['worst_level']:.0f}"
                f"   mean level {row['mean_level']:.3f}   differing {100 * row['share_differing']:.2f}%"
            )
        else:
            print(
                f"  {key:16s} largest {row['largest']:.6f}   mean {row['mean']:.6f}   relative {row['relative']:.6f}"
                f"   differing {100 * row['share_differing']:.3f}%   span {row['span']:.2f}"
            )


def kept(stages_of: dict, prefix: str = "") -> dict[str, mx.array]:
    """The parts of one image's stages that are small enough for the repository."""
    out = {f"{prefix}prompt_embeds_rows": stages_of["prompt_embeds"][0, mx.array(ROWS)]}
    for key in STAGES[1:-2]:
        out[f"{prefix}{key}"] = stages_of[key].reshape(-1)[::STRIDE]
    top, left = (HEIGHT - CROP) // 2, (WIDTH - CROP) // 2
    out[f"{prefix}image_crop"] = stages_of["image"][top : top + CROP, left : left + CROP]
    return out


def run_reference(model_path: Path, out: Path) -> None:
    from mflux.models.common.config.model_config import ModelConfig
    from mflux.models.common.schedulers.flow_match_euler_discrete_scheduler import FlowMatchEulerDiscreteScheduler
    from mflux.models.flux2.variants.txt2img.flux2_klein import Flux2Klein

    out.mkdir(parents=True, exist_ok=True)
    released = Path(__file__).resolve().parent / "released"
    released.mkdir(exist_ok=True)
    model = Flux2Klein(quantize=None, model_path=str(model_path))

    tokens = model.tokenizers["qwen3"].tokenize(prompt=PROMPT, max_length=512)
    timesteps, sigmas = FlowMatchEulerDiscreteScheduler.get_timesteps_and_sigmas(
        image_seq_len=(HEIGHT // 16) * (WIDTH // 16), num_inference_steps=STEPS
    )
    shared = {
        "input_ids": tokens.input_ids.astype(mx.int32),
        "attention_mask": tokens.attention_mask.astype(mx.int32),
        "sigmas": sigmas,
        "timesteps": timesteps,
    }

    made = {}
    for name, (compiled, epsilon) in VARIANTS.items():
        print(name, file=sys.stderr)
        made[name], picture = stages(model, compiled=compiled, epsilon=epsilon)
        picture.save(out / f"{name}.png")
        mx.save_safetensors(str(out / f"{name}.safetensors"), {**made[name], **shared})
    print(f"peak memory so far: {mx.get_peak_memory() / 1e9:.2f} GB", file=sys.stderr)
    reference = made["reference"]

    yardstick = {}
    print("again", file=sys.stderr)
    again, _ = stages(model)
    yardstick["again"] = compare(again, reference)
    for name in list(VARIANTS)[1:]:
        yardstick[name] = compare(made[name], reference)

    print("float32", file=sys.stderr)
    _, hidden = model.text_encoder(
        input_ids=tokens.input_ids,
        attention_mask=tokens.attention_mask,
        output_hidden_states=True,
        dtype=mx.float32,
    )
    stacked = mx.stack([hidden[i] for i in (9, 18, 27)], axis=1)
    wide_embeds = mx.transpose(stacked, (0, 2, 1, 3)).reshape(1, stacked.shape[2], -1)
    mx.eval(wide_embeds)
    del hidden, stacked
    ModelConfig.precision = mx.float32
    try:
        wide, wide_picture = stages(model, prompt_embeds=wide_embeds)
    finally:
        ModelConfig.precision = mx.bfloat16
    wide_picture.save(out / "float32.png")
    mx.save_safetensors(str(out / "float32.safetensors"), {**wide, **shared})
    yardstick["float32"] = compare(wide, reference)

    for folder in (out, released):
        (folder / "yardstick.json").write_text(json.dumps(yardstick, indent=1) + "\n")
    for name, table in yardstick.items():
        show(f"the reference against itself, {name}:", table)

    expected = {**shared, "rows": mx.array(ROWS, dtype=mx.int32)}
    expected.update(kept(reference))
    expected.update(kept(made["direct-checkpoint-epsilon"], prefix="direct."))
    expected.update(kept(wide, prefix="float32."))
    mx.save_safetensors(str(released / "expected.safetensors"), expected)
    print(f"wrote {out} and {released}", file=sys.stderr)


def run_compare(out: Path, port: Path, against: str) -> None:
    reference = mx.load(str(out / f"{against}.safetensors"))
    ours = mx.load(str(port))
    print(f"tokens the same: {bool(mx.array_equal(ours['input_ids'], reference['input_ids']))}")
    show(f"{port.name} against {against}:", compare(ours, reference))
    alone = {}
    if "velocity_alone" in ours:
        alone["velocity_0"] = ours["velocity_alone"]
    if "decoded_alone" in ours:
        alone["decoded"] = ours["decoded_alone"]
    # The port's file says, in the bytes of a name, whose inputs these were run on.
    if alone and bytes(np.array(ours["alone_inputs"]).astype(np.uint8)).decode() == against:
        show(f"its transformer and its decoder alone, on the inputs of {against}:", compare(alone, reference))


# --- Starting from a picture ------------------------------------------------------------------

EDIT_STAGES = ["prompt_embeds", "reference_tokens", "noise"]
EDIT_STAGES += [f"{kind}_{step}" for step in range(STEPS) for kind in ("velocity", "latents")]
EDIT_STAGES += ["decoded", "image"]


def edit_stages(model, picture: Path, compiled: bool = True, epsilon: float = MFLUX_EPSILON, prompt_embeds=None):
    """One image started from `picture` through the reference's `Flux2KleinEdit.generate_image`,
    with every stage recorded. `prompt_embeds`, when given, takes the place of the text
    encoder's output."""
    from mflux.models.flux2.variants.edit.flux2_klein_edit import Flux2KleinEdit
    from mflux.models.flux2.variants.edit.flux2_klein_edit_helpers import _Flux2KleinEditHelpers
    from mflux.utils.apple_silicon import AppleSiliconUtil

    class Recorder:
        def __init__(self):
            self.noise = None
            self.latents = []

        def call_before_loop(self, latents, **_):
            self.noise = latents

        def call_in_loop(self, latents, **_):
            mx.eval(latents)
            self.latents.append(latents)

    recorder = Recorder()
    model.callbacks.in_loop.clear()
    model.callbacks.before_loop.clear()
    model.callbacks.register(recorder)

    # The classes' own attributes, as they are, to be put back.
    saved_predict = Flux2KleinEdit.__dict__["_predict"]
    saved_conditioning = _Flux2KleinEditHelpers.__dict__["prepare_reference_image_conditioning"]
    velocities = []
    conditioning = {}
    encoded = {}

    def recording_predict(self, transformer):
        predict = saved_predict(self, transformer)

        def run(**kwargs):
            velocity = predict(**kwargs)
            mx.eval(velocity)
            velocities.append(velocity)
            return velocity

        return run

    def recording_conditioning(**kwargs):
        tokens, positions = saved_conditioning.__func__(**kwargs)
        mx.eval(tokens)
        conditioning["tokens"] = tokens
        return tokens, positions

    bound_encode = Flux2KleinEdit._encode_prompt_pair.__get__(model)

    def recording_encode(**kwargs):
        result = bound_encode(**kwargs)
        if prompt_embeds is not None:
            result = (prompt_embeds, *result[1:])
        encoded["prompt_embeds"] = result[0]
        return result

    # mflux compiles the transformer's call except on an M1 or M2.
    original_chip = AppleSiliconUtil.is_m1_or_m2
    AppleSiliconUtil.is_m1_or_m2 = staticmethod(lambda: not compiled)
    Flux2KleinEdit._predict = recording_predict
    _Flux2KleinEditHelpers.prepare_reference_image_conditioning = staticmethod(recording_conditioning)
    model._encode_prompt_pair = recording_encode
    set_qk_epsilon(model.transformer, epsilon)
    started = time.perf_counter()
    try:
        image = model.generate_image(
            seed=SEED,
            prompt=EDIT_PROMPT,
            num_inference_steps=STEPS,
            height=HEIGHT,
            width=WIDTH,
            guidance=1.0,
            image_paths=[str(picture)],
        )
    finally:
        Flux2KleinEdit._predict = saved_predict
        _Flux2KleinEditHelpers.prepare_reference_image_conditioning = saved_conditioning
        AppleSiliconUtil.is_m1_or_m2 = original_chip
        del model._encode_prompt_pair
        set_qk_epsilon(model.transformer, MFLUX_EPSILON)
    elapsed = time.perf_counter() - started

    rows, cols = HEIGHT // 16, WIDTH // 16
    final = recorder.latents[-1]
    packed = final.reshape(1, rows, cols, final.shape[-1]).transpose(0, 3, 1, 2)
    out = {
        "prompt_embeds": encoded["prompt_embeds"],
        "reference_tokens": conditioning["tokens"],
        "noise": recorder.noise,
        "decoded": model.vae.decode_packed_latents(packed),
        "image": mx.array(np.asarray(image.image.convert("RGB"), dtype=np.uint8)),
    }
    for step in range(STEPS):
        out[f"velocity_{step}"] = velocities[step]
        out[f"latents_{step}"] = recorder.latents[step]
    mx.eval(out)
    out = {k: (v.astype(mx.float32) if v.dtype == mx.bfloat16 else v) for k, v in out.items()}
    print(f"  one edit: {elapsed:.1f} s, peak memory so far {mx.get_peak_memory() / 1e9:.2f} GB", file=sys.stderr)
    return out, image.image


def kept_edit(stages_of: dict, prefix: str = "") -> dict[str, mx.array]:
    """The parts of one edit's stages that are small enough for the repository."""
    out = {f"{prefix}prompt_embeds_rows": stages_of["prompt_embeds"][0, mx.array(ROWS)]}
    for key in EDIT_STAGES[1:-2]:
        out[f"{prefix}{key}"] = stages_of[key].reshape(-1)[::STRIDE]
    top, left = (HEIGHT - CROP) // 2, (WIDTH - CROP) // 2
    out[f"{prefix}image_crop"] = stages_of["image"][top : top + CROP, left : left + CROP]
    return out


def run_edit_reference(model_path: Path, out: Path) -> None:
    import PIL.Image

    from mflux.models.common.config.model_config import ModelConfig
    from mflux.models.common.schedulers.flow_match_euler_discrete_scheduler import FlowMatchEulerDiscreteScheduler
    from mflux.models.flux2.variants.edit.flux2_klein_edit import Flux2KleinEdit
    from mflux.models.flux2.variants.edit.flux2_klein_edit_helpers import _Flux2KleinEditHelpers
    from mflux.utils.image_util import ImageUtil

    out.mkdir(parents=True, exist_ok=True)
    released = Path(__file__).resolve().parent / "released"
    released.mkdir(exist_ok=True)
    picture = out / "edit-picture.png"
    PIL.Image.fromarray(edit_picture()).save(picture)
    model = Flux2KleinEdit(quantize=None, model_path=str(model_path))

    tokens = model.tokenizers["qwen3"].tokenize(prompt=EDIT_PROMPT, max_length=512)
    timesteps, sigmas = FlowMatchEulerDiscreteScheduler.get_timesteps_and_sigmas(
        image_seq_len=(HEIGHT // 16) * (WIDTH // 16), num_inference_steps=STEPS
    )
    # The picture as the encoder is given it.
    given = ImageUtil.to_array(
        _Flux2KleinEditHelpers.prepare_reference_image(ImageUtil.load_image(picture).convert("RGB"))
    )
    shared = {
        "input_ids": tokens.input_ids.astype(mx.int32),
        "attention_mask": tokens.attention_mask.astype(mx.int32),
        "sigmas": sigmas,
        "timesteps": timesteps,
    }

    made = {}
    for name, (compiled, epsilon) in VARIANTS.items():
        print(f"edit, {name}", file=sys.stderr)
        made[name], image = edit_stages(model, picture, compiled=compiled, epsilon=epsilon)
        image.save(out / f"edit-{name}.png")
        mx.save_safetensors(str(out / f"edit-{name}.safetensors"), {**made[name], **shared})
    reference = made["reference"]

    yardstick = {}
    print("edit, again", file=sys.stderr)
    again, _ = edit_stages(model, picture)
    yardstick["again"] = compare(again, reference, EDIT_STAGES)
    for name in list(VARIANTS)[1:]:
        yardstick[name] = compare(made[name], reference, EDIT_STAGES)

    print("edit, float32", file=sys.stderr)
    _, hidden = model.text_encoder(
        input_ids=tokens.input_ids,
        attention_mask=tokens.attention_mask,
        output_hidden_states=True,
        dtype=mx.float32,
    )
    stacked = mx.stack([hidden[i] for i in (9, 18, 27)], axis=1)
    wide_embeds = mx.transpose(stacked, (0, 2, 1, 3)).reshape(1, stacked.shape[2], -1)
    mx.eval(wide_embeds)
    del hidden, stacked
    ModelConfig.precision = mx.float32
    try:
        wide, wide_picture = edit_stages(model, picture, prompt_embeds=wide_embeds)
    finally:
        ModelConfig.precision = mx.bfloat16
    wide_picture.save(out / "edit-float32.png")
    mx.save_safetensors(str(out / "edit-float32.safetensors"), {**wide, **shared})
    yardstick["float32"] = compare(wide, reference, EDIT_STAGES)

    for folder in (out, released):
        (folder / "yardstick_edit.json").write_text(json.dumps(yardstick, indent=1) + "\n")
    for name, table in yardstick.items():
        show(f"the reference's edit against itself, {name}:", table)

    expected = {**shared, "rows": mx.array(ROWS, dtype=mx.int32), "picture": given.reshape(-1)[::STRIDE]}
    expected.update(kept_edit(reference))
    expected.update(kept_edit(made["direct-checkpoint-epsilon"], prefix="direct."))
    expected.update(kept_edit(wide, prefix="float32."))
    mx.save_safetensors(str(released / "expected_edit.safetensors"), expected)
    print(f"wrote {out} and {released}", file=sys.stderr)


def run_edit_compare(out: Path, port: Path, against: str) -> None:
    reference = mx.load(str(out / f"edit-{against}.safetensors"))
    ours = mx.load(str(port))
    print(f"tokens the same: {bool(mx.array_equal(ours['input_ids'], reference['input_ids']))}")
    show(f"{port.name} against edit-{against}:", compare(ours, reference, EDIT_STAGES))
    alone = {}
    if "velocity_alone" in ours:
        alone["velocity_0"] = ours["velocity_alone"]
    if "decoded_alone" in ours:
        alone["decoded"] = ours["decoded_alone"]
    if alone and bytes(np.array(ours["alone_inputs"]).astype(np.uint8)).decode() == f"edit-{against}":
        show(f"its transformer and its decoder alone, on the inputs of edit-{against}:", compare(alone, reference))


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--model", type=Path, default=None, help="the released snapshot folder")
    parser.add_argument("--out", type=Path, required=True, help="a folder outside the repository")
    parser.add_argument("--compare", type=Path, default=None, help="the port's stages, from the Swift test")
    parser.add_argument("--against", default="reference", choices=[*VARIANTS, "float32"])
    parser.add_argument("--edit", action="store_true", help="an image started from a picture")
    args = parser.parse_args()
    if args.compare is not None:
        (run_edit_compare if args.edit else run_compare)(args.out, args.compare, args.against)
    elif args.model is not None:
        (run_edit_reference if args.edit else run_reference)(args.model, args.out)
    else:
        parser.error("give --model to run the reference, or --compare to set the port beside it")


if __name__ == "__main__":
    main()
