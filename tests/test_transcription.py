"""Unit tests for the unified transcription core. No ASR models are loaded."""
from __future__ import annotations

import contextlib
import io
import json
import os
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from unittest import mock
import wave
from pathlib import Path
from types import SimpleNamespace

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "server"))

import transcription as T  # noqa: E402
import server as S  # noqa: E402


def make_wav(path: Path, seconds: float = 0.2) -> Path:
    with wave.open(str(path), "wb") as handle:
        handle.setnchannels(1)
        handle.setsampwidth(2)
        handle.setframerate(16000)
        handle.writeframes(b"\x00\x00" * int(16000 * seconds))
    return path


def make_result(segments=None) -> T.TranscriptionResult:
    return T.TranscriptionResult(
        text="你好\n世界", segments=segments, engine="whisper", language="zh",
        model="fake-model", audio_seconds=3.0, infer_seconds=0.5, rtf=0.1667)


class FakeEngine(T.EngineBase):
    name = "fake"
    model_label = "fake-model"
    capabilities = T.EngineCapabilities(timestamps=True, progress=True, language_detection=True)

    def __init__(self, available=True, failure=None, delay=0.0):
        self._available = available
        self._failure = failure
        self._delay = delay

    def available(self):
        return self._available

    def load(self, ctx):
        ctx.check_cancel()

    def transcribe(self, wav, language, ctx):
        while self._delay:
            ctx.check_cancel()
            time.sleep(0.01)
        if self._failure:
            raise self._failure
        ctx.progress(0.5, "识别中")
        return T.EngineOutput("hello", [T.TranscriptionSegment(0.0, 1.0, "hello")], "zh")


def fake_runner_engines(engine=None):
    return {"fake": engine or FakeEngine()}


def fake_probe(_path):
    return 1.0


def fake_prepare(path, _tempdir, _ctx, _duration):
    return path


def make_ctx(engine, tempdir, task=None, events=None):
    task = task or T.TranscriptionTask(T.TranscriptionRequest(str(tempdir / "x.wav"), engine.name))
    events = events if events is not None else []

    def sink(event):
        events.append(event)

    ctx = T.TaskContext(task, Path(tempdir), sink)
    return task, ctx, events


class ResultSchemaTests(unittest.TestCase):
    def test_result_to_dict_has_schema_and_segments(self):
        result = make_result([T.TranscriptionSegment(0.0, 1.5, "你好"),
                              T.TranscriptionSegment(2.0, 3.0, "世界")])
        data = result.to_dict()
        self.assertEqual(data["schema_version"], "1.0")
        self.assertEqual(data["engine"], "whisper")
        self.assertEqual(data["language"], "zh")
        self.assertEqual(len(data["segments"]), 2)
        self.assertEqual(data["segments"][0], {"start": 0.0, "end": 1.5, "text": "你好"})

    def test_result_without_segments_serializes_null(self):
        data = make_result(None).to_dict()
        self.assertIsNone(data["segments"])

    def test_json_export_roundtrips(self):
        result = make_result([T.TranscriptionSegment(0.0, 1.0, "a")])
        parsed = json.loads(T.to_json(result))
        self.assertEqual(parsed["text"], "你好\n世界")
        self.assertEqual(parsed["schema_version"], "1.0")

    def test_event_serialization(self):
        event = T.TranscriptionEvent(task_id="abc", type="progress", stage="transcribing",
                                     progress=0.4213, determinate=True, label="识别中")
        data = event.to_dict()
        self.assertEqual(data["task_id"], "abc")
        self.assertEqual(data["type"], "progress")
        self.assertEqual(data["progress"], 0.4213)
        self.assertTrue(data["determinate"])
        self.assertEqual(set(data), {"schema_version", "task_id", "type", "state", "stage",
                                     "progress", "determinate", "label", "message", "workdir",
                                     "timestamp"})
        self.assertEqual(data["schema_version"], "1.0")

    def test_legacy_dict_keeps_v01_keys(self):
        legacy = T.to_legacy_dict(make_result(None))
        self.assertEqual(set(legacy), {"text", "segments", "engine", "model",
                                       "audio_seconds", "infer_seconds", "rtf"})
        self.assertEqual(legacy["segments"], [])


