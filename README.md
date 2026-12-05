# stt-dropper

**English** · [简体中文](README.zh-CN.md) · [日本語](README.ja.md)

Drag a video or audio file onto a small macOS app and get a timestamped transcript.
Everything runs on your Mac — no upload, no account, no per-minute fee.

`macOS 13+` · `Apple Silicon` · `offline` · `MIT`

## What it is

A native SwiftUI window with one job: drop a file, get text. Behind it sits a local
transcription service (whisper.cpp, sherpa-onnx SenseVoice, Qwen3-ASR via MLX) that is
also exposed as an MCP server and an agent skill, so the app, the CLI and coding agents
share one backend and one set of models.

## Features

- **Drag & drop** one or many files; they queue and run in order.
- **Four modes**: auto, fastest, terminology, long files.
- **Timestamps** per phrase (whisper), per ~30 s block (qwen), or whole file (SenseVoice).
- **Real progress** for whisper (ffmpeg conversion + whisper.cpp percentage), phase-based
  progress for the others, plus a live elapsed timer.
- **Cancel** a running job; the queue continues with the next file.
- **Timestamp switch** controls both the display and the copied/saved text.
- **MCP + skill**: agents call `transcribe` and `list_engines` directly.
- **Private by construction**: no network calls at inference time.

## Install

### One command

```sh
gh repo clone Pzmpdm/stt-dropper
cd stt-dropper
./install.sh
```

`install.sh` does six things:

1. downloads the three model sets (~2.2 GB) into `~/.local/share/stt`
2. creates a Python 3.12 venv with sherpa-onnx, mlx-audio and numpy
3. installs `server/server.py` into the store
4. installs the two agent skills into `~/.agents/skills`
5. registers the MCP server in `~/.codex/config.toml` when that file exists
6. builds and ad-hoc signs `~/Applications/视频转文字.app`

The first run needs network for the models; every later run is local.

| Option | Meaning |
|---|---|
| `--store DIR` | use another model/venv root (also `STT_ROOT`) |
| `--skip-models` | models are already downloaded |
| `--skip-app` | backend and agents only |
| `--skip-skill` | do not install skills |
| `--skip-mcp` | do not touch the Codex config |
| `--check` | report what is present, change nothing |

Or install straight from GitHub without cloning (needs `git`):

```sh
curl -fsSL https://raw.githubusercontent.com/Pzmpdm/stt-dropper/main/install.sh | bash
```

### Manual

```sh
./build.sh
open "$HOME/Applications/视频转文字.app"
```

The app expects the model store at `~/.local/share/stt`; set `STT_ROOT` to relocate it.
The store layout is documented in [`server/README.md`](server/README.md).

### Verify

```sh
./install.sh --check
```

## Use

Drop files on the dashed area, or click it to pick files.

| Mode | Engine | Best for |
|---|---|---|
| 自动 auto | qwen ≤120 s, whisper longer | default |
| 极速 fast | SenseVoice | short clips, instant |
| 术语 terms | Qwen3-ASR | code terms, Chinese/English mixed |
| 长文件 long | whisper.cpp | multi-minute recordings |

For automation: `--file <path> --engine <engine> --out <txt>`.

## MCP

The server exposes two tools, `transcribe` and `list_engines`, over stdio MCP. Codex,
DeepSeek Harness, Claude Desktop and Cursor can all connect to it. Config snippets live in
[`mcp/`](mcp/README.md).

## Agent skills

`skills/transcribe-local` teaches an agent when to call the MCP tool and which engine to
pick; `skills/stt-setup` covers install and repair. `install.sh` copies both to
`~/.agents/skills` and links them into `~/.codex/skills` and `~/.claude/skills` when those
directories exist.

## Requirements

- macOS 13 or newer, Apple Silicon
- Xcode command line tools (`swiftc`)
- `ffmpeg` (`brew install ffmpeg`)
- ~3 GB free disk for models and the venv
- 16 GB RAM recommended; the qwen path peaks around 2.8 GB

## Limits

- Single speaker; no diarization.
- A 1-hour video takes roughly 6–10 minutes on an M1 Pro with whisper.
- Timestamps for qwen and SenseVoice are coarse; those models expose no word timings.
- The app is macOS-only; the server runs anywhere Python runs.

## License

MIT © 2026 Pzmpdm. See [LICENSE](LICENSE). The upstream models and tools keep their own
licenses; sources are listed in [`server/README.md`](server/README.md).

## Layout

```
app/        SwiftUI app, icon generator, Info.plist
server/     stdio MCP server + CLI (shared by the app and agents)
skills/     transcribe-local, stt-setup
mcp/        Codex / DSH / Claude Desktop config snippets
install.sh  one-shot installer
build.sh    build and ad-hoc sign the .app
```
