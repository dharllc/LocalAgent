"""Records the reference scores for an image prompt on the released Qwen3.8-Flash-Next
or Qwen4-35B-A3B.

The small random models of `make_vision_fixtures.py` cannot stand in for the released one:
MLX runs other kernels at a real model's sizes (docs/decisions.md, 0006). This script shows the
released model an image and a question through the reference's own path (oMLX's `qwen4_exp`,
github.com/jundot/omlx, Apache-2.0: its server's image decoding, its message layout, the
model's chat template, mlx-vlm's Qwen3-VL processor and vision tower, and the language
model) and saves what `Qwen4ExpVisionModelTests` then compares the app's port with.

It needs an environment with oMLX on the path and the model on disk (the files here were made
with oMLX at commit ade9f20, MLX 0.32.4, mlx-vlm 0.7.11, transformers 5.22.2, Pillow 13.0.0,
on an M3 Max with 128 GiB, with the oQ5e MTP conversion of Flash-Next):

    python -I make_released_reference.py --images            # only draw the two test images
    python -I make_released_reference.py --tokens --model <snapshot folder>
                                                             # only the prompts' tokens: loads
                                                             # the tokenizer, no weights
    python -I make_released_reference.py --tower --model <snapshot folder>
                                                             # only the vision tower: 1 GB
    python -I make_released_reference.py --model <snapshot folder>

For Qwen4-35B-A3B-oQ6e-mtp (d60cd031), use oMLX e8c1977, MLX 0.32.5,
mlx-vlm 36494b4 and tiktoken. Put the reviewed Apache-2.0 encoding_qwen4.py from
Qwen/Qwen4-35B-A3B on PYTHONPATH. Use the same shapes.png. This writes only
released/moe.safetensors. It also records a control run with one-dimensional
positions in place of the image coordinates (scores_flat_sample).

    python make_released_reference.py --moe --model <snapshot folder>

The original Flash-Next command loads the model, which takes about 84 GB of memory with its n-gram table left on
disk, as the reference's server leaves it on a Mac of this size. Nothing else that large may
be running.

It writes, into `released/` beside this script:

  shapes.png            450 by 330 pixels: a red circle and a blue square on white. The
                        processor resizes it to 448 by 320: 14 by 10 image tokens.
  sign.png              A second image, with a word and a number written in it, for the test
                        of a conversation.
  tokens.safetensors    The tokens of four requests as the reference renders them: the prompt
                        below, both images on one message, an image with no text, and a
                        conversation of three turns with an image in the first and the last.
  tower.safetensors     Every eighth of the vision tower's 140 outputs for shapes.png with
                        the tower's weights widened to 32-bit floats, where rounding leaves
                        little room (`image_features_f32`), and how far the reference's own
                        features, as released, move when the tower runs on the CPU and in 32
                        bits (`image_features_rounding`).
  expected.safetensors  For the prompt "shapes.png, then a question" and 32 tokens generated
                        after it by greedy decoding:
                          input_ids        the prompt's tokens, the image's 140 in it
                          generated_ids    the tokens the reference generated
                          position_ids     every prompt token's position on its three planes
                          rope_delta       how far positions are from indices after the prompt
                          pixel_row_sums   the sum of each patch's values, as the processor
                                           hands them to the tower
                          image_features   the vision tower's 140 outputs
                          sample_ids       512 token ids, drawn once
                          top_ids          at each position, the reference's 64 highest tokens
                          scores_sample    the reference's scores at sample_ids, per position
                          scores_top       its scores at top_ids, per position
                          spread_*         how far the reference is from itself when it is fed
                                           another way, per position: the largest difference
                                           over the whole vocabulary (`_all`), over those same
                                           token ids (`_ids`), and whether its highest token is
                                           the same (`_same`)

Whole score vectors are not kept in the repository (248,320 numbers a position). `--scores
DIR` makes the run also write the reference's whole scores, as served, to a folder outside
the repository (a quarter of a gigabyte); the Swift test writes the port's when
`LOCALAGENT_QWEN4_EXP_SCORES` names a file, and

    python -I make_released_reference.py --scores DIR --compare PORT.safetensors

prints how far apart they are over the whole vocabulary.
"""

