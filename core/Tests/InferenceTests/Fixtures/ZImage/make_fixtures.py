"""Makes the Z-Image fixtures: a small random model and the reference's answers for it.

The reference is mflux (github.com/filipstrand/mflux, MIT), the MLX implementation that runs
`Tongyi-MAI/Z-Image-Turbo` on a Mac, cross-checked here against diffusers (Apache-2.0:
`ZImageTransformer2DModel`, `ZImagePipeline`), which the model's publishers wrote it for. This
script needs an environment with mflux, diffusers and torch installed (the fixtures here were
made with mflux 0.24.0, MLX 0.32.4, diffusers 0.43.0, torch 2.15.0 and transformers 5.24.0, on
the GPU of an M3 Max):

    python -I make_fixtures.py                       # the model, then the reference's answers
    python -I make_fixtures.py --tokenizer DIR       # also prompts.json, from the released tokenizer

`--tokenizer` names the `tokenizer/` folder of the released checkpoint. Without it
`prompts.json` is left as it is.

It writes, beside this script:

  tiny/                 A checkpoint in the layout and tensor names the model is published in
                        (`model_index.json`, `scheduler/`, `transformer/`, `vae/`,
                        `text_encoder/`, `tokenizer/`), with random weights in float32:
                          transformer   2 refiner blocks of each kind and 2 main blocks, 48
                                        wide (2 heads of 24), caption features 16 wide
                          vae           the decoder of an AutoencoderKL only, channels
                                        32/32/64/64, 16 latent channels, no post_quant_conv
                          text_encoder  a Qwen3 decoder of 6 layers, 16 wide (2 heads over 1
                                        key/value head), of which the pipeline reads the
                                        output of the fifth, as it reads the 35th of 36
                          tokenizer     a byte-level BPE of 303 tokens, split as the released
                                        tokenizer splits, with the special tokens the prompt
                                        format uses
  tiny/sizes.json       the bytes of tensors in the checkpoint, and of those the port reads
  tiny/expected.safetensors       the reference's answers in float32 (below)
  tiny/expected_bf16.safetensors  the same answers with the weights rounded to bfloat16 and
                                  the model run in bfloat16, as the released one is
  schedules.json        diffusers' sigmas and timesteps for several step counts
  prompts.json          what the released tokenizer's chat template makes of a few prompts,
                        and their tokens (only with --tokenizer)

Every answer is computed by mflux's own modules, loaded from exactly the bytes in `tiny/`
through mflux's own weight mapping, so the tensor names and the layout of the convolutions
are checked too. The answers:

  transformer.*   What the transformer returns (the velocity, the negative of the network's
                  output, as mflux returns it) for a latent image of 6 by 8 latent pixels
                  (12 tokens, padded to 32) with 7 caption features (padded to 32), at three
                  times, and for one of 8 by 16 (32 tokens) with 32 caption features, which
                  are padded nowhere. Diffusers' transformer, loaded from the same file, is
                  set beside mflux's for each, in float32.
  vae.*           The decode of a latent image of 6 by 8 (a 48 by 64 image), by the
                  reference's low-memory decoder: in one strip, and in strips of 5 rows with
                  the attention's queries in chunks of 7.
  text.*          The hidden state the pipeline reads (the second to last) for 23 tokens.
  noise.*         The starting latents for a seed, in 32-bit floats: all of them at 48 by
                  64, and every 997th number at 1024 by 1024.
  pipeline.*      One image through the steps of diffusers' `ZImagePipeline`, run with
                  mflux's modules: 64 by 48 pixels, 3 steps, seed 7, the latents kept in
                  32-bit floats between steps. The tokens, the prompt's features, the noise,
                  the schedule, the velocity and the latents of every step, the decoded image
                  and its pixels.
"""

from __future__ import annotations

import argparse
import json
import shutil
import sys
from pathlib import Path

import mlx.core as mx
import numpy as np
from mlx import nn
from mlx.utils import tree_flatten, tree_unflatten