class ResultParsingTests(unittest.TestCase):
    def test_from_dict_roundtrip(self):
        result = make_result([T.TranscriptionSegment(0.0, 1.0, "a")])
        restored = T.TranscriptionResult.from_dict(result.to_dict())
        self.assertEqual(restored.text, result.text)
        self.assertEqual(restored.segments[0].text, "a")
        self.assertEqual(restored.schema_version, "1.0")

    def test_from_dict_rejects_unknown_schema(self):
        data = make_result(None).to_dict()
        data["schema_version"] = "2.0"
        with self.assertRaises(T.TranscriptionError) as raised:
            T.TranscriptionResult.from_dict(data)
        self.assertEqual(raised.exception.code, "incompatible_schema")

    def test_from_dict_rejects_broken_result(self):
        with self.assertRaises(T.TranscriptionError) as raised:
            T.TranscriptionResult.from_dict({"schema_version": "1.0"})
        self.assertEqual(raised.exception.code, "invalid_result")

    def test_catalog_reports_missing_store(self):
        with tempfile.TemporaryDirectory() as tmp:
            catalog = T.catalog(Path(tmp))
            self.assertEqual(catalog["schema_version"], "1.0")
            self.assertEqual(catalog["engines"]["whisper"]["status"], "not_installed")
            self.assertIn("capabilities", catalog["engines"]["qwen"])


class ExportResultCliTests(unittest.TestCase):
    def _run(self, payload, fmt):
        with tempfile.TemporaryDirectory() as tmp:
            result_file = Path(tmp) / "result.json"
            result_file.write_text(json.dumps(payload))
            return subprocess.run(
                [sys.executable, str(ROOT / "server" / "server.py"),
                 "--export-result", str(result_file), "--format", fmt],
                capture_output=True, text=True)

    def test_srt_from_saved_result(self):
        result = make_result([T.TranscriptionSegment(0.0, 1.0, "a")])
        proc = self._run(result.to_dict(), "srt")
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertIn("00:00:00,000 --> 00:00:01,000", proc.stdout)

    def test_vtt_from_saved_result(self):
        result = make_result([T.TranscriptionSegment(0.0, 1.0, "a")])
        proc = self._run(result.to_dict(), "vtt")
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertTrue(proc.stdout.startswith("WEBVTT"))

    def test_no_segments_is_refused(self):
        result = make_result(None)
        proc = self._run(result.to_dict(), "srt")
        self.assertEqual(proc.returncode, 1)
        self.assertIn("export_unavailable", proc.stderr)

    def test_bad_schema_is_refused(self):
        result = make_result(None).to_dict()
        result["schema_version"] = "9.9"
        proc = self._run(result, "txt")
        self.assertEqual(proc.returncode, 1)
        self.assertIn("incompatible_schema", proc.stderr)


class EngineCatalogCliTests(unittest.TestCase):
    def test_engines_cli_is_structured(self):
        proc = subprocess.run(
            [sys.executable, str(ROOT / "server" / "server.py"), "--engines"],
            capture_output=True, text=True)
        self.assertEqual(proc.returncode, 0, proc.stderr)
        data = json.loads(proc.stdout)
        self.assertEqual(data["schema_version"], "1.0")
        self.assertEqual(set(data["engines"]), {"whisper", "sensevoice", "qwen"})
        for engine in data["engines"].values():
            self.assertIn("status", engine)
            self.assertIn("capabilities", engine)


