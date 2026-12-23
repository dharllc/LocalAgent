"""Makes the Inkling 2 fixtures: small random models and the reference's answers for them.

The reference is oMLX's `inkling2` (github.com/jundot/omlx, Apache-2.0), the only published
implementation of the architecture for MLX. This script needs an environment with oMLX
installed (the fixtures here were made with commit ade9f20, MLX 0.32.4, on the GPU):

    python -I make_fixtures.py              # both models, then the reference's answers
    python -I make_fixtures.py --out DIR    # somewhere other than beside this script

It writes, for each of two models, a model folder in the tensor names of the released MLX
conversions (config.json, model.safetensors, model.safetensors.index.json) and
expected.safetensors, which `Inkling2ReferenceTests` reads:

  f32     Activations and weights in float32. The routed experts are packed, because the
          reference has no other kind: NVFP4 with a scale per expert in layers 0-4, MXFP8
          in layer 5, affine 4-bit (the config's default) in layers 6-7.
  quant   The released conversions' formats: bfloat16 activations; attention projections,
          embedding and output head affine 8-bit; the same packed experts; queries, router
          and loop controllers in float32.

Each model is loaded for its answers in a fresh process, through the reference's own loader
(`mlx_lm.utils.load_model` after oMLX's registration), so the answers are computed from
exactly the bytes in model.safetensors.
"""

from __future__ import annotations

import argparse
import json
import subprocess
import sys
from pathlib import Path

import mlx.core as mx
import numpy as np
from mlx.utils import tree_flatten

VARIANTS = ("f32", "quant")

# 48 tokens: a prompt of 40, fed whole or in three calls, then 8 fed one at a time.
PROMPT = 40
STEPS = 8
CHUNKS = [16, 16, 8]

LAYERS = 8
NVFP4_LAYERS = range(0, 5)
MXFP8_LAYERS = range(5, 6)

# Small enough that 48 tokens reach past every threshold: the sliding window (8), the reach
# of the position bias (12) and the start of query scaling (16).
TEXT = dict(
    model_type="inkling2_loop_text",
    model_max_length=1048576,
    hidden_size=64,
    num_hidden_layers=LAYERS,
    vocab_size=128,
    unpadded_vocab_size=120,
    num_attention_heads=4,
    num_key_value_heads=2,
    head_dim=16,
    swa_num_attention_heads=4,
    swa_num_key_value_heads=1,
    swa_head_dim=16,
    sliding_window_size=8,
    d_rel=4,
    rel_extent=12,
    q_bias=False,
    o_bias=False,
    log_scaling_n_floor=16,
    log_scaling_alpha=0.1,
    rms_norm_eps=1e-6,
    use_value_norm_no_gamma=True,
    qk_l2_clip_threshold=4.0,
    rel_l2_clip_threshold=2.0,
    # Sliding: 0 (starts a block), 1, 3, 4 (starts a block), 6 (starts a block).
    # Global: 2 (starts a block), 5, 7.
    local_layer_ids=[0, 1, 3, 4, 6],
    sconv_kernel_size=4,
    final_logit_softcapping=6.0,
    n_layers_per_attn_res_block=2,
    attn_res_normalize_values=True,
    n_routed_experts=32,
    num_experts_per_tok=4,
    n_shared_experts=0,
    intermediate_size=64,
    mlp_gate_softcap=4.0,
    mlp_up_softcap=25.0,
    route_scale=8.0,
    use_gate_bias=True,
    # Layers 2-5 run three times: a global and a sliding layer at the start of a block, and
    # one of each inside a block.
    loop_config=dict(core_start=2, core_end=6, num_passes=3, gate_rank=8, is_varloop=False),
)

AFFINE8 = {"bits": 8, "group_size": 64, "mode": "affine"}
NVFP4 = {"bits": 4, "group_size": 16, "mode": "nvfp4"}
MXFP8 = {"bits": 8, "group_size": 32, "mode": "mxfp8"}

# Standard deviations of the random weights, by the last part of a tensor's name.
#
# A random model of this architecture is chaotic unless its weights are chosen with care:
# every layer renormalizes its inputs, the experts are switched discretely, and the loop
# controllers round their inputs to 16 bits whatever the model's own precision. With
# weights of ordinary size the reference's answers for one prompt, fed in one call or in
# three, differ by as much as the answers span. So the experts and the depth-mixing queries
# are kept mild, and in the float32 model the loop controllers are kept weak: a 16-bit
# rounding that falls the other way moves a controller's output by about half a percent of
# itself, and the float32 model has to stay well inside 1e-4 however its prompt is fed.
# With these values the reference agrees with itself to 1e-5 (f32) and 0.13 (quant), on
# answers that span about +-5.
SIGMA = {
    "norm": 0.1,  # around 1
    "q_scale": 0.2,  # around 1
    "r_scale": 0.2,  # around 1
    "query": 0.5,
    "rel_proj": 0.5,
    "k_conv": 0.3,
    "v_conv": 0.3,
    "k_static": 0.3,
    "v_static": 0.3,
    "attn_conv": 0.3,
    "mlp_conv": 0.3,
    "router_weight": 0.3,
    "router_bias": 0.5,
    "embed": 1.0,
    "lm_head": 0.25,
    "proj": 1.6,  # times 1 / sqrt(inputs)
    "experts": 0.1,  # times 1 / sqrt(inputs); twice that for w13
}
# The 16-bit model rounds everywhere, so it is compared against the spread of the
# reference's own answers, and can afford loop controllers that matter.
VARIANT_SIGMA = {
    "f32": {"loop_down": 0.005, "loop_gain_forget": 0.004},
    "quant": {"loop_down": 0.05, "loop_gain_forget": 0.1, "proj": 0.8},
}
# What the reference keeps in float32 whatever the model's precision.
FP32_KEYS = (".query", "router_weight", "router_bias", "loop_down", "loop_gain_forget", ".global_scale")