from mflux.models.common.config.model_config import ModelConfig
from mflux.models.common.tokenizer.tokenizer import LanguageTokenizer
from mflux.models.common.tokenizer.tokenizer_loader import TokenizerLoader
from mflux.models.common.vae.block_decoder import VAEBlockDecoder
from mflux.models.common.weights.mapping.weight_mapper import WeightMapper
from mflux.models.z_image.latent_creator.z_image_latent_creator import ZImageLatentCreator
from mflux.models.z_image.model.z_image_text_encoder.prompt_encoder import PromptEncoder
from mflux.models.z_image.model.z_image_text_encoder.text_encoder import TextEncoder
from mflux.models.z_image.model.z_image_transformer.transformer import ZImageTransformer
from mflux.models.z_image.model.z_image_vae.common.unet_mid_block import UNetMidBlock
from mflux.models.z_image.model.z_image_vae.decoder.conv_in import ConvIn
from mflux.models.z_image.model.z_image_vae.decoder.conv_norm_out import ConvNormOut
from mflux.models.z_image.model.z_image_vae.decoder.conv_out import ConvOut
from mflux.models.z_image.model.z_image_vae.decoder.decoder import Decoder
from mflux.models.z_image.model.z_image_vae.decoder.up_decoder_block import UpDecoderBlock
from mflux.models.z_image.model.z_image_vae.vae import VAE
from mflux.models.z_image.weights.z_image_weight_definition import ZImageWeightDefinition
from mflux.models.z_image.weights.z_image_weight_mapping import ZImageWeightMapping

SEED = 20261122

TRANSFORMER = dict(
    all_patch_size=[2],
    all_f_patch_size=[1],
    in_channels=16,
    dim=48,
    n_layers=2,
    n_refiner_layers=2,
    n_heads=2,
    n_kv_heads=2,
    norm_eps=1e-5,
    qk_norm=True,
    cap_feat_dim=16,
    rope_theta=256.0,
    t_scale=1000.0,
    axes_dims=[8, 8, 8],
    axes_lens=[1536, 512, 512],
)

VAE_BLOCKS = (32, 32, 64, 64)
SCALING_FACTOR = 0.3611
SHIFT_FACTOR = 0.1159

# The vocabulary is the tokenizer's, whatever size its training reaches (`write_tokenizer`).
TEXT = dict(
    vocab_size=0,
    hidden_size=16,
    num_hidden_layers=6,
    num_attention_heads=2,
    num_key_value_heads=1,
    intermediate_size=32,
    max_position_embeddings=40960,
    rope_theta=1000000.0,
    rms_norm_eps=1e-6,
    head_dim=8,
    attention_bias=False,
)

# What the released pipeline uses: 512 tokens at most (`ZImagePipeline._encode_prompt`), the
# scheduler config's static shift of 3.
MAX_TEXT = 512
SHIFT = 3.0

PIPELINE = dict(prompt="a red circle on a white table, 35mm photo", seed=7, width=64, height=48, steps=3)

SPECIAL_TOKENS = ["<|endoftext|>", "<|im_start|>", "<|im_end|>"]

# How the released tokenizer splits text before its merges: among other things, a digit at a
# time.
QWEN_SPLIT = (
    r"(?i:'s|'t|'re|'ve|'m|'ll|'d)|[^\r\n\p{L}\p{N}]?\p{L}+|\p{N}| ?[^\s\p{L}\p{N}]+[\r\n]*"
    r"|\s*[\r\n]+|\s+(?!\S)|\s+"
)

# One user message and the start of a reply with thinking left on: what the released
# checkpoint's own template writes for the call the pipeline makes (`enable_thinking=True`).
# `prompts.json` holds the released template's output, which the port's formatting is checked
# against.
CHAT_TEMPLATE = (
    "{%- for message in messages %}"
    "{{- '<|im_start|>' + message.role + '\\n' + message.content + '<|im_end|>' + '\\n' }}"
    "{%- endfor %}"
    "{%- if add_generation_prompt %}"
    "{{- '<|im_start|>assistant\\n' }}"
    "{%- if enable_thinking is defined and enable_thinking is false %}"
    "{{- '<think>\\n\\n</think>\\n\\n' }}"
    "{%- endif %}"
    "{%- endif %}"
)

CORPUS = [
    "a red circle on a white table, 35mm photo",
    "a watercolor painting of a lighthouse at dawn",
    "the quick brown fox jumps over the lazy dog",
    "an astronaut riding a horse on the moon, highly detailed",
    "a bowl of ramen with a soft egg, studio lighting",
    "user assistant think system",
]

PROMPTS = [
    "a red circle on a white table, 35mm photo",
    "A lighthouse on a cliff at dawn.\nWatercolor, soft light — \"quiet\" & <calm>",
    "猫が窓辺で眠っている 🐈",
]


# --- The model -----------------------------------------------------------------------------


