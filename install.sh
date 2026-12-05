#!/bin/bash
# Installer for stt-dropper: core models, venv, server, optional integrations, app.
set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" 2>/dev/null && pwd || pwd)"
if [ ! -f "$REPO_DIR/server/server.py" ]; then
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
WITH_SV=0
WITH_MCP=0
WITH_SKILLS=0
WITH_CODEX_SKILLS=0
WITH_CLAUDE_SKILLS=0
CHECK=0

usage() {
  cat <<'EOF'
Usage: ./install.sh [options]

  --store DIR            model/venv root (default: ~/.local/share/stt, also STT_ROOT)
  --with-sensevoice      also install the optional SenseVoice model
  --with-skills          install skills into ~/.agents/skills
  --with-codex-skills    link the skills into ~/.codex/skills (implies --with-skills)
  --with-claude-skills   link the skills into ~/.claude/skills (implies --with-skills)
  --with-mcp             register the MCP server in ~/.codex/config.toml
  --skip-models          do not download weights or build whisper.cpp
  --skip-app             do not build the macOS app
  --check                report what is present, change nothing
  -h, --help             this help

Integrations are opt-in: without the flags above no Codex/Claude configuration,
skills directory or MCP registration is touched.
EOF
}

while [ $# -gt 0 ]; do
  case "$1" in
    --store) STT_ROOT="$2"; shift 2 ;;
    --with-sensevoice) WITH_SV=1; shift ;;
    --with-skills) WITH_SKILLS=1; shift ;;
    --with-codex-skills) WITH_CODEX_SKILLS=1; WITH_SKILLS=1; shift ;;
    --with-claude-skills) WITH_CLAUDE_SKILLS=1; WITH_SKILLS=1; shift ;;
    --with-mcp) WITH_MCP=1; shift ;;
    --skip-models) DO_MODELS=0; shift ;;
    --skip-app) DO_APP=0; shift ;;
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
CONFIG="$HOME/Library/Application Support/stt-dropper/config.json"
WHISPER_CPP_COMMIT="197887742188b0ca0368e350b6815e57a80e1375"

sha256_file() { shasum -a 256 "$1" | awk '{print $1}'; }
os_version() { sw_vers -productVersion 2>/dev/null || echo unknown; }
os_major() { os_version | cut -d. -f1; }

report_system() {
  printf 'system: macOS %s (%s), %s\n' "$(os_version)" "$(os_major)" "$(uname -m)"
}

check_mode() {
  local bad=0
  report_system
  [ "$(os_major)" -ge 14 ] 2>/dev/null || { echo "  WARN macOS < 14 is not supported"; bad=1; }
  [ "$(uname -m)" = "arm64" ] || { echo "  WARN only Apple Silicon (arm64) is supported"; bad=1; }
  printf 'store: %s\n\n' "$STT_ROOT"

  if [ -f "$STT_ROOT/server.py" ]; then echo "  ok   server.py"; else echo "  MISS server.py"; bad=1; fi
  if [ -f "$STT_ROOT/transcription.py" ]; then echo "  ok   transcription.py"; else echo "  MISS transcription.py"; bad=1; fi
  if [ -x "$STT_ROOT/.venv/bin/python" ]; then
    if "$STT_ROOT/.venv/bin/python" -c "import sherpa_onnx, numpy" >/dev/null 2>&1; then
      echo "  ok   python env"
    else
      echo "  MISS python env (import sherpa_onnx/numpy failed)"; bad=1
    fi
  else
    echo "  MISS python env"; bad=1
  fi
  if [ -x "$WHISPER_BIN" ]; then echo "  ok   whisper-cli"; else echo "  MISS whisper-cli"; bad=1; fi
  if [ -s "$WHISPER_MODEL" ]; then echo "  ok   whisper model"; else echo "  MISS whisper model"; bad=1; fi
  if [ -s "$QWEN_DIR/model.safetensors" ] && [ -s "$QWEN_DIR/config.json" ]; then
    echo "  ok   qwen3-asr"
  else
    echo "  MISS qwen3-asr"; bad=1
  fi
  if command -v ffmpeg >/dev/null 2>&1 && command -v ffprobe >/dev/null 2>&1; then
    echo "  ok   ffmpeg"
  else
    echo "  MISS ffmpeg"; bad=1
  fi

  if [ -s "$SV_DIR/model.int8.onnx" ]; then echo "  opt  sensevoice"; else echo "  opt  sensevoice (not installed)"; fi
  [ -d "$HOME/.agents/skills/transcribe-local" ] && echo "  opt  skills" || echo "  opt  skills (not installed)"
  grep -q '^\[mcp_servers\.stt\]' "$HOME/.codex/config.toml" 2>/dev/null && echo "  opt  codex mcp" || echo "  opt  codex mcp (not registered)"

  echo
  if [ "$bad" = 0 ]; then echo "core components OK"; else echo "core components incomplete"; fi
  return "$bad"
}

