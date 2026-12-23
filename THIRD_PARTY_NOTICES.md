# Third-party notices

LocalAgent includes code adapted from the projects below. Each adapted file names its source in its header. The full license texts are in [`licenses/`](licenses/).

| Project | License | Adapted for |
|---|---|---|
| [oMLX](https://github.com/jundot/omlx/tree/ade9f20) | [Apache-2.0](licenses/omlx.txt), with a [notice](licenses/omlx-NOTICE.txt) | Inkling 2 and Qwen4-Exp |
| [mlx-vlm](https://github.com/Neywa-Labs/mlx-vlm/tree/138d7617d39653b39a5cbc379b1b5907a4481d67) | [MIT](licenses/mlx-vlm.txt) | Image input for Qwen4-Exp |
| [Pillow 13.0.0](https://github.com/python-pillow/Pillow/tree/13.0.0) | [MIT-CMU](licenses/pillow.txt) | Image scaling for Inkling 2 and Qwen4-Exp |
| [Qwen4](https://huggingface.co/Qwen/Qwen4-35B-A3B) | [Apache-2.0](licenses/qwen.txt) | The Qwen4 tokenizer and chat format |
| [mflux](https://github.com/mflux-community/mflux/tree/d39c9639e6ac22407a725432cc221a83fab19f1b) | [MIT](licenses/mflux.txt) | FLUX.2 klein and Z-Image |
| [Diffusers](https://github.com/huggingface/diffusers) | [Apache-2.0](licenses/diffusers.txt) | FLUX.2 klein and Z-Image |
| [ltx-2-mlx-swift](https://github.com/xocialize/ltx-2-mlx-swift) | [Apache-2.0](licenses/ltx-2-mlx-swift.txt) | LTX-2.3 |
| [ltx-2-mlx](https://github.com/dgrauet/ltx-2-mlx) | [MIT](licenses/ltx-2-mlx.txt) | LTX-2.3 |
| [LTX-2](https://github.com/Lightricks/LTX-2) | [Apache-2.0](licenses/ltx-2.txt) | LTX-2.3 |
| [shadcn/ui](https://github.com/shadcn-ui/ui) | [MIT](licenses/shadcn-ui.txt) | The interface's components |

The build downloads the packages listed in [`core/Package.resolved`](core/Package.resolved) and [`electron/package-lock.json`](electron/package-lock.json), which have their own licenses. So do the models, which are not part of this repository.
