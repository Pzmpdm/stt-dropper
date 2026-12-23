# stt-dropper

[English](README.md) · **简体中文** · [日本語](README.ja.md)

把视频或音频拖进一个 macOS 小窗口，直接拿到带时间戳的文字稿。
全部在本机完成：不上传、不登录、不按分钟收费。

`macOS 14+` · `Apple Silicon` · `离线` · `MIT` · `v0.2.0-dev`

## 它是什么

一个只做一件事的原生 SwiftUI 窗口：丢文件，出文字。窗口背后是一套本地转写服务，
同时以 stdio MCP 服务器和两个 Agent 技能的形式暴露出来，App、命令行和编码 Agent
共用同一套后端。

```
SwiftUI App ──Process──▶ server/server.py --cli <文件> --engine <引擎>
                              ├─ whisper.cpp            长文件、逐句时间戳
                              ├─ sherpa-onnx SenseVoice 可选、最快
                              └─ mlx-audio Qwen3-ASR    术语/标点最好
MCP 客户端 ──stdio──▶ server/server.py
```

## 特性

- **拖放**：一次拖一个或多个文件，按顺序排队。
- **三个引擎**：whisper.cpp、SenseVoice（可选）、MLX 上的 Qwen3-ASR。
- **四种模式**：自动、极速、术语、长文件。
- **时间戳**：whisper 逐句，qwen 约 30 秒一块，SenseVoice 整段一块。
- **真实进度**：whisper 有 ffmpeg 转换进度 + whisper.cpp 自己的百分比，另外两个引擎
  显示阶段进度；旁边有实时计时。
- **取消**：运行中点取消会终止当前任务，队列继续处理下一个文件。
- **时间戳开关**：同时控制界面显示和复制/保存的文本。
- **MCP + 技能**：供 Agent 使用，全部按需安装。
- **导出**：统一结果可导出 TXT、JSON、SRT、VTT；没有真实时间戳的引擎不会生成字幕时间轴。
- **引擎状态**来自后端 `--engines`，时间戳与字幕导出能力由真实 capabilities 决定，
  不在 Swift 里硬编码。
- **队列与历史**：批量添加、串行处理、删除/调整等待顺序、清空等待、失败重试；
  完成/失败记录本地持久化，可搜索、重新打开和导出，打开历史不会重新跑 ASR。
- **默认私密**：推理阶段不产生任何网络请求。

## 安装

### 环境要求

- macOS **14.0 及以上**，**仅 Apple Silicon（arm64）**
- Xcode 命令行工具（`swiftc`）
- `ffmpeg` 和 `ffprobe`（`brew install ffmpeg`）
- `uv`（推荐）或 Python **3.11+**
- 约 2.5 GB 可用磁盘（核心模型 + venv）

### 一条命令

```sh
gh repo clone Pzmpdm/stt-dropper
cd stt-dropper
./install.sh
```

不克隆也可以（仓库公开，需要 `git`）：

```sh
curl -fsSL https://raw.githubusercontent.com/Pzmpdm/stt-dropper/main/install.sh | bash
```

默认安装会下载**核心模型**（Whisper + Qwen3-ASR）、创建固定版本的 Python 环境、
安装后端、写入 App 配置，并构建 `~/Applications/视频转文字.app`。
它**不会**修改 Codex、Claude 或 DSH 的任何配置。

可选组件必须显式开启：

```sh
./install.sh --with-sensevoice      # 安装可选的 SenseVoice 模型
./install.sh --with-skills          # 把技能装到 ~/.agents/skills
./install.sh --with-codex-skills    # 链到 ~/.codex/skills
./install.sh --with-claude-skills   # 链到 ~/.claude/skills
./install.sh --with-mcp             # 在 ~/.codex/config.toml 注册 MCP
```

