# stt-dropper

**English** · [简体中文](README.zh-CN.md) · [日本語](README.ja.md)

Drag a video or audio file onto a small macOS app and get a timestamped transcript.
Everything runs on your Mac: no upload, no account, no per-minute fee.

`macOS 14+` · `Apple Silicon` · `offline` · `MIT` · `v0.2.0-dev`

## What it is

A native SwiftUI window with one job: drop a file, get text. Behind it is a local
transcription service that is also exposed as a stdio MCP server and two agent skills,
so the app, the CLI and coding agents share one backend.

```
SwiftUI app ──Process──▶ server/server.py --cli <file> --engine <name>
                              ├─ whisper.cpp            long files, phrase timestamps
                              ├─ sherpa-onnx SenseVoice optional, fastest
                              └─ mlx-audio Qwen3-ASR    best terms/punctuation
MCP client ──stdio──▶ server/server.py
```

## Features

- **Drag & drop** one or many files; they queue and run in order.
- **Three engines**: whisper.cpp, SenseVoice (optional), Qwen3-ASR via MLX.
- **Four modes**: auto, fastest, terminology, long files.
- **Timestamps** per phrase (whisper), per ~30 s block (qwen), or the whole file (SenseVoice).
- **Real progress** for whisper (ffmpeg conversion + whisper.cpp percentage), phase-based
  progress for the others, plus a live elapsed timer.
- **Cancel** a running job; the queue continues with the next file.
- **Timestamp switch** controls the display and the copied/saved text.
- **MCP + skills** for agents, both opt-in.
- **Exports**: TXT, JSON, SRT and VTT from one result; SRT/VTT are refused when the
  engine has no real timestamps.
- **Engine status** comes from the backend (`--engines`); capabilities drive timestamp
  and subtitle-export availability instead of a hardcoded table.
- **Queue & history**: batch add, one-at-a-time processing, remove/reorder/clear waiting,
  retry failed tasks, and local persistent history with search, reopen and export.
  Opening history never re-runs ASR.
- **Private by construction**: no network calls during inference.

## Install

### Requirements

- macOS **14.0 or newer**, **Apple Silicon (arm64) only**
- Xcode command line tools (`swiftc`)
- `ffmpeg` and `ffprobe` (`brew install ffmpeg`)
- `uv` (recommended) or Python **3.11+**
- about 2.5 GB free disk for the core models and the venv

### One command

```sh
gh repo clone Pzmpdm/stt-dropper
cd stt-dropper
./install.sh
```

Or, without cloning (public repo, needs `git`):

```sh
curl -fsSL https://raw.githubusercontent.com/Pzmpdm/stt-dropper/main/install.sh | bash
```

The default install downloads the **core** models (Whisper + Qwen3-ASR), creates a
pinned Python venv, installs the backend, writes the app config, and builds
`~/Applications/视频转文字.app`. It does **not** touch Codex, Claude or DSH
configuration.

Optional pieces are explicit:

```sh
./install.sh --with-sensevoice      # add the optional SenseVoice model
./install.sh --with-skills          # copy skills into ~/.agents/skills
./install.sh --with-codex-skills    # link skills into ~/.codex/skills
./install.sh --with-claude-skills   # link skills into ~/.claude/skills
./install.sh --with-mcp             # register the MCP server in ~/.codex/config.toml
```

| Option | Meaning |
|---|---|
| `--store DIR` | use another model/venv root (also `STT_ROOT`) |
| `--with-sensevoice` | download the optional SenseVoice model |
| `--with-skills` | install skills into `~/.agents/skills` |
| `--with-codex-skills` | link skills into `~/.codex/skills` (implies `--with-skills`) |
| `--with-claude-skills` | link skills into `~/.claude/skills` (implies `--with-skills`) |
| `--with-mcp` | append `[mcp_servers.stt]` to `~/.codex/config.toml` |
| `--skip-models` | do not download weights or build whisper.cpp |
| `--skip-app` | backend only |
| `--check` | report what is present, change nothing |

Models are pinned by revision and verified with SHA-256 (`models.tsv`). SenseVoice is
optional: if its download fails the installer warns and continues, and the core app
keeps working.

### Verify

```sh
./install.sh --check
```

### Manual build

```sh
./build.sh
open "$HOME/Applications/视频转文字.app"
```

## Privacy

- Audio never leaves the machine. There is no upload, no telemetry and no account.
- Inference is offline; `server/server.py` sets `HF_HUB_OFFLINE=1` and
  `TRANSFORMERS_OFFLINE=1`.
- Only the **installation** uses the network: model weights come from Hugging Face and
  GitHub, Python packages from PyPI.
- The app does not record the microphone and requests no microphone permission.
- The MCP server and CLI only read the file path you pass to them; temporary WAV files
  are created under the system temp directory and removed afterwards.
- The model store and its path are local: `~/.local/share/stt`, overridable with
  `STT_ROOT` or `~/Library/Application Support/stt-dropper/config.json`.

## Use

Drop files on the dashed area, or click it to pick files.

| Mode | Engine | Best for |
|---|---|---|
| 自动 auto | qwen ≤120 s, whisper longer | default |
| 极速 fast | SenseVoice (optional) | short clips, instant |
| 术语 terms | Qwen3-ASR | code terms, Chinese/English mixed |
| 长文件 long | whisper.cpp | multi-minute recordings |

For automation: `--file <path> --engine <engine> --out <txt>`.

## MCP and agent skills

The backend exposes `transcribe` and `list_engines` over stdio MCP. Configuration is
manual unless you pass `--with-mcp` (Codex). Snippets for Codex, DeepSeek Harness,
Claude Desktop and Cursor are in [`mcp/`](mcp/README.md).

