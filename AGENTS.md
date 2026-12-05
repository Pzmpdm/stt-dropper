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
app/                  SwiftUI app, Info.plist, icon generator
server/
  transcription.py    unified core: engines, task lifecycle, exports
  server.py           stdio MCP protocol + v0.1-compatible CLI
  README.md           backend notes
tests/
  test_transcription.py       unit tests (no models, no ffmpeg)
  integration_real_models.py  real models, opt-in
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
STT_RUN_INTEGRATION=1 STT_TEST_AUDIO=/path/clip.wav \
  python3 -m unittest tests.integration_real_models -v   # real models, opt-in
```

Unit tests must not download models or require ffmpeg. Use fake engines, fake
subprocess binaries, injected `probe`/`prepare`, and injected model loaders. Integration
tests are skipped unless the env vars above are set and are not run in CI.

CI (`.github/workflows/ci.yml`) runs unit tests, syntax checks, builds the app on
macOS 15 arm64, verifies `minos 14.0`, and checks required files.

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
5. The app is ad-hoc signed; notarization is not part of v0.1.0.

## Security boundaries

- The MCP `transcribe` tool reads any path the user can read; it is a local, trusted
  boundary. Do not expose this server over a network transport.
- `install.sh` downloads from Hugging Face, GitHub and PyPI. Model files are verified
  with SHA-256; pip packages are version-pinned but not hash-pinned.
- ffmpeg is GPL and invoked as a separate process. Do not bundle it into the app.
- Model weights are not MIT (SenseVoice/FunASR in particular); see THIRD_PARTY_NOTICES.
