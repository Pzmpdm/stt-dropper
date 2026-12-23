#!/usr/bin/env python3
"""Local speech-to-text MCP server and CLI.

The engine adapters, task lifecycle and exporters live in `transcription.py`.
This file only owns the stdio protocol and the v0.1-compatible CLI surface.
"""
import argparse
import contextlib
import json
import os
import signal
import sys
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import transcription as T  # noqa: E402

TOOLS = [
    {
        "name": "transcribe",
        "description": "Transcribe a local audio or video file to text, fully offline. "
                       "engine=auto picks qwen for files <=120 s and whisper for longer ones.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "audio_path": {"type": "string",
                               "description": "Absolute path (or ~/...) to a local media file"},
                "engine": {"type": "string", "enum": ["auto", "sensevoice", "whisper", "qwen"],
                           "description": "auto (default), sensevoice (optional), "
                                          "whisper (long files), qwen (best terms)"},
                "language": {"type": "string",
                             "description": "Language code for whisper, e.g. zh, en, auto"},
            },
            "required": ["audio_path"],
        },
    },
    {
        "name": "list_engines",
        "description": "Report which local ASR engines are available and what they support.",
        "inputSchema": {"type": "object", "properties": {}},
    },
]

_NOTES = {
    "sensevoice": "fastest; optional model; no segment timestamps",
    "whisper": "best long-file speed; real segment timestamps; no punctuation on real speech",
    "qwen": "best terms/punctuation; real chunk timestamps; ~3 s cold load",
}


def run_transcribe(args, task=None, event_sink=None):
    """Run one request and return the v0.1-compatible dict."""
    request = T.TranscriptionRequest(
        audio_path=args.get("audio_path") or args.get("path") or "",
        engine=args.get("engine") or "auto",
        language=args.get("language") or "auto",
    )
    runner = T.TranscriptionRunner(T.build_engines())
    result = runner.run(request, task=task, event_sink=event_sink)
    return T.to_legacy_dict(result)


def tool_transcribe(args):
    try:
        out = run_transcribe(args)
        return {"content": [{"type": "text", "text": json.dumps(out, ensure_ascii=False)}],
                "isError": False}
    except T.TranscriptionError as error:
        payload = {"error": error.message, "code": error.code}
        return {"content": [{"type": "text", "text": json.dumps(payload, ensure_ascii=False)}],
                "isError": True}


def tool_list_engines(_args):
    doc = T.catalog()
    doc["default_rule"] = "auto: <=120 s -> qwen, otherwise whisper"
    doc["notes"] = _NOTES
    return {"content": [{"type": "text", "text": json.dumps(doc, ensure_ascii=False, indent=2)}],
            "isError": False}


def handle(request):
    method = request.get("method")
    request_id = request.get("id")
    try:
        if method == "initialize":
            params = request.get("params") or {}
            return {"jsonrpc": "2.0", "id": request_id, "result": {
                "protocolVersion": params.get("protocolVersion") or "2025-06-18",
                "capabilities": {"tools": {"listChanged": False}},
                "serverInfo": {"name": "stt-local", "version": "0.2.0"},
            }}
        if method == "tools/list":
            return {"jsonrpc": "2.0", "id": request_id, "result": {"tools": TOOLS}}
        if method == "tools/call":
            params = request.get("params") or {}
            name = params.get("name")
            arguments = params.get("arguments") or {}
            if name == "transcribe":
                return {"jsonrpc": "2.0", "id": request_id, "result": tool_transcribe(arguments)}
            if name == "list_engines":
                return {"jsonrpc": "2.0", "id": request_id, "result": tool_list_engines(arguments)}
            raise ValueError(f"unknown tool {name!r}")
        if method in ("ping", "logging/setLevel"):
            return {"jsonrpc": "2.0", "id": request_id, "result": {}}
        if method == "resources/list":
            return {"jsonrpc": "2.0", "id": request_id, "result": {"resources": []}}
        if method == "resources/templates/list":
            return {"jsonrpc": "2.0", "id": request_id, "result": {"resourceTemplates": []}}
        if method == "prompts/list":
            return {"jsonrpc": "2.0", "id": request_id, "result": {"prompts": []}}
        raise LookupError(f"method not found: {method}")
    except LookupError as error:
        return {"jsonrpc": "2.0", "id": request_id,
                "error": {"code": -32601, "message": str(error)}}
    except Exception as error:  # noqa: BLE001 - surface the real reason to the caller
        print("error:", repr(error), file=sys.stderr, flush=True)
        return {"jsonrpc": "2.0", "id": request_id,
                "error": {"code": -32603, "message": str(error)}}


