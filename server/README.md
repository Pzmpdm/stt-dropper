# Local STT store

Self-contained, per-user speech-to-text for agent runtimes (DeepSeek Harness, Codex).
Audio never leaves the machine.

## Layout

```
~/.local/share/stt/
  server.py                     MCP stdio server (transcribe, list_engines)
  .venv/                        uv venv: sherpa-onnx 2.0.3, mlx-audio 0.6.9, numpy
  whisper/bin/whisper-cli       whisper.cpp 1.9.6-dev (commit 1978877) + dylibs
  whisper/ggml-large-v3-turbo-q5_0.bin
  sensevoice/sherpa-onnx-sense-voice-zh-en-ja-ko-yue-int8-2024-07-17/
  qwen3-asr-0.6b-8bit/          mlx-community/Qwen3-ASR-0.6B-8bit
```

Overrides: `STT_MODELS_DIR`, `STT_WHISPER_CLI`, `STT_WHISPER_MODEL`,
`STT_SENSEVOICE_DIR`, `STT_QWEN_DIR`.

## Engines

| engine | model | notes |
|---|---|---|
| sensevoice | SenseVoice Small int8, 2024-07-17 | CPU, fastest (~0.1 s / 5 s) |
| whisper | large-v3-turbo q5_0 | Metal, best for long files; no punctuation on real speech, may emit Traditional on short zh clips |
| qwen | Qwen3-ASR 0.6B 8bit | M1 GPU, best terms/punctuation, ~3 s cold load |

`auto`: <=120 s -> qwen, longer -> whisper.

## Provenance

- whisper.cpp: https://github.com/ggml-org/whisper.cpp (MIT), model from
  https://huggingface.co/ggerganov/whisper.cpp (MIT)
- SenseVoice: https://github.com/FunAudioLLM/SenseVoice (weights under the FunASR model license)
- Qwen3-ASR: https://huggingface.co/Qwen/Qwen3-ASR-0.6B (Apache-2.0),
  MLX conversion https://huggingface.co/mlx-community/Qwen3-ASR-0.6B-8bit (commit 89e96d9)

## Use

DSH: `mcp-manager.servers.stt` in `~/.dsh/profiles/desktop/cordis.patch.yml`.
Codex: `[mcp_servers.stt]` in `~/.codex/config.toml`.
Skill: `~/.agents/skills/transcribe-local` (symlinked from `~/.codex/skills/transcribe-local`).

## Update a model

Replace the directory/file in place, keep the path, and restart the agent.
`server.py` imports lazily, so no cache to clear.
