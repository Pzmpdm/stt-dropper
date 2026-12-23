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

## Qwen batch

From this checkout, use the installed STT Python environment and **local** MLX weights.
The mode always selects Qwen (never `auto`), stays offline and processes one file at
a time. Example with the default installation:

```sh
STT="$HOME/.local/share/stt"
"$STT/.venv/bin/python" server/server.py --qwen-batch \
  --model-dir "$STT/qwen3-asr-0.6b-8bit" --repeat 2 clip-a.wav clip-b.wav > qwen-06.jsonl
```

For a 1.7B comparison, start a **new process** with an already-installed compatible
1.7B MLX directory and a different output filename. Use the same files in the same
order and record both model revisions/quantizations. This entry point expects
`model.safetensors` (like the existing adapter); it does not install or verify a
1.7B model. The reported model name identifies the directory, not the model revision.

Each successful stdout line includes the transcript and monotonic wall-clock seconds:
`load_seconds` is the loading phase (including model imports on first use);
`transcribe_seconds` is the transcription phase including MLX synchronization;
`task_seconds` covers the entire runner call including probing, audio conversion
and temporary-file cleanup, **excluding** Python startup and JSON output.
`transcribe_rtf` divides transcription-phase seconds by audio duration. The existing
result's legacy `infer_seconds` and `rtf` cover more than inference; don't use them as
inference-only measurements. The first successful load is process-cold, not
necessarily OS-cache-cold. Later files reuse the model; close the process to release it.
To include process startup and output costs, time the whole shell command separately.

Failures produce an error line and do not skip later files (final exit 1); a user
interrupt stops the batch (130). Results include local filenames and transcripts:
review before sharing. The GUI uses a separate request-at-a-time protocol, described below.

## GUI queue worker

Updated app and backend together enable reuse automatically. The GUI checks
`--engines` for `queue_worker: true`; without it, the single-file CLI remains
the fallback. Adjacent Qwen/Auto items in the same queue share one runner.
Auto still chooses the engine *per file*, and explicit Whisper/SenseVoice jobs
keep their single-file processes. The worker exits on queue drain or engine
switch, so adding a new file later to an empty queue starts cold.

`--queue-worker` accepts one JSON object per stdin line with `task_id`,
`audio_path` and `engine` (qwen or auto). Events include that exact task ID;
a final result is emitted after temporary-file cleanup. Only then can the GUI
complete that item, save its history and send the next request. EOF retires an
idle worker. Any failed/cancelled request retires the process instead of
reusing possibly inconsistent state. The GUI retains SIGINT followed by a
task-tree kill if cancellation stalls. No network listener or model downloads.

Portable tests: `python3 -m unittest discover -s tests -v` and
`python3 tests/gui_warm_queue.py --fixture-only`. On macOS the latter script
also accepts the built STTDropper executable as its sole argument to exercise
the GUI queue and history with synthetic audio and a fake local model.
