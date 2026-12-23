"""Runs the reference on a released Inkling 2 Mini with an image, and writes down its scores.

The small random models of `make_vision_fixtures.py` cannot stand in for the released one:
MLX runs other kernels at a real model's sizes (docs/decisions.md, 0006). This script shows the
released model an image and a question through the reference's own path (oMLX's `inkling2`,
github.com/jundot/omlx, Apache-2.0: its server's image decoding, its processor, its chat
template handling, its vision tower and language model) and saves what
`Inkling2VisionModelTests` then compares the app's port with.

It needs an environment with oMLX installed and the 17 GB model on disk (the files here were
made with oMLX at commit ade9f20, MLX 0.32.4, mlx-vlm 0.7.11, transformers 5.22.2, Pillow
13.0.0, on an M3 Max, with `mlx-community/Inkling-2-Mini-oQ4e-mtp`):

    python -I make_released_reference.py --model ~/.cache/huggingface/hub/models--mlx-community--Inkling-2-Mini-oQ4e-mtp/snapshots/<revision>
    python -I make_released_reference.py --images     # only draw the two test images again

It writes, into `released/` beside this script:

  shapes.png            330 by 250 pixels: a red circle and a blue square on white. Not a whole
                        number of 40-pixel blocks either way, so it is padded: 9 by 7 blocks,
                        63 image tokens.
  sign.png              A second image, with a word and a number written in it, for the tests
                        of a conversation.
  expected.safetensors  For the prompt "shapes.png, then a question" and 48 tokens generated
                        after it by greedy decoding:
                          input_ids        the prompt's tokens, the image's 63 placeholders in it
                          tokens_two_images, tokens_image_alone
                                           the tokens of two more requests: both images on
                                           one message, and sign.png with no text
                          generated_ids    the tokens the reference generated
                          image_features   the vision tower's 63 embeddings
                          image_features_f32  the same with the tower's weights widened to
                                           32-bit floats, where rounding leaves little room
                          image_features_rounding  how far the reference's own features move
                                           when the tower runs on the CPU, and in 32 bits
                          sample_ids       512 token ids, drawn once
                          top_ids          at each position, the reference's 64 highest tokens
                          scores_sample    the reference's scores at sample_ids, per position
                          scores_top       its scores at top_ids, per position
                          spread_*         how far the reference is from itself when it is fed
                                           another way, per position: the largest difference
                                           over those same token ids (`_ids`) and over the
                                           whole vocabulary (`_all`), and whether its highest
                                           token is the same (`_same`)

Whole score vectors are not kept in the repository (201,024 numbers a position). For the
record in docs/spec/inference.md the port's were compared with the reference's over the whole
vocabulary too: `--scores DIR` makes the run also write the reference's whole scores to a
folder outside the repository, the Swift test writes the port's when
`LOCALAGENT_INKLING2_SCORES` names a file, and

    python -I make_released_reference.py --scores DIR --compare PORT.safetensors

prints how far apart they are.
"""

from __future__ import annotations

import argparse
import io
import sys
from pathlib import Path

sys.dont_write_bytecode = True

import mlx.core as mx  # noqa: E402
import numpy as np  # noqa: E402
from PIL import Image, ImageDraw, ImageFont  # noqa: E402

QUESTION = "What colour is the circle, and what colour is the square? Answer in one short sentence."
TWO_IMAGES_QUESTION = "Which of these two images has writing in it?"
GENERATED = 48
SAMPLE = 512
TOP = 64


# MARK: - The images


def draw_shapes() -> Image.Image:
    image = Image.new("RGB", (330, 250), (255, 255, 255))
    draw = ImageDraw.Draw(image)
    draw.ellipse((30, 55, 150, 175), fill=(220, 30, 30))
    draw.rectangle((190, 60, 300, 170), fill=(30, 60, 220))
    return image


def draw_sign() -> Image.Image:
    image = Image.new("RGB", (400, 200), (250, 240, 200))
    draw = ImageDraw.Draw(image)
    draw.rectangle((10, 10, 389, 189), outline=(20, 20, 20), width=6)
    font = ImageFont.load_default(size=64)
    draw.text((200, 70), "HARBOUR", fill=(20, 20, 20), font=font, anchor="mm")
    draw.text((200, 140), "4172", fill=(160, 20, 20), font=font, anchor="mm")
    return image


