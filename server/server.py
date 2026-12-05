#!/usr/bin/env python3
"""Local speech-to-text MCP server (stdio). No network, no upload.

Engines are the ones measured in this machine's benchmark:
  sensevoice  sherpa-onnx SenseVoice Small int8 (CPU, fastest, weakest on terms)
  whisper     whisper.cpp large-v3-turbo q5_0 (Metal, long files, no punctuation on this build)
  qwen        Qwen3-ASR 0.6B 8bit via mlx-audio (best terms/punctuation, ~3 s cold load)
"""
import json, os, re, shutil, subprocess, sys, tempfile, time, wave
from pathlib import Path

os.environ.setdefault("HF_HUB_OFFLINE", "1")
os.environ.setdefault("TRANSFORMERS_OFFLINE", "1")

HOME = Path.home()
CONFIG_PATH = HOME / "Library/Application Support/stt-dropper/config.json"


def resolve_root() -> Path:
    env = os.environ.get("STT_MODELS_DIR")
    if env:
        return Path(env).expanduser()
    try:
        cfg = json.loads(CONFIG_PATH.read_text())
        root = cfg.get("sttRoot")
        if root:
            return Path(root).expanduser()
    except (OSError, ValueError):
        pass
    return HOME / ".local/share/stt"


STT_ROOT = resolve_root()
WHISPER_CLI = Path(os.environ.get("STT_WHISPER_CLI", STT_ROOT / "whisper/bin/whisper-cli"))
WHISPER_MODEL = Path(os.environ.get("STT_WHISPER_MODEL", STT_ROOT / "whisper/ggml-large-v3-turbo-q5_0.bin"))
SV_DIR = Path(os.environ.get("STT_SENSEVOICE_DIR", STT_ROOT / "sensevoice/sherpa-onnx-sense-voice-zh-en-ja-ko-yue-int8-2024-07-17"))
QWEN_DIR = Path(os.environ.get("STT_QWEN_DIR", STT_ROOT / "qwen3-asr-0.6b-8bit"))
FFMPEG = os.environ.get("FFMPEG") or shutil.which("ffmpeg") or "/opt/homebrew/bin/ffmpeg"
FFPROBE = os.environ.get("FFPROBE") or shutil.which("ffprobe") or "/opt/homebrew/bin/ffprobe"

_sv = None
_qwen = None


def log(*a):
    print(*a, file=sys.stderr, flush=True)


def duration(path):
    out = subprocess.run([FFPROBE, "-v", "error", "-show_entries", "format=duration",
                          "-of", "csv=p=0", str(path)], capture_output=True, text=True).stdout.strip()
    try:
        return float(out)
    except ValueError:
        return 0.0


def as_wav16k(path: Path, tmpdir: str, progress=None, dur: float = 0.0):
    """Return (wav_path, cleanup_path or None)."""
    try:
        with wave.open(str(path), "rb") as w:
            if w.getframerate() == 16000 and w.getnchannels() == 1 and w.getsampwidth() == 2:
                return path, None
    except (wave.Error, EOFError):
        pass
    out = Path(tmpdir) / "audio.wav"
    cmd = [FFMPEG, "-nostdin", "-v", "error", "-y", "-i", str(path),
           "-vn", "-sn", "-dn", "-map", "0:a:0?", "-ac", "1", "-ar", "16000",
           "-c:a", "pcm_s16le", "-progress", "pipe:1", "-nostats", str(out)]
    p = subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                         text=True, bufsize=1)
    for line in p.stdout:
        if progress and line.startswith("out_time_us=") and dur > 0:
            try:
                us = int(line.split("=", 1)[1])
            except ValueError:
                continue
            progress(0.02 + 0.08 * min(us / 1e6 / dur, 1.0), "转换音频")
    if p.wait() != 0:
        raise RuntimeError("ffmpeg 无法从该文件提取音频（可能没有音轨）")
    return out, out


def samples(wav: Path):
    import numpy as np
    with wave.open(str(wav), "rb") as f:
        return np.frombuffer(f.readframes(f.getnframes()), dtype="<i2").astype("float32") / 32768.0


def sensevoice(wav: Path, language: str, progress, dur: float, tmpdir: str):
    global _sv
    if _sv is None:
        progress(0.12, "加载模型")
        import sherpa_onnx
        _sv = sherpa_onnx.OfflineRecognizer.from_sense_voice(
            str(SV_DIR / "model.int8.onnx"), str(SV_DIR / "tokens.txt"),
            num_threads=4, language="auto", use_itn=True)
    progress(0.45, "识别中")
    st = _sv.create_stream()
    st.accept_waveform(16000, samples(wav))
    _sv.decode_stream(st)
    text = st.result.text.strip()
    return text, [{"start": 0.0, "end": round(dur, 3), "text": text}]