| 参数 | 含义 |
|---|---|
| `--store DIR` | 换一个模型/venv 目录（等同 `STT_ROOT`） |
| `--with-sensevoice` | 下载可选的 SenseVoice 模型 |
| `--with-skills` | 技能装到 `~/.agents/skills` |
| `--with-codex-skills` | 链到 `~/.codex/skills`（隐含 `--with-skills`） |
| `--with-claude-skills` | 链到 `~/.claude/skills`（隐含 `--with-skills`） |
| `--with-mcp` | 向 `~/.codex/config.toml` 追加 `[mcp_servers.stt]` |
| `--skip-models` | 不下载模型、不编译 whisper.cpp |
| `--skip-app` | 只装后端 |
| `--check` | 只检查，不改任何东西 |

模型按 revision 固定，并用 SHA-256 校验（`models.tsv`）。SenseVoice 是可选的：
下载失败只会警告并继续，核心功能不受影响。

### 验证

```sh
./install.sh --check
```

### 手动构建

```sh
./build.sh
open "$HOME/Applications/视频转文字.app"
```

## 隐私

- 音频不离开这台机器：不上传、无遥测、无账号。
- 推理阶段离线；`server/server.py` 设置 `HF_HUB_OFFLINE=1` 和
  `TRANSFORMERS_OFFLINE=1`。
- 只有**安装阶段**联网：模型来自 Hugging Face / GitHub，Python 包来自 PyPI。
- App 不录音，也不申请麦克风权限。
- MCP 服务器和 CLI 只读你传入的文件路径；临时 WAV 写在系统临时目录，用完删除。
- 模型目录是本地的：默认 `~/.local/share/stt`，可用 `STT_ROOT` 或
  `~/Library/Application Support/stt-dropper/config.json` 修改。

## 使用

把文件拖进虚线框，或点击虚线框选文件。

| 模式 | 引擎 | 适合 |
|---|---|---|
| 自动 | 不超过 120 秒用 qwen，更长用 whisper | 默认 |
| 极速 | SenseVoice（可选） | 短句、要立刻出字 |
| 术语 | Qwen3-ASR | 编程术语、中英混输 |
| 长文件 | whisper.cpp | 几分钟以上的录音 |

自动化参数：`--file <路径> --engine <引擎> --out <txt>`。

## MCP 与 Agent 技能

后端通过 stdio MCP 暴露 `transcribe` 和 `list_engines`。除了 `--with-mcp`（Codex）
之外，配置都需要手动完成。Codex、DeepSeek Harness、Claude Desktop、Cursor 的配置
片段在 [`mcp/`](mcp/README.md)。

技能在 [`skills/`](skills)：`transcribe-local`（何时、如何转写）和 `stt-setup`
（安装与修复）。只有加 `--with-skills` 才会安装。

## CLI 与导出

后端也可以直接调用：

```sh
STT="$HOME/.local/share/stt"
"$STT/.venv/bin/python" "$STT/server.py" --cli input.mp4 --engine auto   # v0.1 JSON
"$STT/.venv/bin/python" "$STT/server.py" --cli input.mp4 --json         # 统一结果
"$STT/.venv/bin/python" "$STT/server.py" --cli input.mp4 --jsonl        # 事件流
"$STT/.venv/bin/python" "$STT/server.py" --cli input.mp4 --export srt   # txt|json|srt|vtt
"$STT/.venv/bin/python" "$STT/server.py" --engines                      # 状态 + 能力
"$STT/.venv/bin/python" "$STT/server.py" --export-result result.json --format srt --output out.srt
```

`--progress` 保留 `@@PROGRESS` stderr 行以兼容旧版；GUI 本身使用 `--jsonl`。统一结果
增加 `schema_version` 和 `language`。SenseVoice 没有真实的片段级时间戳，
`--export srt|vtt` 会返回 `export_unavailable`，而不是伪造时间轴。
`--export-result` 直接复用已保存的结果，不会加载模型或重新推理。

## 本地数据与隐私

历史记录只保存在本机
`~/Library/Application Support/stt-dropper/history/`：

- `records/<task-id>.json` 保存文件名、**原始音视频的绝对路径**、引擎、模型、语言、
  时间戳和耗时。
- `results/<task-id>.json` 保存**明文 JSON 的完整转写文本**。
- 原始音视频不会复制到历史目录。
- 不会自动上传，没有云同步，也没有遥测。
- 删除单条历史会同时删除 manifest 和结果文件；清空历史会删除所有非运行中的历史，
  不会碰模型、`config.json` 或原始媒体文件。
