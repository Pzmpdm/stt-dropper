# AGENTS.md

Working notes for agents and contributors. Read this before changing the project.

## What this is

A macOS app that turns local video/audio into timestamped text, plus a shared local
backend exposed as a stdio MCP server and two agent skills.

```
SwiftUI app ──Process──▶ server/server.py --cli <file> --engine <name>
                              │
MCP client ──stdio──▶ server/server.py ──▶ server/transcription.py
                                              ├─ whisper.cpp            long files, phrase timestamps
                                              ├─ sherpa-onnx SenseVoice optional, fastest, no timestamps
                                              └─ mlx-audio Qwen3-ASR    terms/punctuation, chunk timestamps
```

No audio leaves the machine. The installer downloads model weights once; inference is
offline (`HF_HUB_OFFLINE=1`, `TRANSFORMERS_OFFLINE=1` in `transcription.py` callers).

## Supported environment

- macOS **14.0+**, **Apple Silicon (arm64) only**. The app is compiled with
  `-target arm64-apple-macos14.0`.
- Xcode command line tools (`swiftc`), `ffmpeg`/`ffprobe`, `cmake` (only when
  whisper.cpp must be built), `uv` or Python 3.11+.

## Layout

```
app/
  main.swift          App entry, appearance handling
  Types.swift         event/result/capability models
  Backend.swift       --engines query, JSONL process reader, export runner
  AppModel.swift      queue, cancellation, history writes, exports, launch hooks
  QueueLogic.swift    pure queue operations (dedupe, remove, move, retry)
  HistoryStore.swift  per-record JSON manifests + atomic result files
  Views.swift         SwiftUI views (main window, cards, history, settings)
  Info.plist
server/
  transcription.py    unified core: engines, task lifecycle, exports
  server.py           stdio MCP protocol + v0.1-compatible CLI
  README.md           backend notes
tools/makeicon.swift  build-time icon generator
tests/
  test_transcription.py       Python unit tests (no models, no ffmpeg)
  GuiSelfTest.swift           JSONL, queue, history and force-kill checks
  HistoryStress.swift         1000-record mock load/search/large-result stress
  integration_real_models.py  real models, opt-in
docs/gui-light.png, gui-dark.png
skills/               transcribe-local, stt-setup (installed opt-in)
mcp/                  client config snippets
models.tsv            pinned model URLs + sha256
requirements.txt      direct Python dependencies
requirements.lock     full pinned environment
install.sh            installer
build.sh              app build + ad-hoc sign
THIRD_PARTY_NOTICES.md
```

## Unified transcription core

`server/transcription.py` is the single source of truth. `server.py` must not
reimplement engine logic.

Public types:

- `TranscriptionRequest(audio_path, engine="auto", language="auto")`
- `TranscriptionSegment(start, end, text)` — only real timestamps
- `TranscriptionResult(text, segments, engine, language, model, audio_seconds,
  infer_seconds, rtf, schema_version="1.0")`
- `TranscriptionEvent(task_id, type, state, stage, progress, determinate, label,
  message, timestamp)`
- `TranscriptionError(code, message)` / `Cancelled` / `ExportError`
- `EngineCapabilities(timestamps, progress, language_detection, streaming)`

Engine contract (`EngineBase`): `available()`, `load(ctx)`, `transcribe(wav, language,
ctx) -> EngineOutput`. Capabilities must be truthful:

| engine | timestamps | progress | language |
|---|---|---|---|
| whisper | yes (segment offsets) | yes (whisper.cpp percent) | yes |
| qwen | yes (model chunk start/end) | no | yes |
| sensevoice | **no** (returns `segments=None`) | no | yes (`lang`) |

Never synthesize timestamps, confidence or language. SenseVoice does expose token
timestamps internally, but this version deliberately does not turn them into subtitle
cues; keep `segments=None` unless a future phase defines real segment semantics.

## Task lifecycle

States: `queued → preprocessing → loading → transcribing → completed`, plus `failed`
and `cancelled` from any non-terminal state. `TranscriptionTask` owns the id, state,
events, error and a `cancel_event`.

- `task.cancel()` is thread-safe and only sets the flag; the runner performs the
  transition and emits the `cancelled` state.
- Cancellation is checked between phases and inside subprocess loops. A watcher thread
  terminates ffmpeg/whisper when the flag flips, even if the child prints nothing.
- Qwen and SenseVoice run in-process; they cannot be interrupted mid-call. Cancellation
  takes effect at the next boundary.
- `TemporaryDirectory` is always cleaned in `finally`; `task.workdir` is retained as a
  path for diagnostics/tests but must not exist after the run.

## CLI and MCP compatibility

`server.py --cli <file> --engine ...` keeps the v0.1 contract:

- default stdout: one JSON object with exactly
  `text, segments, engine, model, audio_seconds, infer_seconds, rtf`