from __future__ import annotations

import argparse
import sys
import time
from pathlib import Path

sys.dont_write_bytecode = True
sys.stdout.reconfigure(line_buffering=True)

import mlx.core as mx  # noqa: E402
import numpy as np  # noqa: E402
from PIL import Image, ImageDraw, ImageFont  # noqa: E402

HERE = Path(__file__).resolve().parent
QUESTION = "What two shapes are in this picture, and what colour is each? Answer in one short sentence."
GENERATED = 32
TOP = 64


# MARK: - The images


def draw_shapes() -> Image.Image:
    image = Image.new("RGB", (450, 330), "white")
    draw = ImageDraw.Draw(image)
    draw.ellipse((50, 85, 210, 245), fill=(220, 20, 20))
    draw.rectangle((255, 90, 405, 240), fill=(20, 40, 220))
    return image


def draw_sign() -> Image.Image:
    image = Image.new("RGB", (480, 224), (255, 250, 205))
    draw = ImageDraw.Draw(image)
    draw.rectangle((8, 8, 471, 215), outline=(0, 0, 0), width=6)
    font = ImageFont.load_default(size=64)
    draw.text((240, 70), "MAGNOLIA", fill=(0, 0, 0), font=font, anchor="mm")
    draw.text((240, 150), "7391", fill=(0, 90, 0), font=font, anchor="mm")
    return image


def build_images(out: Path) -> None:
    out.mkdir(parents=True, exist_ok=True)
    draw_shapes().save(out / "shapes.png")
    draw_sign().save(out / "sign.png")
    print("images:", [(p.name, Image.open(p).size) for p in sorted(out.glob("*.png"))])


# MARK: - The reference


def patch() -> None:
    from omlx.patches import mlx_vlm_qwen4_exp_compat as compat

    assert compat.apply_mlx_vlm_qwen4_exp_compat_patch() or compat.is_applied()


def load_processor(model_path: Path):
    """The reference's processor alone: the tokenizer, the chat template, the image settings."""
    patch()
    from mlx_vlm.models.qwen3_vl.processing_qwen3_vl import Qwen3VLProcessor

    return Qwen3VLProcessor.from_pretrained(str(model_path))


def load(model_path: Path, moe: bool):
    """The model as the reference's server loads it: the n-gram table left on disk, the
    draft head left out, weight names put right before quantized layers are matched."""
    from omlx.engine import vlm as engine
    from omlx.patches.mlx_vlm_qwen4_exp_compat import configure_qwen4_exp_runtime

    patch()
    mode = configure_qwen4_exp_runtime(model_path, mode="mmap", mtp_enabled=False)
    assert mode == "mmap", mode
    from mlx_vlm.utils import load as vlm_load

    with (
        engine._force_qwen4_exp_sanitize_on_load(model_path),
        engine._transpose_qwen35_mlx_vision_patch_embed_on_load(model_path),
    ):
        if moe:
            from mlx_vlm.utils import load_model
            model = load_model(model_path, lazy=True)
            processor = None
        else:
            model, processor = vlm_load(str(model_path), lazy=True)
    model.eval()
    return model, processor


def render(processor, turns: list[tuple[str, str, int]]) -> str:
    """A conversation as the reference's server renders it. Each turn is a role, its text and
    how many images it shows; a message with images is laid out images first."""
    import mlx_vlm.prompt_utils as prompt_utils

    messages = []
    for role, text, images in turns:
        if images:
            message = prompt_utils.get_message_json("qwen4_exp", text, role, num_images=images)
            assert [part["type"] for part in message["content"]] == ["image"] * images + ["text"], message
        else:
            message = {"role": role, "content": text}
        messages.append(message)
    return processor.apply_chat_template(messages, tokenize=False, add_generation_prompt=True)


