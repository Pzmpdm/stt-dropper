# stt-dropper

[English](README.md) · [简体中文](README.zh-CN.md) · **日本語**

動画や音声ファイルを小さな macOS アプリにドラッグするだけで、タイムスタンプ付きの
文字起こしが得られます。処理はすべて Mac 上で完結し、アップロードもアカウント登録も
従量課金もありません。

`macOS 14+` · `Apple Silicon` · `オフライン` · `MIT` · `v0.2.0-dev`

## これは何か

「ファイルを落とすと文字になる」だけを目的にしたネイティブ SwiftUI ウィンドウです。
裏側にはローカルの文字起こしサービスがあり、同じものが stdio MCP サーバーと 2 つの
Agent スキルとして公開されています。アプリ、CLI、コーディング Agent が同じ
バックエンドを共有します。

```
SwiftUI アプリ ──Process──▶ server/server.py --cli <ファイル> --engine <エンジン>
                              ├─ whisper.cpp            長いファイル、文ごとの時刻
                              ├─ sherpa-onnx SenseVoice 任意、最速
                              └─ mlx-audio Qwen3-ASR    用語・句読点が最良
MCP クライアント ──stdio──▶ server/server.py
```

## 特長

- **ドラッグ＆ドロップ**：複数ファイルをまとめて投入でき、順番に処理します。
- **3 つのエンジン**：whisper.cpp、SenseVoice（任意）、MLX 上の Qwen3-ASR。
- **4 つのモード**：自動、高速、用語、長いファイル。
- **タイムスタンプ**：whisper は文ごと、qwen は約 30 秒ごと、SenseVoice は全体で 1 つ。
- **実際の進捗**：whisper は ffmpeg の変換進捗と whisper.cpp 自身の割合、他はフェーズ
  表示。経過時間も表示します。
- **キャンセル**：実行中の処理を止め、次のファイルへ進みます。
- **タイムスタンプ切り替え**：表示とコピー／保存テキストの両方に効きます。
- **MCP + スキル**：Agent 向け、すべて任意インストール。
- **エクスポート**：TXT / JSON / SRT / VTT。実際のタイムスタンプがないエンジンでは
  字幕タイムラインを生成しません。
- **エンジン状態**はバックエンドの `--engines` から取得し、タイムスタンプと字幕出力の
  可否は実際の capabilities で決まります（Swift 側に固定表を持ちません）。
- **キューと履歴**：一括追加、1 件ずつの実行、待機の削除・並べ替え、失敗の再試行、
  完了/失敗履歴のローカル保存（検索・再表示・エクスポート）。履歴を開いても ASR は
  再実行しません。
- **設計からプライベート**：推論時にネットワーク通信は行いません。

## インストール

### 必要なもの

- macOS **14.0 以降**、**Apple Silicon（arm64）のみ**
- Xcode コマンドラインツール（`swiftc`）
- `ffmpeg` と `ffprobe`（`brew install ffmpeg`）
- `uv`（推奨）または Python **3.11+**
- コアモデルと venv 用に約 2.5 GB の空きディスク

### ワンコマンド

```sh
gh repo clone Pzmpdm/stt-dropper
cd stt-dropper
./install.sh
```

クローンせずに（公開リポジトリ、`git` が必要）：

```sh
curl -fsSL https://raw.githubusercontent.com/Pzmpdm/stt-dropper/main/install.sh | bash
```

既定のインストールでは**コアモデル**（Whisper + Qwen3-ASR）を取得し、固定バージョンの
Python 環境を作成し、バックエンドを導入し、アプリ設定を書き込み、
`~/Applications/视频转文字.app` をビルドします。Codex、Claude、DSH の設定は
**変更しません**。

任意の機能は明示的に指定します：

```sh
./install.sh --with-sensevoice      # 任意の SenseVoice モデルを追加
./install.sh --with-skills          # スキルを ~/.agents/skills に導入
./install.sh --with-codex-skills    # ~/.codex/skills にリンク
./install.sh --with-claude-skills   # ~/.claude/skills にリンク
./install.sh --with-mcp             # ~/.codex/config.toml に MCP を登録
```

