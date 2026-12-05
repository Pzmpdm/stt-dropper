# stt-dropper

[English](README.md) · **简体中文** · [日本語](README.ja.md)

把视频或音频拖进一个 macOS 小窗口，直接拿到带时间戳的文字稿。
全部在本机完成：不上传、不登录、不按分钟收费。

`macOS 13+` · `Apple Silicon` · `离线` · `MIT`

## 它是什么

一个只做一件事的原生 SwiftUI 窗口：丢文件，出文字。窗口背后是一套本地转写服务
（whisper.cpp、sherpa-onnx SenseVoice、MLX 上的 Qwen3-ASR），同时以 MCP 服务器和
Agent 技能的形式暴露出来，所以 App、命令行和编码 Agent 共用同一套模型和后端。

## 特性

- **拖放**：一次拖一个或多个文件，按顺序排队处理。
- **四种模式**：自动、极速、术语、长文件。
- **时间戳**：whisper 逐句，qwen 约 30 秒一块，SenseVoice 整段一块。
- **真实进度**：whisper 有 ffmpeg 转换进度 + whisper.cpp 自己的百分比，另外两个引擎
  显示阶段进度；旁边有实时计时。
- **取消**：运行中点取消会终止当前任务，队列继续处理下一个文件。
- **时间戳开关**：同时控制界面显示和复制/保存的文本。
- **MCP + 技能**：Agent 可以直接调用 `transcribe` 和 `list_engines`。
- **默认私密**：推理阶段不产生任何网络请求。

## 安装

### 一键安装

```sh
gh repo clone Pzmpdm/stt-dropper
cd stt-dropper
./install.sh
```

`install.sh` 会做六件事：

1. 把三套模型（约 2.2 GB）下载到 `~/.local/share/stt`
2. 创建 Python 3.12 虚拟环境，装 sherpa-onnx、mlx-audio、numpy
3. 把 `server/server.py` 装进模型目录
4. 把两个 Agent 技能装到 `~/.agents/skills`
5. 如果存在 `~/.codex/config.toml`，注册 MCP 服务器
6. 编译并 ad-hoc 签名 `~/Applications/视频转文字.app`

第一次运行需要联网下模型，之后全程本地。

| 参数 | 含义 |
|---|---|
| `--store DIR` | 换一个模型/venv 目录（等同 `STT_ROOT`） |
| `--skip-models` | 模型已存在，跳过下载 |
| `--skip-app` | 只装后端和 Agent 相关 |
| `--skip-skill` | 不装技能 |
| `--skip-mcp` | 不改 Codex 配置 |
| `--check` | 只检查、不改任何东西 |

也可以不克隆，直接从 GitHub 安装（需要 `git`）：

```sh
curl -fsSL https://raw.githubusercontent.com/Pzmpdm/stt-dropper/main/install.sh | bash
```

### 手动安装

```sh
./build.sh
open "$HOME/Applications/视频转文字.app"
```

App 默认从 `~/.local/share/stt` 读模型；用 `STT_ROOT` 可以改位置。
目录结构见 [`server/README.md`](server/README.md)。

### 验证

```sh
./install.sh --check
```

## 使用

把文件拖进虚线框，或点击虚线框选文件。

| 模式 | 引擎 | 适合 |
|---|---|---|
| 自动 | 不超过 120 秒用 qwen，更长用 whisper | 默认 |
| 极速 | SenseVoice | 短句、要立刻出字 |
| 术语 | Qwen3-ASR | 编程术语、中英混输 |
| 长文件 | whisper.cpp | 几分钟以上的录音 |

自动化参数：`--file <路径> --engine <引擎> --out <txt>`。

## MCP

服务器通过 stdio MCP 暴露 `transcribe` 和 `list_engines` 两个工具，Codex、DeepSeek
Harness、Claude Desktop、Cursor 都能接。配置片段在 [`mcp/`](mcp/README.md)。

## Agent 技能

`skills/transcribe-local` 教 Agent 什么时候调用 MCP、选哪个引擎；
`skills/stt-setup` 负责安装和排查。`install.sh` 会把它们装到 `~/.agents/skills`，
并在 `~/.codex/skills`、`~/.claude/skills` 存在时建立软链。

## 环境要求

- macOS 13 及以上，Apple Silicon
- Xcode 命令行工具（`swiftc`）
- `ffmpeg`（`brew install ffmpeg`）
- 约 3 GB 可用磁盘（模型 + venv）
- 建议 16 GB 内存；qwen 路径峰值约 2.8 GB

## 限制

- 单人说话，没有说话人分离。
- M1 Pro 上用 whisper 转 1 小时视频大约要 6–10 分钟。
- qwen 和 SenseVoice 的时间戳比较粗，模型本身不提供词级时间。
- App 只支持 macOS；服务器只要 Python 能跑就能跑。

## 许可证

MIT © 2026 Pzmpdm，见 [LICENSE](LICENSE)。上游模型和工具沿用各自的许可证，来源列在
[`server/README.md`](server/README.md)。

## 目录结构

```
app/        SwiftUI App、图标生成、Info.plist
server/     stdio MCP 服务器 + CLI（App 和 Agent 共用）
skills/     transcribe-local、stt-setup
mcp/        Codex / DSH / Claude Desktop 配置片段
install.sh  一键安装
build.sh    编译并 ad-hoc 签名 .app
```
