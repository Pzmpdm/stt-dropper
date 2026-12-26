# Third-party notices

This repository's own source code is licensed under the MIT License (see [LICENSE](LICENSE)).
The components below are **not** covered by that license. They are downloaded by the
installer or installed from package indexes at runtime; they are not part of this
repository.

## 1. Model weights (downloaded by `install.sh`, not distributed here)

| Model | Source | Revision | License |
|---|---|---|---|
| Whisper large-v3-turbo q5_0 (ggml) | https://huggingface.co/ggerganov/whisper.cpp | `5359861c739e955e79d9a303bcbc70fb988958b1` | MIT |
| Qwen3-ASR-0.6B (base weights) | https://huggingface.co/Qwen/Qwen3-ASR-0.6B | — | Apache-2.0 |
| Qwen3-ASR-0.6B-8bit (MLX conversion) | https://huggingface.co/mlx-community/Qwen3-ASR-0.6B-8bit | `89e96d92ba34aca20b3e29fb10cc284097d1219f` | Apache-2.0 |
| SenseVoice Small int8 (optional) | https://github.com/k2-fsa/sherpa-onnx/releases/tag/asr-models | sha256 `7d1efa2138a65b0b488df37f8b89e3d91a60676e416f515b952358d83dfd347e` | FunASR Model Open Source License Agreement v1.1 |

### SenseVoice / FunASR

The SenseVoice model and its conversions are released under the
[FunASR Model Open Source License Agreement v1.1](https://github.com/modelscope/FunASR/blob/main/MODEL_LICENSE),
which is **not an OSI license**. It permits use, copying, modification and sharing, but
requires attribution and retention of the model names, and contains additional terms
(e.g. a termination clause for prohibited conduct). The `sherpa-onnx` tarball used by
this installer is a converted package whose README points to that agreement.

The MIT license of this repository does **not** apply to these weights. If you
redistribute the weights (for example inside a DMG), you must comply with the FunASR
terms and re-check the license of the specific conversion you ship.

All model downloads are optional except Whisper and Qwen, which are the core engines.

## 2. Invoked tools

| Component | Version / revision | License | Distribution note |
|---|---|---|---|
| whisper.cpp | commit `197887742188b0ca0368e350b6815e57a80e1375` | MIT | built from source by the installer |
| ffmpeg / ffprobe | Homebrew build (e.g. 9.0.2, `--enable-gpl`) | GPL-3.0-or-later (the Homebrew build is GPL-enabled) | invoked as a separate executable; not distributed with this project |
| cmake, git, uv | build-time only | their own licenses | not distributed |
| Apple SwiftUI / AppKit / UniformTypeIdentifiers / SF Symbols | macOS SDK | Apple terms | system-provided, not redistributed |

If a future distribution bundles ffmpeg inside the app, the GPL obligations attach to
that distribution; the current project only calls an ffmpeg binary installed by the user.

## 3. Python packages (installed at runtime, pinned in `requirements.lock`)

`sherpa-onnx` and `mlx-audio` are the direct dependencies; the rest are transitive.
They are installed into a private venv and are not committed to this repository.

| License | Packages |
|---|---|
| Apache-2.0 | sherpa-onnx, sherpa-onnx-core, transformers, tokenizers, safetensors, huggingface-hub, hf-xet, kernels, sentencepiece, requests, regex (also CNRI-Python) |
| MIT | mlx, mlx-metal, mlx-audio, sounddevice, miniaudio, pydantic, pydantic-core, rich, pyyaml, typer, typing-inspection, urllib3, tomlkit, truststore, annotated-doc, annotated-types, anyio, charset-normalizer, filelock, h11, markdown-it-py, mdurl, tqdm |
| BSD-3-Clause | numpy, scipy, click, fsspec, jinja2, markupsafe, idna, pycparser, httpcore2, httpx2, packaging (dual Apache-2.0 OR BSD-2-Clause) |
| BSD-2-Clause | pygments |
| ISC | shellingham |
| MPL-2.0 | certifi; tqdm (MPL-2.0 AND MIT) |
| MIT-0 | cffi |
| PSF-2.0 | typing-extensions |

No GPL or AGPL Python package is installed. MPL-2.0 packages are used unmodified;
if you redistribute a bundle containing them, keep their license texts and make the
corresponding source available as required by MPL-2.0.

`onnxruntime` is bundled as `libonnxruntime.dylib` inside the `sherpa-onnx` wheel.
It is MIT-licensed upstream (https://github.com/microsoft/onnxruntime), although the
wheel does not ship a separate license file.

Full license texts are shipped in each package's `*.dist-info/licenses/` directory
after installation (`~/.local/share/stt/.venv/...`).

## 4. Apple

SwiftUI, AppKit, UniformTypeIdentifiers and SF Symbols are provided by macOS and are not
redistributed by this project. SF Symbols are used at runtime; their files are not
bundled.

## 5. Compatibility summary

- The repository code can be MIT-licensed: all linked/invoked code is permissive
  (MIT/BSD/Apache/ISC/PSF) and no GPL code is linked into the app.
- Apache-2.0 components require keeping their notices if you redistribute binaries.
- MPL-2.0 components are unmodified and only relevant if you redistribute them.
- ffmpeg is GPL but is an external executable; do not bundle it under this MIT project.
- SenseVoice weights are **not** MIT and are downloaded separately; they must be
  attributed and their license terms accepted by the user.
