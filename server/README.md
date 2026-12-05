# Local STT backend

`server.py` is both a stdio MCP server and a one-shot CLI. It runs entirely on this
machine and never uploads audio.

## Layout

```
~/.local/share/stt/
  server.py                     MCP stdio server + CLI
  .venv/                        pinned Python environment (requirements.lock)
  whisper/bin/whisper-cli       whisper.cpp, pinned commit
  whisper/ggml-large-v3-turbo-q5_0.bin
  sensevoice/                   optional, only with --with-sensevoice
    sherpa-onnx-sense-voice-zh-en-ja-ko-yue-int8-2024-07-17/
  qwen3-asr-0.6b-8bit/          pinned MLX conversion
  build/                        whisper.cpp source/build cache
```

The installer writes `~/Library/Application Support/stt-dropper/config.json` with
`{"sttRoot": "..."}`. The server checks, in order: `STT_MODELS_DIR`, that config file,
then the default `~/.local/share/stt`. Individual model paths can still be overridden
with `STT_WHISPER_CLI`, `STT_WHISPER_MODEL`, `STT_SENSEVOICE_DIR`, `STT_QWEN_DIR`.

## Engines

| engine | model | notes |
|---|---|---|
| whisper | large-v3-turbo q5_0 | Metal; best for long files; no punctuation on real speech, may emit Traditional on short zh clips |
| qwen | Qwen3-ASR 0.6B 8bit (MLX) | best terms/punctuation; ~3 s cold load |
| sensevoice | SenseVoice Small int8 | optional; CPU; fastest; weakest on English terms |

`auto`: ≤120 s → qwen, longer → whisper.

## Pinned sources

| Item | Pin |
|---|---|
| whisper.cpp | commit `197887742188b0ca0368e350b6815e57a80e1375` |
| Whisper model | HF revision `5359861c739e955e79d9a303bcbc70fb988958b1`, sha256 `39422170…` |
| Qwen3-ASR 8bit | HF revision `89e96d92ba34aca20b3e29fb10cc284097d1219f`, sha256 `b5bfe4ab…` |
| SenseVoice tarball | sha256 `7d1efa21…` (optional) |
| Python env | `requirements.lock` |

Exact per-file hashes are in [`models.tsv`](../models.tsv). The installer verifies every
download.

## Licenses

This directory is part of the MIT-licensed repository. Models and tools have their own
terms: Whisper (MIT), Qwen3-ASR (Apache-2.0), SenseVoice (FunASR model license, not
MIT), ffmpeg (GPL, external). See [`THIRD_PARTY_NOTICES.md`](../THIRD_PARTY_NOTICES.md).

## Use

```sh
"$HOME/.local/share/stt/.venv/bin/python" \
  "$HOME/.local/share/stt/server.py" --cli input.mp4 --engine auto --progress
```

MCP clients: see [`mcp/README.md`](../mcp/README.md). The installer only registers MCP
when you pass `--with-mcp`; DSH is configured manually.

## Update a model

Change the revision and sha256 in `models.tsv`, re-run `./install.sh`, and update
`THIRD_PARTY_NOTICES.md` if the license changed. `server.py` loads models lazily, so
restart the agent after replacing files.
