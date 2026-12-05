#!/usr/bin/env python3
"""Unified transcription core for stt-dropper.

This module owns the engine adapters, the task lifecycle, the result schema and the
exporters. `server.py` is the MCP/CLI surface over it; the SwiftUI app keeps using the
legacy `--cli --progress` JSON from `server.py`.

No model is loaded at import time and no network call is made here.
"""
from __future__ import annotations

import importlib.util
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import threading
import time
import uuid
import wave
from dataclasses import dataclass, field
from pathlib import Path
from typing import Callable, Optional, Sequence

SCHEMA_VERSION = "1.0"

HOME = Path.home()
CONFIG_PATH = HOME / "Library/Application Support/stt-dropper/config.json"
DEFAULT_STORE = HOME / ".local/share/stt"

TERMINAL_STATES = {"completed", "failed", "cancelled"}
_ALLOWED_TRANSITIONS = {
    "queued": {"preprocessing", "cancelled", "failed"},
    "preprocessing": {"loading", "cancelled", "failed"},
    "loading": {"transcribing", "cancelled", "failed"},
    "transcribing": {"completed", "cancelled", "failed"},
}

_LANGUAGE_ALIASES = {
    "zh": "zh",
    "chinese": "zh",
    "en": "en",
    "english": "en",
    "ja": "ja",
    "japanese": "ja",
    "ko": "ko",
    "korean": "ko",
    "yue": "yue",
    "cantonese": "yue",
}


def resolve_store() -> Path:
    """Resolve the model store: env, app config file, then the default."""
    env = os.environ.get("STT_MODELS_DIR")
    if env:
        return Path(env).expanduser()
    try:
        config = json.loads(CONFIG_PATH.read_text())
        root = config.get("sttRoot")
        if root:
            return Path(root).expanduser()
    except (OSError, ValueError):
        pass
    return DEFAULT_STORE


def _ffmpeg() -> str:
    return os.environ.get("FFMPEG") or shutil.which("ffmpeg") or "/opt/homebrew/bin/ffmpeg"


def _ffprobe() -> str:
    return os.environ.get("FFPROBE") or shutil.which("ffprobe") or "/opt/homebrew/bin/ffprobe"


def normalize_language(value: object) -> Optional[str]:
    """Turn engine-specific language markers into a short code, or None."""
    if not value:
        return None
    text = str(value).strip()
    text = text.replace("<|", "").replace("|>", "").strip()
    key = text.lower()
    return _LANGUAGE_ALIASES.get(key, key or None)


class TranscriptionError(Exception):
    """A failure with a stable machine-readable code."""

    def __init__(self, code: str, message: str):
        super().__init__(message)
        self.code = code
        self.message = message

    def to_dict(self) -> dict:
        return {"code": self.code, "message": self.message}


class Cancelled(TranscriptionError):
    def __init__(self, message: str = "cancelled"):
        super().__init__("cancelled", message)


class ExportError(TranscriptionError):
    def __init__(self, message: str):
        super().__init__("export_unavailable", message)


@dataclass(frozen=True)
class TranscriptionSegment:
    start: float
    end: float
    text: str

    def to_dict(self) -> dict:
        return {"start": round(self.start, 3), "end": round(self.end, 3), "text": self.text}


@dataclass(frozen=True)
class EngineCapabilities:
    timestamps: bool
    progress: bool
    language_detection: bool
    streaming: bool = False

    def to_dict(self) -> dict:
        return {
            "timestamps": self.timestamps,
            "progress": self.progress,
            "language_detection": self.language_detection,
            "streaming": self.streaming,
        }


@dataclass(frozen=True)
class TranscriptionRequest:
    audio_path: str
    engine: str = "auto"
    language: str = "auto"