class EngineAdapterTests(unittest.TestCase):
    def test_whisper_adapter_parses_json_and_progress(self):
        with tempfile.TemporaryDirectory() as tmp:
            tmpdir = Path(tmp)
            script = tmpdir / "fake-whisper"
            script.write_text(
                "#!/bin/sh\n"
                "base=''\n"
                "while [ $# -gt 0 ]; do\n"
                "  if [ \"$1\" = '-of' ]; then base=\"$2\"; shift 2; else shift; fi\n"
                "done\n"
                "printf '%s' '{\"result\":{\"language\":\"zh\"},\"transcription\":["
                "{\"offsets\":{\"from\":0,\"to\":1200},\"text\":\"hello\"},"
                "{\"offsets\":{\"from\":1200,\"to\":2400},\"text\":\"world\"}]}' > \"$base.json\"\n"
                "echo 'whisper_print_progress_callback: progress =  50%' >&2\n"
            )
            script.chmod(0o755)
            model = tmpdir / "model.bin"
            model.write_bytes(b"x")
            wav = make_wav(tmpdir / "a.wav")
            engine = T.WhisperEngine(script, model)
            task, ctx, events = make_ctx(engine, tmpdir)
            output = engine.transcribe(wav, "zh", ctx)
            self.assertEqual(output.text, "hello\nworld")
            self.assertEqual(len(output.segments), 2)
            self.assertEqual(output.language, "zh")
            progress = [e for e in events if e.type == "progress"]
            self.assertTrue(progress)
            self.assertTrue(progress[0].determinate)
            self.assertAlmostEqual(progress[0].progress, 0.5)

    def test_qwen_adapter_maps_segments_and_language(self):
        class FakeModel:
            def generate(self, path, chunk_duration=30):
                return SimpleNamespace(
                    text="你好",
                    segments=[{"start": 0.0, "end": 1.25, "text": "你好"}],
                    language=["Chinese"],
                )

        with tempfile.TemporaryDirectory() as tmp:
            tmpdir = Path(tmp)
            engine = T.QwenEngine(tmpdir, loader=lambda _path: FakeModel())
            task, ctx, _events = make_ctx(engine, tmpdir)
            engine.load(ctx)
            output = engine.transcribe(make_wav(tmpdir / "a.wav"), "auto", ctx)
            self.assertEqual(output.text, "你好")
            self.assertEqual(output.language, "zh")
            self.assertEqual(output.segments[0].end, 1.25)

    def test_sensevoice_adapter_has_no_fake_timestamps(self):
        class FakeStream:
            def accept_waveform(self, sample_rate, samples):
                self.samples = samples

        class FakeRecognizer:
            def create_stream(self):
                return FakeStream()

            def decode_stream(self, stream):
                stream.result = SimpleNamespace(text="你好", lang="<|zh|>")

        with tempfile.TemporaryDirectory() as tmp:
            tmpdir = Path(tmp)
            engine = T.SenseVoiceEngine(tmpdir, factory=lambda _d: FakeRecognizer(),
                                        samples=lambda _p: [0.0] * 16000)
            task, ctx, _events = make_ctx(engine, tmpdir)
            engine.load(ctx)
            output = engine.transcribe(make_wav(tmpdir / "a.wav"), "auto", ctx)
            self.assertEqual(output.text, "你好")
            self.assertEqual(output.language, "zh")
            self.assertIsNone(output.segments)

    def test_capabilities_do_not_overclaim(self):
        whisper = T.WhisperEngine(Path("a"), Path("b"))
        sense = T.SenseVoiceEngine(Path("c"))
        qwen = T.QwenEngine(Path("d"))
        self.assertTrue(whisper.capabilities.timestamps)
        self.assertTrue(whisper.capabilities.progress)
        self.assertFalse(sense.capabilities.timestamps)
        self.assertFalse(sense.capabilities.progress)
        self.assertTrue(qwen.capabilities.timestamps)
        self.assertFalse(qwen.capabilities.progress)