def main():
    print("stt-local ready", str(T.resolve_store()), file=sys.stderr, flush=True)
    for line in sys.stdin:
        line = line.strip()
        if not line:
            continue
        try:
            request = json.loads(line)
        except json.JSONDecodeError:
            continue
        if request.get("id") is None:
            continue
        sys.stdout.write(json.dumps(handle(request), ensure_ascii=False) + "\n")
        sys.stdout.flush()


def engines_cli() -> int:
    catalog = T.catalog()
    catalog["queue_worker"] = True
    sys.stdout.write(json.dumps(catalog, ensure_ascii=False) + "\n")
    return 0


def export_result_cli(argv) -> int:
    parser = argparse.ArgumentParser(prog="server.py --export-result")
    parser.add_argument("result_path")
    parser.add_argument("--format", required=True, choices=["txt", "json", "srt", "vtt"])
    parser.add_argument("--output", "-o")
    args = parser.parse_args(argv)
    try:
        data = json.loads(Path(args.result_path).read_text())
        result = T.TranscriptionResult.from_dict(data)
        payload = T.export(result, args.format)
    except T.TranscriptionError as error:
        print(json.dumps({"error": error.message, "code": error.code},
                         ensure_ascii=False), file=sys.stderr, flush=True)
        return 1
    except (OSError, ValueError) as error:
        print(json.dumps({"error": str(error), "code": "invalid_result"},
                         ensure_ascii=False), file=sys.stderr, flush=True)
        return 1
    if args.output:
        try:
            Path(args.output).write_text(payload)
        except OSError as error:
            print(json.dumps({"error": str(error), "code": "write_failed"},
                             ensure_ascii=False), file=sys.stderr, flush=True)
            return 1
    else:
        sys.stdout.write(payload)
    return 0


def _legacy_progress_emitter(task):
    """Map unified events to the v0.1 @@PROGRESS lines the GUI parses."""

    def emit(fraction, label):
        document = {"fraction": round(float(fraction), 3), "label": label}
        if task.engine:
            document["engine"] = task.engine
        sys.stderr.write("@@PROGRESS " + json.dumps(document, ensure_ascii=False) + "\n")
        sys.stderr.flush()

    def sink(event):
        if event.type == "state":
            if event.state == "preprocessing":
                emit(0.02, "准备音频")
            elif event.state == "loading":
                emit(0.12, "加载模型")
            elif event.state == "transcribing":
                emit(0.12, "识别中")
            elif event.state == "completed":
                emit(1.0, "完成")
            return
        if event.type != "progress":
            return
        if event.stage == "preprocessing":
            emit(0.02 + 0.08 * (event.progress or 0.0), "转换音频")
        elif event.stage == "transcribing":
            if event.determinate:
                emit(0.12 + 0.86 * (event.progress or 0.0), event.label or "识别中")
            else:
                emit(0.35, event.label or "识别中")

    return sink


def queue_worker() -> int:
    """GUI-only serial JSONL transport. One runner is retained until EOF or failure."""
    os.environ["HF_HUB_OFFLINE"] = os.environ["TRANSFORMERS_OFFLINE"] = "1"
    # Keep stdout exclusively for protocol events, including when native libraries
    # write to fd 1 instead of Python's sys.stdout. This is a dedicated CLI process.
    sys.stdout.flush()
    with os.fdopen(os.dup(sys.stdout.fileno()), "w", encoding="utf-8", buffering=1) as protocol:
        os.dup2(sys.stderr.fileno(), sys.stdout.fileno())
        return _queue_worker_loop(sys.stdin, protocol)