- `--progress`: `@@PROGRESS` JSON lines on stderr with `fraction`, `label`, `engine`
- exit code 0 on success, 1 on error, 130 on cancellation

Additive modes:

- `--json`: unified result (adds `schema_version`, `language`, nullable `segments`)
- `--jsonl`: one event per line, then a `{"type":"result",...}` line
- `--export txt|json|srt|vtt`, optionally `--output PATH`

SRT/VTT require real segments; an engine without them must fail with
`export_unavailable` instead of fabricating a timeline.

MCP tools remain `transcribe` and `list_engines` with the same parameters. The
transcribe result keeps the legacy keys; `list_engines` adds `capabilities`. Anything
printed to stdout outside the JSON-RPC framing is a protocol bug; logs go to stderr.

## GUI (v0.2)

The SwiftUI app consumes per-file `--cli --jsonl` or negotiated `--queue-worker` JSONL and never parses `@@PROGRESS` or the
legacy JSON for live state.

- `TranscriptionRun` reads stdout and stderr on separate queues with
  `FileHandle.availableData` (not `read(upToCount:)`, which can buffer until EOF),
  reassembles lines from arbitrary chunks, decodes each line, and delivers events on a
  serial callback queue.
  Malformed lines are counted and never crash the task; the task fails only when the
  process exits without a valid result.
- Each run has a Swift token and a backend `task_id`. Events with another token or task
  id are dropped, so a stale task cannot update a newer item.
- Every event carrying `schema_version` must be `1.0`; the result object is checked too.
  Unknown event types are ignored.
- Terminal policy: once an item is `completed`/`failed`/`cancelled`, later events are
  ignored. If the user requests cancel before the result event is processed, the result
  is discarded and the item becomes `cancelled`; if completion was already processed,
  cancel is a no-op. This keeps the final state single-valued.
- Engine availability comes from `server.py --engines` (no model inference) and drives
  the picker, status line and timestamp/export hints. Swift must not hardcode the
  capability table.
- Cancel is two-stage: SIGINT to the backend, then after 3 seconds kill the task's
  process tree (children first, root last). `killall`/global kills are forbidden. The
  backend exposes `workdir` in the `preprocessing` event; the app removes it if a forced
  kill prevents Python cleanup. App termination (`willTerminate`) also force-kills the
  active task tree so closing the window cannot orphan ffmpeg/whisper/Python.
- Exports encode the stored unified result and call `--export-result` (TXT/JSON/SRT/VTT).
  No audio path is passed, so exporting never loads a model or re-runs ASR. SRT/VTT are
  disabled when the result has no segments.
- Launch hooks used by automation and tests: `--file` (repeatable), `--engine`,
  `--out`, `--out-dir`, `--save-result`, `--export-after`, `--export-to`,
  `--cancel-after`, `--retry-failed`, `--file-engine engine:path`,
  `--auto-quit`, `--appearance light|dark`, `--show-history`, `--dump-history PATH`.

## Queue and persistent history (v0.2 Phase 3)

Queue:

- `AppModel` owns `[TranscriptionItem]`; exactly one item transcribes at a time.
  The queue-worker result (sent after task cleanup) is the handoff point for
  adjacent Qwen/Auto items. On error/cancel, wait for actual process exit and
  start fresh. Queue drain closes worker stdin; fall back to per-file CLI when
  the catalog lacks `queue_worker: true`.
- Each item captures its engine when added. Changing the picker updates only waiting
  items, so started/completed items keep the engine that produced their result.
- `QueueLogic` is pure and unit-tested: dedupe by canonical path among non-terminal
  items, remove/clear waiting only, move waiting up/down, next waiting, retry failed.
- A failed item is retried with the same item UUID; the resulting history write updates
  the existing failed record instead of creating a second one.
- Duplicate paths are skipped while a matching item is waiting/running; a terminal item
  can be added again as a new task. Cancelling the current task auto-starts the next.
- The GUI gets duration from `AVURLAsset` and size from `URLResourceValues`; it does not
  spawn ffprobe just to populate the queue.

History storage (`~/Library/Application Support/stt-dropper/history/`):

```
records/<task-uuid>.json    one manifest per terminal task (schema_version 1.0)
results/<task-uuid>.json    unified TranscriptionResult, no audio
```

There is deliberately no monolithic `index.json`. One corrupt manifest can be
quarantined without losing every record; listing scans manifests (small, local) and
sorts by `completed_at` with fractional-second ISO-8601. Writes use `Data.write(.atomic)`.

- Only `completed` and `failed` tasks are written, after a worker result or backend exit.
  Cancelled/running tasks never create a success record.
- Result file is written before the manifest; if the manifest write fails the result is
  removed. A completed manifest is immutable: retries/duplicate callbacks cannot
  overwrite it. A failed manifest may be updated by the same task UUID on retry.