| オプション | 意味 |
|---|---|
| `--store DIR` | モデル／venv の場所を変更（`STT_ROOT` と同じ） |
| `--with-sensevoice` | 任意の SenseVoice モデルを取得 |
| `--with-skills` | スキルを `~/.agents/skills` に導入 |
| `--with-codex-skills` | `~/.codex/skills` にリンク（`--with-skills` を含む） |
| `--with-claude-skills` | `~/.claude/skills` にリンク（`--with-skills` を含む） |
| `--with-mcp` | `~/.codex/config.toml` に `[mcp_servers.stt]` を追加 |
| `--skip-models` | モデル取得と whisper.cpp のビルドを行わない |
| `--skip-app` | バックエンドのみ |
| `--check` | 確認のみで何も変更しない |

モデルは revision を固定し、SHA-256 で検証します（`models.tsv`）。SenseVoice は任意で、
取得に失敗しても警告して継続し、コア機能は動作します。

### 確認

```sh
./install.sh --check
```

### 手動ビルド

```sh
./build.sh
open "$HOME/Applications/视频转文字.app"
```

## プライバシー

- 音声はマシンの外に出ません。アップロード、テレメトリ、アカウントはありません。
- 推論はオフラインです。`server/server.py` は `HF_HUB_OFFLINE=1` と
  `TRANSFORMERS_OFFLINE=1` を設定します。
- ネットワークを使うのは**インストール時のみ**です。モデルは Hugging Face と GitHub、
  Python パッケージは PyPI から取得します。
- アプリはマイクを録音せず、マイク権限も要求しません。
- MCP サーバーと CLI は渡されたファイルパスだけを読みます。一時 WAV はシステムの
  一時ディレクトリに作り、処理後に削除します。
- モデルの場所はローカルです：既定は `~/.local/share/stt`、`STT_ROOT` または
  `~/Library/Application Support/stt-dropper/config.json` で変更できます。

## 使い方

点線の枠にファイルをドロップするか、枠をクリックして選択します。

| モード | エンジン | 向いている用途 |
|---|---|---|
| 自動 | 120 秒以下は qwen、それ以上は whisper | 既定 |
| 高速 | SenseVoice（任意） | 短い音声、即時性重視 |
| 用語 | Qwen3-ASR | プログラミング用語、中国語・英語混在 |
| 長いファイル | whisper.cpp | 数分以上の録音 |

自動化用に `--file <パス> --engine <エンジン> --out <txt>` も使えます。

## MCP と Agent スキル

バックエンドは stdio MCP で `transcribe` と `list_engines` を公開します。`--with-mcp`
（Codex）以外は手動設定です。Codex、DeepSeek Harness、Claude Desktop、Cursor の
設定例は [`mcp/`](mcp/README.md) にあります。

スキルは [`skills/`](skills)：`transcribe-local`（いつ、どう文字起こしするか）と
`stt-setup`（インストールと修復）。`--with-skills` を指定したときだけ導入されます。

## CLI とエクスポート

バックエンドは直接呼び出すこともできます：

```sh
STT="$HOME/.local/share/stt"
"$STT/.venv/bin/python" "$STT/server.py" --cli input.mp4 --engine auto   # v0.1 JSON
"$STT/.venv/bin/python" "$STT/server.py" --cli input.mp4 --json         # 統一結果
"$STT/.venv/bin/python" "$STT/server.py" --cli input.mp4 --jsonl        # イベント列
"$STT/.venv/bin/python" "$STT/server.py" --cli input.mp4 --export srt   # txt|json|srt|vtt
"$STT/.venv/bin/python" "$STT/server.py" --engines                      # 状態 + 能力
"$STT/.venv/bin/python" "$STT/server.py" --export-result result.json --format srt --output out.srt
```

`--progress` は互換用に `@@PROGRESS` stderr 行を維持します（アプリ本体は `--jsonl`）。
統一結果には `schema_version` と `language` が追加されます。SenseVoice には実際の
セグメント時刻がないため、`--export srt|vtt` は偽のタイムラインを作らず
`export_unavailable` を返します。`--export-result` は保存済み結果を再利用し、
モデルを読み込みません。

## ローカルデータとプライバシー

履歴はこの Mac の
`~/Library/Application Support/stt-dropper/history/` にのみ保存されます：

- `records/<task-id>.json` にはファイル名、**元の音声/動画の絶対パス**、エンジン、
  モデル、言語、時刻、所要時間が入ります。
- `results/<task-id>.json` には**全文を平文 JSON** で保存します。
- 元の音声/動画は履歴ディレクトリへコピーしません。
- 自動アップロード、クラウド同期、テレメトリはありません。
- 1 件削除すると manifest と結果ファイルを削除します。全削除は実行中以外の履歴を
  消し、モデル、`config.json`、元メディアには触れません。
- 履歴は暗号化されておらず、自動保持期限もまだありません。