def prepare(processor, turns: list[tuple[str, str, int]], image_paths: list[Path]):
    """A prompt's tokens and pixels: the images decoded by the server's own loader, then the
    processor."""
    from mlx_vlm.utils import prepare_inputs
    from omlx.utils import image as server

    pictures = [server._load_image_bytes(path.read_bytes(), field="image_url") for path in image_paths]
    inputs = prepare_inputs(processor, images=pictures, prompts=[render(processor, turns)])
    return inputs["input_ids"], inputs["pixel_values"], inputs["image_grid_thw"]


def requests(out: Path) -> dict[str, tuple[list[tuple[str, str, int]], list[Path]]]:
    shapes, sign = out / "shapes.png", out / "sign.png"
    return {
        "tokens_prompt": ([("user", QUESTION, 1)], [shapes]),
        "tokens_two_images": ([("user", "What do these two pictures have in common?", 2)], [shapes, sign]),
        "tokens_image_alone": ([("user", "", 1)], [sign]),
        "tokens_conversation": (
            [
                ("system", "Be brief."),
                ("user", QUESTION, 1),
                ("assistant", "A red circle and a blue square.", 0),
                ("user", "Which of the two is on the left?", 0),
                ("assistant", "The circle.", 0),
                ("user", "What number is written in this picture?", 1),
            ],
            [shapes, sign],
        ),
    }


def write_tokens(processor, out: Path) -> None:
    saved = {}
    for name, (turns, paths) in requests(out).items():
        turns = [turn if len(turn) == 3 else (*turn, 0) for turn in turns]
        ids, _, grid = prepare(processor, turns, paths)
        saved[name] = ids[0].astype(mx.int32)
        print(name, ids.shape[1], "tokens, grids", grid.tolist())
    mx.save_safetensors(str(out / "tokens.safetensors"), saved)


def switch_kernels(off: bool) -> None:
    """Turns the reference's own Metal kernels for this model off or on. With them off it
    takes its general paths, which is the arithmetic the app's port has."""
    from mlx_vlm.models.qwen4_exp import attn_fused, hc_fused, qsa_fast

    hc_fused._DISABLED = off
    attn_fused._DISABLED = off
    for name in ("_NATIVE_QSA_SCORE_DISABLED", "_NATIVE_QSA_TOPK_DISABLED", "_NATIVE_QSA_MAIN_DISABLED",
                 "_NAX_QSA_MAIN_DISABLED", "_DECODE_SELECT_DISABLED", "_DECODE_SDPA_DISABLED"):
        setattr(qsa_fast, name, off)


def moe_prompt(model_path: Path, picture: Path):
    """Qwen4's segmented encoder, with the same vision processor and the one test picture."""
    import base64
    import json
    import tiktoken
    from encoding_qwen4 import Qwen4ChatEncoder
    from mlx_vlm.models.qwen3_vl.processing_qwen3_vl import Qwen3VLImageProcessor

    config = json.loads((model_path / "tokenizer_config.json").read_text())
    ranks = {base64.b64decode(word): int(rank)
             for word, rank in (line.split() for line in (model_path / "tiktoken.model").read_bytes().splitlines())}
    controls = {token["content"]: int(key) for key, token in config["added_tokens_decoder"].items()}
    encoding = tiktoken.Encoding(name="qwen4", pat_str=config["pretokenize_regex"],
                                 mergeable_ranks=ranks, special_tokens=controls)

    class Tokenizer:
        def tokenize_segment(self, text, allow_special):
            return encoding.encode(text, allowed_special="all" if allow_special else set(), disallowed_special=())

    turns = [{"role": "user", "content": [{"type": "image"}, {"type": "text", "text": QUESTION}]}]
    ids = Qwen4ChatEncoder(Tokenizer()).render_tokens(turns, add_generation_prompt=True)
    settings = json.loads((model_path / "preprocessor_config.json").read_text())
    processor = Qwen3VLImageProcessor(**settings, min_pixels=settings["size"]["shortest_edge"],
                                    max_pixels=settings["size"]["longest_edge"])
    image = processor.preprocess([Image.open(picture).convert("RGB")])
    grid = image["image_grid_thw"]
    count = int(grid.prod()) // settings["merge_size"] ** 2
    index = ids.index(controls["<|image_pad|>"])
    ids[index:index+1] = [ids[index]] * count
    return mx.array([ids]), mx.array(image["pixel_values"]), mx.array(grid)


