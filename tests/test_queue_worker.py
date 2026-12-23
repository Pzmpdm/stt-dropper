"""Exercise the GUI's queue worker stdio with CPU-only fixture dependencies."""
import json
import os
from pathlib import Path
import signal
import queue
import threading
import subprocess
import sys
import tempfile
import unittest
import wave

SERVER = Path(__file__).resolve().parents[1] / "server" / "server.py"


class QueueWorkerTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        root = Path(self.temp.name)
        model = root / "qwen3-asr-0.6b-8bit"
        model.mkdir()
        (model / "model.safetensors").touch()
        pkg = root / "mlx_audio" / "stt"
        pkg.mkdir(parents=True)
        (pkg.parent / "__init__.py").touch()
        (pkg / "__init__.py").touch()
        (pkg / "utils.py").write_text(
            "from types import SimpleNamespace\n"
            "import os, time\n"
            "def generate(*a, **k):\n"
            "    print('fixture inference')\n"
            "    os.write(1, b'fixture native output\\n')\n"
            "    time.sleep(float(os.environ.get('FIXTURE_DELAY', '0')))\n"
            "    return SimpleNamespace(text='fixture')\n"
            "def load_model(path):\n"
            "    assert os.environ['HF_HUB_OFFLINE'] == '1'\n"
            "    print('fixture loader initialized')\n"
            "    return SimpleNamespace(generate=generate)\n")
        mlx = root / "mlx"
        mlx.mkdir()
        (mlx / "__init__.py").touch()
        (mlx / "core.py").write_text("def synchronize(): pass\n")
        probe = root / "ffprobe"
        probe.write_text("#!/bin/sh\nprintf '1.0\\n'\n")
        probe.chmod(0o755)
        self.wav = root / "sample.wav"
        with wave.open(str(self.wav), "wb") as output:
            output.setparams((1, 2, 16000, 0, "NONE", "not compressed"))
            output.writeframes(bytes(32000))
        self.env = {**os.environ, "PYTHONPATH": str(root), "FFPROBE": str(probe),
                    "STT_MODELS_DIR": str(root), "STT_QWEN_DIR": str(model)}

    def request(self, task_id, audio_path=None, engine="qwen"):
        return json.dumps({"task_id": task_id,
                           "audio_path": str(audio_path or self.wav),
                           "engine": engine}) + "\n"

    def start(self, **env):
        proc = subprocess.Popen([sys.executable, str(SERVER), "--queue-worker"],
                                stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                stderr=subprocess.PIPE, text=True,
                                env={**self.env, **env})
        proc.protocol_lines = queue.Queue()

        def read_stdout():
            for line in proc.stdout:
                proc.protocol_lines.put(line)
            proc.protocol_lines.put(None)

        proc.reader = threading.Thread(target=read_stdout, daemon=True)
        proc.reader.start()
        def cleanup():
            if proc.poll() is None:
                proc.kill()
            proc.wait(timeout=5)
            proc.reader.join(timeout=5)
            for pipe in (proc.stdin, proc.stdout, proc.stderr):
                if not pipe.closed:
                    pipe.close()
        self.addCleanup(cleanup)
        return proc

    def finish(self, proc):
        proc.stdin.close()
        proc.wait(timeout=10)
        proc.reader.join(timeout=5)
        return proc.stderr.read()

    def read_event(self, proc):
        try:
            line = proc.protocol_lines.get(timeout=10)
        except queue.Empty:
            self.fail("worker timed out waiting for protocol event")
        self.assertTrue(line, "worker exited before protocol event")
        return json.loads(line)

    def read_through(self, proc, event_type):
        rows = []
        while True:
            row = self.read_event(proc)
            rows.append(row)
            if row["type"] == event_type:
                return rows

    def send(self, proc, request):
        proc.stdin.write(request)
        proc.stdin.flush()

    def assert_clean_result(self, rows, task_id):
        self.assertEqual({r["task_id"] for r in rows}, {task_id})
        self.assertEqual(rows[-1]["result"]["text"], "fixture")
        workdir = next(r["workdir"] for r in rows if r.get("state") == "preprocessing")
        self.assertFalse(Path(workdir).exists())

    def test_catalog_advertises_queue_worker(self):
        result = subprocess.run([sys.executable, str(SERVER), "--engines"],
                                capture_output=True, text=True, env=self.env,
                                check=True, timeout=10)
        self.assertIs(json.loads(result.stdout)["queue_worker"], True)

    def test_two_requests_share_live_worker_and_model(self):
        proc = self.start()
        self.send(proc, self.request("GUI-1"))
        first = self.read_through(proc, "result")
        self.assert_clean_result(first, "GUI-1")
        self.assertIsNone(proc.poll())
        self.send(proc, self.request("GUI-2", engine="auto"))
        self.assert_clean_result(self.read_through(proc, "result"), "GUI-2")
        stderr = self.finish(proc)
        self.assertEqual(proc.returncode, 0)
        self.assertEqual(stderr.count("fixture loader initialized"), 1)
        self.assertEqual(stderr.count("fixture native output"), 2)

    def test_error_is_framed_and_worker_restarts(self):
        proc = self.start()
        self.send(proc, self.request("missing", self.wav.parent / "missing.wav"))
        rows = self.read_through(proc, "error")
        self.assertEqual(rows[-1]["code"], "file_not_found")
        self.assertEqual({r["task_id"] for r in rows}, {"missing"})
        self.finish(proc)
        self.assertEqual(proc.returncode, 1)
        replacement = self.start()
        self.send(replacement, self.request("next"))
        self.assert_clean_result(self.read_through(replacement, "result"), "next")
        self.finish(replacement)
        self.assertEqual(replacement.returncode, 0)

    def test_cancelled_worker_exits_and_cleans_tempdir(self):
        proc = self.start(FIXTURE_DELAY="0.5")
        self.send(proc, self.request("cancel-me"))
        rows = []
        while True:
            event = self.read_event(proc)
            rows.append(event)
            if event.get("state") == "transcribing":
                proc.send_signal(signal.SIGINT)
                break
        rows.extend(self.read_through(proc, "error"))
        self.assertEqual(rows[-1]["code"], "cancelled")
        self.assertFalse(any(r["type"] == "result" for r in rows))
        workdir = next(r["workdir"] for r in rows if r.get("state") == "preprocessing")
        self.assertFalse(Path(workdir).exists())
        self.finish(proc)
        self.assertEqual(proc.returncode, 130)

    def test_idle_sigint_ends_worker_after_completed_request(self):
        proc = self.start()
        self.send(proc, self.request("finished"))
        self.read_through(proc, "result")
        proc.send_signal(signal.SIGINT)
        proc.wait(timeout=10)
        self.assertEqual(proc.returncode, 130)

    def test_invalid_request_is_framed_and_does_not_poison_later_worker(self):
        proc = self.start()
        self.send(proc, self.request("bad", engine="unknown"))
        rows = self.read_through(proc, "error")
        self.assertEqual(rows[-1]["task_id"], "bad")
        self.assertEqual(rows[-1]["code"], "invalid_request")
        self.finish(proc)
        self.assertEqual(proc.returncode, 1)