def config(variant: str) -> dict:
    quant: dict = {"group_size": 64, "bits": 4, "mode": "affine"}
    sliding = set(TEXT["local_layer_ids"])
    if variant == "quant":
        quant["model.embed"] = AFFINE8
        quant["lm_head"] = AFFINE8
    for i in range(LAYERS):
        if variant == "quant":
            names = ["in_proj"] if i in sliding else ["q_proj", "k_proj", "v_proj"]
            for name in names + ["o_proj"]:
                quant[f"model.layers.{i}.attn.{name}"] = AFFINE8
        packing = NVFP4 if i in NVFP4_LAYERS else MXFP8 if i in MXFP8_LAYERS else None
        if packing:
            quant[f"model.layers.{i}.mlp.experts.w13"] = packing
            quant[f"model.layers.{i}.mlp.experts.w2"] = packing
    return {
        "architectures": ["Inkling2LoopForConditionalGeneration"],
        "model_type": "inkling2_loop",
        "eos_token_id": 119,
        "text_config": dict(TEXT, torch_dtype="float32" if variant == "f32" else "bfloat16"),
        "quantization_config": quant,
        "quantization": quant,
    }


def register() -> None:
    from omlx.patches.inkling2 import apply_inkling2_patch

    assert apply_inkling2_patch()


def knob(name: str, variant: str) -> float:
    return float(VARIANT_SIGMA[variant].get(name, SIGMA.get(name, 0.0)))


def sigma(key: str, shape, variant: str) -> tuple[float, float]:
    """(mean, standard deviation) of a float parameter."""
    last = key.rsplit(".", 1)[-1]
    if key.endswith("norm.weight"):
        return 1.0, knob("norm", variant)
    if last in ("q_scale", "r_scale"):
        return 1.0, knob(last, variant)
    if key == "model.embed.weight":
        return 0.0, knob("embed", variant)
    if key == "lm_head.weight":
        return 0.0, knob("lm_head", variant)
    if last == "weight":  # attention projections
        return 0.0, knob("proj", variant) / shape[-1] ** 0.5
    assert last in SIGMA or last in VARIANT_SIGMA[variant], key
    return 0.0, knob(last, variant)


def build(variant: str, out: Path) -> None:
    register()
    import mlx_lm.models.inkling2 as inkling2

    cfg = config(variant)
    model = inkling2.Model(inkling2.ModelArgs.from_dict(cfg))
    rng = np.random.default_rng(20261121)
    dense_dtype = mx.float32 if variant == "f32" else mx.bfloat16
    weights: dict[str, mx.array] = {}
    params = dict(tree_flatten(model.parameters()))
    expert_bases = sorted({k.rsplit(".", 1)[0] for k in params if ".mlp.experts." in k})

    for key, value in params.items():
        if ".mlp.experts." in key:
            continue
        mean, std = sigma(key, value.shape, variant)
        array = mx.array((mean + std * rng.standard_normal(value.shape)).astype(np.float32))
        array = array if key.endswith(FP32_KEYS) else array.astype(dense_dtype)
        base = key.rsplit(".", 1)[0]
        if variant == "quant" and base in cfg["quantization"]:
            spec = cfg["quantization"][base]
            wq, scales, biases = mx.quantize(array, group_size=spec["group_size"], bits=spec["bits"])
            weights[f"{base}.weight"] = wq
            weights[f"{base}.scales"] = scales
            weights[f"{base}.biases"] = biases
        else:
            weights[key] = array

    default = {k: cfg["quantization"][k] for k in ("group_size", "bits", "mode")}
    for base in expert_bases:
        shape = params[f"{base}.weight"].shape  # [experts, outputs, packed inputs]
        spec = cfg["quantization"].get(base, default)
        experts, out_dims = shape[0], shape[1]
        in_dims = shape[2] * 32 // spec["bits"]
        std = knob("experts", variant) / in_dims**0.5 * (2.0 if base.endswith("w13") else 1.0)
        # Experts differ in size, so that NVFP4's scales per expert differ too.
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
            weights[f"{base}.weight"] = mx.stack(codes)
            weights[f"{base}.scales"] = mx.stack(scales)
            weights[f"{base}.global_scale"] = mx.stack(largest).astype(mx.float32)
        elif spec["mode"] == "mxfp8":
            wq, scales = mx.quantize(dense, group_size=32, bits=8, mode="mxfp8")
            weights[f"{base}.weight"] = wq
            weights[f"{base}.scales"] = scales
        else:
            wq, scales, biases = mx.quantize(
                dense.astype(dense_dtype), group_size=spec["group_size"], bits=spec["bits"]
            )
            weights[f"{base}.weight"] = wq
            weights[f"{base}.scales"] = scales
            weights[f"{base}.biases"] = biases

    mx.eval(weights)
    directory = out / variant
    directory.mkdir(parents=True, exist_ok=True)
    mx.save_safetensors(str(directory / "model.safetensors"), weights, metadata={"format": "mlx"})
    (directory / "config.json").write_text(json.dumps(cfg, indent=2) + "\n")
    index = {"metadata": {"format": "mlx"}, "weight_map": {k: "model.safetensors" for k in sorted(weights)}}
    (directory / "model.safetensors.index.json").write_text(json.dumps(index, indent=2) + "\n")
    print(variant, "built:", len(weights), "tensors,", (directory / "model.safetensors").stat().st_size, "bytes")


