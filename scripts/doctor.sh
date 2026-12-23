#!/bin/sh
# Checks that this machine can build and run LocalAgent, and lists models
# found in the Hugging Face cache. Read-only: changes nothing.

REQUIRED_MACOS_MAJOR=27
fail=0

ok()   { printf '  ok    %s\n' "$1"; }
bad()  { printf '  FAIL  %s\n' "$1"; fail=1; }
note() { printf '  note  %s\n' "$1"; }

echo "Machine"
arch=$(uname -m)
if [ "$arch" = "arm64" ]; then ok "Apple Silicon ($arch)"; else bad "Apple Silicon required, found $arch"; fi

os=$(sw_vers -productVersion 2>/dev/null)
os_major=${os%%.*}
if [ "${os_major:-0}" -ge "$REQUIRED_MACOS_MAJOR" ]; then
  ok "macOS $os"
else
  bad "macOS $REQUIRED_MACOS_MAJOR+ required, found ${os:-unknown}"
fi

mem_bytes=$(sysctl -n hw.memsize 2>/dev/null)
[ -n "$mem_bytes" ] && note "$((mem_bytes / 1073741824)) GB memory"

echo "Toolchain"
if xcodebuild -version >/dev/null 2>&1; then
  ok "$(xcodebuild -version | tr '\n' ' ')"
  sdk=$(xcrun --sdk macosx --show-sdk-version 2>/dev/null)
  sdk_major=${sdk%%.*}
  if [ "${sdk_major:-0}" -ge "$REQUIRED_MACOS_MAJOR" ]; then
    ok "macOS SDK $sdk"
  else
    bad "macOS $REQUIRED_MACOS_MAJOR SDK required to build, found ${sdk:-none} (install a newer Xcode)"
  fi
else
  bad "Xcode not found (xcodebuild unavailable)"
fi

# MLX compiles Metal shaders, which needs Xcode's separately downloaded Metal Toolchain.
if xcodebuild -showComponent MetalToolchain 2>/dev/null | grep -q 'Status: installed'; then
  ok "Metal Toolchain"
else
  bad "Metal Toolchain missing (run: xcodebuild -downloadComponent MetalToolchain)"
fi

# The Xcode project for the app's native module is generated from electron/project.yml.
if command -v xcodegen >/dev/null 2>&1; then
  ok "XcodeGen $(xcodegen --version 2>/dev/null | grep -o '[0-9][0-9.]*' | head -1)"
else
  bad "XcodeGen missing (run: brew install xcodegen)"
fi

if swift --version >/dev/null 2>&1; then
  ok "$(swift --version 2>&1 | grep -o 'Swift version [0-9.]*' | head -1)"
else
  bad "swift not found"
fi