def randomize(module: nn.Module, key_seed: int) -> None:
    """Gives every tensor a value of its own: the modules start their normalization weights at
    one, their biases and padding tokens at zero, and an answer would not notice a weight like
    that going missing or to the wrong place."""
    mx.random.seed(key_seed)
    updates = []
    for name, value in tree_flatten(module.parameters()):
        leaf = name.rsplit(".", 1)[-1]
        if value.ndim == 1 and leaf == "weight":
            new = 1.0 + 0.2 * mx.random.normal(value.shape)
        elif value.ndim == 1:
            new = 0.1 * mx.random.normal(value.shape)
        elif leaf.endswith("pad_token"):
            new = mx.random.normal(value.shape)
        else:
            fan_in = int(np.prod(value.shape[1:]))
            new = mx.random.normal(value.shape) * (0.6 / np.sqrt(fan_in))
        updates.append((name, new.astype(mx.float32)))
    module.update(tree_unflatten(updates))
    mx.eval(module.parameters())


def tiny_decoder() -> Decoder:
    """mflux's Z-Image decoder, which is built at the released sizes, at the fixture's."""
    channels = list(reversed(VAE_BLOCKS))
    decoder = Decoder.__new__(Decoder)
    nn.Module.__init__(decoder)
    decoder.conv_in = ConvIn(in_channels=16, out_channels=channels[0])
    decoder.mid_block = UNetMidBlock(channels=channels[0])
    decoder.up_blocks = [
        UpDecoderBlock(
            in_channels=channels[max(level - 1, 0)],
            out_channels=channels[level],
            num_layers=3,
            add_upsample=level < len(channels) - 1,
        )
        for level in range(len(channels))
    ]
    decoder.conv_norm_out = ConvNormOut(channels=channels[-1])
    decoder.conv_out = ConvOut(in_channels=channels[-1], out_channels=3)
    return decoder


def build_models() -> tuple[ZImageTransformer, VAE, TextEncoder]:
    transformer = ZImageTransformer(
        patch_size=2,
        f_patch_size=1,
        in_channels=TRANSFORMER["in_channels"],
        dim=TRANSFORMER["dim"],
        n_layers=TRANSFORMER["n_layers"],
        n_refiner_layers=TRANSFORMER["n_refiner_layers"],
        n_heads=TRANSFORMER["n_heads"],
        norm_eps=TRANSFORMER["norm_eps"],
        qk_norm=True,
        cap_feat_dim=TRANSFORMER["cap_feat_dim"],
        rope_theta=TRANSFORMER["rope_theta"],
        t_scale=TRANSFORMER["t_scale"],
        axes_dims=TRANSFORMER["axes_dims"],
        axes_lens=TRANSFORMER["axes_lens"],
    )
    vae = VAE.__new__(VAE)
    nn.Module.__init__(vae)
    vae.decoder = tiny_decoder()
    vae.decode_mode = VAEBlockDecoder.LOW_MEMORY  # as ZImageInitializer sets it
    text_encoder = TextEncoder(
        vocab_size=TEXT["vocab_size"],
        hidden_size=TEXT["hidden_size"],
        num_hidden_layers=TEXT["num_hidden_layers"],
        num_attention_heads=TEXT["num_attention_heads"],
        num_key_value_heads=TEXT["num_key_value_heads"],
        intermediate_size=TEXT["intermediate_size"],
        head_dim=TEXT["head_dim"],
        rope_theta=TEXT["rope_theta"],
        rms_norm_eps=TEXT["rms_norm_eps"],
    )
    # mflux gives the text encoder's query and key norms MLX's default epsilon, 1e-5; the
    # checkpoint's config, and transformers' Qwen3, use `rms_norm_eps`. The port follows the
    # checkpoint.
    for layer in text_encoder.layers:
        layer.self_attn.q_norm.eps = TEXT["rms_norm_eps"]
        layer.self_attn.k_norm.eps = TEXT["rms_norm_eps"]
    return transformer, vae, text_encoder


def inverse(mapping) -> dict[str, tuple[str, bool]]:
    """mflux's weight mapping read backwards: for each of its parameter patterns, the name in
    the checkpoint and whether the tensor is a convolution's, kept transposed."""
    out = {}
    for target in mapping:
        out[target.to_pattern] = (target.from_pattern[0], target.transform is not None)
    return out