@dataclass
class TranscriptionResult:
    text: str
    segments: Optional[list[TranscriptionSegment]]
    engine: str
    language: Optional[str]
    model: str
    audio_seconds: float
    infer_seconds: float
    rtf: Optional[float]
    schema_version: str = SCHEMA_VERSION

    @classmethod
    def from_dict(cls, data: dict) -> "TranscriptionResult":
        if data.get("schema_version") != SCHEMA_VERSION:
            raise TranscriptionError(
                "incompatible_schema",
                f"unsupported schema_version {data.get('schema_version')!r}; "
                f"expected {SCHEMA_VERSION!r}")
        try:
            raw_segments = data.get("segments")
            segments = None
            if raw_segments is not None:
                segments = [TranscriptionSegment(
                    start=float(item["start"]),
                    end=float(item["end"]),
                    text=str(item["text"]),
                ) for item in raw_segments]
            return cls(
                text=str(data["text"]),
                segments=segments,
                engine=str(data["engine"]),
                language=(str(data["language"]) if data.get("language") else None),
                model=str(data.get("model") or data["engine"]),
                audio_seconds=float(data.get("audio_seconds") or 0.0),
                infer_seconds=float(data.get("infer_seconds") or 0.0),
                rtf=(float(data["rtf"]) if data.get("rtf") is not None else None),
                schema_version=SCHEMA_VERSION,
            )
        except (KeyError, TypeError, ValueError) as error:
            raise TranscriptionError("invalid_result", f"cannot read result: {error}")

    def to_dict(self) -> dict:
        return {
            "schema_version": self.schema_version,
            "text": self.text,
            "segments": None if self.segments is None else [s.to_dict() for s in self.segments],
            "engine": self.engine,
            "language": self.language,
            "model": self.model,
            "audio_seconds": self.audio_seconds,
            "infer_seconds": self.infer_seconds,
            "rtf": self.rtf,
        }


@dataclass
class TranscriptionEvent:
    task_id: str
    type: str  # "state" | "progress"
    state: Optional[str] = None
    stage: Optional[str] = None
    progress: Optional[float] = None
    determinate: bool = False
    label: Optional[str] = None
    message: Optional[str] = None
    workdir: Optional[str] = None
    timestamp: float = field(default_factory=time.time)

    def to_dict(self) -> dict:
        return {
            "schema_version": SCHEMA_VERSION,
            "task_id": self.task_id,
            "type": self.type,
            "state": self.state,
            "stage": self.stage,
            "progress": None if self.progress is None else round(self.progress, 4),
            "determinate": self.determinate,
            "label": self.label,
            "message": self.message,
            "workdir": self.workdir,
            "timestamp": round(self.timestamp, 3),
        }


class TranscriptionTask:
    """One transcription run. `cancel()` is safe to call from another thread."""

    def __init__(self, request: TranscriptionRequest):
        self.id = uuid.uuid4().hex
        self.request = request
        self.state = "queued"
        self.engine: Optional[str] = None
        self.error: Optional[TranscriptionError] = None
        self.events: list[TranscriptionEvent] = []
        self.cancel_event = threading.Event()
        self.workdir: Optional[str] = None

    @property
    def cancelled(self) -> bool:
        return self.cancel_event.is_set()

    def cancel(self) -> bool:
        if self.state in TERMINAL_STATES:
            return False
        self.cancel_event.set()
        return True

    def transition(self, new_state: str) -> None:
        if new_state == self.state:
            return
        if self.state in TERMINAL_STATES:
            raise TranscriptionError("invalid_state", f"task already {self.state}")
        allowed = _ALLOWED_TRANSITIONS.get(self.state, set())
        if new_state not in allowed:
            raise TranscriptionError(
                "invalid_state", f"cannot move from {self.state} to {new_state}"
            )
        self.state = new_state


class EngineOutput:
    def __init__(self, text: str, segments: Optional[list[TranscriptionSegment]],
                 language: Optional[str]):
        self.text = text
        self.segments = segments
        self.language = language


class TaskContext:
    """What an engine may do: report progress, check cancellation, use a temp dir."""

    def __init__(self, task: TranscriptionTask, tempdir: Path,
                 emit: Callable[[TranscriptionEvent], None]):
        self.task = task
        self.tempdir = tempdir
        self._emit = emit

    @property
    def cancelled(self) -> bool:
        return self.task.cancel_event.is_set()

    def check_cancel(self) -> None:
        if self.cancelled:
            raise Cancelled()

    def progress(self, fraction: float, label: str,
                 determinate: bool = True, stage: str = "transcribing") -> None:
        self.check_cancel()
        self._emit(TranscriptionEvent(
            task_id=self.task.id,
            type="progress",
            stage=stage,
            progress=max(0.0, min(1.0, float(fraction))),
            determinate=determinate,
            label=label,
        ))


class EngineBase:
    name = ""
    model_label = ""
    capabilities = EngineCapabilities(False, False, False)

    def available(self) -> bool:
        return False

    def status(self) -> str:
        """installed and usable / installed but dependency missing / not installed."""
        if not self.available():
            return "not_installed"
        return "available"

    def load(self, ctx: TaskContext) -> None:
        return None

    def transcribe(self, wav: Path, language: str,
                   ctx: TaskContext) -> EngineOutput:
        raise NotImplementedError


