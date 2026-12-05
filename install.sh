#!/bin/bash
# One-shot installer for stt-dropper: models, venv, MCP server, agent skills, macOS app.
set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" 2>/dev/null && pwd || pwd)"
if [ ! -f "$REPO_DIR/server/server.py" ]; then
  # Running from a pipe or a copied script: fetch the repository first.
  command -v git >/dev/null 2>&1 || { echo "error: git is required for the curl installer" >&2; exit 1; }
  tmp="$(mktemp -d)"
  trap 'rm -rf "$tmp"' EXIT
  echo "fetching stt-dropper..."
  git clone --depth 1 https://github.com/Pzmpdm/stt-dropper "$tmp/repo" >/dev/null 2>&1 \
    || { echo "error: could not clone the repository" >&2; exit 1; }
  "$tmp/repo/install.sh" "$@"
  exit $?
fi
STT_ROOT="${STT_ROOT:-$HOME/.local/share/stt}"
DO_MODELS=1
DO_APP=1
DO_SKILL=1
DO_MCP=1
CHECK=0

usage() {
  cat <<'EOF'
Usage: ./install.sh [options]

  --store DIR      model/venv root (default: ~/.local/share/stt, also STT_ROOT)
  --skip-models    don't download missing model weights
  --skip-app       don't build the macOS app
  --skip-skill     don't install agent skills
  --skip-mcp       don't register the MCP server in ~/.codex/config.toml
  --check          only report what is present, change nothing
  -h, --help       this help
EOF
}

while [ $# -gt 0 ]; do
  case "$1" in
    --store) STT_ROOT="$2"; shift 2 ;;
    --skip-models) DO_MODELS=0; shift ;;
    --skip-app) DO_APP=0; shift ;;
    --skip-skill) DO_SKILL=0; shift ;;
    --skip-mcp) DO_MCP=0; shift ;;
    --check) CHECK=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "unknown option: $1" >&2; usage; exit 2 ;;
  esac
done

say() { printf '\n\033[1m== %s\033[0m\n' "$*"; }
warn() { printf 'warning: %s\n' "$*" >&2; }
die() { printf 'error: %s\n' "$*" >&2; exit 1; }
need() { command -v "$1" >/dev/null 2>&1 || die "missing $1 ($2)"; }

WHISPER_BIN="$STT_ROOT/whisper/bin/whisper-cli"
WHISPER_MODEL="$STT_ROOT/whisper/ggml-large-v3-turbo-q5_0.bin"
SV_DIR="$STT_ROOT/sensevoice/sherpa-onnx-sense-voice-zh-en-ja-ko-yue-int8-2024-07-17"
QWEN_DIR="$STT_ROOT/qwen3-asr-0.6b-8bit"
WHISPER_URL="https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-large-v3-turbo-q5_0.bin"
SV_URL="https://huggingface.co/csukuangfj/sherpa-onnx-sense-voice-zh-en-ja-ko-yue-int8-2024-07-17/resolve/main"
QWEN_URL="https://huggingface.co/mlx-community/Qwen3-ASR-0.6B-8bit/resolve/main"
QWEN_FILES="config.json generation_config.json chat_template.json merges.txt model.safetensors.index.json preprocessor_config.json tokenizer_config.json vocab.json model.safetensors"

if [ "$CHECK" = 1 ]; then
  printf '\nstore: %s\n\n' "$STT_ROOT"
  ok=0; bad=0
  report() { if eval "$2"; then printf '  ok   %-22s %s\n' "$1" "$3"; ok=$((ok+1)); else printf '  MISS %-22s %s\n' "$1" "$3"; bad=$((bad+1)); fi; }
  report "server.py"   "[ -f \"$STT_ROOT/server.py\" ]" "$STT_ROOT/server.py"
  report "venv"        "[ -x \"$STT_ROOT/.venv/bin/python\" ]" "$STT_ROOT/.venv/bin/python"
  report "whisper-cli" "[ -x \"$WHISPER_BIN\" ]" "$WHISPER_BIN"
  report "whisper model" "[ -s \"$WHISPER_MODEL\" ]" "$WHISPER_MODEL"
  report "sensevoice"   "[ -s \"$SV_DIR/model.int8.onnx\" ]" "$SV_DIR"
  report "qwen3-asr"    "[ -s \"$QWEN_DIR/model.safetensors\" ]" "$QWEN_DIR"
  report "skill transcribe-local" "[ -d \"$HOME/.agents/skills/transcribe-local\" ]" "~/.agents/skills/transcribe-local"
  report "skill stt-setup"        "[ -d \"$HOME/.agents/skills/stt-setup\" ]" "~/.agents/skills/stt-setup"
  report "codex mcp"   "grep -q '^\\[mcp_servers\\.stt\\]' \"$HOME/.codex/config.toml\" 2>/dev/null" "~/.codex/config.toml"
  printf '\n%d ok, %d missing\n' "$ok" "$bad"
  [ "$bad" = 0 ] || exit 1
  exit 0
fi

[ "$(uname -s)" = "Darwin" ] || die "macOS only"
[ "$(uname -m)" = "arm64" ] || warn "expected Apple Silicon; whisper.cpp build may need changes"