def to_checkpoint_names(component: str, module: nn.Module) -> dict[str, mx.array]:
    """The module's tensors under the names, and in the layouts, the published checkpoint
    uses: the inverse of mflux's mapping, which `load_models` then applies."""
    mapping = {
        "transformer": ZImageWeightMapping.get_transformer_mapping(),
        "vae": ZImageWeightMapping.get_vae_mapping(),
        "text_encoder": ZImageWeightMapping.get_text_encoder_mapping(),
    }[component]
    patterns = inverse(mapping)
    out = {}
    for name, value in tree_flatten(module.parameters()):
        if component == "vae" and not name.startswith("decoder."):
            continue
        if component == "text_encoder" and name.startswith("rotary_emb."):
            continue
        found = None
        for to_pattern, (from_pattern, transposed) in patterns.items():
            regex = "^" + to_pattern.replace(".", r"\.")
            for placeholder in ("{layer}", "{block}", "{res}", "{i}"):
                regex = regex.replace(placeholder, r"(\d+)")
            import re

            match = re.match(regex + "$", name)
            if match is None:
                continue
            numbers = iter(match.groups())
            source = from_pattern
            for placeholder in ("{layer}", "{block}", "{res}", "{i}"):
                while placeholder in source:
                    source = source.replace(placeholder, next(numbers), 1)
            found = (source, transposed)
            break
        assert found is not None, f"{component}: no checkpoint name for {name}"
        source, transposed = found
        if transposed:
            value = value.transpose(0, 3, 1, 2)  # MLX keeps (out, h, w, in); the file (out, in, h, w)
        out[source] = value
    return out


def write_checkpoint(out: Path) -> None:
    if out.exists():
        shutil.rmtree(out)
    for name in ("transformer", "vae", "text_encoder", "scheduler", "tokenizer"):
        (out / name).mkdir(parents=True)
    TEXT["vocab_size"] = write_tokenizer(out / "tokenizer")

    transformer, vae, text_encoder = build_models()
    randomize(transformer, SEED)
    randomize(vae, SEED + 1)
    randomize(text_encoder, SEED + 2)

    def dump(path: Path, value: dict) -> None:
        path.write_text(json.dumps(value, indent=2) + "\n")

    dump(
        out / "model_index.json",
        {
            "_class_name": "ZImagePipeline",
            "scheduler": ["diffusers", "FlowMatchEulerDiscreteScheduler"],
            "text_encoder": ["transformers", "Qwen3Model"],
            "tokenizer": ["transformers", "Qwen2Tokenizer"],
            "transformer": ["diffusers", "ZImageTransformer2DModel"],
            "vae": ["diffusers", "AutoencoderKL"],
        },
    )
    dump(
        out / "scheduler" / "scheduler_config.json",
        {
            "_class_name": "FlowMatchEulerDiscreteScheduler",
            "num_train_timesteps": 1000,
            "use_dynamic_shifting": False,
            "shift": SHIFT,
        },
    )
    dump(out / "transformer" / "config.json", {"_class_name": "ZImageTransformer2DModel", **TRANSFORMER})
    dump(
        out / "vae" / "config.json",
        {
            "_class_name": "AutoencoderKL",
            "act_fn": "silu",
            "block_out_channels": list(VAE_BLOCKS),
            "down_block_types": ["DownEncoderBlock2D"] * 4,
            "force_upcast": True,
            "in_channels": 3,
            "latent_channels": 16,
            "latents_mean": None,
            "latents_std": None,
            "layers_per_block": 2,
            "mid_block_add_attention": True,
            "norm_num_groups": 32,
            "out_channels": 3,
            "sample_size": 64,
            "scaling_factor": SCALING_FACTOR,
            "shift_factor": SHIFT_FACTOR,
            "up_block_types": ["UpDecoderBlock2D"] * 4,
            "use_post_quant_conv": False,
            "use_quant_conv": False,
        },
    )
    dump(
        out / "text_encoder" / "config.json",
        {
            "architectures": ["Qwen3ForCausalLM"],
            "model_type": "qwen3",
            "hidden_act": "silu",
            "tie_word_embeddings": True,
            **{k: v for k, v in TEXT.items()},
        },
    )

    # In two files with an index, as the released transformer is (in three).
    weights = to_checkpoint_names("transformer", transformer)
    first = {k: v for k, v in weights.items() if not k.startswith("layers.")}
    second = {k: v for k, v in weights.items() if k not in first}
    shards = {
        "diffusion_pytorch_model-00001-of-00002.safetensors": first,
        "diffusion_pytorch_model-00002-of-00002.safetensors": second,
    }
    for name, tensors in shards.items():
        mx.save_safetensors(str(out / "transformer" / name), tensors, metadata={"format": "pt"})
    dump(
        out / "transformer" / "diffusion_pytorch_model.safetensors.index.json",
        {"metadata": {}, "weight_map": {k: name for name, tensors in shards.items() for k in sorted(tensors)}},
    )
    # The released file also holds the encoder, which the port leaves on disk. A few tensors
    # stand for it here, so that leaving them out is tested: they are not the reference's.
    decoder = to_checkpoint_names("vae", vae)
    unread = {
        "encoder.conv_in.weight": mx.random.normal((128, 3, 3, 3)),
        "encoder.conv_in.bias": mx.random.normal((128,)),
    }
    mx.save_safetensors(
        str(out / "vae" / "diffusion_pytorch_model.safetensors"),
        {**decoder, **unread},
        metadata={"format": "pt"},
    )
    # In two files with an index, as the released text encoder is (in three), with the last
    # layer and the final norm, which the pipeline never reads.
    text = to_checkpoint_names("text_encoder", text_encoder)
    text_first = {k: v for k, v in text.items() if not k.startswith("model.layers.") or int(k.split(".")[2]) < 3}
    text_second = {k: v for k, v in text.items() if k not in text_first}
    text_shards = {"model-00001-of-00002.safetensors": text_first, "model-00002-of-00002.safetensors": text_second}
    for name, tensors in text_shards.items():
        mx.save_safetensors(str(out / "text_encoder" / name), tensors, metadata={"format": "pt"})
    dump(
        out / "text_encoder" / "model.safetensors.index.json",
        {"metadata": {}, "weight_map": {k: name for name, tensors in text_shards.items() for k in sorted(tensors)}},
    )

    # What the port reads of all this: the transformer, the decoder, and the text encoder up
    # to the hidden state that is used.
    def size(tensors: dict) -> int:
        return sum(v.nbytes for v in tensors.values())

    depth = TEXT["num_hidden_layers"] - 1
    text_read = {
        k: v
        for k, v in text.items()
        if k == "model.embed_tokens.weight" or (k.startswith("model.layers.") and int(k.split(".")[2]) < depth)
    }
    dump(
        out / "sizes.json",
        {
            "stored_bytes": size(weights) + size(decoder) + size(unread) + size(text),
            "loaded_bytes": size(weights) + size(decoder) + size(text_read),
        },
    )