def probe_duration(path: Path) -> float:
    result = subprocess.run(
        [_ffprobe(), "-v", "error", "-show_entries", "format=duration",
         "-of", "csv=p=0", str(path)],
        capture_output=True, text=True,
    )
    if result.returncode != 0:
        raise TranscriptionError("invalid_audio", "cannot read audio duration")
    try:
        duration = float(result.stdout.strip())
    except ValueError:
        raise TranscriptionError("invalid_audio", "cannot read audio duration")
    if duration <= 0:
        raise TranscriptionError("invalid_audio", "audio has no duration")
    return duration


def _stop_process(process: subprocess.Popen) -> None:
    """Terminate the process and its direct children (ffmpeg/whisper helpers)."""
    try:
        subprocess.run(["pkill", "-TERM", "-P", str(process.pid)],
                       capture_output=True, text=True, timeout=5)
    except (OSError, subprocess.SubprocessError):
        pass
    try:
        process.terminate()
    except OSError:
        pass
    try:
        process.wait(timeout=5)
    except subprocess.TimeoutExpired:
        try:
            process.kill()
        except OSError:
            pass
        process.wait()


def _watch_cancel(ctx: TaskContext, process: subprocess.Popen) -> None:
    """Kill the child early when cancel() is called, even if it prints nothing."""

    def loop() -> None:
        while process.poll() is None:
            if ctx.task.cancel_event.wait(0.2):
                _stop_process(process)
                return

    threading.Thread(target=loop, daemon=True).start()


def _is_16k_mono_wav(path: Path) -> bool:
    try:
        with wave.open(str(path), "rb") as handle:
            return (handle.getframerate() == 16000 and handle.getnchannels() == 1
                    and handle.getsampwidth() == 2)
    except (wave.Error, EOFError, OSError):
        return False


def prepare_audio(path: Path, tempdir: Path, ctx: TaskContext, duration: float) -> Path:
    """Return a 16 kHz mono WAV, converting with progress when needed."""
    if _is_16k_mono_wav(path):
        return path
    output = tempdir / "audio.wav"
    command = [
        _ffmpeg(), "-nostdin", "-v", "error", "-y", "-i", str(path),
        "-vn", "-sn", "-dn", "-map", "0:a:0?", "-ac", "1", "-ar", "16000",
        "-c:a", "pcm_s16le", "-progress", "pipe:1", "-nostats", str(output),
    ]
    process = subprocess.Popen(command, stdout=subprocess.PIPE,
                               stderr=subprocess.DEVNULL, text=True)
    _watch_cancel(ctx, process)
    try:
        for line in process.stdout:
            if ctx.cancelled:
                _stop_process(process)
                raise Cancelled()
            if line.startswith("out_time_us=") and duration > 0:
                try:
                    micros = int(line.split("=", 1)[1])
                except ValueError:
                    continue
                ctx.progress(min(1.0, micros / 1e6 / duration),
                             "转换音频", True, stage="preprocessing")
        returncode = process.wait()
    finally:
        if process.poll() is None:
            _stop_process(process)
    if ctx.cancelled:
        raise Cancelled()
    if returncode != 0:
        raise TranscriptionError("invalid_audio", "ffmpeg could not extract an audio track")
    return output


def _read_samples(wav: Path):
    import numpy as np
    with wave.open(str(wav), "rb") as handle:
        return (np.frombuffer(handle.readframes(handle.getnframes()), dtype="<i2")
                .astype("float32") / 32768.0)