if [ "$CHECK" = 1 ]; then
  check_mode
  exit $?
fi

say "preflight"
[ "$(uname -s)" = "Darwin" ] || die "macOS only"
[ "$(uname -m)" = "arm64" ] || die "Apple Silicon (arm64) only"
[ "$(os_major)" -ge 14 ] || die "macOS 14 or newer required (found $(os_version))"
need ffmpeg "brew install ffmpeg"
need ffprobe "brew install ffmpeg"
need curl "curl"
if command -v uv >/dev/null 2>&1; then
  PY_KIND=uv
else
  need python3 "Python 3.11+ or uv (brew install uv)"
  python3 -c 'import sys; raise SystemExit(0 if sys.version_info >= (3, 11) else 1)' \
    || die "Python 3.11+ required (found $(python3 -V 2>&1)); install uv or a newer Python"
  PY_KIND=venv
fi
if [ "$DO_APP" = 1 ]; then
  need swiftc "xcode-select --install"
fi

say "store: $STT_ROOT"
mkdir -p "$STT_ROOT/whisper/bin" "$STT_ROOT/sensevoice" "$QWEN_DIR"

say "server"
cp "$REPO_DIR/server/server.py" "$STT_ROOT/server.py"
cp "$REPO_DIR/server/transcription.py" "$STT_ROOT/transcription.py"
chmod +x "$STT_ROOT/server.py"

say "python environment ($PY_KIND)"
if [ ! -x "$STT_ROOT/.venv/bin/python" ]; then
  if [ "$PY_KIND" = "uv" ]; then
    (cd "$STT_ROOT" && uv venv .venv --python 3.12 >/dev/null)
    uv pip install --python "$STT_ROOT/.venv/bin/python" -r "$REPO_DIR/requirements.lock"
  else
    python3 -m venv "$STT_ROOT/.venv"
    "$STT_ROOT/.venv/bin/python" -m pip install -q --upgrade pip
    "$STT_ROOT/.venv/bin/python" -m pip install -q -r "$REPO_DIR/requirements.lock"
  fi
else
  echo "already present"
fi

install_whisper_bin() {
  [ -x "$WHISPER_BIN" ] && { echo "already present"; return 0; }
  need git "Xcode command line tools"
  need cmake "brew install cmake"
  local src="$STT_ROOT/build/whisper.cpp"
  if [ ! -d "$src/.git" ]; then
    mkdir -p "$src"
    git -C "$src" init -q
    git -C "$src" remote add origin https://github.com/ggml-org/whisper.cpp 2>/dev/null || true
  fi
  git -C "$src" fetch --depth 1 origin "$WHISPER_CPP_COMMIT" >/dev/null 2>&1 \
    || die "could not fetch whisper.cpp $WHISPER_CPP_COMMIT"
  git -C "$src" checkout -q FETCH_HEAD
  cmake -S "$src" -B "$src/build" -DCMAKE_BUILD_TYPE=Release \
    -DWHISPER_BUILD_TESTS=OFF -DWHISPER_BUILD_EXAMPLES=ON -DGGML_METAL=ON >/dev/null
  cmake --build "$src/build" --target whisper-cli -j "$(sysctl -n hw.ncpu)" >/dev/null \
    || die "whisper.cpp build failed"
  cp "$src/build/bin/"* "$STT_ROOT/whisper/bin/"
  echo "built whisper.cpp at $WHISPER_CPP_COMMIT"
}

fetch_model() { # name url sha dest mode
  local name="$1" url="$2" sha="$3" dest="$STT_ROOT/$4" mode="$5" tmp actual
  if [ "$mode" = "file" ] && [ -f "$dest" ] && [ "$(sha256_file "$dest")" = "$sha" ]; then
    echo "ok $name"
    return 0
  fi
  if [ "$mode" = "tar" ] && [ -d "$dest/sherpa-onnx-sense-voice-zh-en-ja-ko-yue-int8-2024-07-17" ]; then
    echo "ok $name"
    return 0
  fi
  tmp="$(mktemp -d)"
  echo "download $name"
  if ! curl -fL --retry 3 --connect-timeout 20 -o "$tmp/file" "$url"; then
    rm -rf "$tmp"
    return 1
  fi
  actual="$(sha256_file "$tmp/file")"
  if [ "$actual" != "$sha" ]; then
    warn "sha256 mismatch for $name (expected $sha, got $actual)"
    rm -rf "$tmp"
    return 1
  fi
  if [ "$mode" = "tar" ]; then
    mkdir -p "$dest"
    tar -xjf "$tmp/file" -C "$dest" || { rm -rf "$tmp"; return 1; }
  else
    mkdir -p "$(dirname "$dest")"
    mv "$tmp/file" "$dest"
  fi
  rm -rf "$tmp"
  echo "ok $name"
}

