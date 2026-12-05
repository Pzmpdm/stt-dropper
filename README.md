# 视频转文字 (stt-dropper)

A small macOS app: drag a video or audio file in, get a timestamped transcript.
Everything runs locally — no upload, no API key, no account.


## How it works

```
SwiftUI app  ──Process──▶  server/server.py --cli <file> --engine <name>
                                   │
                                   ├─ whisper.cpp (Metal)      long files, sentence timestamps
                                   ├─ sherpa-onnx SenseVoice   fastest, Chinese/mixed
                                   └─ mlx-audio Qwen3-ASR      best terms & punctuation
```

The same `server.py` is also a stdio MCP server used by DeepSeek Harness and Codex
(`transcribe`, `list_engines`), so the app, the CLI and the agents share one backend.

## Requirements

- macOS 13+, Apple Silicon
- Xcode command line tools (`swiftc`)
- The local model store at `~/.local/share/stt` (see below), or `STT_ROOT` pointing at it

## Model store

The repo does not ship the ~2.2 GB of weights. `~/.local/share/stt` must contain:

```
server.py                     copy from server/server.py (or run with STT_ROOT)
.venv/                        python 3.12 venv with sherpa-onnx, mlx-audio, numpy
whisper/bin/whisper-cli       whisper.cpp 1.9.6-dev build + dylibs
whisper/ggml-large-v3-turbo-q5_0.bin
sensevoice/sherpa-onnx-sense-voice-zh-en-ja-ko-yue-int8-2024-07-17/
qwen3-asr-0.6b-8bit/          mlx-community/Qwen3-ASR-0.6B-8bit
```

See `server/README.md` for provenance and update instructions. Set `STT_ROOT` to
relocate the store; the app passes it through to the backend.

## Build and install

```sh
./build.sh
open "$HOME/Applications/视频转文字.app"
```

`APP_OUT=/path/to/Some.app ./build.sh` installs elsewhere. The bundle is ad-hoc signed;
rebuild after edits.

## Usage

- Drag one or more files onto the dashed area, or click it to pick files.
- Engine selector:

  | 档位 | Engine | Best for |
  |---|---|---|
  | 自动 | qwen ≤120 s, whisper longer | default |
  | 极速 | SenseVoice | short clips, fastest |
  | 术语 | Qwen3-ASR | code terms, zh/en mixed |
  | 长文件 | whisper.cpp | multi-minute recordings |

- Progress: determinate for whisper (ffmpeg conversion + whisper.cpp progress), phase-based
  indeterminate for the others. Live elapsed timer; 取消 stops the current job.
- Timestamps: whisper per phrase, qwen per ~30 s block, SenseVoice one block. The 时间戳
  switch controls both display and copy/save output.
- Launch arguments for automation: `--file <path> --engine <engine> --out <txt>`.

## Limitations

- One speaker, one file at a time; no diarization.
- A 1-hour video takes roughly 6–10 minutes on an M1 Pro with whisper; use 极速 for speed.
- Timestamps come from the model's own segmentation; qwen/sensevoice are coarse.
- The app depends on the model store; moving it without `STT_ROOT` breaks transcription.