def whisper(wav: Path, language: str, progress, dur: float, tmpdir: str):
    lang = "auto" if language in ("", "auto") else language
    base = str(Path(tmpdir) / "whisper")
    cmd = [str(WHISPER_CLI), "-m", str(WHISPER_MODEL), "-l", lang, "-t", "4",
           "-np", "-pp", "-oj", "-of", base, "-f", str(wav)]
    progress(0.05, "加载模型")
    p = subprocess.Popen(cmd, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE,
                         text=True, bufsize=1)
    tail = []
    for line in p.stderr:
        tail.append(line)
        if len(tail) > 60:
            tail.pop(0)
        m = re.search(r"progress\s*=\s*(\d+)%", line)
        if m:
            pct = min(100, int(m.group(1)))
            progress(0.12 + 0.86 * pct / 100.0, "识别中")
    rc = p.wait()
    if rc != 0:
        raise RuntimeError("whisper-cli exit %d: %s" % (rc, "".join(tail)[-400:]))
    data = json.loads(Path(base + ".json").read_text())
    segs = []
    for s in data.get("transcription", []):
        t = (s.get("text") or "").strip()
        if not t:
            continue
        off = s.get("offsets", {})
        segs.append({"start": round(off.get("from", 0) / 1000.0, 3),
                     "end": round(off.get("to", 0) / 1000.0, 3),
                     "text": t})
    text = "\n".join(x["text"] for x in segs)
    return text, segs


def qwen(wav: Path, language: str, progress, dur: float, tmpdir: str):
    global _qwen
    if _qwen is None:
        progress(0.12, "加载模型")
        from mlx_audio.stt.utils import load_model
        _qwen = load_model(str(QWEN_DIR))
    progress(0.35, "识别中")
    import mlx.core as mx
    out = _qwen.generate(str(wav), chunk_duration=30)
    mx.synchronize()
    text = (out.text or "").strip()
    segs = []
    for s in (getattr(out, "segments", None) or []):
        t = (s.get("text") or "").strip()
        if not t:
            continue
        segs.append({"start": round(float(s.get("start", 0.0)), 3),
                     "end": round(float(s.get("end", dur)), 3),
                     "text": t})
    if not segs and text:
        segs = [{"start": 0.0, "end": round(dur, 3), "text": text}]
    return text, segs


ENGINES = {
    "sensevoice": ("SenseVoice Small int8 (sherpa-onnx CPU)", sensevoice),
    "whisper": ("whisper.cpp large-v3-turbo q5_0 (Metal)", whisper),
    "qwen": ("Qwen3-ASR 0.6B 8bit (mlx-audio, M1 GPU)", qwen),
}


def available():
    return {
        "sensevoice": SV_DIR.is_dir() and (SV_DIR / "model.int8.onnx").is_file(),
        "whisper": WHISPER_CLI.is_file() and WHISPER_MODEL.is_file(),
        "qwen": QWEN_DIR.is_dir() and (QWEN_DIR / "model.safetensors").is_file(),
    }


def run_transcribe(args, progress=None):
    progress = progress or (lambda f, label, engine=None: None)
    raw = args.get("audio_path") or args.get("path")
    if not raw:
        raise ValueError("audio_path is required")
    path = Path(os.path.expanduser(raw))
    if not path.is_file():
        raise ValueError(f"file not found: {path}")
    for exe in (FFMPEG, FFPROBE):
        if not Path(exe).is_file():
            raise ValueError("ffmpeg/ffprobe not found; install with: brew install ffmpeg")
    engine = args.get("engine") or "auto"
    language = args.get("language") or "auto"
    avail = available()
    dur = duration(path)
    if engine == "auto":
        engine = "qwen" if dur <= 120 else "whisper"
    if engine not in ENGINES:
        raise ValueError(f"unknown engine {engine!r}; use auto, sensevoice, whisper, qwen")
    if not avail.get(engine):
        raise ValueError(f"engine {engine} unavailable (model missing); available={avail}")
    started = time.perf_counter()
    progress(0.02, "准备音频", engine)
    with tempfile.TemporaryDirectory(prefix="stt-") as td:
        wav, _ = as_wav16k(path, td, progress, dur)
        text, segs = ENGINES[engine][1](wav, language, progress, dur, td)
    progress(1.0, "完成")
    took = time.perf_counter() - started
    return {
        "text": text,
        "segments": segs,
        "engine": engine,
        "model": ENGINES[engine][0],
        "audio_seconds": round(dur, 3),
        "infer_seconds": round(took, 3),
        "rtf": round(took / dur, 4) if dur else None,
    }


def tool_transcribe(args):
    out = run_transcribe(args)
    return {"content": [{"type": "text", "text": json.dumps(out, ensure_ascii=False)}], "isError": False}