class TaskLifecycleTests(unittest.TestCase):
    def _runner(self, engine=None):
        return T.TranscriptionRunner(fake_runner_engines(engine), probe=fake_probe,
                                     prepare=fake_prepare)

    def test_state_sequence_and_result(self):
        with tempfile.TemporaryDirectory() as tmp:
            wav = make_wav(Path(tmp) / "a.wav")
            events = []
            task = T.TranscriptionTask(T.TranscriptionRequest(str(wav), "fake"))
            result = self._runner().run(task.request, task=task,
                                        event_sink=events.append)
            states = [e.state for e in events if e.type == "state"]
            self.assertEqual(states, ["queued", "preprocessing", "loading",
                                      "transcribing", "completed"])
            self.assertEqual(task.state, "completed")
            self.assertEqual(result.text, "hello")
            self.assertEqual(result.engine, "fake")

    def test_invalid_transition_is_rejected(self):
        task = T.TranscriptionTask(T.TranscriptionRequest("x.wav"))
        with self.assertRaises(T.TranscriptionError):
            task.transition("completed")

    def test_missing_file_fails_task(self):
        runner = self._runner()
        request = T.TranscriptionRequest("/no/such/file.wav", "fake")
        task = T.TranscriptionTask(request)
        with self.assertRaises(T.TranscriptionError) as raised:
            runner.run(request, task=task)
        self.assertEqual(raised.exception.code, "file_not_found")
        self.assertEqual(task.state, "failed")

    def test_unavailable_engine_fails_task(self):
        runner = self._runner(FakeEngine(available=False))
        with tempfile.TemporaryDirectory() as tmp:
            wav = make_wav(Path(tmp) / "a.wav")
            request = T.TranscriptionRequest(str(wav), "fake")
            task = T.TranscriptionTask(request)
            with self.assertRaises(T.TranscriptionError) as raised:
                runner.run(request, task=task)
            self.assertEqual(raised.exception.code, "engine_unavailable")
            self.assertEqual(task.state, "failed")

    def test_engine_exception_becomes_engine_failed(self):
        runner = self._runner(FakeEngine(failure=RuntimeError("boom")))
        with tempfile.TemporaryDirectory() as tmp:
            wav = make_wav(Path(tmp) / "a.wav")
            request = T.TranscriptionRequest(str(wav), "fake")
            task = T.TranscriptionTask(request)
            with self.assertRaises(T.TranscriptionError) as raised:
                runner.run(request, task=task)
            self.assertEqual(raised.exception.code, "engine_failed")
            self.assertEqual(task.state, "failed")
            self.assertIn("boom", raised.exception.message)

    def test_cancel_cleans_tempdir(self):
        engine = FakeEngine(delay=1.0)
        runner = self._runner(engine)
        with tempfile.TemporaryDirectory() as tmp:
            wav = make_wav(Path(tmp) / "a.wav")
            request = T.TranscriptionRequest(str(wav), "fake")
            task = T.TranscriptionTask(request)
            outcome = {}

            def run():
                try:
                    runner.run(request, task=task)
                except T.TranscriptionError as error:
                    outcome["error"] = error

            thread = threading.Thread(target=run)
            thread.start()
            for _ in range(200):
                if task.state == "transcribing":
                    break
                time.sleep(0.01)
            workdir = task.workdir
            task.cancel()
            thread.join(timeout=5)
            self.assertFalse(thread.is_alive())
            self.assertEqual(task.state, "cancelled")
            self.assertEqual(outcome["error"].code, "cancelled")
            self.assertFalse(Path(workdir).exists())

    def test_subprocess_cancel_terminates_child(self):
        with tempfile.TemporaryDirectory() as tmp:
            tmpdir = Path(tmp)
            script = tmpdir / "fake-slow-whisper"
            script.write_text("#!/bin/sh\nsleep 30\n")
            script.chmod(0o755)
            model = tmpdir / "model.bin"
            model.write_bytes(b"x")
            engine = T.WhisperEngine(script, model)
            task, ctx, _events = make_ctx(engine, tmpdir)
            outcome = {}

            def run():
                try:
                    engine.transcribe(make_wav(tmpdir / "a.wav"), "zh", ctx)
                except T.TranscriptionError as error:
                    outcome["error"] = error

            thread = threading.Thread(target=run)
            thread.start()
            time.sleep(0.4)
            started = time.time()
            task.cancel()
            thread.join(timeout=5)
            self.assertFalse(thread.is_alive(), "cancel did not stop the subprocess")
            self.assertLess(time.time() - started, 4.0)
            self.assertEqual(outcome["error"].code, "cancelled")
            time.sleep(0.3)
            matches = subprocess.run(["pgrep", "-f", str(script)], capture_output=True, text=True)
            self.assertEqual(matches.stdout.strip(), "")


class ExportTests(unittest.TestCase):
    def _segments(self):
        return [T.TranscriptionSegment(0.0, 1.5, "你好"),
                T.TranscriptionSegment(2.0, 3.0, "世界")]

    def test_timestamp_format(self):
        self.assertEqual(T.format_timestamp(0.0, ","), "00:00:00,000")
        self.assertEqual(T.format_timestamp(3661.234, ","), "01:01:01,234")
        self.assertEqual(T.format_timestamp(-5, "."), "00:00:00.000")

    def test_txt(self):
        self.assertEqual(T.to_txt(make_result(self._segments())), "你好\n世界\n")

    def test_srt(self):
        expected = ("1\n00:00:00,000 --> 00:00:01,500\n你好\n\n"
                    "2\n00:00:02,000 --> 00:00:03,000\n世界\n")
        self.assertEqual(T.to_srt(make_result(self._segments())), expected)

    def test_vtt(self):
        expected = ("WEBVTT\n\n00:00:00.000 --> 00:00:01.500\n你好\n\n"
                    "00:00:02.000 --> 00:00:03.000\n世界\n")
        self.assertEqual(T.to_vtt(make_result(self._segments())), expected)

    def test_no_timestamps_raises(self):
        with self.assertRaises(T.ExportError) as raised:
            T.to_srt(make_result(None))
        self.assertEqual(raised.exception.code, "export_unavailable")
        with self.assertRaises(T.ExportError):
            T.to_vtt(make_result(None))

    def test_unknown_export(self):
        with self.assertRaises(T.TranscriptionError):
            T.export(make_result(self._segments()), "docx")