def run(model_path: Path, out: Path, scores: Path | None, moe: bool = False) -> None:
    started = time.time()
    # As the reference's server and mlx-lm do around generation: keep the model's memory in
    # place. Without it a model that fills most of the Mac is paged in and out at every step.
    mx.set_wired_limit(mx.device_info()["max_recommended_working_set_size"])
    model, processor = load(model_path, moe)
    language = model.language_model
    print(f"loaded in {time.time() - started:.0f} s; active memory {mx.get_active_memory() / 2**30:.1f} GiB")

    if moe:
        ids, pixel_values, grid = moe_prompt(model_path, out / "shapes.png")
    else:
        ids, pixel_values, grid = prepare(processor, [("user", QUESTION, 1)], [out / "shapes.png"])
    prompt_length = ids.shape[1]
    features = model.get_input_embeddings(ids, pixel_values, image_grid_thw=grid, mask=mx.ones_like(ids))
    tower_dtype = model.vision_tower.patch_embed.proj.weight.dtype
    image_features, _ = model.vision_tower(pixel_values.astype(tower_dtype), grid)
    mx.eval(features.inputs_embeds, features.position_ids, features.rope_deltas, image_features)
    print(f"prompt of {prompt_length} tokens, grid {grid.tolist()}, tower in {tower_dtype}, "
          f"rope delta {features.rope_deltas.tolist()}")

    def feed(tokens: mx.array, lengths: list[int], *, flat_prompt: bool = False) -> mx.array:
        """The model's scores at every position: the prompt in calls of the given lengths, as
        the server prefills it, then the tokens after it one at a time, as it decodes."""
        language._position_ids = None
        language._rope_deltas = None
        cache = language.make_cache()
        outputs = []
        position = 0
        positions = features.position_ids
        if flat_prompt:
            assert tokens.shape[1] == prompt_length
            positions = mx.broadcast_to(mx.arange(prompt_length, dtype=positions.dtype), positions.shape)
        for length in lengths:
            logits = language(
                tokens[:, position : position + length],
                inputs_embeds=features.inputs_embeds[:, position : position + length],
                cache=cache,
                position_ids=positions,
            ).logits
            mx.eval(logits, [c.state for c in cache])
            outputs.append(logits[0].astype(mx.float32))
            position += length
        assert position == prompt_length
        for index in range(prompt_length, tokens.shape[1]):
            logits = language(tokens[:, index : index + 1], cache=cache, rope_deltas=features.rope_deltas).logits
            mx.eval(logits, [c.state for c in cache])
            outputs.append(logits[0].astype(mx.float32))
        result = mx.concatenate(outputs, axis=0)
        mx.eval(result)
        del cache
        mx.clear_cache()
        return result

    # Greedy decoding, as served: the prompt in one call, then a token at a time.
    language._position_ids = None
    language._rope_deltas = None
    cache = language.make_cache()
    logits = language(ids, inputs_embeds=features.inputs_embeds, cache=cache, position_ids=features.position_ids).logits
    generated = []
    token = mx.argmax(logits[:, -1], axis=-1)
    began = time.time()
    for _ in range(GENERATED):
        generated.append(int(token.item()))
        logits = language(token[None], cache=cache, rope_deltas=features.rope_deltas).logits
        token = mx.argmax(logits[:, -1], axis=-1)
    print(f"generated at {GENERATED / (time.time() - began):.1f} tokens/s")
    del cache
    mx.clear_cache()

    tokens = mx.concatenate([ids, mx.array([generated], dtype=ids.dtype)], axis=1)
    served = feed(tokens, [prompt_length])

    rng = np.random.default_rng(20261121)
    sample_ids = mx.array(np.sort(rng.choice(served.shape[-1], 512, replace=False)).astype(np.int32))
    top_ids = mx.argsort(-served, axis=-1)[:, :TOP].astype(mx.int32)
    expected = {
        "input_ids": ids[0].astype(mx.int32),
        "generated_ids": mx.array(generated, dtype=mx.int32),
        "position_ids": features.position_ids[:, 0].astype(mx.int32),
        "rope_delta": features.rope_deltas.reshape(-1).astype(mx.int32),
        "image_grid_thw": grid.astype(mx.int32),
        "pixel_row_sums": pixel_values.astype(mx.float32).sum(axis=-1),
        "image_features": image_features.astype(mx.float16),
        "sample_ids": sample_ids,
        "top_ids": top_ids,
        "scores_sample": served[:, sample_ids],
        "scores_top": mx.take_along_axis(served, top_ids, axis=-1),
    }
    if moe:
        # Compare the effect of the spatial coordinates over the prompt itself.
        # The first 32 generated tokens alone may barely depend on where the shapes are.
        flat = feed(ids, [prompt_length], flat_prompt=True)
        expected["scores_flat_sample"] = flat[:, sample_ids]
    if scores is not None:
        scores.mkdir(parents=True, exist_ok=True)
        np.save(scores / "served.npy", np.asarray(served))

    def spread(name: str, other: mx.array) -> None:
        """How far another way of feeding the same tokens moves the reference's own scores."""
        difference = mx.abs(other - served)
        ids_difference = mx.maximum(
            difference[:, sample_ids].max(axis=-1),
            mx.take_along_axis(difference, top_ids, axis=-1).max(axis=-1),
        )
        expected[f"spread_{name}_all"] = difference.max(axis=-1)
        expected[f"spread_{name}_ids"] = ids_difference
        expected[f"spread_{name}_same"] = (mx.argmax(other, axis=-1) == mx.argmax(served, axis=-1)).astype(mx.int32)
        whole = np.asarray(expected[f"spread_{name}_all"])
        same = int(np.asarray(expected[f"spread_{name}_same"]).sum())
        print(f"reference against itself, {name}: median {np.median(whole):.3f}, largest {whole.max():.3f} "
              f"(prompt {whole[:prompt_length].max():.3f}, generated {whole[prompt_length:].max():.3f}), "
              f"same highest token at {same} of {whole.size} positions")

    span = np.asarray(mx.abs(served).max())
    print(f"scores span about ±{float(span):.0f}")
    # The prompt cut where chunks would fall, and inside the image.
    spread("chunked", feed(tokens, [8, 60, prompt_length - 68]))
    # A token at a time, through the image too.
    spread("stepwise", feed(tokens, [1] * prompt_length))
    # Its general paths in place of its own Metal kernels.
    try:
        switch_kernels(off=True)
        spread("general", feed(tokens, [prompt_length]))
        spread("general_stepwise", feed(tokens, [1] * prompt_length))
    except Exception as error:  # noqa: BLE001  (the other comparisons are still worth keeping)
        print("the general paths could not be run:", type(error).__name__, error)
    finally:
        switch_kernels(off=False)
    if not moe:
        write_tokens(processor, out)

    mx.eval(expected)
    destination = out / ("moe.safetensors" if moe else "expected.safetensors")
    mx.save_safetensors(str(destination), expected)
    print(f"wrote {destination}; peak memory {mx.get_peak_memory() / 2**30:.1f} GiB; "
          f"{time.time() - started:.0f} s in all")