The skills live in [`skills/`](skills): `transcribe-local` (when and how to transcribe)
and `stt-setup` (install and repair). They are only installed with `--with-skills`.

## CLI and exports

The backend also works directly:

```sh
STT="$HOME/.local/share/stt"
"$STT/.venv/bin/python" "$STT/server.py" --cli input.mp4 --engine auto   # v0.1 JSON
"$STT/.venv/bin/python" "$STT/server.py" --cli input.mp4 --json         # unified result
"$STT/.venv/bin/python" "$STT/server.py" --cli input.mp4 --jsonl        # event stream
"$STT/.venv/bin/python" "$STT/server.py" --cli input.mp4 --export srt   # txt|json|srt|vtt
"$STT/.venv/bin/python" "$STT/server.py" --engines                      # status + capabilities
"$STT/.venv/bin/python" "$STT/server.py" --export-result result.json --format srt --output out.srt
```

`--progress` keeps the `@@PROGRESS` stderr lines for compatibility; the app itself uses
`--jsonl`. The unified result adds `schema_version` and `language`. SenseVoice has no
real segment timestamps, so `--export srt|vtt` returns `export_unavailable` instead of
inventing a timeline. `--export-result` reuses a saved result and never loads a model.

## Local data and privacy

History is stored only on this Mac, under
`~/Library/Application Support/stt-dropper/history/`:

- `records/<task-id>.json` stores the filename, the **absolute path of the original
  audio/video**, engine, model, language, timestamps and durations.
- `results/<task-id>.json` stores the **full transcript in plaintext JSON**.
- Original audio/video is never copied into the history directory.
- Nothing is uploaded automatically; there is no cloud sync or telemetry.
- Deleting one history entry removes its manifest and result file. Clearing history
  removes all non-running history; models, `config.json` and original media are not
  touched.
- History is not encrypted at rest and does not yet have an automatic retention policy.

If a transcript or its source path is sensitive, delete the history entry after use.

## Architecture

- `app/` — SwiftUI UI, JSONL event reader (stdout/stderr on separate threads), engine
  catalog, serial task queue, two-stage cancellation, per-record history and result
  exports. It shells out to the backend and never links a model. `main.swift` is the
  entry point; `AppModel.swift` owns the queue and `HistoryStore.swift` the manifests.
- `server/transcription.py` — unified core: engine adapters, task lifecycle,
  progress/cancellation, result schema and TXT/JSON/SRT/VTT exporters.
- `server/server.py` — MCP/CLI facade; keeps the v0.1 JSON and `@@PROGRESS` contract.
- `install.sh` — preflight, pinned downloads, venv, opt-in integrations, app build.
- `build.sh` — compiles the Swift app (target `arm64-apple-macos14.0`), icon, bundle,
  ad-hoc signature.

## Troubleshooting

| Symptom | Fix |
|---|---|
| `macOS 14 or newer required` | upgrade macOS; older systems are unsupported |
| `Apple Silicon (arm64) only` | this app does not run on Intel Macs |
| `Python 3.11+ required` | `brew install uv` (the installer then uses Python 3.12) |
| `missing ffmpeg` | `brew install ffmpeg` |
| `engine ... unavailable` | that model is not installed; rerun `./install.sh`, or add `--with-sensevoice` |
| SenseVoice download fails | it is optional; the core install continues. Retry with `--with-sensevoice` |
| MCP tools missing | only `--with-mcp` writes the Codex config; add DSH manually in Settings → MCP |
| process killed by signal 9 | out of memory; close large apps and retry |
| Finder-launched app cannot find models | check `sttRoot` in `~/Library/Application Support/stt-dropper/config.json`, or set `STT_ROOT` |
| app does not open | requires macOS 14+; rebuild with `./build.sh` |
| whisper build fails | install `cmake` (`brew install cmake`) |

## Known limitations

- Single speaker; no diarization.
- A 1-hour video takes roughly 6–10 minutes on an M1 Pro with whisper.
- Timestamps for qwen and SenseVoice are coarse; those models expose no word timings.
- macOS 14+ and Apple Silicon only; the app is arm64-only.
- No streaming dictation; files are transcribed after they are fully read.
- The app is ad-hoc signed, not notarized; a downloaded binary would be blocked by
  Gatekeeper. Building locally is the supported path for v0.1.0.
- SenseVoice weights use the FunASR model license, not MIT.

## License

The source code in this repository is MIT © 2026 Pzmpdm; see [LICENSE](LICENSE).
Model weights and third-party tools keep their own licenses and are **not** covered by
MIT — in particular SenseVoice/FunASR, Apache-2.0 components and the GPL ffmpeg binary.
See [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).

## Layout

```
app/                  SwiftUI app sources, Info.plist
tools/                build-time icon generator
server/               stdio MCP server + CLI
skills/               transcribe-local, stt-setup (opt-in)
mcp/                  client config snippets
models.tsv            pinned model URLs + sha256
requirements.txt      direct Python dependencies
requirements.lock     full pinned environment
install.sh            installer
build.sh              app build + ad-hoc sign
AGENTS.md             contributor/agent notes
THIRD_PARTY_NOTICES.md
```

## Keep Qwen warm for a local batch

Drop several files together: with a matching backend, adjacent Qwen/Auto jobs share one worker and reuse any loaded Qwen model. The worker exits when the queue drains, on failure, or when cancelled. Older backends use the original per-file path. To compare local models and collect timings, use the optional batch CLI. See [batch usage and timing definitions](server/README.md#qwen-batch).