機密性の高い転写やパスがある場合は、使用後に履歴を削除してください。

## アーキテクチャ

- `app/` — SwiftUI UI、JSONL イベント読み取り（stdout/stderr を別スレッド）、
  エンジン状態取得、直列キュー、2 段階キャンセル、タスク単位の履歴、結果エクスポート。
  サブプロセスでバックエンドを呼び、モデルはリンクしません。`main.swift` が入口で、
  `AppModel.swift` がキュー、`HistoryStore.swift` がマニフェストを管理します。
- `server/transcription.py` — 統一コア：エンジンアダプタ、タスクのライフサイクル、
  進捗・キャンセル、結果スキーマ、TXT/JSON/SRT/VTT エクスポート。
- `server/server.py` — MCP/CLI の窓口。v0.1 の JSON と `@@PROGRESS` 契約を維持します。
- `install.sh` — 事前チェック、固定バージョンの取得、venv、任意の連携、アプリのビルド。
- `build.sh` — Swift アプリのビルド（`arm64-apple-macos14.0`）、アイコン、バンドル、
  ad-hoc 署名。

## トラブルシューティング

| 症状 | 対処 |
|---|---|
| `macOS 14 or newer required` | macOS をアップグレード；旧 OS は非対応 |
| `Apple Silicon (arm64) only` | Intel Mac では動作しません |
| `Python 3.11+ required` | `brew install uv`（インストーラーが 3.12 を使います） |
| `missing ffmpeg` | `brew install ffmpeg` |
| `engine ... unavailable` | そのモデルが未導入；`./install.sh` を再実行、または `--with-sensevoice` |
| SenseVoice の取得に失敗 | 任意コンポーネントなのでコアは継続；`--with-sensevoice` で再試行 |
| MCP ツールが見えない | Codex 設定を書くのは `--with-mcp` のみ；DSH は Settings → MCP で手動追加 |
| シグナル 9 で終了 | メモリ不足；大きなアプリを閉じて再試行 |
| Finder 起動のアプリがモデルを見つけない | `~/Library/Application Support/stt-dropper/config.json` の `sttRoot` を確認、または `STT_ROOT` を設定 |
| アプリが開かない | macOS 14+ が必要；`./build.sh` で再ビルド |
| whisper のビルドに失敗 | `cmake` を導入（`brew install cmake`） |

## 既知の制約

- 話者は 1 人想定で、話者分離はありません。
- M1 Pro で whisper を使うと、1 時間の動画に約 6〜10 分かかります。
- qwen と SenseVoice のタイムスタンプは粗めです（モデルが単語時刻を提供しません）。
- macOS 14+ と Apple Silicon のみ。アプリは arm64 専用です。
- ストリーミング入力はありません。ファイルを最後まで読んでから処理します。
- アプリは ad-hoc 署名で公証なし。ネットからダウンロードしたバイナリは Gatekeeper に
  ブロックされます。v0.1.0 はローカルビルドが正式な手段です。
- SenseVoice の重みは FunASR モデルライセンスであり、MIT ではありません。

## ライセンス

このリポジトリのソースコードは MIT © 2026 Pzmpdm です（[LICENSE](LICENSE)）。
モデルの重みと第三者のツールはそれぞれのライセンスに従い、MIT の対象では**ありません**。
特に SenseVoice/FunASR、Apache-2.0 のコンポーネント、GPL の ffmpeg に注意してください。
詳細は [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md) を参照してください。

## 構成

```
app/                  SwiftUI アプリのソース、Info.plist
tools/                ビルド時のアイコン生成
server/               stdio MCP サーバー + CLI
skills/               transcribe-local、stt-setup（任意）
mcp/                  各クライアントの設定例
models.tsv            固定モデル URL + sha256
requirements.txt      直接の Python 依存
requirements.lock     完全固定の環境
install.sh            インストーラー
build.sh              アプリのビルド + ad-hoc 署名
AGENTS.md             コントリビューター／Agent 向けメモ
THIRD_PARTY_NOTICES.md
```

## Qwen モデルを再利用するバッチ処理

複数ファイルをまとめてドロップすると、新しいバックエンドは連続する Qwen／自動モードの処理でワーカーと読み込み済みの Qwen モデルを再利用します。キュー終了・キャンセル・失敗時にワーカーを解放します。旧バックエンドでは従来どおりです。モデル比較と時間計測にはバッチ CLI を使用してください。[使い方と計測範囲](server/README.md#qwen-batch)を参照してください。