def _queue_worker_loop(requests, protocol) -> int:
    active = None

    def emit(row):
        protocol.write(json.dumps(row, ensure_ascii=False) + "\n")
        protocol.flush()

    def on_sigint(_signum, _frame):
        if active is None:
            raise KeyboardInterrupt
        active.cancel()

    previous = signal.signal(signal.SIGINT, on_sigint)
    try:
        runner = T.TranscriptionRunner(T.build_engines())
        for line in requests:
            if not line.strip():
                continue
            task_id = None
            try:
                document = json.loads(line)
                if not isinstance(document, dict):
                    raise ValueError("request must be an object")
                task_id = document.get("task_id")
                path = document.get("audio_path")
                engine = document.get("engine")
                if not isinstance(task_id, str) or not task_id:
                    task_id = None
                    raise ValueError("task_id must be a nonempty string")
                if not isinstance(path, str) or not path:
                    raise ValueError("audio_path must be a nonempty string")
                if engine not in ("auto", "qwen"):
                    raise ValueError("engine must be auto or qwen")
            except ValueError as error:
                emit({"type": "error", "task_id": task_id,
                      "code": "invalid_request", "message": str(error)})
                return 1

            request = T.TranscriptionRequest(path, engine=engine)
            active = T.TranscriptionTask(request)
            active.id = task_id

            def on_event(event):
                emit(event.to_dict())

            try:
                result = runner.run(request, task=active, event_sink=on_event)
            except T.TranscriptionError as error:
                emit({"type": "error", "task_id": task_id,
                      "code": error.code, "message": error.message})
                return 130 if error.code == "cancelled" else 1
            except Exception as error:
                # Includes cleanup failures not converted by the runner.
                emit({"type": "error", "task_id": task_id,
                      "code": "worker_failed", "message": str(error)})
                return 1
            finally:
                active = None

            # The runner has returned and removed its task's temporary directory.
            # The GUI may send the next request as soon as it receives this result.
            emit({"type": "result", "task_id": task_id, "result": result.to_dict()})
        return 0
    except KeyboardInterrupt:
        return 130
    finally:
        signal.signal(signal.SIGINT, previous)


def qwen_batch(argv) -> int:
    """Offline serial worker for a finite batch. One Qwen model per process."""
    parser = argparse.ArgumentParser(prog="server.py --qwen-batch")
    parser.add_argument("--model-dir", type=Path, required=True,
                        help="installed local MLX Qwen3-ASR directory (no downloads)")
    parser.add_argument("--repeat", type=int, default=1,
                        help="passes through all files, in the same process")
    parser.add_argument("files", nargs="+")
    args = parser.parse_args(argv)
    if args.repeat < 1:
        parser.error("--repeat must be positive")
    directory = args.model_dir.expanduser().resolve()
    engine = T.QwenEngine(directory)
    if not engine.available():
        parser.error(f"no supported Qwen weights (model.safetensors) in {directory}")
    # A directory name is a user-supplied identifier, not a verified model size.
    engine.model_label = f"Qwen3-ASR (local MLX: {directory.name})"
    runner = T.TranscriptionRunner({"qwen": engine})
    failed = False
    for iteration in range(1, args.repeat + 1):
        for path in args.files:
            row = {"iteration": iteration, "file": path, "model_dir": str(directory)}
            stages = {}

            def on_event(event):
                if event.type == "state":
                    stages[event.state] = time.perf_counter()

            start = time.perf_counter()
            try:
                with contextlib.redirect_stdout(sys.stderr):
                    result = runner.run(T.TranscriptionRequest(path, engine="qwen"),
                                        event_sink=on_event)
                elapsed = time.perf_counter() - start
                load = stages["transcribing"] - stages["loading"]
                infer = stages["completed"] - stages["transcribing"]
                row.update(type="result", result=result.to_dict(), timings={
                    "load_seconds": load, "transcribe_seconds": infer,
                    "task_seconds": elapsed,
                    "transcribe_rtf": infer / result.audio_seconds if result.audio_seconds else None,
                })
            except (T.Cancelled, KeyboardInterrupt):
                print(json.dumps(dict(row, type="error", code="cancelled")), flush=True)
                return 130
            except T.TranscriptionError as error:
                row.update(type="error", code=error.code, message=error.message)
                failed = True
            print(json.dumps(row, ensure_ascii=False), flush=True)
    return int(failed)


