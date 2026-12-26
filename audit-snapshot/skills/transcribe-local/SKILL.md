---
name: transcribe-local
description: 本地离线语音转文字：把本地音频或视频转成带时间戳的文字稿，并按场景选择 SenseVoice / Whisper / Qwen3-ASR 引擎。当用户要求转写、转录、语音转文字、听写、生成字幕、问"这段录音说了什么"，或给出本地音视频路径要文字稿时使用。
---

# 本地语音转文字

音频不离开这台机器。优先用 `stt` MCP 的 `mcp__stt__transcribe`；没有 MCP 时用同一份后端的 CLI。

## 调用方式

```
mcp__stt__transcribe  audio_path=<绝对路径>  engine=auto  language=auto
mcp__stt__list_engines
```

返回 JSON：`text`、`segments[{start,end,text}]`、`engine`、`model`、`audio_seconds`、
`infer_seconds`、`rtf`。先看 `list_engines` 确认引擎是否可用——SenseVoice 是可选模型，
没装时不要选它。

CLI 兜底（`$STT_ROOT` 默认 `~/.local/share/stt`）：

```sh
"$STT_ROOT/.venv/bin/python" "$STT_ROOT/server.py" --cli <file> --engine auto --progress
```

`--progress` 会在 stderr 输出 `@@PROGRESS {"fraction":…,"label":…}`，适合接到进度条。

## 引擎取舍（M1 Pro 实测）

| 场景 | 引擎 | 依据 |
|---|---|---|
| 中文技术内容、术语、中英混输、要标点 | `qwen` | 9 个术语认对 7 个；5 秒 0.3 秒、83 秒 3.1 秒（热） |
| 短句、要最快 | `sensevoice`（可选） | 5 秒 0.1 秒；但 `GitHub`→`it`、`PID`→`pi`，英文会被压成小写 |
| 长文件（几分钟到一小时） | `whisper` | 83 秒 7.4 秒；一小时约 6–10 分钟；这版量化模型在真实语音上不给标点 |
| 纯静音 / 没说话 | `qwen` | 另外两个会幻觉出 `Thank you.` 或 `我.` |

`auto`：≤120 秒用 qwen，更长用 whisper。用户明确要快且 SenseVoice 可用时再换 `sensevoice`。

## 时间戳

- whisper：逐句（模型分段）
- qwen：约 30 秒一块（模型内部按静音切）
- sensevoice：整段一块

需要字幕时优先 whisper，然后用 `segments[].start/end` 生成 SRT/VTT。

## 隐私与边界

- 只处理本地文件，不上传；不要改调云端 ASR。
- 不修改源文件；转换产物在临时目录，自动清理。
- 不支持 URL/流媒体，先下载到本地。
- 没有音轨的视频会报 `ffmpeg 无法从该文件提取音频`。

## 装不上时

加载 `stt-setup` 技能，或直接跑仓库里的 `./install.sh --check`。