- 历史目前不加密，也没有自动保留期限。

如果某份转写或源文件路径敏感，用完请删除对应历史记录。

## 架构

- `app/` — SwiftUI 界面、JSONL 事件读取（stdout/stderr 独立线程）、引擎状态查询、
  串行任务队列、两级取消、逐任务历史与结果导出；通过子进程调用后端，不链接模型。
  `main.swift` 是入口，`AppModel.swift` 管理队列，`HistoryStore.swift` 管理清单。
- `server/transcription.py` — 统一核心：引擎适配、任务生命周期、进度/取消、结果 schema
  和 TXT/JSON/SRT/VTT 导出。
- `server/server.py` — MCP/CLI 门面；保持 v0.1 的 JSON 与 `@@PROGRESS` 契约。
- `install.sh` — 预检、固定版本下载、venv、按需集成、构建 App。
- `build.sh` — 编译 Swift App（target `arm64-apple-macos14.0`）、图标、打包、ad-hoc 签名。

## 故障排查

| 现象 | 处理 |
|---|---|
| `macOS 14 or newer required` | 升级系统；旧系统不支持 |
| `Apple Silicon (arm64) only` | 不支持 Intel Mac |
| `Python 3.11+ required` | `brew install uv`（安装脚本会用它建 3.12 环境） |
| `missing ffmpeg` | `brew install ffmpeg` |
| `engine ... unavailable` | 对应模型没装；重跑 `./install.sh`，或加 `--with-sensevoice` |
| SenseVoice 下载失败 | 它是可选的，核心安装会继续；可以用 `--with-sensevoice` 重试 |
| MCP 工具不存在 | 只有 `--with-mcp` 会写 Codex 配置；DSH 在 Settings → MCP 手动添加 |
| 转写进程被信号 9 终止 | 内存不足，关掉大内存应用后重试 |
| Finder 启动的 App 找不到模型 | 检查 `~/Library/Application Support/stt-dropper/config.json` 的 `sttRoot`，或设 `STT_ROOT` |
| App 打不开 | 需要 macOS 14+；用 `./build.sh` 重新构建 |
| whisper 编译失败 | 安装 `cmake`（`brew install cmake`） |

## 已知限制

- 单人说话，没有说话人分离。
- M1 Pro 上用 whisper 转 1 小时视频大约要 6–10 分钟。
- qwen 和 SenseVoice 的时间戳比较粗，模型本身不提供词级时间。
- 只支持 macOS 14+ 和 Apple Silicon；App 是 arm64。
- 没有流式听写；文件需要完整读取后再转写。
- App 是 ad-hoc 签名，未公证；从网络下载的二进制会被 Gatekeeper 拦。v0.1.0 支持的
  方式是本地构建。
- SenseVoice 权重使用 FunASR 模型许可，不是 MIT。

## 许可证

本仓库源码采用 MIT © 2026 Pzmpdm，见 [LICENSE](LICENSE)。
模型权重和第三方工具保留各自的许可证，**不**在 MIT 覆盖范围内——尤其是
SenseVoice/FunASR、Apache-2.0 组件和 GPL 的 ffmpeg。详见
[THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md)。

## 目录结构

```
app/                  SwiftUI App 源码、Info.plist
tools/                构建时图标生成
server/               stdio MCP 服务器 + CLI
skills/               transcribe-local、stt-setup（按需安装）
mcp/                  各客户端配置片段
models.tsv            固定模型 URL + sha256
requirements.txt      直接 Python 依赖
requirements.lock     完整固定环境
install.sh            安装脚本
build.sh              App 构建 + ad-hoc 签名
AGENTS.md             贡献者/Agent 说明
THIRD_PARTY_NOTICES.md
```

## 批量转写：让 Qwen 只加载一次

一次拖入多份音视频：新版后端会让相邻的 Qwen／自动模式任务共用进程，已载入的 Qwen 模型无需重载。队列清空、取消或失败时释放进程；旧版后端仍按文件启动。对比本地模型、记录分阶段耗时请用批处理 CLI。见[用法与计时口径](server/README.md#qwen-batch)。