class CliCompatibilityTests(unittest.TestCase):
    class FakeRunner:
        result = None
        error = None

        def __init__(self, engines):
            self.engines = engines

        def run(self, request, task=None, event_sink=None):
            if self.error:
                raise self.error
            return self.result

    def setUp(self):
        self.result = make_result([T.TranscriptionSegment(0.0, 1.0, "你好")])
        CliCompatibilityTests.FakeRunner.result = self.result
        CliCompatibilityTests.FakeRunner.error = None
        self._patch = mock.patch.object(T, "TranscriptionRunner",
                                                 CliCompatibilityTests.FakeRunner)
        self._patch.start()

    def tearDown(self):
        self._patch.stop()

    def _run(self, *extra):
        old_argv = sys.argv
        sys.argv = ["server.py", "--cli", "input.wav", *extra]
        buffer = io.StringIO()
        try:
            with contextlib.redirect_stdout(buffer):
                code = S.cli()
        finally:
            sys.argv = old_argv
        return code, buffer.getvalue()

    def test_default_output_is_legacy_json(self):
        code, output = self._run("--engine", "whisper")
        self.assertEqual(code, 0)
        payload = json.loads(output)
        self.assertEqual(set(payload), {"text", "segments", "engine", "model",
                                        "audio_seconds", "infer_seconds", "rtf"})

    def test_json_output_has_schema(self):
        code, output = self._run("--json")
        self.assertEqual(code, 0)
        payload = json.loads(output)
        self.assertEqual(payload["schema_version"], "1.0")
        self.assertEqual(payload["segments"][0]["text"], "你好")

    def test_export_srt(self):
        code, output = self._run("--export", "srt")
        self.assertEqual(code, 0)
        self.assertIn("00:00:00,000 --> 00:00:01,000", output)

    def test_error_is_reported(self):
        CliCompatibilityTests.FakeRunner.error = T.TranscriptionError("engine_failed", "boom")
        code, output = self._run()
        self.assertEqual(code, 1)
        self.assertEqual(json.loads(output)["code"], "engine_failed")


class McpCompatibilityTests(unittest.TestCase):
    def test_tools_list(self):
        response = S.handle({"jsonrpc": "2.0", "id": 1, "method": "tools/list"})
        names = [tool["name"] for tool in response["result"]["tools"]]
        self.assertEqual(names, ["transcribe", "list_engines"])

    def test_list_engines_has_capabilities(self):
        buffer = io.StringIO()
        with contextlib.redirect_stdout(buffer):
            response = S.handle({"jsonrpc": "2.0", "id": 2, "method": "tools/call",
                                 "params": {"name": "list_engines", "arguments": {}}})
        self.assertEqual(buffer.getvalue(), "")
        doc = json.loads(response["result"]["content"][0]["text"])
        self.assertIn("capabilities", doc["engines"]["whisper"])
        self.assertIn("timestamps", doc["engines"]["sensevoice"]["capabilities"])

    def test_transcribe_tool_keeps_legacy_shape(self):
        legacy = {"text": "hi", "segments": [], "engine": "fake", "model": "m",
                  "audio_seconds": 1.0, "infer_seconds": 0.1, "rtf": 0.1}
        buffer = io.StringIO()
        with mock.patch.object(S, "run_transcribe", return_value=legacy):
            with contextlib.redirect_stdout(buffer):
                response = S.handle({"jsonrpc": "2.0", "id": 3, "method": "tools/call",
                                     "params": {"name": "transcribe",
                                                "arguments": {"audio_path": "x.wav"}}})
        self.assertEqual(buffer.getvalue(), "")
        payload = json.loads(response["result"]["content"][0]["text"])
        self.assertEqual(payload["text"], "hi")
        self.assertFalse(response["result"]["isError"])


if __name__ == "__main__":
    unittest.main()