def cli():
    parser = argparse.ArgumentParser(prog="server.py --cli")
    parser.add_argument("audio_path")
    parser.add_argument("--engine", "-e", default="auto")
    parser.add_argument("--language", "-l", default="auto")
    parser.add_argument("--progress", action="store_true")
    parser.add_argument("--json", action="store_true", dest="as_json")
    parser.add_argument("--jsonl", action="store_true", dest="as_jsonl")
    parser.add_argument("--export", choices=["txt", "json", "srt", "vtt"])
    parser.add_argument("--output", "-o")
    args = parser.parse_args(sys.argv[2:])

    if args.as_json and args.as_jsonl:
        parser.error("--json and --jsonl are mutually exclusive")
    if args.as_jsonl and args.output:
        parser.error("--jsonl writes to stdout and cannot be combined with --output")
    if args.export and (args.as_json or args.as_jsonl):
        parser.error("--export cannot be combined with --json/--jsonl")

    request = T.TranscriptionRequest(
        audio_path=args.audio_path, engine=args.engine, language=args.language)
    task = T.TranscriptionTask(request)

    def on_sigint(_signum, _frame):
        task.cancel()

    signal.signal(signal.SIGINT, on_sigint)

    sinks = []
    if args.progress:
        sinks.append(_legacy_progress_emitter(task))
    if args.as_jsonl:
        def jsonl_sink(event):
            print(json.dumps(event.to_dict(), ensure_ascii=False), flush=True)
        sinks.append(jsonl_sink)

    def combined_sink(event):
        for sink in sinks:
            sink(event)

    try:
        result = T.TranscriptionRunner(T.build_engines()).run(
            request, task=task, event_sink=combined_sink if sinks else None)
    except T.TranscriptionError as error:
        if args.as_jsonl:
            print(json.dumps({"type": "error", "task_id": task.id, "code": error.code,
                              "message": error.message}, ensure_ascii=False), flush=True)
        else:
            print(json.dumps({"error": error.message, "code": error.code},
                             ensure_ascii=False))
        return 130 if error.code == "cancelled" else 1

    if args.as_jsonl:
        print(json.dumps({"type": "result", "task_id": task.id,
                          "result": result.to_dict()}, ensure_ascii=False), flush=True)
        return 0

    if args.export:
        try:
            payload = T.export(result, args.export)
        except T.TranscriptionError as error:
            print(json.dumps({"error": error.message, "code": error.code},
                             ensure_ascii=False))
            return 1
    elif args.as_json:
        payload = json.dumps(result.to_dict(), ensure_ascii=False, indent=2) + "\n"
    else:
        payload = json.dumps(T.to_legacy_dict(result), ensure_ascii=False) + "\n"

    if args.output:
        Path(args.output).write_text(payload)
    else:
        sys.stdout.write(payload)
    return 0


if __name__ == "__main__":
    if sys.argv[1:2] == ["--queue-worker"]:
        raise SystemExit(queue_worker())
    if sys.argv[1:2] == ["--qwen-batch"]:
        os.environ["HF_HUB_OFFLINE"] = os.environ["TRANSFORMERS_OFFLINE"] = "1"
        raise SystemExit(qwen_batch(sys.argv[2:]))
    if sys.argv[1:2] == ["--cli"]:
        raise SystemExit(cli())
    if sys.argv[1:2] == ["--engines"]:
        raise SystemExit(engines_cli())
    if sys.argv[1:2] == ["--export-result"]:
        raise SystemExit(export_result_cli(sys.argv[2:]))
    main()