def build_images(out: Path) -> None:
    out.mkdir(parents=True, exist_ok=True)
    draw_shapes().save(out / "shapes.png")
    draw_sign().save(out / "sign.png")
    print("images:", [(p.name, Image.open(p).size) for p in sorted(out.glob("*.png"))])


# MARK: - The reference


def load(model_path: Path):
    from omlx.patches.inkling2 import vlm

    model, processor = vlm.load(str(model_path))
    model.eval()
    return model, processor


def prepare(model, processor, image_paths: list[Path], text: str = QUESTION):
    """A prompt as the reference's server makes it: the images decoded by its own loader, the
    message laid out and rendered as its engine does, the processor's tokens and pixels."""
    import mlx_vlm.prompt_utils as prompt_utils
    from mlx_vlm.utils import prepare_inputs
    from omlx.utils import image as server

    pictures = [server._load_image_bytes(path.read_bytes(), field="image_url") for path in image_paths]
    message = prompt_utils.get_message_json(model.config.model_type, text, "user", num_images=len(pictures))
    assert [part["type"] for part in message["content"]] == ["image"] * len(pictures) + ["text"], message
    prompt = processor.apply_chat_template([message], tokenize=False, add_generation_prompt=True)
    inputs = prepare_inputs(processor, images=pictures, prompts=[prompt])
    return prompt, inputs["input_ids"], inputs["pixel_values"], inputs["image_grid_thw"]


def general_paths():
    """Replaces the reference's own Metal kernels by its general paths: the arithmetic the
    app's port has. Returns a function that puts the kernels back."""
    from omlx.patches.inkling2 import kernels

    saved = (kernels._use_flash, kernels.attn_res_mix, kernels.route_topk)

    def attn_res_mix(blocks, partial_n, query, scale):
        src = mx.stack([*blocks, partial_n], axis=-2)
        w = mx.softmax((src @ query.T) * scale, axis=-2, precise=True)
        return w.swapaxes(-1, -2) @ src

    def route_topk(logits, bias, top_k, route_scale):
        scores = mx.sigmoid(logits)
        inds = mx.argpartition(-(scores + bias), kth=top_k - 1, axis=-1)[..., :top_k]
        w = mx.take_along_axis(scores, inds, axis=-1)
        return inds, w / (mx.sum(w, axis=-1, keepdims=True) + 1e-20) * route_scale

    kernels._use_flash = lambda length, window: False
    kernels.attn_res_mix = attn_res_mix
    kernels.route_topk = route_topk

    def restore():
        kernels._use_flash, kernels.attn_res_mix, kernels.route_topk = saved

    return restore


def feed(model, ids: mx.array, embeddings: mx.array, lengths: list[int]) -> mx.array:
    """The model's scores for every position, fed in calls of the given lengths and then one
    position at a time, continuing one cache. Positions are given as embeddings, the image's
    features in place."""
    cache = model.make_cache()
    outputs = []
    position = 0
    total = ids.shape[1]
    for length in lengths + [1] * (total - sum(lengths)):
        logits = model.language_model(
            ids[:, position : position + length], cache=cache, inputs_embeds=embeddings[:, position : position + length]
        )
        mx.eval(logits, [c.state for c in cache])
        outputs.append(logits[0].astype(mx.float32))
        position += length
    return mx.concatenate(outputs, axis=0)


def table_row(name: str, scores: np.ndarray, served: np.ndarray) -> str:
    """How far two sets of scores are apart: over every position, and over the positions a
    token is sampled from (the prompt's last and the generated ones)."""
    parts = []
    for label, rows in (("all", slice(None)), ("sampled", slice(-(GENERATED + 1), None))):
        everywhere = np.abs(scores[rows] - served[rows]).max(axis=-1)
        same = int((scores[rows].argmax(axis=-1) == served[rows].argmax(axis=-1)).sum())
        parts.append(
            f"{label}: median {float(np.median(everywhere)):6.3f} largest {float(everywhere.max()):6.3f} "
            f"same top {same}/{len(everywhere)}"
        )
    return f"{name:28} " + "   ".join(parts)