def run_tower(model_path: Path, out: Path) -> None:
    """The vision tower alone, which is under 1 GB: its features for the test picture as
    released, with its weights widened to 32-bit floats, and on the CPU."""
    import json

    from mlx.utils import tree_map
    from mlx_vlm.models.qwen4_exp.config import ModelConfig
    from mlx_vlm.models.qwen4_exp.vision import VisionModel

    patch()
    config = ModelConfig.from_dict(json.loads((model_path / "config.json").read_text()))
    tower = VisionModel(config.vision_config)
    weights = {}
    for shard in sorted(model_path.glob("model-*.safetensors")):
        for key, value in mx.load(str(shard)).items():
            if key.startswith("vision_tower."):
                weights[key[len("vision_tower."):]] = value
    tower.load_weights(list(weights.items()))
    tower.eval()
    mx.eval(tower.parameters())
    released_dtype = tower.patch_embed.proj.weight.dtype
    processor = load_processor(model_path)
    _, pixel_values, grid = prepare(processor, [("user", QUESTION, 1)], [out / "shapes.png"])

    def features(device=None) -> mx.array:
        dtype = tower.patch_embed.proj.weight.dtype
        if device is None:
            result, _ = tower(pixel_values.astype(dtype), grid)
        else:
            with mx.stream(device):
                result, _ = tower(pixel_values.astype(dtype), grid)
        mx.eval(result)
        return result.astype(mx.float32)

    released = features()
    on_cpu = features(mx.cpu)
    tower.update(tree_map(lambda v: v.astype(mx.float32), tower.parameters()))
    wide = features()
    saved = {
        # Every eighth image token, in full precision.
        "image_features_f32": wide[::8],
        # How far the reference's own features move when the tower runs elsewhere:
        # on the CPU, and in 32 bits.
        "image_features_rounding": mx.array(
            [float(mx.abs(on_cpu - released).max()), float(mx.abs(wide - released).max())]
        ),
    }
    mx.save_safetensors(str(out / "tower.safetensors"), saved)
    print(f"tower in {released_dtype}: features span about ±{float(mx.abs(released).max()):.3f}; "
          f"the CPU's differ by {float(mx.abs(on_cpu - released).max()):.4f}, "
          f"32-bit ones by {float(mx.abs(wide - released).max()):.4f}; peak memory {mx.get_peak_memory() / 2**30:.1f} GiB")
    full = out / "expected.safetensors"
    if full.exists():
        theirs = mx.load(str(full))["image_features"].astype(mx.float32)
        print("against the whole model's run:", float(mx.abs(theirs - released.astype(mx.float16).astype(mx.float32)).max()))