def load(variant: str, out: Path):
    register()
    from mlx_lm.utils import load_model

    model, _ = load_model(out / variant)
    assert type(model).__module__ == "omlx.patches.inkling2.model", type(model)
    model.eval()
    return model


def feed(model, tokens: list[int], prefill: list[int]) -> mx.array:
    """The model's output for every token, fed in calls of the given lengths and then one
    token at a time, continuing one cache throughout."""
    cache = model.make_cache()
    outputs = []
    position = 0
    for length in prefill + [1] * (len(tokens) - sum(prefill)):
        chunk = mx.array(tokens[position : position + length])[None]
        logits = model(chunk, cache=cache)
        mx.eval(logits, [c.state for c in cache])
        outputs.append(logits[0])
        position += length
    return mx.concatenate(outputs, axis=0).astype(mx.float32)


def no_log_scaling(model) -> None:
    for layer in model.layers:
        layer.attn.log_floor = None


def no_loop_messages(model) -> None:
    for layer in model.layers:
        if "loop_gain_forget" in layer:
            layer.loop_gain_forget = mx.zeros_like(layer.loop_gain_forget)


def no_relative_bias(model) -> None:
    for layer in model.layers:
        layer.attn.rel_proj = mx.zeros_like(layer.attn.rel_proj)


def no_router_bias(model) -> None:
    for layer in model.layers:
        layer.mlp.router_bias = mx.zeros_like(layer.mlp.router_bias)


def no_convolutions(model) -> None:
    """The convolutions over a layer's two outputs. (Those over keys and values stay.)"""
    for layer in model.layers:
        layer.attn_conv = mx.zeros_like(layer.attn_conv)
        layer.mlp_conv = mx.zeros_like(layer.mlp_conv)


# The reference with one part switched off. The port must NOT match these: they show that
# the fixture exercises the part, and by how much.
DIAGNOSTICS = (no_log_scaling, no_loop_messages, no_relative_bias, no_router_bias, no_convolutions)


def run(variant: str, out: Path) -> None:
    rng = np.random.default_rng(7)
    real = TEXT["unpadded_vocab_size"]
    tokens = [int(t) for t in rng.integers(0, real, PROMPT + STEPS)]
    model = load(variant, out)
    expected = {
        "input_ids": mx.array(tokens, dtype=mx.int32),
        "logits_single": feed(model, tokens, [PROMPT]),
        "logits_chunked": feed(model, tokens, CHUNKS),
        "logits_stepwise": feed(model, tokens, []),
    }
    for switch_off in DIAGNOSTICS:
        other = load(variant, out)
        switch_off(other)
        expected[f"logits_{switch_off.__name__}_diagnostic"] = feed(other, tokens, [PROMPT])
    mx.eval(expected)
    mx.save_safetensors(str(out / variant / "expected.safetensors"), expected)

    single = expected["logits_single"]
    assert bool(mx.all(mx.isinf(single[:, real:])).item())

    def spread(name: str) -> float:
        return mx.abs(single[:, :real] - expected[name][:, :real]).max().item()

    print(variant, "answers span", round(single[:, :real].min().item(), 2), "to", round(single[:, :real].max().item(), 2))
    for name in expected:
        if name not in ("input_ids", "logits_single"):
            print(f"  largest difference from logits_single: {name} {spread(name):.3g}")


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--out", type=Path, default=Path(__file__).resolve().parent)
    parser.add_argument("--build", choices=VARIANTS, help="only build this model's weights")
    parser.add_argument("--run", choices=VARIANTS, help="only compute this model's expected answers")
    args = parser.parse_args()
    if args.build:
        build(args.build, args.out)
    elif args.run:
        run(args.run, args.out)
    else:
        for stage in ("--build", "--run"):
            for variant in VARIANTS:
                subprocess.run([sys.executable, "-I", __file__, "--out", str(args.out), stage, variant], check=True)


if __name__ == "__main__":
    main()
