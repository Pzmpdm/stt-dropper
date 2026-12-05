# Local STT backend

`server.py` is the stdio MCP server and CLI; `transcription.py` is the shared core
(engine adapters, task lifecycle, result schema, exporters). Both run entirely on this
machine and never upload audio.

## Layout

```
~/.local/share/stt/
  server.py                     MCP stdio protocol + CLI surface
  transcription.py              unified core
  .venv/                        pinned Python environment (requirements.lock)
  whisper/bin/whisper-cli       whisper.cpp, pinned commit
  whisper/ggml-large-v3-turbo-q5_0.bin
  sensevoice/                   optional, only with --with-sensevoice
    sherpa-onnx-sense-voice-zh-en-ja-ko-yue-int8-2024-07-17/
  qwen3-asr-0.6b-8bit/          pinned MLX conversion
  build/                        whisper.cpp source/build cache
```

`transcription.py` resolves the store in this order: `STT_MODELS_DIR`, then
`~/Library/Application Support/stt-dropper/config.json` (`sttRoot`), then
`~/.local/share/stt`. Individual paths can be overridden with `STT_WHISPER_CLI`,
`STT_WHISPER_MODEL`, `STT_SENSEVOICE_DIR`, `STT_QWEN_DIR`.

## Engines and capabilities

| engine | timestamps | progress | language | notes |
|---|---|---|---|---|
| whisper | yes (segment offsets) | yes (whisper.cpp %) | yes | best for long files |
| qwen | yes (model chunks) | no | yes | best terms/punctuation |
| sensevoice | no (`segments=null`) | no | yes | optional, fastest |

`auto`: ≤120 s → qwen, longer → whisper. Capabilities are exposed by the MCP
`list_engines` tool and are not inferred heuristically.

## CLI

The default output is the v0.1-compatible JSON (`text, segments, engine, model,
audio_seconds, infer_seconds, rtf`), so the app keeps working unchanged:

```sh
"$HOME/.local/share/stt/.venv/bin/python" \
  "$HOME/.local/share/stt/server.py" --cli input.mp4 --engine auto --progress
```

`--progress` writes `@@PROGRESS {"fraction":0.42,"label":"识别中","engine":"whisper"}`
to stderr. Additive modes:

```sh
... --cli input.mp4 --json              # unified result with schema_version/language
... --cli input.mp4 --jsonl             # event stream, then a result line
... --cli input.mp4 --export srt        # txt | json | srt | vtt; --output PATH
```

SRT/VTT fail with `export_unavailable` when the engine has no real timestamps (for
example SenseVoice); no synthetic timeline is produced.

JSONL events carry `schema_version`, `task_id`, `type` (`state`/`progress`), stage,
progress/determinate, label/message and the task `workdir` on the preprocessing event.
The result line is `{"type":"result", ...}`. Errors are `{"type":"error", ...}`.

Engine status for the GUI (no model inference):

```sh
... --engines
```

Exports from an already-produced result (no audio, no model load):

```sh
... --export-result result.json --format srt --output result.srt
```

## MCP

Tools: `transcribe` and `list_engines`, same parameters as v0.1. `transcribe` returns
the legacy JSON; `list_engines` returns status and `capabilities`. Stdout carries only JSON-RPC
framing; diagnostics go to stderr.

See [`mcp/README.md`](../mcp/README.md) for client configuration.

## Task lifecycle

`queued → preprocessing → loading → transcribing → completed`, plus `failed` and
`cancelled`. Cancellation is checked between phases and inside subprocess loops; a
watcher terminates ffmpeg/whisper early, and temporary directories are always removed.
In-process engines (qwen/sensevoice) stop at the next boundary.

## Tests

```sh
python3 -m unittest discover -s tests -v
STT_RUN_INTEGRATION=1 STT_TEST_AUDIO=/path/clip.wav \
  python3 -m unittest tests.integration_real_models -v
```

Unit tests use fake engines/loaders and do not need models or ffmpeg.

## Licenses

This directory is MIT. Models and tools keep their own terms: Whisper (MIT),
Qwen3-ASR (Apache-2.0), SenseVoice (FunASR model license, not MIT), ffmpeg (GPL,
external). See [`THIRD_PARTY_NOTICES.md`](../THIRD_PARTY_NOTICES.md).
