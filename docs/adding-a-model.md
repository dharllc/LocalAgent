# Adding a model

LocalAgent does not download models. You download one with `hf`, the Hugging Face command-line tool, and the app lists whatever is in the Hugging Face cache. This guide goes from an empty cache to a working chat, then covers the optional image and video models. File rules are in [spec/models.md](spec/models.md).

## 1. Install the `hf` tool

```sh
hf --version
```

If that fails, install it with `brew install hf`. If you have `uv`, you can skip the install and put `uvx` in front of every command below (`uvx hf download ...`).

## 2. Download a small chat model

`mlx-community/Qwen3-4B-Instruct-2507-4bit` is a 4-bit MLX conversion that supports tools, so it works for chat and agent chats. Check its size against your free disk space (`df -h ~`), then download:

```sh
hf download mlx-community/Qwen3-4B-Instruct-2507-4bit --dry-run
hf download mlx-community/Qwen3-4B-Instruct-2507-4bit
```

The files land in the Hugging Face cache, `~/.cache/huggingface/hub/models--mlx-community--Qwen3-4B-Instruct-2507-4bit/snapshots/<revision>/`. If `HF_HUB_CACHE` or `HF_HOME` is set in your shell, they go there instead. An app opened from the Finder cannot see shell variables, so add that folder with **Add Folder…** under Model folders in Settings > Models.

## 3. Check it

Run `make doctor` at the repository root. Under "Models" it prints the cache folder and one line per model. Yours should read:

```text
mlx-community/Qwen3-4B-Instruct-2507-4bit        MLX
```

In the app, open the model picker beside the Send button (⌘K). The picker refreshes by itself when a download finishes. With no models the chat window says "No models found" and shows the folders it watches (**Check Again** rescans). Choose the model and send a message.

## Choosing another model

The app runs MLX models. Search the `mlx-community` organization on Hugging Face, or:

```sh
hf models ls --author mlx-community --search "<name>" --pipeline-tag text-generation --sort downloads --limit 10
```

- Fewer bits (`-4bit` against `-8bit`) mean a smaller download and less memory.
- The app warns when a model needs more than 70% of this Mac's memory, and refuses one that would leave less than a tenth free (at least 2 GB) unless you choose Load Anyway.
- Models in GGUF format are not supported. Find the MLX version.
- A model that takes images shows "Images" in the picker. Search with `--pipeline-tag image-text-to-text`.
- A gated repository (`401` or `403`) needs a Hugging Face account. Accept its license on the model's page and run `hf auth login` yourself. Never paste a token into a chat or a file.

## The image model

An image model lets an agent chat make pictures with `generate_image` ([spec/image-generation.md](spec/image-generation.md)). The app runs two, both Apache-2.0 and not gated. Leave out the extra files, giving `--exclude` once per pattern:

```sh
hf download black-forest-labs/FLUX.2-klein-4B --exclude "flux-2-klein-4b.safetensors" --exclude "*.jpg"
hf download Tongyi-MAI/Z-Image-Turbo --exclude "assets/*"
```

FLUX.2 klein is about 16 GB and the faster of the two. Z-Image Turbo is about 33 GB, stored in 32-bit floats and loaded in 20 GB of memory. Do not download quantized or converted copies from other repositories: the app reads the layout and precision the model is published in.

`make doctor` lists each as `image model (for generate_image)`. In the picker it sits under "unavailable" with "An image model. The agent's generate_image tool uses it." In Settings > Models it appears under Image models, where **Default** chooses between them. To try one, ask for a picture in an agent chat with a model that supports tools.

## The video model

The `generate_video` tool makes short videos with sound. LocalAgent uses a compatible LTX-2.3 checkpoint, a ×2 latent upscaler and a separate MLX Gemma 3 12B text encoder. Check each model’s source and license. LocalAgent adds no content filter of its own.

- The checkpoint must include the audio and video components. The sampler uses the DMD schedule for an FP8 mixed checkpoint. Other LTX-2.3 variants may use different settings.
- Keep the checkpoint in `split/diffusion_models/` and its upscaler in `split/latent_upscale_models/`, or put both at the top of the same folder. Add the encoder like a chat model.
- Allow roughly 38 GB of memory for the pair, depending on the weights. Enable both models in **Settings > Models**. Hover over `generate_video` in **Settings > Agent** to see the pair in use.

See [Video generation](spec/video-generation.md) for the model layout and memory check.

## If something goes wrong

| Symptom | What to do |
|---|---|
| Listed as "Download incomplete" | Run the same `hf download` again. |
| Listed as GGUF | Download the MLX version. |
| Listed but unavailable | Read the reason on its row: a missing file, an unsupported architecture or an unsupported vision processor. |
| Downloaded but not listed | It went to another folder. Add that folder under Settings > Models. |

`hf cache ls` shows the cache with sizes. `hf cache rm model/<org>/<name>` deletes a model for every tool that uses the cache.