install_models() {
  local name url sha dest mode required
  while IFS=$'\t' read -r name url sha dest mode required; do
    [ -z "$name" ] && continue
    case "$name" in \#*) continue ;; esac
    if [ "$required" = "0" ] && [ "$WITH_SV" != "1" ]; then
      echo "optional: $name not requested (use --with-sensevoice)"
      continue
    fi
    if ! fetch_model "$name" "$url" "$sha" "$dest" "$mode"; then
      if [ "$required" = "1" ]; then
        die "required model failed: $name"
      else
        warn "optional model failed: $name (installation continues)"
      fi
    fi
  done < "$REPO_DIR/models.tsv"
}

if [ "$DO_MODELS" = 1 ]; then
  say "whisper.cpp binary"
  install_whisper_bin
  say "models"
  install_models
else
  say "models skipped (--skip-models)"
fi

say "app configuration"
mkdir -p "$(dirname "$CONFIG")"
if command -v python3 >/dev/null 2>&1; then
  python3 - "$STT_ROOT" "$CONFIG" <<'PY'
import json, os, sys
root, path = sys.argv[1], sys.argv[2]
os.makedirs(os.path.dirname(path), exist_ok=True)
with open(path, "w", encoding="utf-8") as f:
    json.dump({"sttRoot": root}, f, ensure_ascii=False, indent=2)
    f.write("\n")
PY
else
  printf '{"sttRoot": "%s"}\n' "$STT_ROOT" > "$CONFIG"
fi
echo "wrote $CONFIG"

install_skills() {
  [ "$WITH_SKILLS" = 1 ] || return 0
  say "agent skills"
  mkdir -p "$HOME/.agents/skills"
  for name in transcribe-local stt-setup; do
    [ -d "$REPO_DIR/skills/$name" ] || continue
    rm -rf "$HOME/.agents/skills/$name"
    cp -R "$REPO_DIR/skills/$name" "$HOME/.agents/skills/$name"
    echo "installed $name"
  done
  if [ "$WITH_CODEX_SKILLS" = 1 ]; then
    if [ -d "$HOME/.codex/skills" ]; then
      for name in transcribe-local stt-setup; do
        ln -sfn "../../.agents/skills/$name" "$HOME/.codex/skills/$name"
      done
      echo "linked into ~/.codex/skills"
    else
      warn "~/.codex/skills does not exist; skipping Codex skill links"
    fi
  fi
  if [ "$WITH_CLAUDE_SKILLS" = 1 ]; then
    if [ -d "$HOME/.claude/skills" ]; then
      for name in transcribe-local stt-setup; do
        ln -sfn "../../.agents/skills/$name" "$HOME/.claude/skills/$name"
      done
      echo "linked into ~/.claude/skills"
    else
      warn "~/.claude/skills does not exist; skipping Claude skill links"
    fi
  fi
}

install_mcp() {
  [ "$WITH_MCP" = 1 ] || return 0
  say "MCP (Codex)"
  local cfg="$HOME/.codex/config.toml"
  [ -f "$cfg" ] || { warn "no ~/.codex/config.toml; skipping MCP registration"; return 0; }
  if grep -q '^\[mcp_servers\.stt\]' "$cfg"; then
    echo "already registered"
    return 0
  fi
  cp "$cfg" "$cfg.bak-stt-install-$(date +%Y%m%d%H%M%S)"
  cat >> "$cfg" <<EOF

[mcp_servers.stt]
command = "$STT_ROOT/.venv/bin/python"
args = ["$STT_ROOT/server.py"]
startup_timeout_sec = 60
tool_timeout_sec = 600.0
EOF
  echo "added [mcp_servers.stt] to $cfg"
}

install_skills
install_mcp

if [ "$DO_APP" = 1 ]; then
  say "macOS app"
  "$REPO_DIR/build.sh"
else
  say "app build skipped (--skip-app)"
fi

say "done"
cat <<EOF
store:  $STT_ROOT
config: $CONFIG
cli:    "$STT_ROOT/.venv/bin/python" "$STT_ROOT/server.py" --cli <file> --engine auto --progress
check:  ./install.sh --check
EOF
if [ "$WITH_SV" != "1" ]; then
  echo "SenseVoice is optional: rerun with --with-sensevoice to install it."
fi
cat <<EOF
DSH: add the MCP server in Settings -> MCP (not modified by this installer).
Codex MCP: rerun with --with-mcp (not modified by default).
Skills:    rerun with --with-skills / --with-codex-skills / --with-claude-skills.
EOF