class WhisperEngine(EngineBase):
    name = "whisper"
    model_label = "whisper.cpp large-v3-turbo q5_0 (Metal)"
    capabilities = EngineCapabilities(timestamps=True, progress=True, language_detection=True)

    def __init__(self, binary: Path, model: Path):
        self.binary = Path(binary)
        self.model = Path(model)

    def available(self) -> bool:
        return self.binary.is_file() and self.model.is_file()

    def status(self) -> str:
        if not self.available():
            return "not_installed"
        if not os.access(self.binary, os.X_OK):
            return "unavailable"
        return "available"

    def transcribe(self, wav: Path, language: str, ctx: TaskContext) -> EngineOutput:
        base = ctx.tempdir / "whisper"
        lang = "auto" if language in ("", "auto", None) else language
        command = [
            str(self.binary), "-m", str(self.model), "-l", lang, "-t", "4",
            "-np", "-pp", "-oj", "-of", str(base), "-f", str(wav),
        ]
        process = subprocess.Popen(command, stdout=subprocess.DEVNULL,
                                   stderr=subprocess.PIPE, text=True, bufsize=1)
        _watch_cancel(ctx, process)
        tail: list[str] = []
        try:
            for line in process.stderr:
                if ctx.cancelled:
                    _stop_process(process)
                    raise Cancelled()
                tail.append(line)
                if len(tail) > 60:
                    tail.pop(0)
                match = re.search(r"progress\s*=\s*(\d+)%", line)
                if match:
                    ctx.progress(min(1.0, int(match.group(1)) / 100.0), "识别中")
            returncode = process.wait()
        finally:
            if process.poll() is None:
                _stop_process(process)
            if process.stderr is not None:
                process.stderr.close()
        if ctx.cancelled:
            raise Cancelled()
        if returncode != 0:
            detail = "".join(tail)[-400:].strip()
            raise TranscriptionError("engine_failed", f"whisper-cli exited {returncode}: {detail}")
        json_path = Path(str(base) + ".json")
        try:
            payload = json.loads(json_path.read_text())
        except (OSError, ValueError) as error:
            raise TranscriptionError("engine_failed", f"cannot read whisper output: {error}")
        segments: list[TranscriptionSegment] = []
        for item in payload.get("transcription", []):
            text = (item.get("text") or "").strip()
            if not text:
                continue
            offsets = item.get("offsets") or {}
            segments.append(TranscriptionSegment(
                start=float(offsets.get("from", 0)) / 1000.0,
                end=float(offsets.get("to", 0)) / 1000.0,
                text=text,
            ))
        language_code = normalize_language((payload.get("result") or {}).get("language"))
        return EngineOutput("\n".join(s.text for s in segments), segments, language_code)


class SenseVoiceEngine(EngineBase):
    name = "sensevoice"
    model_label = "SenseVoice Small int8 (sherpa-onnx CPU)"
    capabilities = EngineCapabilities(timestamps=False, progress=False, language_detection=True)

    def __init__(self, directory: Path, threads: int = 4,
                 factory: Optional[Callable[[Path], object]] = None,
                 samples: Optional[Callable[[Path], Sequence[float]]] = None):
        self.directory = Path(directory)
        self.threads = threads
        self._factory = factory
        self._samples = samples or _read_samples
        self._recognizer = None

    def available(self) -> bool:
        return (self.directory / "model.int8.onnx").is_file() and (self.directory / "tokens.txt").is_file()

    def status(self) -> str:
        if not self.available():
            return "not_installed"
        if importlib.util.find_spec("sherpa_onnx") is None:
            return "unavailable"
        return "available"

    def load(self, ctx: TaskContext) -> None:
        if self._recognizer is not None:
            return
        ctx.check_cancel()
        if self._factory is not None:
            self._recognizer = self._factory(self.directory)
            return
        import sherpa_onnx
        self._recognizer = sherpa_onnx.OfflineRecognizer.from_sense_voice(
            str(self.directory / "model.int8.onnx"),
            str(self.directory / "tokens.txt"),
            num_threads=self.threads,
            language="auto",
            use_itn=True,
        )

    def transcribe(self, wav: Path, language: str, ctx: TaskContext) -> EngineOutput:
        ctx.check_cancel()
        if self._recognizer is None:
            self.load(ctx)
        stream = self._recognizer.create_stream()
        stream.accept_waveform(16000, self._samples(wav))
        self._recognizer.decode_stream(stream)
        ctx.check_cancel()
        result = stream.result
        text = (result.text or "").strip()
        return EngineOutput(text, None, normalize_language(getattr(result, "lang", None)))