def compare(scores: Path, port: Path) -> None:
    """The port's whole scores (written by the Swift test) against the reference's."""
    theirs = {p.stem: np.load(p) for p in sorted(scores.glob("*.npy"))}
    ours = {k: np.asarray(v) for k, v in mx.load(str(port)).items()}
    served = theirs["served"]
    print("| | median | largest | same highest token |")
    for name, other in list(ours.items()) + [(f"reference, {k}", v) for k, v in theirs.items() if k != "served"]:
        difference = np.abs(other.astype(np.float32) - served).max(axis=-1)
        same = int((other.argmax(axis=-1) == served.argmax(axis=-1)).sum())
        print(f"| {name} | {np.median(difference):.3f} | {difference.max():.3f} | {same} of {difference.size} |")


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--model", type=Path)
    parser.add_argument("--out", type=Path, default=HERE / "released")
    parser.add_argument("--moe", action="store_true")
    parser.add_argument("--images", action="store_true")
    parser.add_argument("--tokens", action="store_true")
    parser.add_argument("--tower", action="store_true")
    parser.add_argument("--scores", type=Path)
    parser.add_argument("--compare", type=Path)
    arguments = parser.parse_args()
    out = arguments.out.resolve()
    if arguments.compare:
        compare(arguments.scores, arguments.compare)
        return
    if arguments.moe:
        run(arguments.model.expanduser().resolve(), out, arguments.scores, moe=True)
        return
    build_images(out)
    if arguments.images:
        return
    if arguments.tokens:
        write_tokens(load_processor(arguments.model), out)
        return
    if arguments.tower:
        run_tower(arguments.model.expanduser().resolve(), out)
        return
    model_path = arguments.model.expanduser().resolve()
    run(model_path, out, arguments.scores)


if __name__ == "__main__":
    main()