def write_tokenizer(out: Path) -> int:
    """Writes a small tokenizer and returns the size of its vocabulary."""
    from tokenizers import Regex, Tokenizer, decoders, models, normalizers, pre_tokenizers, processors, trainers
    from transformers import PreTrainedTokenizerFast

    # The parts of the released tokenizer.json around its vocabulary, as they are there.
    tokenizer = Tokenizer(models.BPE())
    tokenizer.normalizer = normalizers.NFC()
    tokenizer.pre_tokenizer = pre_tokenizers.Sequence(
        [
            pre_tokenizers.Split(Regex(QWEN_SPLIT), behavior="isolated"),
            pre_tokenizers.ByteLevel(add_prefix_space=False, use_regex=False),
        ]
    )
    tokenizer.post_processor = processors.ByteLevel(add_prefix_space=False, trim_offsets=False, use_regex=False)
    tokenizer.decoder = decoders.ByteLevel(add_prefix_space=False, trim_offsets=False, use_regex=False)
    trainer = trainers.BpeTrainer(
        vocab_size=300,
        initial_alphabet=pre_tokenizers.ByteLevel.alphabet(),
        special_tokens=[],
        show_progress=False,
    )
    tokenizer.train_from_iterator(CORPUS, trainer)
    tokenizer.add_special_tokens(SPECIAL_TOKENS)
    wrapped = PreTrainedTokenizerFast(
        tokenizer_object=tokenizer,
        pad_token="<|endoftext|>",
        eos_token="<|im_end|>",
        additional_special_tokens=["<|im_start|>", "<|im_end|>"],
        model_max_length=131072,
        chat_template=CHAT_TEMPLATE,
    )
    wrapped.save_pretrained(str(out))
    # The released checkpoint names its tokenizer class, and the app reads it.
    config_path = out / "tokenizer_config.json"
    config = json.loads(config_path.read_text())
    config["tokenizer_class"] = "Qwen2Tokenizer"
    config_path.write_text(json.dumps(config, indent=2) + "\n")
    return tokenizer.get_vocab_size()


