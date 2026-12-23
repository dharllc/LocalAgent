"""Makes the FLUX.2 klein fixtures: a small random model and the reference's answers for it.

The reference is mflux (github.com/filipstrand/mflux, MIT), the MLX implementation that runs
`black-forest-labs/FLUX.2-klein-4B` on a Mac. This script needs an environment with mflux
installed and nothing else of note (the fixtures here were made with mflux 0.24.0 at commit
d39c963, MLX 0.32.2, transformers 5.24.0, tokenizers 0.23.3, on the GPU of an M3 Max; torch
is not needed):

    python -I make_fixtures.py                       # the model, then the reference's answers
    python -I make_fixtures.py --tokenizer DIR       # also prompts.json, from the released tokenizer
    python -I make_fixtures.py --out DIR             # somewhere other than beside this script

`--tokenizer` names the `tokenizer/` folder of the released checkpoint. Without it
`prompts.json` is left as it is.

It writes, beside this script:

  tiny/                 A checkpoint in the layout and tensor names the model is published in
                        (`model_index.json`, `scheduler/`, `transformer/`, `vae/`,
                        `text_encoder/`, `tokenizer/`), with random weights in float32:
                          transformer   2 double-stream and 3 single-stream blocks, 32 wide
                                        (2 heads of 16), text features 48 wide
                          vae           the encoder and the decoder, channels 32/32/64/64,
                                        with the latent batch-norm statistics
                          text_encoder  a Qwen3 decoder of 28 layers, 16 wide (2 heads over 1
                                        key/value head), so that hidden layers 9, 18 and 27
                                        exist as they do in the released model
                          tokenizer     a byte-level BPE of 303 tokens, split as the released
                                        tokenizer splits, with the special tokens the prompt
                                        format uses
  tiny/sizes.json       the bytes of tensors in the checkpoint, and of those the port reads
  tiny/expected.safetensors       the reference's answers in float32 (below)
  tiny/expected_bf16.safetensors  the same answers with the weights rounded to bfloat16 and
                                  the model run in bfloat16, as the released one is
  references/           pictures a new image starts from, made here (`write_references`), and
                        what the reference reads each as (below)
  schedules.json        the reference's sigmas and timesteps for several sizes and step counts
  prompts.json          what the released tokenizer's chat template makes of a few prompts,
                        and their tokens (only with --tokenizer)

Every answer is computed by mflux's own modules, loaded from exactly the bytes in `tiny/`
through mflux's own weight mapping (`Flux2WeightMapping`), so the tensor names and the
layout of the convolutions are checked too.

The weights of the transformer, the decoder and the text encoder are the ones they were
before the checkpoint had an encoder (`write_checkpoint` draws them as it did), so every
answer below but those of the encoder and the edit is what it was. The answers:

  transformer.*   The predicted velocity for latents on a 3 by 4 grid and 7 text tokens, at
                  three timesteps (1000, 612.5 and 0.5, which the reference reads as 500).
                  `velocity_reference_epsilon` is the first of them from mflux unmodified:
                  see QK_NORM_EPS below.
  vae.*           The decode of packed latents on a 3 by 4 grid (a 48 by 64 image), by the
                  reference's low-memory decoder: in one strip, and in strips of 5 rows with
                  the attention's queries in chunks of 7.
  text.*          The stacked hidden states (layers 9, 18, 27) for 512 tokens of which 23 are
                  real and the rest padding, and for 40 tokens with no padding.
  noise.*         The starting latents for a seed: all of them at 48 by 64, and every 997th
                  number at 1024 by 1024.
  pipeline.*      One image through the reference's own `Flux2Klein.generate_image`: 64 by
                  48 pixels, 3 steps, seed 7. The tokens, the prompt embedding, the noise, the
                  velocity and the latents of every step, the decoded image and its pixels.
  encoder.*       The encoder alone (`Flux2VAE.encode`, the mean of what it makes) on a
                  random picture of 64 by 48 pixels, given in 32-bit floats as the pipeline
                  gives one (`ImageUtil.to_array`).
  reference.*     The pictures of `references/` the edits start from, as the reference reads
                  them (`input_<n>`: `prepare_reference_image` and `to_array`), and what they
                  become for the transformer (`prepare_reference_image_conditioning`): the
                  packed, normalized tokens of both, and where each is.
  edit.*          One image through the reference's own `Flux2KleinEdit.generate_image`,
                  started from `portrait.png` (53 by 71 pixels, read at 48 by 64): 64 by 48
                  pixels, 3 steps, seed 7. The same stages as `pipeline.*`, with the
                  reference's tokens and their positions.
  edit2.*         The same, started from `portrait.png` and `wide.png` (90 by 40 pixels with
                  transparency, read at 80 by 32). The prompt is the first edit's, so its
                  tokens and features are kept only there.

`references/` holds the pictures, as PNG files, and `references/expected.safetensors` what
the reference reads each as, which needs no model: `loaded.<name>`, the picture's colours as
`ImageUtil.load_image` gives them (laid over white where it is not opaque), and
`prepared.<name>`, the picture once scaled to at most a megapixel and cut to multiples of 16
(`_Flux2KleinEditHelpers.prepare_reference_image`). `large.png` is 1030 by 1020 pixels, so it
is scaled down; of it, every 61st byte of the prepared picture is kept, and the sum of all
its bytes.
`references/sizes.json` is the size the reference scales pictures of other sizes to, the
size it reads them at, and where it cuts them.
"""

