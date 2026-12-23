# Inference

The app runs models with MLX only, in its own process, through `mlx-swift-lm`. It has no llama.cpp, GGUF support or connection to Ollama or any other server ([decisions](../decisions.md)). It implements five architectures itself because the library lacks them: [Qwen4-Exp](#qwen4-exp) and [Inkling 2](#inkling-2) for chat, and the optional generators [FLUX.2 klein](#flux2-klein), [Z-Image](#z-image) ([image-generation.md](image-generation.md)) and [LTX-2.3](#ltx-23-video) ([video-generation.md](video-generation.md)).

## The engine interface

MLX sits behind the `Engine` protocol (`core/Sources/Inference/Engine.swift`), so MLX types stay out of the rest of the app and tests can use `ScriptedEngine`, a fake with no weights. `MLXEngine` loads models side by side, streams several requests at once and keeps a prompt cache per conversation, owned by the model that made it. `InferenceService` wraps it and does scheduling, loading, prompt fitting, thinking separation, tool-call passing and metrics ([analytics.md](analytics.md)). A request the model cannot serve fails before anything loads.

Engines keep conversation text out of errors and logs: a generation failure is reported by type unless the engine replaced it with a known-safe message. Templates come from the model's files, except [Qwen4's](#qwen4-35b-a3b).

## What the MLX library provides

The version is pinned in `core/Package.resolved`. The library loads a model from a folder, keeps a `ChatSession` with its cache and transcript, and parses tool calls without running them. The app never uses its stock tokenizer loader, which creates Hub clients and a network monitor, and reads the same files with `LocalTokenizerLoader`. The library does not, so the app does:

- Keep the cache after a cancelled response or a refused tool call, or let a transcript be edited. Cancel, regenerate and edit-and-resend reprocess the whole conversation. To reuse the cache a follow-up must return the reply as streamed (`PromptHistory`).
- Keep a conversation inside the window. Its rotating cache silently overwrites the oldest entries, the system prompt included, so the app fits every request itself.
- Accept `llama` configs with YaRN scaling. `YarnLlamaFallback` retries them.

## Generation settings

Settings resolve in four layers, later winning: the app defaults with the user's own on top (Settings > Models, "Defaults for every model"); the model's `generation_config.json`; settings saved for the model; settings of the chat. The user's defaults do not outrank a model's own values, so a default temperature has no effect on a model whose files set one (the controls show "Model's default"). Model files never set a token limit, window or seed. The system prompt has default, model and chat layers.

| Setting | App default | Range |
|---|---|---|
| Max response tokens | no limit | 1 or more |
| Temperature | 0.7 | 0 to 2 (0 is greedy) |
| Top-p | 0.95 | 0.01 to 1 (the library reads 0 as off) |
| Repetition penalty | off | 1 to 2 |
| Context window | model's maximum | 512 to the maximum |
| Seed | random | 0 or more |

Top-k is honored when a model's files set it. A layer inherits, sets a value or turns a setting off, so a chat can return to "no limit". A chat's layer is in `chats.settings_json`, `chats.system_prompt` and `chats.system_prompt_off`, or in memory in a zero retention chat ([privacy-and-storage.md](privacy-and-storage.md)).

With no token limit, a model that never emits its end token runs until the window is full. Stop ends it. The app ships no cap.

## Model lifecycle

- Chat models stay in memory while they fit with the reserve of the [memory check](#memory-check-before-loading). To make room, models give way one at a time: video, image, then chat, least recently used first. A model in use never does.
- Up to three chats respond at once (one to four in Settings > Models), started in request order, and a chat that waits shows "Waiting for model". An image or video runs alone. Responses take turns on the GPU and are no faster together.
- One model loads at a time, on first use. It stays until the idle time (default 15 minutes, never while anything runs) or quit.
- During each response the engine raises MLX's wired-memory limit to the system's recommended maximum. Without it a model that fills the Mac runs far slower.

## Load progress

`LoadGauge` divides the memory MLX has gained since the load began by the memory the model will hold. It never goes back and reports 100% only when the model is ready.

## Reading the prompt

The library reports each chunk of up to 512 prompt positions as it hands it to the GPU, before it is read, so each report stands for the chunk before it (`PromptReadingGauge`).

## Memory check before loading

`MemoryAssessment` compares a model's memory figure with the Mac's physical memory. It is tight above 70% and too large when less than the reserve would stay free. The reserve is a tenth of physical memory, at least 2 GB, the only allowance for macOS, other apps and the prompt cache.

The figure is the size on disk, except for a model that keeps part of itself on disk or unused. The catalog then asks the engine (`ModelDescriptor.memoryBytes`): Qwen4-Exp, Inkling 2, Z-Image (loaded as bfloat16) and the video model with its text encoder.

A too-large model fails with "not enough memory" naming both sizes unless the request sets `allowsOversizedModel`. A tight one loads. The picker flags both, and the first time a chat would load one it asks above the composer, Load or Cancel (Load Anyway if too large). The answer lasts until quit.

## Qwen4-Exp

`qwen4_exp` is Qwen3.8-Flash-Next ([decision 0006](../decisions.md)). Unlike the library's Qwen3.5 it has hyper-connections, an n-gram embedding looked up in a huge hashed table, sparse attention past 2,048 tokens, and RMSNorm weights stored as an offset from 1.

`MLX/Qwen4ExpModel.swift` is adapted from the Apache-2.0 oMLX reference (`qwen4_exp/language.py`), with `MLX/Qwen4ExpMTP.swift`, `MLX/Qwen4ExpLoader.swift` and `NGramTableReader.swift`.

- The loader evaluates only the core model and tower. The draft head and n-gram table each load only if they fit `MemoryFit.fits`. A table that does not fit stays on disk. One that fits goes to the GPU in chunks, because one 3.84 GB buffer crashes Electron's heap allocator.
- It refuses a checkpoint whose recorded hashing constants differ from the derived ones.
- The message generator splits an earlier reply at `</think>` into the template's `reasoning_content` and answer, or the cache misses every turn.
- The cache cannot be rewound, and a smaller window does not shrink it, because sparse attention needs every key.

Preserve the reference's numerics. Fixtures in `core/Tests/InferenceTests/Fixtures/Qwen4Exp/` come from the reference (oMLX commit `ade9f20`).

### Qwen4-35B-A3B

`mlx-community/Qwen4-35B-A3B-oQ6e-mtp` names `qwen4_moe`, which oMLX and the app map to the same model. Its checkpoint supplies Python instead of a chat template, which the app never runs. `Qwen4Tokenizer` reads `tiktoken.model`, and `Qwen4ChatEncoder.swift` implements the [reference encoder](https://huggingface.co/Qwen/Qwen4-35B-A3B/blob/main/encoding_qwen4.py). Only the encoder inserts control tokens. Check a cold load with `make test-electron-model` and `LOCALAGENT_ELECTRON_MODEL`.

### Qwen4-Exp and images

A checkpoint takes images when its config has a vision configuration and its weights hold `vision_tower.` or `model.visual.` tensors. The tower ports mlx-vlm's `qwen3_vl/vision.py` (MIT). The library's Qwen processor differs from the reference (a 1,280-token cap, an attention mask), so the app ports the processor too. After an image a token's position is not its index, and that offset lives in the prompt cache. With no attention mask, follow-ups and new images continue the cache.

## Inkling 2

`inkling2_loop` is Inkling 2 Mini, tested with `mlx-community/Inkling-2-Mini-oQ4e-mtp` ([decision 0006](../decisions.md)). Layers 6 to 17 loop three times per token, so a token is 48 layer visits with a cache each. Only MLX conversions load. The original release is refused with a reason.

`MLX/Inkling2Model.swift` is adapted from oMLX's `omlx/patches/inkling2/` (Apache-2.0).

- The model writes its turn as messages in special tokens that the library cannot parse. `Inkling2ResponseTranslator` passes thinking on in `<think>` tags, turns calls into `toolCall` or `rejectedToolCall` events and strips special tokens.
- A session gets no tools of its own, since the library would hold the JSON back until it closed. The engine puts them in the template context and `Inkling2ToolRouting` passes them on. `Inkling2MessageGenerator` keeps the cache valid across tool round trips.
- Not ported: the draft head. The cache cannot be rewound.

Preserve the reference's numerics. The fixtures (`Fixtures/Inkling2/`, oMLX `ade9f20`) have 16-wide heads against the real 128. A first port passed them yet was wrong on real weights, because MLX's fused kernel misread a reversed view of the position bias, so `Inkling2ReferenceTests` also checks attention at real head sizes.

### Inkling 2 and images

The tower (`MLX/Inkling2Vision.swift`, a port of the reference's `vision.py`) turns each 40 by 40 pixel block into one embedding replacing an image token, so an image costs `ceil(height/40) × ceil(width/40)` tokens.

#### Whether a checkpoint has a tower

`Inkling2Checkpoint.hasVisionTower(in:)` decides for the loader, the memory figure and image support alike. Both must hold: `vision_config` states `hidden_size`, `num_hidden_layers` and `num_attention_heads` and can be read, and a weight file holds a `vision_tower.` tensor. Otherwise it loads as a language model without the "Images" mark.

## Images

`ImageSupport` decides `ModelDescriptor.supportsImages` ([models.md](models.md), "Image support"; [attachments.md](attachments.md)). A model that takes no images is sent none, and a request whose message to answer has one is refused (`imagesNotSupported`). Images travel in memory as `CIImage`, never to disk in either privacy mode.

### The library's vision processors

A library vision model gets its prompt from a processor named by `processor_class` (made up for `qwen3_5` and `qwen3_5_moe`, forced for `mistral3` and `gemma4_unified`). `LibraryVisionProcessors` records what each of the 15 does with the conversation.

- Twelve render every message and the tools through the chat template. Their models are shown images and loaded by `VLMModelFactory`.
- Three (`PixtralProcessor`, `Idefics3Processor`, `PaliGemmaProcessor`) use only the last message's text, so the system prompt, earlier turns and tools never reach the model. Their models are not shown images. They load as a language model if the library has one of that type, and otherwise are unavailable, as are models of processors the library lacks.

Limitation: seven of the twelve (Gemma 3, Gemma 4, Gemma 4 Unified, Mistral 3, SmolVLM, FastVLM, Muse Glimmer) attach an attention mask even to text, and the library rebuilds its cache on every turn whose input has one, so each turn reprocesses the whole conversation. A Qwen3.6 checkpoint showed no cached tokens on follow-ups, text-only too. A vision-configured checkpoint of a type in both library registries loads as a vision model and pays this.

## FLUX.2 klein

`black-forest-labs/FLUX.2-klein-4B` (Apache-2.0) makes an image from a prompt, optionally starting from pictures. `MLXImageEngine` implements `ImageEngine`. Its networks are the app's (`MLX/Flux2*.swift`).

It is distilled: 4 steps, no guidance, no negative prompt. A checkpoint whose `model_index.json` lacks `is_distilled` is refused, and a size must be a multiple of 16 up to 2,048 by 2,048. Starting pictures become extra tokens at every step, as in mflux's `Flux2KleinEdit`.

The port follows [mflux](https://github.com/mflux-community/mflux) 0.24.0 (MIT) operation for operation, except on purpose: the checkpoint's attention epsilon (1e-6, not mflux's 1e-5), a text encoder that stops at layer 27, the transformer called without `mx.compile`, and sizes refused rather than rounded. Preserve the precision: bfloat16, widened to 32 bits only where the reference widens.

## Z-Image

`Tongyi-MAI/Z-Image-Turbo` (Apache-2.0) and its fine-tunes use the same engine, which picks the model from `model_index.json` ([decision 0011](../decisions.md)). It has the same text encoder, a 6.15-billion-parameter transformer (`MLX/ZImageTransformer.swift`) and FLUX.1's autoencoder. It is distilled: 8 steps, no guidance. A transformer file may use diffusers' layout or ComfyUI's single-file layout (fused `attention.qkv.weight`), which `ZImageCheckpoint.targets` maps. Unlike mflux it uses the config's static schedule shift of 3, 8 steps not 9, and 32-bit latents between steps.

## LTX-2.3 (video)

LTX-2.3 (22B) makes video and sound together ([decision 0011](../decisions.md)). `MLXVideoEngine` runs it ([video-generation.md](video-generation.md)). The transformer, prompt connectors, decoders, vocoder and upscaler are the app's (`MLX/LTX*.swift`). The library's Gemma 3 reads the prompt.

It loads an LTX-2.3 ComfyUI `fp8mixed` checkpoint, the ×2 latent upscaler and an MLX Gemma 3 12B text encoder (3,840 wide, 48 layers). See [Video models](models.md#video-models).

The code ports [ltx-2-mlx-swift](https://github.com/xocialize/ltx-2-mlx-swift) (Apache-2.0) and [ltx-2-mlx](https://github.com/dgrauet/ltx-2-mlx) (MIT), themselves ports of Lightricks' LTX-2 (Apache-2.0). To keep agreement, round where Lightricks rounds: transformer inputs, prompt and noise levels in bfloat16, a layer's bias inside its matrix multiply, rotary frequencies in 64 bits. Not built: starting from a picture, sound or video; sizes over 896 by 512; videos over ten seconds.

## Context overflow

When a conversation exceeds the context window the app drops the oldest turns, keeps the system prompt and shows a marker. It never truncates silently (`ContextBudget`, `ContextTrimmer`). The window is the model's `max_position_embeddings` or the window setting if lower. With neither there is no window and nothing is counted or trimmed.

- The response reserve is the response limit, or 1,024 tokens, never more than a quarter of the window. The prompt's room is the window less the reserve, and the trim target is half of it.
- A prompt that fits is sent as is. Otherwise whole exchanges (a user message and everything up to the next, so a tool call never loses its result) are dropped oldest first, as few as reach the target. The system prompt and latest exchange stay.
- If the latest exchange alone does not fit, the request fails with "too long for the model's context window".
- An unlimited response stops at the window's end.

A trim costs the cache, since what remains no longer continues it. In a large window that reprocessing is a pause of minutes, and whether half is the right target is not settled.

The service emits `contextTrimmed` with the first message still sent. The chat stores it (`chats.context_start_message_id`), shows "Earlier messages are no longer in the model's context" above it and sends only messages from there on.

## Errors

Each failure is shown in the chat where it happened. A failure mid-stream keeps the partial text, marked interrupted (`InferenceError`).

## Tool calling

`GenerationRequest.tools` lists what a model may call ([agent-tools.md](agent-tools.md)), and its own chat template renders tools, earlier calls and results. A call arrives as `GenerationEvent.toolCall`, in order with the text, with an identifier tying it to its result. One the library could not accept arrives as `rejectedToolCall`. A request with tools for a model whose template cannot describe them (`ModelDescriptor.supportsTools`) is refused before loading, because the template would drop them silently. A follow-up reuses the cache only if it returns the assistant message as produced.

## Thinking output

`ThinkingSplitter` separates reasoning as it streams. It recognizes `<think>`, `<thinking>` and `[THINK]` with their closing forms, regardless of chunking. A block counts only before the answer starts, so an answer that mentions `<think>` is left alone. If a template opens the tag in the prompt, the engine restores the tag.

## Upgrading the MLX library

After changing the pins in `core/Package.resolved`:

1. Set `MLXSupport.engineVersion` to the new `mlx-swift-lm` version. `EnginePlumbingTests` fails until it matches.
2. Read each vision processor's `prepare(input:)` again, and the registries and loading rules (`VLMProcessorTypeRegistry`, `VLMProcessorLoadingRegistry`) for new, removed or re-forced processors. Update `LibraryVisionProcessors`, including `libraryVersion`, and the list under [The library's vision processors](#the-librarys-vision-processors). `LibraryVisionProcessorTests` runs every recorded processor. A processor the library gains is not shown images until recorded. If the library gives the three last-message-only processors a chat template, lift their exclusion.
3. Re-check [What the MLX library provides](#what-the-mlx-library-provides), and the Qwen4-Exp and Inkling 2 ports against their references.
4. Run `make test-model`, `VisionModelTests` included. It shows whether `YarnLlamaFallback` is still needed (`mlx-community/DeepSeek-Prover-V2-7B-8bit` needs it). Remove it when the library accepts YaRN configs.