say "store: $STT_ROOT"
mkdir -p "$STT_ROOT/whisper/bin" "$SV_DIR" "$QWEN_DIR"

say "server"
cp "$REPO_DIR/server/server.py" "$STT_ROOT/server.py"
chmod +x "$STT_ROOT/server.py"

say "python environment"
if [ ! -x "$STT_ROOT/.venv/bin/python" ]; then
  if command -v uv >/dev/null 2>&1; then
    (cd "$STT_ROOT" && uv venv .venv --python 3.12 >/dev/null && \
     uv pip install --python .venv/bin/python sherpa-onnx mlx-audio numpy)
  else
    need python3 "Python 3.12"
    python3 -m venv "$STT_ROOT/.venv"
    "$STT_ROOT/.venv/bin/python" -m pip install -q --upgrade pip
    "$STT_ROOT/.venv/bin/python" -m pip install -q sherpa-onnx mlx-audio numpy
  fi
else
  echo "already present"
fi

if [ "$DO_MODELS" = 1 ]; then
  say "whisper.cpp binary"
  if [ -x "$WHISPER_BIN" ]; then
    echo "already present"
  elif command -v whisper-cli >/dev/null 2>&1; then
    ln -sf "$(command -v whisper-cli)" "$WHISPER_BIN"
    echo "linked $(command -v whisper-cli)"
  else
    need git "Xcode command line tools"
    need cmake "brew install cmake"
    src="$STT_ROOT/build/whisper.cpp"
    if [ ! -d "$src/.git" ]; then
      git clone --depth 1 https://github.com/ggml-org/whisper.cpp "$src"
    fi
    cmake -S "$src" -B "$src/build" -DCMAKE_BUILD_TYPE=Release \
      -DWHISPER_BUILD_TESTS=OFF -DWHISPER_BUILD_EXAMPLES=ON -DGGML_METAL=ON >/dev/null
    cmake --build "$src/build" --target whisper-cli -j "$(sysctl -n hw.ncpu)" >/dev/null
    cp "$src/build/bin/"* "$STT_ROOT/whisper/bin/"
    echo "built whisper-cli"
  fi

  say "models"
  fetch() { # url dest
    if [ -s "$2" ]; then echo "ok ${2#$STT_ROOT/}"; return 0; fi
    echo "downloading $1"
    curl -fL --retry 3 --connect-timeout 20 --progress-bar -o "$2.part" "$1" || die "download failed: $1"
    mv "$2.part" "$2"
  }
  fetch "$WHISPER_URL" "$WHISPER_MODEL"
  fetch "$SV_URL/model.int8.onnx" "$SV_DIR/model.int8.onnx"
  fetch "$SV_URL/tokens.txt" "$SV_DIR/tokens.txt"
  for f in $QWEN_FILES; do
    fetch "$QWEN_URL/$f" "$QWEN_DIR/$f"
  done
fi

if [ "$DO_SKILL" = 1 ]; then
  say "agent skills"
  mkdir -p "$HOME/.agents/skills"
  for name in transcribe-local stt-setup; do
    [ -d "$REPO_DIR/skills/$name" ] || continue
    rm -rf "$HOME/.agents/skills/$name"
    cp -R "$REPO_DIR/skills/$name" "$HOME/.agents/skills/$name"
    for d in "$HOME/.codex/skills" "$HOME/.claude/skills"; do
      [ -d "$d" ] && ln -sfn "../../.agents/skills/$name" "$d/$name"
    done
    echo "installed $name"
  done
fi

if [ "$DO_MCP" = 1 ]; then
  say "MCP (Codex)"
  cfg="$HOME/.codex/config.toml"
  if [ -f "$cfg" ]; then
    if grep -q '^\[mcp_servers\.stt\]' "$cfg"; then
      echo "already registered"
    else
      cp "$cfg" "$cfg.bak-stt-install-$(date +%Y%m%d%H%M%S)"
      cat >> "$cfg" <<EOF

[mcp_servers.stt]
command = "$STT_ROOT/.venv/bin/python"
args = ["$STT_ROOT/server.py"]
startup_timeout_sec = 60
tool_timeout_sec = 600.0
EOF
      echo "added [mcp_servers.stt] to $cfg"
    fi
  else
    echo "no ~/.codex/config.toml, skipping"
  fi
fi

if [ "$DO_APP" = 1 ]; then
  say "macOS app"
  if command -v swiftc >/dev/null 2>&1; then
    "$REPO_DIR/build.sh"
  else
    warn "swiftc not found; install Xcode command line tools, then run ./build.sh"
  fi
fi

say "done"
cat <<EOF
store:   $STT_ROOT
cli:     "$STT_ROOT/.venv/bin/python" "$STT_ROOT/server.py" --cli <file> --engine auto --progress
check:   ./install.sh --check
mcp:     Codex registered above; DSH adds it under Settings → MCP or:
           - id: mcp-manager
             config:
               servers:
                 stt:
                   transport: stdio
                   command: $STT_ROOT/.venv/bin/python
                   args: [$STT_ROOT/server.py]
EOF