- Missing result files are kept visible with a `result_missing` error; corrupt manifests
  are moved to `records/quarantine/`; orphan results are ignored and removed by clear.
- Delete and clear refuse IDs that are non-terminal in the queue. They only touch
  `records/` and `results/`, never models, `config.json`, or source audio.
- The original audio path is stored as metadata only; audio is never copied.
- Manifests contain the original absolute path; results contain the full transcript in
  plaintext JSON. This is local-only, not uploaded, not encrypted, and has no automatic
  retention yet. README documents this explicitly.
- Delete/clear are confined to `records/` and `results/`; they must never touch models,
  `config.json`, or original media.
- History search reads result text on a background queue (filename match is cheap).
- History export encodes the stored result and calls `--export-result`; no audio path is
  passed, so opening/exporting history never loads a model or runs ASR.
- Launch hooks for tests: `--show-history`, `--dump-history PATH`.

## Model store and configuration

- Default: `~/.local/share/stt` (`whisper/`, `sensevoice/`, `qwen3-asr-0.6b-8bit/`,
  `server.py`, `transcription.py`, `.venv/`).
- `STT_ROOT` (app) / `STT_MODELS_DIR` (server) override the store.
- Finder-launched apps do not inherit shell env; the installer writes
  `~/Library/Application Support/stt-dropper/config.json` (`{"sttRoot": "..."}`), read
  by both the app and `transcription.py`.

## Build

```sh
./build.sh                       # -> ~/Applications/视频转文字.app
APP_OUT=/tmp/Some.app ./build.sh
vtool -show-build "$HOME/Applications/视频转文字.app/Contents/MacOS/STTDropper" | grep minos
```

## Test

```sh
python3 -m unittest discover -s tests -v          # unit tests, no models/ffmpeg
swiftc -O -swift-version 5 -parse-as-library -o /tmp/gui-selftest \
  app/Types.swift app/Backend.swift app/QueueLogic.swift app/HistoryStore.swift \
  tests/GuiSelfTest.swift
/tmp/gui-selftest                                 # live/fragmented JSONL, force kill
swiftc -O -swift-version 5 -parse-as-library -o /tmp/history-stress \
  app/Types.swift app/QueueLogic.swift app/HistoryStore.swift tests/HistoryStress.swift
/tmp/history-stress                               # 1000 records / 2.5M-char result
STT_RUN_INTEGRATION=1 STT_TEST_AUDIO=/path/clip.wav \
  python3 -m unittest tests.integration_real_models -v   # real models, opt-in
```

Unit tests must not download models or require ffmpeg. Use fake engines, fake
subprocess binaries, injected `probe`/`prepare`, and injected model loaders. Integration
tests are skipped unless the env vars above are set and are not run in CI.

CI (`.github/workflows/ci.yml`) runs the Python unit tests and the Swift
`GuiSelfTest`, builds the app on macOS 15 arm64, verifies `minos 14.0`, and checks
required files.

## Conventions

- No hard-coded `/Users/<name>` paths; resolve from `STT_ROOT`/config.
- No secrets, tokens, personal paths or model files in the repository.
- Pin model revisions and sha256 in `models.tsv`; pin Python deps in
  `requirements.lock`. Update both together and re-run the install in a clean store.
- Keep the app, CLI and MCP behavior aligned: engine names, defaults, legacy keys,
  `segments`, errors.
- Do not add network calls to inference paths.
- Keep README.md, README.zh-CN.md and README.ja.md in sync.

## Integrations are opt-in

The installer must not modify user configuration by default. Only these flags may:

- `--with-mcp` → append `[mcp_servers.stt]` to `~/.codex/config.toml` (with backup)
- `--with-skills` → copy skills to `~/.agents/skills`
- `--with-codex-skills` / `--with-claude-skills` → symlink into those tools' skill dirs

DeepSeek Harness is configured through its Settings UI or `cordis.patch.yml`; the
installer only prints the snippet.

## Release process

1. Bump `app/Info.plist` (`CFBundleShortVersionString`) and the README status line.
2. Run `./install.sh --check`, `./build.sh`, unit tests, integration tests and CI.
3. Review `THIRD_PARTY_NOTICES.md` against `models.tsv`/`requirements.lock`.
4. Commit on `main`. Tagging, pushing tags and creating Releases are maintainer actions;
   do not do them from an automated task without explicit approval.
5. The app is ad-hoc signed; notarization is not part of v0.2.0.

## Security boundaries

- The MCP `transcribe` tool reads any path the user can read; it is a local, trusted
  boundary. Do not expose this server over a network transport.
- `install.sh` downloads from Hugging Face, GitHub and PyPI. Model files are verified
  with SHA-256; pip packages are version-pinned but not hash-pinned.
- ffmpeg is GPL and invoked as a separate process. Do not bundle it into the app.
- Model weights are not MIT (SenseVoice/FunASR in particular); see THIRD_PARTY_NOTICES.
