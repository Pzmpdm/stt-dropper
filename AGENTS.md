# AGENTS.md

Working notes for agents and contributors. Read this before changing the project.

## What this is

A macOS app that turns local video/audio into timestamped text, plus a shared local
backend exposed as a stdio MCP server and two agent skills.

```
SwiftUI app ──Process──▶ server/server.py --cli <file> --engine <name>
                              ├─ whisper.cpp (Metal)      long files, phrase timestamps
                              ├─ sherpa-onnx SenseVoice   optional, fastest
                              └─ mlx-audio Qwen3-ASR      best terms/punctuation
MCP client ──stdio──▶ server/server.py
```

No audio leaves the machine. The installer downloads model weights once; inference is
offline (`HF_HUB_OFFLINE=1`, `TRANSFORMERS_OFFLINE=1` in `server/server.py`).

## Supported environment

- macOS **14.0+**, **Apple Silicon (arm64) only**. The app is compiled with
  `-target arm64-apple-macos14.0`; do not lower it without auditing `onChange` and
  `TimelineView` usage.
- Xcode command line tools (`swiftc`), `ffmpeg`/`ffprobe`, `cmake` (only when
  whisper.cpp must be built), `uv` or Python 3.11+.

## Layout

```
app/                 SwiftUI app, Info.plist, icon generator
server/              stdio MCP server + CLI (shared by app and agents)
skills/              transcribe-local, stt-setup (installed opt-in)
mcp/                 Codex / DSH / Claude Desktop / Cursor config snippets
install.sh           installer (models, venv, server, optional integrations, app)
build.sh             compile + icon + bundle + ad-hoc sign
models.tsv           pinned model URLs + sha256 + destination
requirements.txt     direct dependencies
requirements.lock    full pinned Python environment
THIRD_PARTY_NOTICES  licenses of models, tools and dependencies
```

## Model store and configuration

- Default store: `~/.local/share/stt` (`whisper/`, `sensevoice/`, `qwen3-asr-0.6b-8bit/`,
  `server.py`, `.venv/`).
- `STT_ROOT` (app) / `STT_MODELS_DIR` (server) override the store.
- Finder-launched apps do not inherit shell environment; the installer writes
  `~/Library/Application Support/stt-dropper/config.json` (`{"sttRoot": "..."}`), which
  both the app and `server.py` read after the environment variable.
- SenseVoice is **optional**. Core install is Whisper + Qwen. Only `--with-sensevoice`
  downloads it; a failure there must not abort the install.

## Build

```sh
./build.sh                       # -> ~/Applications/视频转文字.app
APP_OUT=/tmp/Some.app ./build.sh # alternate destination
```

The app must keep `minos 14.0`; verify with:

```sh
vtool -show-build "$HOME/Applications/视频转文字.app/Contents/MacOS/STTDropper" | grep minos
```

## Test

There are no bundled models in CI. Minimal local checks:

```sh
./install.sh --check                          # system + core components
python3 -m py_compile server/server.py
bash -n install.sh && bash -n build.sh
./install.sh --help
```

With a populated store, smoke-test the CLI and all available engines:

```sh
STT="$HOME/.local/share/stt"
"$STT/.venv/bin/python" "$STT/server.py" --cli test.wav --engine whisper
"$STT/.venv/bin/python" "$STT/server.py" --cli test.wav --engine qwen
"$STT/.venv/bin/python" "$STT/server.py" --cli test.wav --engine sensevoice
```

MCP smoke test: start `server.py` as a stdio JSON-RPC server, send `initialize`,
`tools/list`, then `tools/call` for `list_engines` and `transcribe`.

CI (`.github/workflows/ci.yml`) checks syntax, builds the app on macOS 14, verifies
`minos 14.0`, and confirms the installer help/required files.

## Conventions

- No hard-coded `/Users/<name>` paths; resolve from `STT_ROOT`/config.
- No secrets, tokens, personal paths or model files in the repository.
- Pin model revisions and sha256 in `models.tsv`; pin Python deps in
  `requirements.lock`. Update both together and re-run the install in a clean store.
- Keep the app and `server.py` behavior aligned: engine names, defaults, timestamp
  output (`segments`), error messages.
- Do not add network calls to inference paths.
- Keep README.md, README.zh-CN.md and README.ja.md in sync when behavior changes.

## Integrations are opt-in

The installer must not modify user configuration by default. Only these flags may:

- `--with-mcp` → append `[mcp_servers.stt]` to `~/.codex/config.toml` (with backup)
- `--with-skills` → copy skills to `~/.agents/skills`
- `--with-codex-skills` / `--with-claude-skills` → symlink into those tools' skill dirs

DeepSeek Harness is configured through its Settings UI or `cordis.patch.yml`; the
installer only prints the snippet. Never edit DSH/Codex/Claude configs implicitly.

## Release process

1. Bump `app/Info.plist` (`CFBundleShortVersionString`) and the README status line.
2. Run `./install.sh --check`, `./build.sh`, the CLI/MCP smoke tests, and CI.
3. Review `THIRD_PARTY_NOTICES.md` against `models.tsv`/`requirements.lock`.
4. Commit on `main`. Tagging, pushing tags and creating Releases are maintainer actions;
   do not do them from an automated task without explicit approval.
5. The app is ad-hoc signed; notarization is not part of v0.1.0.

## Security boundaries

- The MCP `transcribe` tool reads any path the user can read; it is a local, trusted
  boundary. Do not expose this server over a network transport.
- `install.sh` downloads from Hugging Face, GitHub and PyPI. Checksums cover model
  files, not pip packages; `requirements.lock` pins versions but not hashes.
- ffmpeg is GPL and invoked as a separate process. Do not bundle it into the app.
- Model weights are not MIT (SenseVoice/FunASR in particular); see THIRD_PARTY_NOTICES.