def load_models(directory: Path, precision: mx.Dtype) -> tuple[ZImageTransformer, VAE, TextEncoder]:
    """Builds the reference's modules and fills them from the files, by the reference's own
    mapping and at the precision the reference's loader would cast to."""
    TEXT["vocab_size"] = json.loads((directory / "text_encoder" / "config.json").read_text())["vocab_size"]
    transformer, vae, text_encoder = build_models()
    mappings = {
        "transformer": (transformer, ZImageWeightMapping.get_transformer_mapping()),
        "vae": (vae, ZImageWeightMapping.get_vae_mapping()),
        "text_encoder": (text_encoder, ZImageWeightMapping.get_text_encoder_mapping()),
    }
    for name, (module, mapping) in mappings.items():
        raw = {}
        for shard in sorted((directory / name).glob("*.safetensors")):
            raw.update(mx.load(str(shard)))
        raw = {k: v.astype(precision) for k, v in raw.items()}
        mapped = WeightMapper.apply_mapping(hf_weights=raw, mapping=mapping)
        before = dict(tree_flatten(module.parameters()))
        module.update(mapped, strict=False)
        after = dict(tree_flatten(module.parameters()))
        untouched = [k for k in after if after[k] is before[k] and not k.startswith("rotary_emb.")]
        assert not untouched, f"{name}: not loaded from the file: {untouched[:5]}"
    mx.eval(transformer.parameters(), vae.decoder.parameters(), text_encoder.parameters())
    return transformer, vae, text_encoder


# --- Diffusers, beside the reference -------------------------------------------------------


def diffusers_transformer(directory: Path):
    import torch
    from diffusers import ZImageTransformer2DModel

    return ZImageTransformer2DModel.from_pretrained(str(directory / "transformer"), torch_dtype=torch.float32).eval()


def diffusers_velocity(model, image: mx.array, time: float, caption: mx.array) -> np.ndarray:
    """What diffusers' transformer returns for one latent image `[16, 1, h, w]`, negated as the
    pipeline negates it."""
    import torch

    with torch.no_grad():
        out = model(
            [torch.from_numpy(np.array(image.astype(mx.float32)))],
            torch.tensor([time], dtype=torch.float32),
            [torch.from_numpy(np.array(caption.astype(mx.float32)))],
            return_dict=False,
        )[0]
    return -out[0].numpy()


def diffusers_schedule(steps: int, shift: float) -> tuple[np.ndarray, np.ndarray]:
    """The sigmas (with the final 0) and the timesteps of `ZImagePipeline.__call__`."""
    import torch
    from diffusers import FlowMatchEulerDiscreteScheduler
    from diffusers.pipelines.z_image.pipeline_z_image import get_default_z_image_sigmas

    scheduler = FlowMatchEulerDiscreteScheduler(num_train_timesteps=1000, use_dynamic_shifting=False, shift=shift)
    scheduler.set_timesteps(steps, device="cpu", sigmas=get_default_z_image_sigmas(steps), mu=0.5)
    return scheduler.sigmas.numpy().astype(np.float32), scheduler.timesteps.numpy().astype(np.float32)


# --- The answers ---------------------------------------------------------------------------


def language_tokenizer(directory: Path) -> LanguageTokenizer:
    definition = ZImageWeightDefinition.get_tokenizers()[0]
    raw = TokenizerLoader._load_raw_tokenizer(tokenizer_path=directory, tokenizer_class=definition.tokenizer_class)
    return LanguageTokenizer(
        tokenizer=raw,
        max_length=definition.max_length,
        padding=definition.padding,
        use_chat_template=definition.use_chat_template,
        chat_template_kwargs=definition.chat_template_kwargs or {},
        add_special_tokens=definition.add_special_tokens,
    )


