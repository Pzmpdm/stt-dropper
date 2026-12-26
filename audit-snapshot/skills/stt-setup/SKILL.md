---
name: stt-setup
description: 安装、检查或修复 stt-dropper 的本地转写栈（模型、Python venv、MCP 注册、Agent 技能、macOS App）。当 `stt` MCP 工具不存在、报模型缺失、路径/权限错误，或要在一台新 Mac 上部署这个工具时使用。
---

# 安装与修复 stt-dropper

要求：macOS 14+、Apple Silicon、Xcode 命令行工具、ffmpeg；Python 3.11+ 或 uv。

## 先看现状（只读）

```sh
cd <repo>
./install.sh --check
```

会打印系统、核心组件（server / venv / whisper-cli / whisper / qwen / ffmpeg）和可选组件
（SenseVoice、技能、Codex MCP），核心缺失时返回非 0。

## 安装

```sh
./install.sh                  # 核心：whisper + qwen + App，不改任何工具配置
./install.sh --with-sensevoice
./install.sh --with-skills    # 装到 ~/.agents/skills
./install.sh --with-codex-skills
./install.sh --with-claude-skills
./install.sh --with-mcp       # 才写 ~/.codex/config.toml
./install.sh --store /path    # 自定义模型目录
```

模型按 `models.tsv` 固定 revision + SHA256。SenseVoice 是可选模型：它下载失败只警告，
不会中断整个安装；核心引擎不受影响。

## 验证

```sh
STT="$HOME/.local/share/stt"
"$STT/.venv/bin/python" "$STT/server.py" --cli <音频> --engine whisper
"$STT/.venv/bin/python" "$STT/server.py" --cli <音频> --engine qwen
"$STT/.venv/bin/python" "$STT/server.py" --cli <音频> --engine sensevoice   # 仅当已安装
```

Agent 侧应能看到 `mcp__stt__transcribe`。

## 常见故障

| 现象 | 处理 |
|---|---|
| `macOS 14 or newer required` | 升级系统；项目只支持 macOS 14+ |
| `Apple Silicon (arm64) only` | 不支持 Intel |
| `Python 3.11+ required` | `brew install uv`（安装脚本会用它建 3.12 环境） |
| `missing ffmpeg` | `brew install ffmpeg` |
| `engine ... unavailable` | 该模型没装；核心重跑 `./install.sh`，SenseVoice 加 `--with-sensevoice` |
| SenseVoice 下载失败 | 可选组件，核心照常；检查网络/代理后 `--with-sensevoice` 重试 |
| MCP 工具不存在 | 只有 `--with-mcp` 才会写 Codex 配置；DSH 在 Settings → MCP 手动添加 |
| 转写进程被信号 9 终止 | 内存不足，关闭大内存应用后重试 |
| Finder 启动的 App 找不到模型 | 检查 `~/Library/Application Support/stt-dropper/config.json` 的 `sttRoot`，或设 `STT_ROOT` |
| App 打不开 | 需要 macOS 14+；重新 `./build.sh` |

## 目录

```
$STT_ROOT/                   默认 ~/.local/share/stt
  server.py
  .venv/
  whisper/bin/whisper-cli
  whisper/ggml-large-v3-turbo-q5_0.bin
  sensevoice/                （可选）
  qwen3-asr-0.6b-8bit/
~/Library/Application Support/stt-dropper/config.json   App/CLI 共用的 sttRoot
```