from __future__ import annotations

import argparse
import json
import shutil
import sys
from pathlib import Path

import mlx.core as mx
import numpy as np
import PIL.Image
from mlx import nn
from mlx.utils import tree_flatten

from mflux.callbacks.callback_registry import CallbackRegistry
from mflux.models.common.compute_precision import ComputePrecision
from mflux.models.common.config.config import Config
from mflux.models.common.config.model_config import ModelConfig
from mflux.models.common.schedulers.flow_match_euler_discrete_scheduler import FlowMatchEulerDiscreteScheduler
from mflux.models.common.tokenizer.tokenizer import LanguageTokenizer
from mflux.models.common.tokenizer.tokenizer_loader import TokenizerLoader
from mflux.models.common.vae.block_decoder import VAEBlockDecoder
from mflux.models.common.vae.vae_util import VAEUtil
from mflux.models.common.weights.mapping.weight_mapper import WeightMapper
from mflux.models.flux2.latent_creator.flux2_latent_creator import Flux2LatentCreator
from mflux.models.flux2.model.flux2_text_encoder.prompt_encoder import Flux2PromptEncoder
from mflux.models.flux2.model.flux2_text_encoder.qwen3_text_encoder import Qwen3TextEncoder
from mflux.models.flux2.model.flux2_transformer.transformer import Flux2Transformer
from mflux.models.flux2.model.flux2_vae.encoder.encoder import Flux2Encoder
from mflux.models.flux2.model.flux2_vae.vae import Flux2VAE
from mflux.models.flux2.variants.edit.flux2_klein_edit import Flux2KleinEdit
from mflux.models.flux2.variants.edit.flux2_klein_edit_helpers import _Flux2KleinEditHelpers
from mflux.models.flux2.variants.txt2img.flux2_klein import Flux2Klein
from mflux.models.flux2.weights.flux2_weight_definition import Flux2KleinWeightDefinition
from mflux.models.flux2.weights.flux2_weight_mapping import Flux2WeightMapping
from mflux.utils.image_util import ImageUtil

SEED = 20261121

# The checkpoint's own number for every epsilon of the transformer (`eps` in
# transformer/config.json). Black Forest Labs' code and diffusers use it in the
# normalization of queries and keys as well; mflux writes 1e-5 there. The port follows the
# checkpoint, so the reference modules are given the checkpoint's number before they answer.
# `transformer.velocity_reference_epsilon` is the answer of mflux as it is.
QK_NORM_EPS = 1e-6
MFLUX_QK_NORM_EPS = 1e-5

TRANSFORMER = dict(
    patch_size=1,
    in_channels=128,
    out_channels=None,
    num_layers=2,
    num_single_layers=3,
    attention_head_dim=16,
    num_attention_heads=2,
    joint_attention_dim=48,
    timestep_guidance_channels=64,
    mlp_ratio=3.0,
    axes_dims_rope=(4, 4, 4, 4),
    rope_theta=2000,
    guidance_embeds=False,
)

VAE_BLOCKS = (32, 32, 64, 64)

# The vocabulary is the tokenizer's, whatever size its training reaches (`write_tokenizer`).
TEXT = dict(
    vocab_size=0,
    hidden_size=16,
    num_hidden_layers=28,
    num_attention_heads=2,
    num_key_value_heads=1,
    intermediate_size=32,
    max_position_embeddings=40960,
    rope_theta=1000000.0,
    rms_norm_eps=1e-6,
    head_dim=8,
    attention_bias=False,
)

# What the released pipeline uses: 512 tokens at most, and these hidden layers
# (`Flux2Klein._encode_prompt_pair` in mflux, the defaults of diffusers' Flux2KleinPipeline).
MAX_TEXT = 512
HIDDEN_LAYERS = (9, 18, 27)

PIPELINE = dict(prompt="a red circle on a white table, 35mm photo", seed=7, width=64, height=48, steps=3)

# An image that starts from pictures: the same size, seed and steps, another prompt.
EDIT = dict(prompt="make the circle blue and put a small yellow star beside it", seed=7, width=64, height=48, steps=3)

# The pictures of `references/` (`write_references`), by name: width, height and what they
# are. `portrait` and `wide` are what the edits start from; all are read alone as well.
PICTURES = {
    # Random colours, read at 48 by 64: cut by 2 columns on the left and 3 rows at the top.
    "portrait": (53, 71, "RGB"),
    # Random colours over every opacity from none to full, read at 80 by 32.
    "wide": (90, 40, "RGBA"),
    # Grey, as a PNG of one channel, read at 16 by 32.
    "grey": (20, 36, "L"),
    # Over a megapixel: scaled to 1029 by 1019, then read at 1024 by 1008.
    "large": (1030, 1020, "RGB"),
}
EDIT_PICTURES = ["portrait", "wide"]

# Sizes of picture whose scaling and cutting `references/sizes.json` records.
REFERENCE_SIZES = [
    (53, 71), (90, 40), (20, 36), (1030, 1020), (1024, 1024), (1025, 1024), (1024, 1025), (1040, 1008),
    (1200, 900), (4032, 3024), (3024, 4032), (1920, 1080), (1080, 1920), (2048, 1365), (3000, 1000),
    (8000, 6000), (16, 16), (17, 31), (100, 15), (100_000, 16),
]  # fmt: skip

