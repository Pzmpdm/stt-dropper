---
name: stt-setup
description: 安装、检查或修复 stt-dropper 的本地转写栈（模型、Python venv、MCP 注册、Agent 技能、macOS App）。当 `stt` MCP 工具不存在、报模型缺失、路径/权限错误，或要在一台新 Mac 上部署这个工具时使用。
---

# 安装与修复 stt-dropper

## 先看现状

```sh
cd <repo>
./install.sh --check
```

它会打印模型、venv、whisper 二进制、MCP 配置各自是否就绪。

## 一键安装

```sh
./install.sh              # 全部：模型 + venv + server + 技能 + Codex MCP + App
./install.sh --skip-models   # 模型已存在时
./install.sh --skip-app      # 只要后端/MCP
```

首次运行会下载约 2.2 GB 模型，装 Python 依赖，编译 App 并 ad-hoc 签名。

## 安装后验证

```sh
"$HOME/.local/share/stt/.venv/bin/python" "$HOME/.local/share/stt/server.py" \
  --cli <任意音频> --engine sensevoice
```

有 JSON 输出即成功。Agent 侧应该能看到 `mcp__stt__transcribe`。

## 常见故障

| 现象 | 处理 |
|---|---|
| `engine ... unavailable` | 该模型目录缺失，重跑 `./install.sh`（不要加 `--skip-models`） |
| `ffmpeg 无法从该文件提取音频` | 视频没有音轨，或 ffmpeg 不在 `/opt/homebrew/bin` |
| MCP 工具不存在 | 重启 Agent；DSH 在 Settings → MCP 里确认 `stt` 已启用 |
| 转写进程被信号 9 终止 | 系统内存不足，关掉大内存应用后重试 |
| App 打开就崩 | 重新 `./build.sh`；检查 `~/Applications/视频转文字.app` 是否完整 |
| 模型想换位置 | 设 `STT_ROOT`，App、CLI、MCP 都读它 |

## 目录约定

```
$STT_ROOT/                   默认 ~/.local/share/stt
  server.py
  .venv/
  whisper/bin/whisper-cli
  whisper/ggml-large-v3-turbo-q5_0.bin
  sensevoice/sherpa-onnx-sense-voice-...-int8-2024-07-17/
  qwen3-asr-0.6b-8bit/
```