def reference_pipeline(directory: Path, transformer, vae, text_encoder, precision: mx.Dtype) -> dict[str, mx.array]:
    """One image through the steps of `ZImagePipeline.__call__`: the prompt's features, the
    noise, diffusers' schedule, a step at a time with the latents in 32-bit floats and given
    to the transformer at the model's precision, the decode."""
    tokenizer = language_tokenizer(directory / "tokenizer")
    tokens = tokenizer.tokenize(prompt=PIPELINE["prompt"], max_length=MAX_TEXT)
    caption = PromptEncoder.encode_prompt(prompt=PIPELINE["prompt"], tokenizer=tokenizer, text_encoder=text_encoder)
    height, width = PIPELINE["height"], PIPELINE["width"]
    noise = mx.random.normal(shape=[16, 1, height // 8, width // 8], key=mx.random.key(PIPELINE["seed"]))
    sigmas, timesteps = diffusers_schedule(PIPELINE["steps"], SHIFT)
    out = {
        "pipeline.input_ids": tokens.input_ids.astype(mx.int32),
        "pipeline.attention_mask": tokens.attention_mask.astype(mx.int32),
        "pipeline.prompt_embeds": caption,
        "pipeline.noise": noise,
        "pipeline.sigmas": mx.array(sigmas),
        "pipeline.timesteps": mx.array(timesteps),
    }
    latents = noise
    for step in range(PIPELINE["steps"]):
        # The pipeline's own arithmetic: `(1000 - timestep) / 1000`, in 32-bit floats.
        time = mx.array((np.float32(1000) - timesteps[step : step + 1]) / np.float32(1000))
        velocity = transformer(x=latents.astype(precision), timestep=time, sigmas=None, cap_feats=caption)
        latents = latents + velocity.astype(mx.float32) * float(sigmas[step + 1] - sigmas[step])
        mx.eval(latents)
        out[f"pipeline.velocity_{step}"] = velocity
        out[f"pipeline.latents_{step}"] = latents
    decoded = VAEBlockDecoder.decode(vae=vae, latent=latents[:, 0][None], strips=True, resnet_norm_fp32=False)
    out["pipeline.decoded"] = decoded
    pixels = mx.clip(decoded.astype(mx.float32) / 2 + 0.5, 0, 1)
    pixels = (np.array(pixels[0].transpose(1, 2, 0)) * 255).round().astype(np.uint8)
    out["pipeline.image"] = mx.array(pixels)
    return out


def answers(directory: Path, precision: mx.Dtype) -> dict[str, mx.array]:
    ModelConfig.precision = precision
    transformer, vae, text_encoder = load_models(directory, precision)
    out: dict[str, mx.array] = {}
    mx.random.seed(SEED + 10)

    # The transformer alone: a grid that pads to a multiple of 32 tokens, and one that does not.
    reference = diffusers_transformer(directory) if precision == mx.float32 else None
    for name, (rows, cols, length) in {"padded": (6, 8, 7), "whole": (8, 16, 32)}.items():
        image = mx.random.normal((16, 1, rows, cols)).astype(precision)
        caption = (3.0 * mx.random.normal((length, TRANSFORMER["cap_feat_dim"]))).astype(precision)
        out[f"transformer.{name}.image"] = image
        out[f"transformer.{name}.caption"] = caption
        times = [0.0, 0.3875, 0.9995]
        out[f"transformer.{name}.times"] = mx.array(times, dtype=mx.float32)
        for index, time in enumerate(times):
            velocity = transformer(
                x=image, timestep=mx.array([time], dtype=mx.float32), sigmas=None, cap_feats=caption
            )
            mx.eval(velocity)
            out[f"transformer.{name}.velocity_{index}"] = velocity
            if reference is not None:
                theirs = diffusers_velocity(reference, image, time, caption)
                difference = np.abs(np.array(velocity) - theirs).max()
                assert difference < 2e-4, f"mflux and diffusers differ by {difference} ({name}, t={time})"

    # The decoder alone, in one strip and in several.
    latent = mx.random.normal((1, 16, 6, 8)).astype(precision)
    out["vae.latent"] = latent
    assert VAEBlockDecoder.STRIP_ROWS == 128 and VAEBlockDecoder.ATTENTION_CHUNK == 4096
    out["vae.decoded"] = VAEBlockDecoder.decode(vae=vae, latent=latent, strips=True, resnet_norm_fp32=False)
    mx.eval(out)
    VAEBlockDecoder.STRIP_ROWS, VAEBlockDecoder.ATTENTION_CHUNK = 5, 7
    out["vae.decoded_strips"] = VAEBlockDecoder.decode(vae=vae, latent=latent, strips=True, resnet_norm_fp32=False)
    mx.eval(out)
    VAEBlockDecoder.STRIP_ROWS, VAEBlockDecoder.ATTENTION_CHUNK = 128, 4096

    # The text encoder alone.
    rng = np.random.default_rng(SEED + 11)
    ids = rng.integers(0, TEXT["vocab_size"], size=(1, 23)).astype(np.int32)
    out["text.input_ids"] = mx.array(ids)
    out["text.hidden"] = text_encoder(mx.array(ids), mx.ones((1, 23), dtype=mx.int32))[0]
    mx.eval(out)

    # The noise a seed gives, in 32-bit floats.
    def noise(seed: int, height: int, width: int) -> mx.array:
        return mx.random.normal(shape=[16, 1, height // 8, width // 8], key=mx.random.key(seed))

    out["noise.small_seed7"] = noise(7, 48, 64)
    large_seed = 0xDEADBEEFCAFE
    out["noise.large_seed"] = mx.array([large_seed >> 32, large_seed & 0xFFFFFFFF], dtype=mx.uint32)
    out["noise.small_large_seed"] = noise(large_seed, 48, 64)
    out["noise.full_seed42_every_997th"] = noise(42, 1024, 1024).reshape(-1)[::997]
    # mflux's own noise is these numbers, rounded to the model's precision.
    assert mx.array_equal(
        ZImageLatentCreator.create_noise(7, 48, 64), out["noise.small_seed7"].astype(ModelConfig.precision)
    )

    out.update(reference_pipeline(directory, transformer, vae, text_encoder, precision))
    mx.eval(out)
    return out


def write_schedules(path: Path) -> None:
    cases = []
    for steps, shift in [(8, 3.0), (9, 3.0), (1, 3.0), (3, 3.0), (4, 1.0), (50, 3.0), (8, 6.0)]:
        sigmas, timesteps = diffusers_schedule(steps, shift)
        cases.append(
            {
                "steps": steps,
                "shift": shift,
                "sigmas": [float(x) for x in sigmas],
                "timesteps": [float(x) for x in timesteps],
            }
        )
    path.write_text(json.dumps({"cases": cases}, indent=1) + "\n")


def write_prompts(path: Path, tokenizer_directory: Path, tiny: Path) -> None:
    """What the released tokenizer makes of a few prompts, through the reference's own path."""
    released, small = language_tokenizer(tokenizer_directory), language_tokenizer(tiny / "tokenizer")
    long_prompt = " ".join(["a very long description of a quiet harbour at night,"] * 80)
    cases = []
    for prompt in PROMPTS + [long_prompt]:
        formatted = released.tokenizer.apply_chat_template(
            [{"role": "user", "content": prompt}],
            tokenize=False,
            add_generation_prompt=True,
            **released.chat_template_kwargs,
        )
        case = {"prompt": prompt, "formatted": formatted}
        for name, tokenizer in (("released", released), ("tiny", small)):
            tokens = tokenizer.tokenize(prompt=prompt, max_length=MAX_TEXT)
            ids = np.array(tokens.input_ids)[0]
            mask = np.array(tokens.attention_mask)[0]
            assert ids.shape == (MAX_TEXT,) and mask[: int(mask.sum())].all()
            case[f"{name}_ids"] = [int(x) for x in ids[: int(mask.sum())]]
        cases.append(case)
    path.write_text(json.dumps({"max_length": MAX_TEXT, "cases": cases}, indent=1, ensure_ascii=False) + "\n")


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--out", type=Path, default=Path(__file__).resolve().parent)
    parser.add_argument("--tokenizer", type=Path, default=None)
    parser.add_argument("--keep-model", action="store_true", help="answer for the model already in tiny/")
    args = parser.parse_args()

    tiny = args.out / "tiny"
    ModelConfig.precision = mx.float32
    if not args.keep_model:
        write_checkpoint(tiny)

    mx.save_safetensors(str(tiny / "expected.safetensors"), answers(tiny, mx.float32))
    low = answers(tiny, mx.bfloat16)
    # safetensors readers differ on bfloat16; the numbers are exact in float32.
    low = {k: (v.astype(mx.float32) if v.dtype == mx.bfloat16 else v) for k, v in low.items()}
    mx.save_safetensors(str(tiny / "expected_bf16.safetensors"), low)
    ModelConfig.precision = mx.bfloat16

    write_schedules(args.out / "schedules.json")
    if args.tokenizer is not None:
        write_prompts(args.out / "prompts.json", args.tokenizer, tiny)

    total = sum(f.stat().st_size for f in args.out.rglob("*") if f.is_file())
    print(f"wrote {args.out} ({total / 1e6:.1f} MB)", file=sys.stderr)


if __name__ == "__main__":
    main()