SPECIAL_TOKENS = ["<|endoftext|>", "<|im_start|>", "<|im_end|>"]

# How the released tokenizer splits text before its merges: among other things, a digit at a
# time.
QWEN_SPLIT = (
    r"(?i:'s|'t|'re|'ve|'m|'ll|'d)|[^\r\n\p{L}\p{N}]?\p{L}+|\p{N}| ?[^\s\p{L}\p{N}]+[\r\n]*"
    r"|\s*[\r\n]+|\s+(?!\S)|\s+"
)

# One user message and the start of a reply with thinking switched off: what the released
# checkpoint's own template writes for the call the pipeline makes. `prompts.json` holds the
# released template's output, which the port's formatting is checked against.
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
    "",
    "猫が窓辺で眠っている 🐈",
]


# --- The model -----------------------------------------------------------------------------


def randomize(module: nn.Module, key_seed: int) -> None:
    """Gives every tensor a value of its own: the modules start their normalization weights at
    one and their biases at zero, and an answer would not notice a weight like that going
    missing or to the wrong place."""
    mx.random.seed(key_seed)
    updates = []
    for name, value in tree_flatten(module.parameters()):
        leaf = name.rsplit(".", 1)[-1]
        if leaf == "running_var":
            new = mx.random.uniform(0.5, 1.5, value.shape)
        elif leaf == "running_mean":
            new = 0.3 * mx.random.normal(value.shape)
        elif value.ndim == 1 and leaf == "weight":
            new = 1.0 + 0.2 * mx.random.normal(value.shape)
        elif value.ndim == 1:
            new = 0.1 * mx.random.normal(value.shape)
        elif leaf == "inv_freq":
            continue
        else:
            # The size the modules start their weights at. Larger, and 28 random layers
            # amplify the last bit of a 32-bit float into the fourth decimal.
            fan_in = int(np.prod(value.shape[1:]))
            new = mx.random.normal(value.shape) * (0.6 / np.sqrt(fan_in))
        updates.append((name, new.astype(mx.float32)))
    from mlx.utils import tree_unflatten

    module.update(tree_unflatten(updates))
    mx.eval(module.parameters())


def build_models(small_encoder: bool = True) -> tuple[Flux2Transformer, Flux2VAE, Qwen3TextEncoder]:
    """The reference's modules at the fixture's sizes.

    mflux builds its autoencoder's encoder at the released sizes whatever its decoder's
    (`Flux2VAE.__init__`); the checkpoint's config gives both halves the same channels, and
    the fixture's encoder is as small as its decoder. `small_encoder=False` leaves mflux's own,
    which `write_checkpoint` draws random numbers for first, as it did before the fixture had
    an encoder, so that the other weights stay what they were."""
    transformer = Flux2Transformer(**TRANSFORMER)
    vae = Flux2VAE(decoder_block_out_channels=VAE_BLOCKS)
    vae.decode_mode = VAEBlockDecoder.LOW_MEMORY  # as Flux2Initializer sets it
    if small_encoder:
        vae.encoder = Flux2Encoder(block_out_channels=VAE_BLOCKS)
    text_encoder = Qwen3TextEncoder(**TEXT)
    return transformer, vae, text_encoder


def set_qk_epsilon(transformer: Flux2Transformer, eps: float) -> None:
    for block in transformer.transformer_blocks:
        for norm in (block.attn.norm_q, block.attn.norm_k, block.attn.norm_added_q, block.attn.norm_added_k):
            norm.eps = eps
    for block in transformer.single_transformer_blocks:
        block.attn.norm_q.eps = eps
        block.attn.norm_k.eps = eps


def to_checkpoint_names(component: str, module: nn.Module) -> dict[str, mx.array]:
    """The module's tensors under the names, and in the layouts, the published checkpoint
    uses: the inverse of mflux's mapping, which `load_models` then applies."""
    out = {}
    for name, value in tree_flatten(module.parameters()):
        if component == "transformer":
            name = name.replace("time_guidance_embed.linear_", "time_guidance_embed.timestep_embedder.linear_")
            if name.startswith("transformer_blocks.") and name.endswith(".attn.to_out.weight"):
                name = name.replace(".attn.to_out.weight", ".attn.to_out.0.weight")
        elif component == "vae":
            name = name.replace(".attentions.0.to_out.", ".attentions.0.to_out.0.")
            if value.ndim == 4:
                value = value.transpose(0, 3, 1, 2)  # MLX keeps (out, h, w, in); the file (out, in, h, w)
        elif component == "text_encoder":
            if name.startswith("rotary_emb."):
                continue
            name = "model." + name
        out[name] = value
    return out


