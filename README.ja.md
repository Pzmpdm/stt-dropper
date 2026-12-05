# stt-dropper

[English](README.md) · [简体中文](README.zh-CN.md) · **日本語**

動画や音声ファイルを小さな macOS アプリにドラッグするだけで、タイムスタンプ付きの
文字起こしが得られます。処理はすべて Mac 上で完結し、アップロードもアカウント登録も
従量課金もありません。

`macOS 13+` · `Apple Silicon` · `オフライン` · `MIT`

## これは何か

「ファイルを落とすと文字になる」だけを目的にしたネイティブ SwiftUI ウィンドウです。
その裏側にはローカルの文字起こしサービス（whisper.cpp、sherpa-onnx SenseVoice、
MLX 上の Qwen3-ASR）があり、同じものが MCP サーバーと Agent スキルとしても公開されて
います。アプリ、CLI、コーディング Agent が同じモデルとバックエンドを共有します。

## 特長

- **ドラッグ＆ドロップ**：複数ファイルをまとめて投入でき、順番に処理します。
- **4 つのモード**：自動、高速、用語、長いファイル。
- **タイムスタンプ**：whisper は文ごと、qwen は約 30 秒ごと、SenseVoice は全体で 1 つ。
- **実際の進捗**：whisper は ffmpeg の変換進捗と whisper.cpp 自身の割合、他のエンジンは
  フェーズ表示。経過時間も常に表示されます。
- **キャンセル**：実行中の処理を止め、次のファイルに進みます。
- **タイムスタンプ切り替え**：表示とコピー／保存するテキストの両方に効きます。
- **MCP + スキル**：Agent から `transcribe` と `list_engines` を直接呼べます。
- **設計からプライベート**：推論時にネットワーク通信は行いません。

## インストール

### ワンコマンド

```sh
gh repo clone Pzmpdm/stt-dropper
cd stt-dropper
./install.sh
```

`install.sh` は次の 6 つを行います。

1. 3 種類のモデル（約 2.2 GB）を `~/.local/share/stt` にダウンロード
2. sherpa-onnx、mlx-audio、numpy を入れた Python 3.12 仮想環境を作成
3. `server/server.py` をモデルディレクトリに配置
4. 2 つの Agent スキルを `~/.agents/skills` にインストール
5. `~/.codex/config.toml` があれば MCP サーバーを登録
6. `~/Applications/视频转文字.app` をビルドして ad-hoc 署名

初回のみモデルのダウンロードでネットワークが必要です。以降は完全にローカルです。

| オプション | 意味 |
|---|---|
| `--store DIR` | モデル／venv の場所を変更（`STT_ROOT` と同じ） |
| `--skip-models` | モデルは取得済みとしてスキップ |
| `--skip-app` | バックエンドと Agent 関連のみ |
| `--skip-skill` | スキルを入れない |
| `--skip-mcp` | Codex の設定を変更しない |
| `--check` | 確認のみで何も変更しない |

クローンせずに直接インストールすることもできます（`git` が必要です）。

```sh
curl -fsSL https://raw.githubusercontent.com/Pzmpdm/stt-dropper/main/install.sh | bash
```

### 手動インストール

```sh
./build.sh
open "$HOME/Applications/视频转文字.app"
```

アプリは既定で `~/.local/share/stt` のモデルを使います。場所を変える場合は
`STT_ROOT` を設定してください。ディレクトリ構成は
[`server/README.md`](server/README.md) にあります。

### 確認

```sh
./install.sh --check
```

## 使い方

点線の枠にファイルをドロップするか、枠をクリックしてファイルを選択します。

| モード | エンジン | 向いている用途 |
|---|---|---|
| 自動 | 120 秒以下は qwen、それ以上は whisper | 既定 |
| 高速 | SenseVoice | 短い音声、即時性重視 |
| 用語 | Qwen3-ASR | プログラミング用語、中国語・英語混在 |
| 長いファイル | whisper.cpp | 数分以上の録音 |

自動化用に `--file <パス> --engine <エンジン> --out <txt>` も使えます。

## MCP

stdio MCP で `transcribe` と `list_engines` の 2 つのツールを公開します。Codex、
DeepSeek Harness、Claude Desktop、Cursor から接続できます。設定例は
[`mcp/`](mcp/README.md) にあります。

## Agent スキル

`skills/transcribe-local` は、いつ MCP を呼ぶか、どのエンジンを選ぶかを Agent に教えます。
`skills/stt-setup` はインストールと修復を担当します。`install.sh` が両方を
`~/.agents/skills` にコピーし、`~/.codex/skills` と `~/.claude/skills` があれば
シンボリックリンクを作ります。

## 必要なもの

- macOS 13 以降、Apple Silicon
- Xcode コマンドラインツール（`swiftc`）
- `ffmpeg`（`brew install ffmpeg`）
- モデルと venv 用に約 3 GB の空きディスク
- 16 GB メモリ推奨。qwen 使用時のピークは約 2.8 GB

## 制約

- 話者は 1 人想定で、話者分離はありません。
- M1 Pro で whisper を使うと、1 時間の動画に約 6〜10 分かかります。
- qwen と SenseVoice のタイムスタンプは粗めです（モデルが単語時刻を提供しません）。
- アプリは macOS 専用です。サーバーは Python が動く環境ならどこでも動きます。

## ライセンス

MIT © 2026 Pzmpdm。[LICENSE](LICENSE) を参照してください。上流のモデルとツールは
それぞれのライセンスに従います。出典は [`server/README.md`](server/README.md) にあります。

## 構成

```
app/        SwiftUI アプリ、アイコン生成、Info.plist
server/     stdio MCP サーバー + CLI（アプリと Agent で共用）
skills/     transcribe-local、stt-setup
mcp/        Codex / DSH / Claude Desktop の設定例
install.sh  ワンコマンドインストーラー
build.sh    アプリのビルドと ad-hoc 署名
```