class QwenEngine(EngineBase):
    name = "qwen"
    model_label = "Qwen3-ASR 0.6B 8bit (mlx-audio, M1 GPU)"
    capabilities = EngineCapabilities(timestamps=True, progress=False, language_detection=True)

    def __init__(self, directory: Path,
                 loader: Optional[Callable[[str], object]] = None):
        self.directory = Path(directory)
        self._loader = loader
        self._model = None

    def available(self) -> bool:
        return (self.directory / "model.safetensors").is_file()

    def status(self) -> str:
        if not self.available():
            return "not_installed"
        if (importlib.util.find_spec("mlx_audio") is None
                or importlib.util.find_spec("mlx") is None):
            return "unavailable"
        return "available"

    def load(self, ctx: TaskContext) -> None:
        if self._model is not None:
            return
        ctx.check_cancel()
        loader = self._loader
        if loader is None:
            from mlx_audio.stt.utils import load_model
            loader = load_model
        self._model = loader(str(self.directory))

    def transcribe(self, wav: Path, language: str, ctx: TaskContext) -> EngineOutput:
        ctx.check_cancel()
        output = self._model.generate(str(wav), chunk_duration=30)
        try:
            import mlx.core as mx
            mx.synchronize()
        except ImportError:
            pass
        ctx.check_cancel()
        segments: list[TranscriptionSegment] = []
        for item in (getattr(output, "segments", None) or []):
            text = (item.get("text") or "").strip()
            if not text:
                continue
            segments.append(TranscriptionSegment(
                start=float(item.get("start", 0.0)),
                end=float(item.get("end", 0.0)),
                text=text,
            ))
        language_value = getattr(output, "language", None)
        if isinstance(language_value, (list, tuple)):
            language_value = next((x for x in language_value if x), None)
        return EngineOutput((output.text or "").strip(), segments or None,
                            normalize_language(language_value))


def build_engines(store: Optional[Path] = None) -> dict[str, EngineBase]:
    root = Path(store) if store is not None else resolve_store()
    return {
        "whisper": WhisperEngine(
            Path(os.environ.get("STT_WHISPER_CLI", root / "whisper/bin/whisper-cli")),
            Path(os.environ.get("STT_WHISPER_MODEL",
                               root / "whisper/ggml-large-v3-turbo-q5_0.bin")),
        ),
        "sensevoice": SenseVoiceEngine(
            Path(os.environ.get("STT_SENSEVOICE_DIR",
                               root / "sensevoice/sherpa-onnx-sense-voice-zh-en-ja-ko-yue-int8-2024-07-17")),
        ),
        "qwen": QwenEngine(
            Path(os.environ.get("STT_QWEN_DIR", root / "qwen3-asr-0.6b-8bit")),
        ),
    }


def catalog(store: Optional[Path] = None) -> dict:
    """Status and capabilities for the GUI. Never loads a model."""
    engines = build_engines(store)
    return {
        "schema_version": SCHEMA_VERSION,
        "models_dir": str(Path(store) if store is not None else resolve_store()),
        "engines": {
            name: {
                "status": engine.status(),
                "available": engine.status() == "available",
                "model": engine.model_label,
                "capabilities": engine.capabilities.to_dict(),
            }
            for name, engine in engines.items()
        },
    }


class TranscriptionRunner:
    def __init__(self, engines: dict[str, EngineBase],
                 probe: Optional[Callable[[Path], float]] = None,
                 prepare: Optional[Callable[[Path, Path, TaskContext, float], Path]] = None):
        self.engines = engines
        self._probe = probe or probe_duration
        self._prepare = prepare or prepare_audio

    @staticmethod
    def _emit(task: TranscriptionTask, sink: Optional[Callable[[TranscriptionEvent], None]],
              event: TranscriptionEvent) -> None:
        task.events.append(event)
        if sink is not None:
            sink(event)

    def run(self, request: TranscriptionRequest, task: Optional[TranscriptionTask] = None,
            event_sink: Optional[Callable[[TranscriptionEvent], None]] = None
            ) -> TranscriptionResult:
        task = task or TranscriptionTask(request)
        task.request = request
        start = time.perf_counter()
        tempdir_obj: Optional[tempfile.TemporaryDirectory] = None

        def state(name: str, message: Optional[str] = None,
                  workdir: Optional[str] = None) -> None:
            self._emit(task, event_sink, TranscriptionEvent(
                task_id=task.id, type="state", state=name, message=message,
                workdir=workdir))

        state("queued")
        try:
            path = Path(os.path.expanduser(request.audio_path)).resolve()
            if not path.is_file():
                raise TranscriptionError("file_not_found", f"file not found: {path}")
            if task.cancelled:
                raise Cancelled()

            duration = self._probe(path)

            engine_name = request.engine or "auto"
            if engine_name == "auto":
                engine_name = "qwen" if duration <= 120 else "whisper"
            engine = self.engines.get(engine_name)
            if engine is None:
                raise TranscriptionError(
                    "unsupported_engine",
                    f"unknown engine {engine_name!r}; use auto, sensevoice, whisper, qwen")
            task.engine = engine.name
            if not engine.available():
                raise TranscriptionError(
                    "engine_unavailable",
                    f"engine {engine.name} is not installed; run install.sh --check")

            tempdir_obj = tempfile.TemporaryDirectory(prefix="stt-")
            task.workdir = tempdir_obj.name
            task.transition("preprocessing")
            state("preprocessing", "准备音频", task.workdir)
            ctx = TaskContext(task, Path(tempdir_obj.name), lambda event: self._emit(task, event_sink, event))
            wav = self._prepare(path, Path(tempdir_obj.name), ctx, duration)

            ctx.check_cancel()
            task.transition("loading")
            state("loading", "加载模型")
            engine.load(ctx)

            ctx.check_cancel()
            task.transition("transcribing")
            state("transcribing", "识别中")
            output = engine.transcribe(wav, request.language, ctx)
            ctx.check_cancel()

            elapsed = time.perf_counter() - start
            result = TranscriptionResult(
                text=output.text,
                segments=output.segments,
                engine=engine.name,
                language=output.language,
                model=engine.model_label,
                audio_seconds=round(duration, 3),
                infer_seconds=round(elapsed, 3),
                rtf=round(elapsed / duration, 4) if duration else None,
            )
            task.transition("completed")
            state("completed", "完成")
            return result

        except Cancelled:
            if task.state not in TERMINAL_STATES:
                task.transition("cancelled")
                state("cancelled", "已取消")
            raise
        except TranscriptionError as error:
            task.error = error
            if task.state not in TERMINAL_STATES:
                task.transition("failed")
                state("failed", error.message)
            raise
        except Exception as error:  # noqa: BLE001 - convert unexpected engine failures
            wrapped = TranscriptionError("engine_failed", str(error))
            task.error = wrapped
            if task.state not in TERMINAL_STATES:
                task.transition("failed")
                state("failed", wrapped.message)
            raise wrapped
        finally:
            if tempdir_obj is not None:
                tempdir_obj.cleanup()