def write_checkpoint(out: Path) -> None:
    if out.exists():
        shutil.rmtree(out)
    for name in ("transformer", "vae", "text_encoder", "scheduler", "tokenizer"):
        (out / name).mkdir(parents=True)
    TEXT["vocab_size"] = write_tokenizer(out / "tokenizer")

    transformer, vae, text_encoder = build_models(small_encoder=False)
    randomize(transformer, SEED)
    # With mflux's own encoder in place, as before the fixture had one: the same random numbers
    # reach the decoder, `quant_conv` and the statistics. The small encoder gets its own.
    randomize(vae, SEED + 1)
    vae.encoder = Flux2Encoder(block_out_channels=VAE_BLOCKS)
    randomize(vae.encoder, SEED + 3)
    randomize(text_encoder, SEED + 2)

    def dump(path: Path, value: dict) -> None:
        path.write_text(json.dumps(value, indent=2) + "\n")

    dump(
        out / "model_index.json",
        {
            "_class_name": "Flux2KleinPipeline",
            "is_distilled": True,
            "scheduler": ["diffusers", "FlowMatchEulerDiscreteScheduler"],
            "text_encoder": ["transformers", "Qwen3ForCausalLM"],
            "tokenizer": ["transformers", "Qwen2TokenizerFast"],
            "transformer": ["diffusers", "Flux2Transformer2DModel"],
            "vae": ["diffusers", "AutoencoderKLFlux2"],
        },
    )
    dump(
        out / "scheduler" / "scheduler_config.json",
        {
            "_class_name": "FlowMatchEulerDiscreteScheduler",
            "base_image_seq_len": 256,
            "base_shift": 0.5,
            "max_image_seq_len": 4096,
            "max_shift": 1.15,
            "num_train_timesteps": 1000,
            "shift": 3.0,
            "shift_terminal": None,
            "time_shift_type": "exponential",
            "use_dynamic_shifting": True,
        },
    )
    dump(
        out / "transformer" / "config.json",
        {
            "_class_name": "Flux2Transformer2DModel",
            **{k: (list(v) if isinstance(v, tuple) else v) for k, v in TRANSFORMER.items()},
            "eps": QK_NORM_EPS,
        },
    )
    dump(
        out / "vae" / "config.json",
        {
            "_class_name": "AutoencoderKLFlux2",
            "act_fn": "silu",
            "batch_norm_eps": 0.0001,
            "block_out_channels": list(VAE_BLOCKS),
            "in_channels": 3,
            "latent_channels": 32,
            "layers_per_block": 2,
            "mid_block_add_attention": True,
            "norm_num_groups": 32,
            "out_channels": 3,
            "patch_size": [2, 2],
            "use_post_quant_conv": True,
            "use_quant_conv": True,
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

    mx.save_safetensors(
        str(out / "transformer" / "diffusion_pytorch_model.safetensors"),
        to_checkpoint_names("transformer", transformer),
        metadata={"format": "pt"},
    )
    # The released file also holds a count the port has no use for, and leaves on disk.
    autoencoder = to_checkpoint_names("vae", vae)
    unread = {"bn.num_batches_tracked": mx.array(0, dtype=mx.int64)}
    mx.save_safetensors(
        str(out / "vae" / "diffusion_pytorch_model.safetensors"),
        {**autoencoder, **unread},
        metadata={"format": "pt"},
    )
    # In two files with an index, as the released text encoder is.
    text = to_checkpoint_names("text_encoder", text_encoder)
    first = {k: v for k, v in text.items() if not k.startswith("model.layers.") or int(k.split(".")[2]) < 14}
    second = {k: v for k, v in text.items() if k not in first}
    shards = {"model-00001-of-00002.safetensors": first, "model-00002-of-00002.safetensors": second}
    for name, tensors in shards.items():
        mx.save_safetensors(str(out / "text_encoder" / name), tensors, metadata={"format": "pt"})
    dump(
        out / "text_encoder" / "model.safetensors.index.json",
        {"metadata": {}, "weight_map": {k: name for name, tensors in shards.items() for k in sorted(tensors)}},
    )

    # What the port reads of all this: the transformer, the autoencoder, and the text encoder
    # up to the last hidden layer that is used.
    def size(tensors: dict) -> int:
        return sum(v.nbytes for v in tensors.values())

    last = max(HIDDEN_LAYERS)
    text_read = {
        k: v
        for k, v in text.items()
        if k == "model.embed_tokens.weight" or (k.startswith("model.layers.") and int(k.split(".")[2]) < last)
    }
    transformer_bytes = size(to_checkpoint_names("transformer", transformer))
    encoder_bytes = size({k: v for k, v in autoencoder.items() if k.startswith(("encoder.", "quant_conv."))})
    dump(
        out / "sizes.json",
        {
            "stored_bytes": transformer_bytes + size(autoencoder) + size(unread) + size(text),
            "loaded_bytes": transformer_bytes + size(autoencoder) + size(text_read),
            "encoder_bytes": encoder_bytes,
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


def load_models(directory: Path, precision: mx.Dtype) -> tuple[Flux2Transformer, Flux2VAE, Qwen3TextEncoder]:
    """Builds the reference's modules and fills them from the files, by the reference's own
    mapping and at the precision the reference's loader would cast to."""
    TEXT["vocab_size"] = json.loads((directory / "text_encoder" / "config.json").read_text())["vocab_size"]
    transformer, vae, text_encoder = build_models()
    mappings = {
        "transformer": (transformer, Flux2WeightMapping.get_transformer_mapping()),
        "vae": (vae, Flux2WeightMapping.get_vae_mapping()),
        "text_encoder": (text_encoder, Flux2WeightMapping.get_text_encoder_mapping()),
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
    set_qk_epsilon(transformer, QK_NORM_EPS)
    mx.eval(transformer.parameters(), vae.parameters(), text_encoder.parameters())
    return transformer, vae, text_encoder


# --- The answers ---------------------------------------------------------------------------


class Recorder:
    def __init__(self):
        self.noise = None
        self.latents = []

    def call_before_loop(self, latents, **_):
        self.noise = latents

    def call_in_loop(self, latents, **_):
        mx.eval(latents)
        self.latents.append(latents)


def tiny_tokenizer(directory: Path) -> LanguageTokenizer:
    """The fixture's tokenizer, as the reference's pipelines load theirs."""
    definition = Flux2KleinWeightDefinition.get_tokenizers()[0]
    raw_tokenizer = TokenizerLoader._load_raw_tokenizer(
        tokenizer_path=directory / "tokenizer", tokenizer_class=definition.tokenizer_class
    )
    return LanguageTokenizer(
        tokenizer=raw_tokenizer,
        max_length=definition.max_length,
        padding=definition.padding,
        template=definition.template,
        use_chat_template=definition.use_chat_template,
        chat_template_kwargs=definition.chat_template_kwargs or {},
        add_special_tokens=definition.add_special_tokens,
    )


def bare_model(kind: type, directory: Path, transformer, vae, text_encoder):
    """A `Flux2Klein` or `Flux2KleinEdit` without its initializer, which reads a released
    checkpoint: modules of the released size, where these are the fixture's."""
    model = kind.__new__(kind)
    nn.Module.__init__(model)
    model.vae = vae
    model.transformer = transformer
    model.text_encoder = text_encoder
    model.tokenizers = {"qwen3": tiny_tokenizer(directory)}
    model.model_config = ModelConfig.flux2_klein_4b()
    model.callbacks = CallbackRegistry()
    model.tiling_config = None
    model.prompt_cache = {}
    model.bits = None
    model.lora_paths = None
    model.lora_scales = None
    model.compute_precision = ComputePrecision(None)
    model.small_text_encoder = False
    model.small_decoder = False
    return model


def reference_pipeline(directory: Path, transformer, vae, text_encoder) -> dict[str, mx.array]:
    """One image through the reference's own `generate_image`."""
    model = bare_model(Flux2Klein, directory, transformer, vae, text_encoder)
    tokenizer = model.tokenizers["qwen3"]

    recorder = Recorder()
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
    original_encode = model._encode_prompt_pair

    def recording_encode(**kwargs):
        result = original_encode(**kwargs)
        encoded["prompt_embeds"], encoded["text_ids"] = result[0], result[1]
        return result

    Flux2Klein._predict = staticmethod(recording_predict)
    model._encode_prompt_pair = recording_encode
    try:
        image = model.generate_image(
            seed=PIPELINE["seed"],
            prompt=PIPELINE["prompt"],
            num_inference_steps=PIPELINE["steps"],
            height=PIPELINE["height"],
            width=PIPELINE["width"],
            guidance=1.0,
        )
    finally:
        Flux2Klein._predict = original_predict

    tokens = tokenizer.tokenize(prompt=PIPELINE["prompt"], max_length=MAX_TEXT)
    config = Config(
        model_config=model.model_config,
        num_inference_steps=PIPELINE["steps"],
        height=PIPELINE["height"],
        width=PIPELINE["width"],
        guidance=1.0,
        scheduler="flow_match_euler_discrete",
    )
    rows, cols = PIPELINE["height"] // 16, PIPELINE["width"] // 16
    final = recorder.latents[-1]
    packed = final.reshape(1, rows, cols, final.shape[-1]).transpose(0, 3, 1, 2)
    out = {
        "pipeline.input_ids": tokens.input_ids.astype(mx.int32),
        "pipeline.attention_mask": tokens.attention_mask.astype(mx.int32),
        "pipeline.prompt_embeds": encoded["prompt_embeds"],
        "pipeline.noise": recorder.noise,
        "pipeline.sigmas": config.scheduler.sigmas,
        "pipeline.timesteps": config.scheduler.timesteps,
        "pipeline.decoded": vae.decode_packed_latents(packed),
        "pipeline.image": mx.array(np.asarray(image.image.convert("RGB"), dtype=np.uint8)),
    }
    assert len(velocities) == PIPELINE["steps"] and len(recorder.latents) == PIPELINE["steps"]
    for step in range(PIPELINE["steps"]):
        out[f"pipeline.velocity_{step}"] = velocities[step]
        out[f"pipeline.latents_{step}"] = recorder.latents[step]
    return out


def encoder_answers(vae: Flux2VAE) -> dict[str, mx.array]:
    """The encoder alone, on a picture given as the pipeline gives one: 32-bit floats between
    -1 and 1, channels first, whatever the model computes in."""
    image = mx.random.uniform(-1.0, 1.0, (1, 3, 48, 64), key=mx.random.key(SEED + 12))
    return {"encoder.image": image, "encoder.latents": VAEUtil.encode(vae=vae, image=image, tiling_config=None)}


def reference_answers(references: Path, vae: Flux2VAE) -> dict[str, mx.array]:
    """The pictures the edits start from, as the reference reads them and as the transformer
    is given them."""
    paths = [references / f"{name}.png" for name in EDIT_PICTURES]
    out = {}
    for index, path in enumerate(paths):
        image = _Flux2KleinEditHelpers.prepare_reference_image(ImageUtil.load_image(path).convert("RGB"))
        out[f"reference.input_{index}"] = ImageUtil.to_array(image)
    tokens, positions = _Flux2KleinEditHelpers.prepare_reference_image_conditioning(
        vae=vae, tiling_config=None, image_paths=paths, batch_size=1
    )
    out["reference.tokens"] = tokens
    out["reference.positions"] = positions.astype(mx.int32)
    return out


def reference_edit(prefix: str, directory: Path, pictures: list[str], transformer, vae, text_encoder):
    """One image started from `pictures`, through the reference's own
    `Flux2KleinEdit.generate_image`, every stage recorded under `prefix`."""
    model = bare_model(Flux2KleinEdit, directory, transformer, vae, text_encoder)
    tokenizer = model.tokenizers["qwen3"]
    paths = [str(directory.parent / "references" / f"{name}.png") for name in pictures]

    recorder = Recorder()
    model.callbacks.register(recorder)

    # The class's own attributes, as they are, to be put back.
    saved_predict = Flux2KleinEdit.__dict__["_predict"]
    saved_conditioning = _Flux2KleinEditHelpers.__dict__["prepare_reference_image_conditioning"]
    velocities = []

    def recording_predict(self, transformer):
        predict = saved_predict(self, transformer)

        def run(**kwargs):
            velocity = predict(**kwargs)
            mx.eval(velocity)
            velocities.append(velocity)
            return velocity

        return run

    conditioning = {}

    def recording_conditioning(**kwargs):
        tokens, positions = saved_conditioning.__func__(**kwargs)
        conditioning["tokens"], conditioning["positions"] = tokens, positions
        return tokens, positions

    encoded = {}
    original_encode = model._encode_prompt_pair

    def recording_encode(**kwargs):
        result = original_encode(**kwargs)
        encoded["prompt_embeds"] = result[0]
        return result

    Flux2KleinEdit._predict = recording_predict
    _Flux2KleinEditHelpers.prepare_reference_image_conditioning = staticmethod(recording_conditioning)
    model._encode_prompt_pair = recording_encode
    try:
        image = model.generate_image(
            seed=EDIT["seed"],
            prompt=EDIT["prompt"],
            num_inference_steps=EDIT["steps"],
            height=EDIT["height"],
            width=EDIT["width"],
            guidance=1.0,
            image_paths=paths,
        )
    finally:
        Flux2KleinEdit._predict = saved_predict
        _Flux2KleinEditHelpers.prepare_reference_image_conditioning = saved_conditioning

    tokens = tokenizer.tokenize(prompt=EDIT["prompt"], max_length=MAX_TEXT)
    rows, cols = EDIT["height"] // 16, EDIT["width"] // 16
    final = recorder.latents[-1]
    packed = final.reshape(1, rows, cols, final.shape[-1]).transpose(0, 3, 1, 2)
    out = {
        f"{prefix}.input_ids": tokens.input_ids.astype(mx.int32),
        f"{prefix}.attention_mask": tokens.attention_mask.astype(mx.int32),
        f"{prefix}.prompt_embeds": encoded["prompt_embeds"],
        f"{prefix}.noise": recorder.noise,
        f"{prefix}.reference_tokens": conditioning["tokens"],
        f"{prefix}.reference_positions": conditioning["positions"].astype(mx.int32),
        f"{prefix}.decoded": vae.decode_packed_latents(packed),
        f"{prefix}.image": mx.array(np.asarray(image.image.convert("RGB"), dtype=np.uint8)),
    }
    assert len(velocities) == EDIT["steps"] and len(recorder.latents) == EDIT["steps"]
    for step in range(EDIT["steps"]):
        # The transformer's answer for the image's own tokens: `_predict` leaves out the
        # pictures' before it returns.
        assert velocities[step].shape == recorder.latents[step].shape
        out[f"{prefix}.velocity_{step}"] = velocities[step]
        out[f"{prefix}.latents_{step}"] = recorder.latents[step]
    return out


def answers(directory: Path, precision: mx.Dtype) -> dict[str, mx.array]:
    ModelConfig.precision = precision
    transformer, vae, text_encoder = load_models(directory, precision)
    out: dict[str, mx.array] = {}
    mx.random.seed(SEED + 10)

    # The transformer alone: a grid that is not square, and fewer text tokens than the most.
    rows, cols, text_length = 3, 4, 7
    latents = mx.random.normal((1, rows * cols, TRANSFORMER["in_channels"])).astype(precision)
    text = (3.0 * mx.random.normal((1, text_length, TRANSFORMER["joint_attention_dim"]))).astype(precision)
    image_ids = Flux2LatentCreator.prepare_grid_ids(mx.zeros((1, 1, rows, cols)), t_coord=0)
    text_ids = Flux2PromptEncoder.prepare_text_ids(text)
    out["transformer.latents"] = latents
    out["transformer.text"] = text
    out["transformer.image_ids"] = image_ids
    out["transformer.text_ids"] = text_ids
    timesteps = [1000.0, 612.5, 0.5]
    out["transformer.timesteps"] = mx.array(timesteps, dtype=mx.float32)
    for index, timestep in enumerate(timesteps):
        out[f"transformer.velocity_{index}"] = transformer(
            hidden_states=latents,
            encoder_hidden_states=text,
            timestep=mx.array(timestep, dtype=mx.float32),
            img_ids=image_ids,
            txt_ids=text_ids,
            guidance=None,
        )
    set_qk_epsilon(transformer, MFLUX_QK_NORM_EPS)
    out["transformer.velocity_reference_epsilon"] = transformer(
        hidden_states=latents,
        encoder_hidden_states=text,
        timestep=mx.array(timesteps[0], dtype=mx.float32),
        img_ids=image_ids,
        txt_ids=text_ids,
        guidance=None,
    )
    mx.eval(out)
    set_qk_epsilon(transformer, QK_NORM_EPS)

    # The decoder alone, in one strip and in several.
    packed = mx.random.normal((1, 128, rows, cols)).astype(precision)
    out["vae.packed"] = packed
    assert VAEBlockDecoder.STRIP_ROWS == 128 and VAEBlockDecoder.ATTENTION_CHUNK == 4096
    out["vae.decoded"] = vae.decode_packed_latents(packed)
    mx.eval(out)
    VAEBlockDecoder.STRIP_ROWS, VAEBlockDecoder.ATTENTION_CHUNK = 5, 7
    out["vae.decoded_strips"] = vae.decode_packed_latents(packed)
    mx.eval(out)
    VAEBlockDecoder.STRIP_ROWS, VAEBlockDecoder.ATTENTION_CHUNK = 128, 4096

    # The text encoder alone: padded, as the pipeline feeds it, and not.
    rng = np.random.default_rng(SEED + 11)
    real = 23
    vocabulary = TEXT["vocab_size"]
    padding = json.loads((directory / "tokenizer" / "tokenizer.json").read_text())["added_tokens"][0]
    assert padding["content"] == "<|endoftext|>"
    ids = np.full((1, MAX_TEXT), padding["id"], dtype=np.int32)
    ids[0, :real] = rng.integers(0, vocabulary, size=real)
    mask = np.zeros((1, MAX_TEXT), dtype=np.int32)
    mask[0, :real] = 1
    out["text.input_ids"] = mx.array(ids)
    out["text.attention_mask"] = mx.array(mask)
    out["text.prompt_embeds"] = text_encoder.get_prompt_embeds(
        input_ids=mx.array(ids), attention_mask=mx.array(mask), hidden_state_layers=HIDDEN_LAYERS
    )
    unpadded = rng.integers(0, vocabulary, size=(1, 40)).astype(np.int32)
    out["text.input_ids_unpadded"] = mx.array(unpadded)
    out["text.prompt_embeds_unpadded"] = text_encoder.get_prompt_embeds(
        input_ids=mx.array(unpadded),
        attention_mask=mx.ones((1, 40), dtype=mx.int32),
        hidden_state_layers=HIDDEN_LAYERS,
    )
    mx.eval(out)

    # The noise a seed gives.
    small, _, _, _ = Flux2LatentCreator.prepare_packed_latents(seed=7, height=48, width=64, batch_size=1)
    out["noise.small_seed7"] = small
    large_seed = 0xDEADBEEFCAFE
    out["noise.large_seed"] = mx.array([large_seed >> 32, large_seed & 0xFFFFFFFF], dtype=mx.uint32)
    out["noise.small_large_seed"], _, _, _ = Flux2LatentCreator.prepare_packed_latents(
        seed=large_seed, height=48, width=64, batch_size=1
    )
    full, _, _, _ = Flux2LatentCreator.prepare_packed_latents(seed=42, height=1024, width=1024, batch_size=1)
    out["noise.full_seed42_every_997th"] = full.reshape(-1)[::997]

    out.update(reference_pipeline(directory, transformer, vae, text_encoder))
    mx.eval(out)

    # Starting from pictures.
    out.update(encoder_answers(vae))
    out.update(reference_answers(directory.parent / "references", vae))
    out.update(reference_edit("edit", directory, EDIT_PICTURES[:1], transformer, vae, text_encoder))
    second = reference_edit("edit2", directory, EDIT_PICTURES, transformer, vae, text_encoder)
    for key in ("input_ids", "attention_mask", "prompt_embeds"):
        # The prompt is the first edit's, and so is what is made of it: kept once.
        assert mx.array_equal(second.pop(f"edit2.{key}"), out[f"edit.{key}"])
    out.update(second)
    mx.eval(out)
    return out


def picture(name: str) -> PIL.Image.Image:
    """One of the pictures of `references/`: random colours, or for `large` a pattern of
    gradients and sharp edges that a PNG holds in little space."""
    width, height, mode = PICTURES[name]
    x = np.arange(width)[None, :]
    y = np.arange(height)[:, None]
    if name == "large":
        red = np.broadcast_to(x * 255 // (width - 1), (height, width))
        green = np.broadcast_to(y * 255 // (height - 1), (height, width))
        blue = 255 * ((x // 37 + y // 29) % 2)
        return PIL.Image.fromarray(np.stack([red, green, blue], axis=-1).astype(np.uint8))
    rng = np.random.default_rng(SEED + 20 + list(PICTURES).index(name))
    channels = {"RGB": 3, "RGBA": 4, "L": 1}[mode]
    values = rng.integers(0, 256, size=(height, width, channels), dtype=np.uint8)
    if mode == "RGBA":
        # Every opacity, from none to full, in the part of the picture that is read.
        values[..., 3] = (x * 37 + y * 11) % 256
    image = PIL.Image.fromarray(values[..., 0] if mode == "L" else values)
    assert image.mode == mode and image.size == (width, height)
    return image


class Sized:
    """Stands for a picture in `prepare_reference_image`, and notes what is done to it, so
    that the reference's own arithmetic says how pictures of any size are read."""

    def __init__(self, width: int, height: int, log: dict):
        self.width, self.height, self.log = width, height, log

    def resize(self, size, resample):
        assert resample == PIL.Image.LANCZOS
        self.log["scaled"] = list(size)
        return Sized(size[0], size[1], self.log)

    def crop(self, box):
        self.log["cut"] = list(box[:2])
        return Sized(box[2] - box[0], box[3] - box[1], self.log)


def write_references(out: Path) -> None:
    """The pictures, what the reference reads each as, and how it reads other sizes."""
    out.mkdir(parents=True, exist_ok=True)
    expected = {}
    for name in PICTURES:
        path = out / f"{name}.png"
        picture(name).save(path)
        # As `prepare_reference_image_conditioning` reads a picture, up to `to_array`.
        loaded = ImageUtil.load_image(path).convert("RGB")
        prepared = np.asarray(_Flux2KleinEditHelpers.prepare_reference_image(loaded), dtype=np.uint8)
        if name == "large":
            expected["prepared.large.shape"] = mx.array(prepared.shape, dtype=mx.int32)
            expected["prepared.large.every_61st"] = mx.array(prepared.reshape(-1)[::61])
            expected["prepared.large.sum"] = mx.array([int(prepared.astype(np.int64).sum())], dtype=mx.int64)
        else:
            expected[f"loaded.{name}"] = mx.array(np.asarray(loaded, dtype=np.uint8))
            expected[f"prepared.{name}"] = mx.array(prepared)
    mx.save_safetensors(str(out / "expected.safetensors"), expected)

    cases = []
    for width, height in REFERENCE_SIZES:
        log: dict = {}
        case = {"width": width, "height": height}
        try:
            read = _Flux2KleinEditHelpers.prepare_reference_image(Sized(width, height, log))
            case["scaled"] = log.get("scaled", [width, height])
            case["read"] = [read.width, read.height]
            case["cut"] = log.get("cut", [0, 0])
        except ValueError:
            # Too small once scaled: a side under 16 pixels.
            case["scaled"] = case["read"] = case["cut"] = None
        cases.append(case)
    (out / "sizes.json").write_text(json.dumps({"cases": cases}, indent=1) + "\n")


def write_schedules(path: Path) -> None:
    cases = []
    for width, height, steps in [
        (1024, 1024, 4),
        (1024, 1024, 1),
        (1024, 1024, 8),
        (64, 48, 3),
        (512, 768, 4),
        (1104, 1104, 4),  # 4,761 image tokens: past the 4,300 where the shift stops depending on the steps
        (1040, 1056, 50),
        (2048, 2048, 4),
        (16, 16, 2),
    ]:
        tokens = (height // 16) * (width // 16)
        timesteps, sigmas = FlowMatchEulerDiscreteScheduler.get_timesteps_and_sigmas(
            image_seq_len=tokens, num_inference_steps=steps
        )
        cases.append(
            {
                "width": width,
                "height": height,
                "steps": steps,
                "image_tokens": tokens,
                "mu": FlowMatchEulerDiscreteScheduler._compute_empirical_mu(image_seq_len=tokens, num_steps=steps),
                "sigmas": [float(x) for x in np.array(sigmas, dtype=np.float32)],
                "timesteps": [float(x) for x in np.array(timesteps, dtype=np.float32)],
            }
        )
    path.write_text(json.dumps({"cases": cases}, indent=1) + "\n")


def write_prompts(path: Path, tokenizer_directory: Path, tiny: Path) -> None:
    """What the released tokenizer makes of a few prompts, through the reference's own path."""
    definition = Flux2KleinWeightDefinition.get_tokenizers()[0]

    def language_tokenizer(directory: Path) -> LanguageTokenizer:
        raw = TokenizerLoader._load_raw_tokenizer(tokenizer_path=directory, tokenizer_class=definition.tokenizer_class)
        return LanguageTokenizer(
            tokenizer=raw,
            max_length=definition.max_length,
            padding=definition.padding,
            use_chat_template=definition.use_chat_template,
            chat_template_kwargs=definition.chat_template_kwargs or {},
            add_special_tokens=definition.add_special_tokens,
        )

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
            tokens = tokenizer.tokenize(prompt=prompt, max_length=MAX_TEXT, keep_empty=True)
            ids = np.array(tokens.input_ids)[0]
            mask = np.array(tokens.attention_mask)[0]
            assert ids.shape == (MAX_TEXT,) and mask[: int(mask.sum())].all()
            case[f"{name}_real_tokens"] = int(mask.sum())
            case[f"{name}_ids"] = [int(x) for x in ids[: int(mask.sum())]]
            case[f"{name}_pad_id"] = int(tokenizer.tokenizer.pad_token_id)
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
    write_references(args.out / "references")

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
