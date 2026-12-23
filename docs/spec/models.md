# Models

The app does not download models. It lists the MLX models already on disk. Download with `hf download <repo>` ([adding-a-model.md](../adding-a-model.md)). MLX is the only engine ([decisions](../decisions.md)). It loads MLX conversions and unconverted safetensors.

## Where the app looks

A list of model folders, editable in Settings. The default is the Hugging Face cache: `HF_HUB_CACHE`, else `$HF_HOME/hub`, else `~/.cache/huggingface/hub`. An app opened from the Finder usually cannot see shell variables, so the folder is also a setting. The app never writes to, moves or deletes model files.

A subdirectory that directly holds a model's files (`config.json`, or `*.safetensors` or `*.gguf` weights) is a model named after it, with no revision. A folder that is itself one model's directory is that model.

## Hugging Face cache layout

```
hub/models--<org>--<name>/
  refs/main                  names the current snapshot
  snapshots/<revision>/      the files, as links into blobs/
  blobs/                     the data
```

The app uses the snapshot `refs/main` names, else the newest. Sizes follow links to the real files, including a newer Hub client's shared `blobs/` store.

## Classifying a model

| Found in the snapshot | Classified as |
|---|---|
| `config.json`, tokenizer, complete `*.safetensors` | MLX or plain safetensors, selectable if the architecture is supported |
| `*.gguf` files | GGUF: "GGUF is not supported. Download the MLX version of this model." |
| `model_index.json` naming a pipeline the app runs, every part present | Image model |
| LTX-2.3's checkpoint, its upscaler and a Gemma 3 12B text encoder | Video model |
| No snapshot, a missing file or an unfinished download | Incomplete: "Download incomplete" |
| Anything else | Unsupported, with the reason |

A `*.gguf` file with no top-level `*.safetensors` is GGUF, even while downloading. A chat model without weights, `config.json` or a tokenizer is incomplete if the downloader left an `*.incomplete` file, otherwise unsupported with the file named. Unreadable JSON or no `model_type` is unsupported.

A model is MLX-converted when `config.json` has `quantization`, or its first weights file's header names format `mlx` (only the header is read), or names none and the organization is `mlx-community`. A `model_type` that neither `mlx-swift-lm` nor the app implements is unavailable: `Model type "<type>" is not supported by the MLX engine.`

The chat template is `chat_template` in `tokenizer_config.json`, or `chat_template.jinja` or `chat_template.json`. A model with none stays selectable, marked "Completion only". A base model can carry a template and answer chat with nonsense, so a template does not prove a chat model and the picker cannot tell them apart. Context length is `max_position_embeddings` (under `text_config` for vision-language models). Generation defaults come from `generation_config.json`, but not its token limits, which are often placeholders.

### Tool support

A model can be used in an agent chat ([agent-tools.md](agent-tools.md)) when its chat template reads the `tools` variable. A template that never reads it drops the tools silently. A model without tool support stays selectable for plain chats. A base model whose template reads `tools` counts as tool-capable.

### Image support

`ImageSupport` decides whether a model is shown images ([attachments.md](attachments.md)). A library model needs a `model_type` in the library's vision registry, a non-empty `vision_config`, a processor configuration, and a processor that hands the model the whole conversation. If the last fails, it is a language model when the library has one of its type, else unavailable with the engine's reason ([inference.md](inference.md), "The library's vision processors").

Qwen4-Exp (`qwen4_exp`, `qwen4_moe`) and Inkling 2 (`inkling2_loop`) are decided from the config and weight headers ([Qwen4-Exp and images](inference.md#qwen4-exp-and-images); [Whether a checkpoint has a tower](inference.md#whether-a-checkpoint-has-a-tower)). A text-only conversion is a language model.

## Image models

An image model is a diffusers folder whose `model_index.json` names `Flux2KleinPipeline` (`black-forest-labs/FLUX.2-klein-4B`) or `ZImagePipeline` (`Tongyi-MAI/Z-Image-Turbo` and fine-tunes). It must hold `scheduler/scheduler_config.json`, `tokenizer/tokenizer.json`, and a `config.json` and weights in each of `text_encoder/`, `transformer/` and `vae/`. A missing part makes it incomplete while a download is unfinished, else unsupported, naming the file.

## Video models

The video model ([video-generation.md](video-generation.md)) is LTX-2.3 as published for ComfyUI: `.safetensors` files with no `config.json` or `model_index.json` at the top. The app finds, in `split/diffusion_models/` or the top level, a file whose header names `AVTransformer3DModel` with `vae`, `audio_vae` and `vocoder`, and in `split/latent_upscale_models/` the ×2 upscaler (`LatentUpsampler`).

The text encoder is an MLX Gemma 3 12B (`model_type` `gemma3` or `gemma3_text`, 3,840 wide, 48 layers). The scanner lists compatible encoders in catalog order, sorted by name within each availability group. Each turn uses the first enabled encoder and the memory estimate for that pair. Disabling all compatible encoders removes the video tool.

## Model identity

A model reference is source folder, repository id and revision. A new revision keeps its settings.

## Settings > Models

Settings > Models lists **Chat models**, **Image models** and **Video models**, one line each with name, size and a switch. A line opens to an alias and, for chat models, the model's prompt and settings ([inference.md](inference.md), "Generation settings"). **Defaults for every model** heads the chat models. With several of a kind enabled, **Default** chooses one. A model switched off leaves the picker and the agent's choices.

## The picker

It sits beside Send in the composer and opens with ⌘K. Each chat has its own selection. New chats start with the last chat model selected (`Preferences.lastModel`).

- Entries show name, quantization, size and median speed. A tight or too-large model gets an icon and a line with both numbers ([inference.md](inference.md#memory-check-before-loading)).
- Available models come first, then one line such as "2 unavailable" that opens to the rest with their reasons. Typing searches names, aliases and repository ids.
- "No tools" marks a model whose template cannot describe tools, "Images" one that takes images, "Completion only" one with no chat template.

## Watching for changes

FSEvents watches the folders. The app rescans once a changed folder is still for 1 second, and every 5 seconds at least while changes continue.

## Empty state

With no usable chat model, the chat window shows the watched folders and an example download command.