def to_legacy_dict(result: TranscriptionResult) -> dict:
    """The v0.1 JSON shape used by the app and the MCP transcribe tool."""
    segments = result.segments or []
    return {
        "text": result.text,
        "segments": [s.to_dict() for s in segments],
        "engine": result.engine,
        "model": result.model,
        "audio_seconds": result.audio_seconds,
        "infer_seconds": result.infer_seconds,
        "rtf": result.rtf,
    }


def format_timestamp(seconds: float, separator: str = ".") -> str:
    total_ms = int(round(max(0.0, seconds) * 1000))
    hours, remainder = divmod(total_ms, 3_600_000)
    minutes, remainder = divmod(remainder, 60_000)
    secs, millis = divmod(remainder, 1000)
    return f"{hours:02d}:{minutes:02d}:{secs:02d}{separator}{millis:03d}"


def to_txt(result: TranscriptionResult) -> str:
    text = (result.text or "").strip()
    return text + "\n" if text else ""


def to_json(result: TranscriptionResult) -> str:
    return json.dumps(result.to_dict(), ensure_ascii=False, indent=2) + "\n"


def _require_segments(result: TranscriptionResult) -> list[TranscriptionSegment]:
    if not result.segments:
        raise ExportError(
            f"engine {result.engine} produced no timestamped segments; SRT/VTT not available")
    return result.segments


def to_srt(result: TranscriptionResult) -> str:
    lines: list[str] = []
    for index, segment in enumerate(_require_segments(result), start=1):
        end = max(segment.end, segment.start)
        lines.append(str(index))
        lines.append(f"{format_timestamp(segment.start, ',')} --> {format_timestamp(end, ',')}")
        lines.append(segment.text.strip())
        lines.append("")
    return "\n".join(lines).rstrip() + "\n"


def to_vtt(result: TranscriptionResult) -> str:
    lines = ["WEBVTT", ""]
    for segment in _require_segments(result):
        end = max(segment.end, segment.start)
        lines.append(f"{format_timestamp(segment.start, '.')} --> {format_timestamp(end, '.')}")
        lines.append(segment.text.strip())
        lines.append("")
    return "\n".join(lines).rstrip() + "\n"


def export(result: TranscriptionResult, fmt: str) -> str:
    if fmt == "txt":
        return to_txt(result)
    if fmt == "json":
        return to_json(result)
    if fmt == "srt":
        return to_srt(result)
    if fmt == "vtt":
        return to_vtt(result)
    raise TranscriptionError("unsupported_export", f"unknown export format {fmt!r}")