def compare(scores: Path, port: Path) -> None:
    """The port's whole scores against the reference's, position by position."""
    theirs = {p.stem: np.load(p) for p in sorted(scores.glob("*.npy"))}
    ours = {k: np.asarray(v) for k, v in mx.load(str(port)).items()}
    for name, mine in ours.items():
        for other, reference in theirs.items():
            print(table_row(f"port {name} / {other}", mine[:, : reference.shape[1]], reference))
    for other, reference in theirs.items():
        if other != "served":
            print(table_row(f"reference {other} / served", reference, theirs["served"]))


def run(model_path: Path, out: Path, scores: Path | None) -> None:
    model, processor = load(model_path)
    real = model.args.text.unpadded_vocab_size
    prompt, input_ids, pixels, grid = prepare(model, processor, [out / "shapes.png"])
    count = input_ids.shape[1]
    image_tokens = int((input_ids == model.args.image_token_id).sum().item())
    print("prompt:", repr(prompt))
    print("tokens:", count, "of which image:", image_tokens, "grid:", np.asarray(grid).tolist())

    features = model.encode_image(pixels, grid)
    embeddings = model.get_input_embeddings(input_ids, pixels, image_grid_thw=grid).inputs_embeds
    mx.eval(features, embeddings)

    # The tower again in 32-bit floats, and on the CPU: how much of a feature is rounding.
    from mlx.utils import tree_map

    tower = model.vision_tower
    released = tower.parameters()
    tower.update(tree_map(lambda x: x.astype(mx.float32), released))
    features_f32 = model.encode_image(pixels, grid)
    mx.eval(features_f32)
    tower.update(released)
    mx.set_default_device(mx.cpu)
    features_cpu = model.encode_image(pixels, grid)
    mx.eval(features_cpu)
    mx.set_default_device(mx.gpu)
    span = mx.abs(features.astype(mx.float32)).max().item()
    rounding = []
    for name, other in (("the CPU", features_cpu), ("32-bit weights", features_f32)):
        away = mx.abs(other.astype(mx.float32) - features.astype(mx.float32)).max().item()
        rounding.append(away)
        print(f"features with {name}: at most {away:.4f} from the released ones, which span +-{span:.2f}")

    # As the server runs it: the prompt in one call, then greedy decoding a token at a time.
    cache = model.make_cache()
    logits = model.language_model(input_ids, cache=cache, inputs_embeds=embeddings)
    mx.eval(logits)
    rows = [logits[0].astype(mx.float32)]
    generated: list[int] = []
    for _ in range(GENERATED):
        token = int(mx.argmax(rows[-1][-1, :real]).item())
        generated.append(token)
        logits = model.language_model(mx.array([[token]]), cache=cache)
        mx.eval(logits, [c.state for c in cache])
        rows.append(logits[0].astype(mx.float32))
    # The scores after the last generated token are kept too: one row per position fed.
    served = mx.concatenate(rows, axis=0)
    mx.eval(served)
    text = processor.tokenizer.decode(generated)
    print("generated:", repr(text))

    # The same positions fed other ways, for how far the reference is from itself.
    all_ids = mx.concatenate([input_ids, mx.array([generated])], axis=1)
    tail = model.model.embed_norm(model.model.embed(mx.array([generated])))
    all_embeddings = mx.concatenate([embeddings, tail.astype(embeddings.dtype)], axis=1)
    total = count + GENERATED
    variants = {
        "chunked": feed(model, all_ids, all_embeddings, [40, count - 40]),
        "stepwise": feed(model, all_ids, all_embeddings, []),
        "one_call": feed(model, all_ids, all_embeddings, [total]),
    }
    # With the features of the 32-bit tower: the image seen a rounding's width differently.
    is_image = (all_ids == model.args.image_token_id)[..., None]
    row = mx.maximum(mx.cumsum((all_ids == model.args.image_token_id).flatten()).reshape(all_ids.shape) - 1, 0)
    wide = mx.where(is_image, features_f32[row].astype(all_embeddings.dtype), all_embeddings)
    variants["tower_f32"] = feed(model, all_ids, wide, [count])
    restore = general_paths()
    variants["general"] = feed(model, all_ids, all_embeddings, [count])
    variants["general_stepwise"] = feed(model, all_ids, all_embeddings, [])
    restore()

    rng = np.random.default_rng(20261121)
    sample_ids = mx.array(np.sort(rng.choice(real, SAMPLE, replace=False)).astype(np.int32))
    top_ids = mx.argsort(-served[:, :real], axis=-1)[:, :TOP].astype(mx.int32)
    kept = mx.concatenate([mx.broadcast_to(sample_ids[None], (total, SAMPLE)), top_ids], axis=1)

    # Two more requests, for their tokens alone: two images on one message, and an image
    # with no text.
    two = prepare(model, processor, [out / "shapes.png", out / "sign.png"], TWO_IMAGES_QUESTION)[1]
    alone = prepare(model, processor, [out / "sign.png"], "")[1]
    print("two images:", two.shape[1], "tokens; an image and no text:", alone.shape[1], "tokens")

    expected = {
        "tokens_two_images": two[0].astype(mx.int32),
        "tokens_image_alone": alone[0].astype(mx.int32),
        "input_ids": input_ids[0].astype(mx.int32),
        "generated_ids": mx.array(generated, dtype=mx.int32),
        "image_grid_thw": mx.array(np.asarray(grid).astype(np.int32)),
        "image_features": features,
        "image_features_f32": features_f32,
        "image_features_rounding": mx.array(rounding),
        "sample_ids": sample_ids,
        "top_ids": top_ids,
        "scores_sample": served[:, sample_ids],
        "scores_top": mx.take_along_axis(served, top_ids, axis=-1),
    }
    best = mx.argmax(served[:, :real], axis=-1)
    print(f"{'fed':18} {'median':>8} {'largest':>8} {'same top':>9}   (whole vocabulary; over the kept ids in brackets)")
    for name, other in variants.items():
        difference = mx.abs(other[:, :real] - served[:, :real])
        everywhere = difference.max(axis=-1)
        at_kept = mx.take_along_axis(difference, kept, axis=-1).max(axis=-1)
        same = mx.argmax(other[:, :real], axis=-1) == best
        expected[f"spread_{name}_all"] = everywhere
        expected[f"spread_{name}_ids"] = at_kept
        expected[f"spread_{name}_same"] = same.astype(mx.int32)
        print(
            f"{name:18} {float(np.median(np.asarray(everywhere))):8.3f} {everywhere.max().item():8.3f} "
            f"{int(same.sum().item()):5d}/{total}   "
            f"[{float(np.median(np.asarray(at_kept))):.3f}, {at_kept.max().item():.3f}]"
        )
        worst = np.argsort(-np.asarray(everywhere))[:6]
        print("    furthest at positions", [(int(i), round(float(everywhere[int(i)].item()), 2)) for i in worst])
    print("scores span", round(served[:, :real].min().item(), 2), "to", round(served[:, :real].max().item(), 2))
    mx.eval(expected)
    mx.save_safetensors(str(out / "expected.safetensors"), expected)
    if scores:
        # Whole scores, outside the repository, for --compare.
        scores.mkdir(parents=True, exist_ok=True)
        np.save(scores / "served.npy", np.asarray(served[:, :real]))
        for name in ("general", "stepwise"):
            np.save(scores / f"{name}.npy", np.asarray(variants[name][:, :real]))
    print("wrote", out / "expected.safetensors", (out / "expected.safetensors").stat().st_size, "bytes")


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--out", type=Path, default=Path(__file__).resolve().parent / "released")
    parser.add_argument("--model", type=Path, help="the released model's folder")
    parser.add_argument("--images", action="store_true", help="only draw the images")
    parser.add_argument("--scores", type=Path, help="a folder outside the repository for whole score vectors")
    parser.add_argument("--compare", type=Path, help="the port's whole scores, written by the Swift test")
    args = parser.parse_args()
    if args.compare:
        compare(args.scores, args.compare)
        return
    if args.images or not (args.out / "shapes.png").exists():
        build_images(args.out)
    if args.model:
        run(args.model, args.out, args.scores)


if __name__ == "__main__":
    main()