def tool_list_engines(_args):
    avail = available()
    doc = {
        "engines": {k: {"available": avail.get(k), "model": v[0]} for k, v in ENGINES.items()},
        "default_rule": "auto: <=120 s -> qwen, otherwise whisper",
        "notes": {
            "sensevoice": "fastest (~0.1 s for 5 s audio); lowercase English, weak on tech terms",
            "whisper": "best long-file speed but no punctuation and 2 s fixed cost for short clips",
            "qwen": "best terms/punctuation; ~0.3 s for 5 s, ~3 s cold load",
        },
        "models_dir": str(STT_ROOT),
    }
    return {"content": [{"type": "text", "text": json.dumps(doc, ensure_ascii=False, indent=2)}], "isError": False}


TOOLS = [
    {
        "name": "transcribe",
        "description": "Transcribe a local audio or video file to text, fully offline. "
                       "engine=auto picks qwen for files <=120 s and whisper for longer ones.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "audio_path": {"type": "string", "description": "Absolute path (or ~/...) to a local media file"},
                "engine": {"type": "string", "enum": ["auto", "sensevoice", "whisper", "qwen"],
                           "description": "auto (default), sensevoice (fastest), whisper (long files), qwen (best terms)"},
                "language": {"type": "string", "description": "Language code for whisper, e.g. zh, en, auto"},
            },
            "required": ["audio_path"],
        },
    },
    {
        "name": "list_engines",
        "description": "Report which local ASR engines and models are available and their tradeoffs.",
        "inputSchema": {"type": "object", "properties": {}},
    },
]


def handle(req):
    method = req.get("method")
    rid = req.get("id")
    try:
        if method == "initialize":
            p = req.get("params") or {}
            return {"jsonrpc": "2.0", "id": rid, "result": {
                "protocolVersion": p.get("protocolVersion") or "2025-06-18",
                "capabilities": {"tools": {"listChanged": False}},
                "serverInfo": {"name": "stt-local", "version": "1.0.0"},
            }}
        if method == "tools/list":
            return {"jsonrpc": "2.0", "id": rid, "result": {"tools": TOOLS}}
        if method == "tools/call":
            p = req.get("params") or {}
            name = p.get("name")
            args = p.get("arguments") or {}
            if name == "transcribe":
                return {"jsonrpc": "2.0", "id": rid, "result": tool_transcribe(args)}
            if name == "list_engines":
                return {"jsonrpc": "2.0", "id": rid, "result": tool_list_engines(args)}
            raise ValueError(f"unknown tool {name!r}")
        if method in ("ping", "logging/setLevel"):
            return {"jsonrpc": "2.0", "id": rid, "result": {}}
        if method == "resources/list":
            return {"jsonrpc": "2.0", "id": rid, "result": {"resources": []}}
        if method == "prompts/list":
            return {"jsonrpc": "2.0", "id": rid, "result": {"prompts": []}}
        raise LookupError(f"method not found: {method}")
    except LookupError as e:
        return {"jsonrpc": "2.0", "id": rid, "error": {"code": -32601, "message": str(e)}}
    except Exception as e:  # noqa: BLE001 - surface the real reason to the caller
        log("error:", repr(e))
        return {"jsonrpc": "2.0", "id": rid, "error": {"code": -32603, "message": str(e)}}


def main():
    log("stt-local ready", str(STT_ROOT))
    for line in sys.stdin:
        line = line.strip()
        if not line:
            continue
        try:
            req = json.loads(line)
        except json.JSONDecodeError:
            continue
        if req.get("id") is None:
            continue
        sys.stdout.write(json.dumps(handle(req), ensure_ascii=False) + "\n")
        sys.stdout.flush()


def cli():
    import argparse
    ap = argparse.ArgumentParser(prog="server.py --cli")
    ap.add_argument("audio_path")
    ap.add_argument("--engine", "-e", default="auto")
    ap.add_argument("--language", "-l", default="auto")
    ap.add_argument("--progress", action="store_true")
    a = ap.parse_args(sys.argv[2:])

    def emit(fraction, label, engine=None):
        doc = {"fraction": round(float(fraction), 3), "label": label}
        if engine:
            doc["engine"] = engine
        sys.stderr.write("@@PROGRESS " + json.dumps(doc, ensure_ascii=False) + "\n")
        sys.stderr.flush()

    try:
        out = run_transcribe({"audio_path": a.audio_path, "engine": a.engine,
                              "language": a.language},
                             progress=emit if a.progress else None)
        print(json.dumps(out, ensure_ascii=False))
    except Exception as e:  # noqa: BLE001
        print(json.dumps({"error": str(e)}, ensure_ascii=False))
        raise SystemExit(1)


if __name__ == "__main__":
    if sys.argv[1:2] == ["--cli"]:
        cli()
    else:
        main()