. "$(dirname "$0")/node-version.sh"
if node_version=$(node --version 2>/dev/null); then
  node_version=${node_version#v}
  if node_supported "$node_version"; then
    ok "Node.js $node_version"
  else
    bad "Node.js $node_version is not supported: use $NODE_VERSIONS"
  fi
else
  bad "Node.js missing (Node.js $NODE_VERSIONS, with npm)"
fi
if npm --version >/dev/null 2>&1; then
  ok "npm $(npm --version 2>/dev/null)"
else
  bad "npm missing (it comes with Node.js)"
fi

echo "Models"
if [ -n "$HF_HUB_CACHE" ]; then
  cache=$HF_HUB_CACHE
elif [ -n "$HF_HOME" ]; then
  cache=$HF_HOME/hub
else
  cache=$HOME/.cache/huggingface/hub
fi

if [ -d "$cache" ]; then
  ok "Hugging Face cache: $cache"

  # The JSON header of a .safetensors file: an 8-byte little-endian length, then that many
  # bytes. Nothing after the header is read.
  safetensors_header() {
    n=$(head -c 8 "$1" 2>/dev/null | od -An -t u8 | tr -d ' ')
    [ -n "$n" ] && [ "$n" -gt 0 ] && [ "$n" -le 67108864 ] && head -c $((n + 8)) "$1" | tail -c "$n"
  }

  # Whether a .safetensors file directly in folder $1 has a header that matches every pattern
  # after it, and none of those written with a leading "!". The video model's files say what
  # they are in their headers' metadata, as JSON inside a string, so its quotes are escaped.
  has_safetensors() {
    folder=$1
    shift
    for file in "$folder"/*.safetensors; do
      [ -f "$file" ] || continue
      header=$(safetensors_header "$file") || continue
      matched=1
      for pattern in "$@"; do
        case $pattern in
          !*) printf '%s' "$header" | grep -qE "${pattern#!}" && { matched=0; break; } ;;
          *) printf '%s' "$header" | grep -qE "$pattern" || { matched=0; break; } ;;
        esac
      done
      [ "$matched" -eq 1 ] && return 0
    done
    return 1
  }

  # The video model, LTX-2.3: a checkpoint whose header names its audio-video transformer
  # with both autoencoders and the vocoder, under split/diffusion_models/ or at the top level.
  has_ltx_checkpoint() {
    for folder in "$1/split/diffusion_models" "$1"; do
      has_safetensors "$folder" '\\"_class_name\\": *\\"AVTransformer3DModel\\"' '\\"audio_vae\\"' '\\"vocoder\\"' \
        && return 0
    done
    return 1
  }

  # Its latent upscaler, which doubles width and height, found the same way.
  has_ltx_upscaler() {
    for folder in "$1/split/latent_upscale_models" "$1"; do
      has_safetensors "$folder" '\\"_class_name\\": *\\"LatentUpsampler\\"' '\\"spatial_upsample\\": *true' \
        '!\\"temporal_upsample\\": *true' '!\\"rational_resampler\\": *true' && return 0
    done
    return 1
  }

  # Its text encoder, a download of its own: an MLX conversion of Gemma 3 12B (3,840 wide,
  # 48 layers) with its weights. It is also a chat model, listed as MLX below.
  has_video_text_encoder() {
    for config in "$cache"/models--*/snapshots/*/config.json; do
      [ -f "$config" ] || continue
      grep -qE '"model_type": *"gemma3(_text)?"' "$config" || continue
      grep -qE '"hidden_size": *3840' "$config" || continue
      grep -qE '"num_hidden_layers": *48' "$config" || continue
      case $config in
        "$cache"/models--mlx-community--*) ;;
        *) grep -q '"quantization"' "$config" || continue ;;
      esac
      [ -n "$(find "$(dirname "$config")" -maxdepth 1 -name '*.safetensors' 2>/dev/null | head -1)" ] && return 0
    done
    return 1
  }

  found=0
  for dir in "$cache"/models--*; do
    [ -d "$dir" ] || continue
    found=1
    name=$(basename "$dir" | sed -e 's/^models--//' -e 's/--/\//')
    snap=$(find "$dir/snapshots" -mindepth 1 -maxdepth 1 -type d 2>/dev/null | head -1)
    if [ -z "$snap" ]; then
      kind="incomplete download"
    elif [ ! -f "$snap/config.json" ] && [ ! -f "$snap/model_index.json" ] && has_ltx_checkpoint "$snap"; then
      # A video model the app runs for the generate_video tool. Checked before GGUF files, as
      # the app checks it: its repository also publishes GGUF builds, which are not read.
      if ! has_ltx_upscaler "$snap"; then
        kind="incomplete download"
      elif has_video_text_encoder; then
        kind="video model (for generate_video)"
      else
        kind="video model (needs an MLX Gemma 3 12B text encoder)"
      fi
    elif [ -n "$(find "$snap" -name '*.gguf' 2>/dev/null | head -1)" ]; then
      kind="GGUF (not supported: MLX only)"
    elif [ -f "$snap/config.json" ] && [ -n "$(find "$snap" -maxdepth 1 -name '*.safetensors' 2>/dev/null | head -1)" ]; then
      if grep -q '"quantization"' "$snap/config.json" 2>/dev/null || [ "${name%%/*}" = "mlx-community" ]; then
        kind="MLX"
      else
        kind="safetensors (not MLX-converted, untested)"
      fi
    elif grep -qE '"_class_name": *"(Flux2KleinPipeline|ZImagePipeline)"' "$snap/model_index.json" 2>/dev/null; then
      # An image model the app runs for the generate_image tool: its weights are in subfolders,
      # the transformer's in one file or (Z-Image's) a numbered set of files.
      if { [ -f "$snap/transformer/diffusion_pytorch_model.safetensors" ] \
        || [ -n "$(find -L "$snap/transformer/" -name 'diffusion_pytorch_model-*.safetensors' 2>/dev/null | head -1)" ]; } \
        && [ -f "$snap/vae/diffusion_pytorch_model.safetensors" ] \
        && [ -n "$(find "$snap/text_encoder/" -name '*.safetensors' 2>/dev/null | head -1)" ]; then
        kind="image model (for generate_image)"
      else
        kind="incomplete download"
      fi
    else
      kind="unrecognized"
    fi
    printf '        %-55s %s\n' "$name" "$kind"
  done
  [ "$found" -eq 0 ] && note "no models downloaded yet"
else
  note "no Hugging Face cache at $cache (download a model to create it)"
fi

echo
if [ "$fail" -eq 0 ]; then
  echo "Ready."
else
  echo "Not ready: fix the FAIL lines above."
fi
exit "$fail"
