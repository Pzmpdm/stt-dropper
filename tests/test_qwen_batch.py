"""Exercise the actual batch entry point with a local fake MLX model."""
import contextlib
import io
import json
import os
import subprocess
import wave
from pathlib import Path
import sys
import tempfile
import unittest
from unittest import mock
from types import SimpleNamespace

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "server"))
import server as S
import transcription as T


class BatchTests(unittest.TestCase):
    def run_batch(self, *args):
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            code = S.qwen_batch(list(map(str, args)))
        return code, [json.loads(line) for line in out.getvalue().splitlines()]

    def test_failed_item_does_not_stop_repeated_files_or_reload(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            model = root / "fixture-1.7b"
            model.mkdir()
            (model / "model.safetensors").touch()
            audio = root / "speech.wav"
            audio.touch()
            now = [0.0]
            loaded = []
            def generate(*_args, **_kwargs):
                now[0] += 5
                return SimpleNamespace(text="你好", segments=None, language="zh")
            def load(directory):
                loaded.append(directory)
                now[0] += 3
                return SimpleNamespace(generate=generate)
            def prepare(path, *_):
                now[0] += 2
                return path
            real = T.QwenEngine
            with mock.patch.object(T, "QwenEngine", side_effect=lambda path: real(path, loader=load)), \
                 mock.patch.object(T, "probe_duration", return_value=20.0), \
                 mock.patch.object(T, "prepare_audio", side_effect=prepare), \
                 mock.patch("time.perf_counter", side_effect=lambda: now[0]):
                code, rows = self.run_batch("--model-dir", model, "--repeat", 2,
                                            root / "missing.wav", audio)
            self.assertEqual(code, 1)
            self.assertEqual([r["type"] for r in rows], ["error", "result"] * 2)
            self.assertEqual(rows[0]["code"], "file_not_found")
            self.assertEqual(loaded, [str(model)])
            for row, expected_load in zip(rows[1::2], [3, 0]):
                self.assertEqual(row["result"]["text"], "你好")
                self.assertEqual(row["result"]["engine"], "qwen")
                self.assertIn("fixture-1.7b", row["result"]["model"])
                self.assertEqual(row["model_dir"], str(model))
                self.assertEqual(row["timings"]["load_seconds"], expected_load)
                self.assertEqual(row["timings"]["transcribe_seconds"], 5)
                self.assertEqual(row["timings"]["task_seconds"], 7 + expected_load)
                self.assertEqual(row["timings"]["transcribe_rtf"], 0.25)

    def test_interrupt_stops_batch(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            (root / "model.safetensors").touch()
            with mock.patch.object(T.TranscriptionRunner, "run", side_effect=T.Cancelled):
                code, rows = self.run_batch("--model-dir", root, "--repeat", 2, "test.wav")
            self.assertEqual(code, 130)
            self.assertEqual([r["code"] for r in rows], ["cancelled"])

    def test_subprocess_emits_clean_jsonl_and_loads_once(self):
        # Substitute only external dependencies; exercise parser, adapter and runner.
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            model = root / "fixture"
            model.mkdir()
            (model / "model.safetensors").touch()
            pkg = root / "mlx_audio" / "stt"
            pkg.mkdir(parents=True)
            (pkg.parent / "__init__.py").touch()
            (pkg / "__init__.py").touch()
            (pkg / "utils.py").write_text(
                "from types import SimpleNamespace\n"
                "import os\n"
                "def load_model(path):\n"
                "    assert os.environ['HF_HUB_OFFLINE'] == '1'\n"
                "    print('fake loader initialized')\n"
                "    return SimpleNamespace(generate=lambda *a, **k: SimpleNamespace(text='fixture'))\n")
            mlx = root / "mlx"
            mlx.mkdir()
            (mlx / "__init__.py").touch()
            (mlx / "core.py").write_text("def synchronize(): pass\n")
            probe = root / "ffprobe"
            probe.write_text("#!/bin/sh\nprintf '1.0\\n'\n")
            probe.chmod(0o755)
            wav = root / "sample.wav"
            with wave.open(str(wav), "wb") as output:
                output.setparams((1, 2, 16000, 0, "NONE", "not compressed"))
                output.writeframes(bytes(32000))
            proc = subprocess.run(
                [sys.executable, S.__file__, "--qwen-batch", "--model-dir", str(model),
                 "--repeat", "2", str(wav)], capture_output=True, text=True, timeout=15,
                env={**os.environ, "PYTHONPATH": str(root), "FFPROBE": str(probe)})
            self.assertEqual(proc.returncode, 0, proc.stderr)
            self.assertEqual(proc.stderr.count("fake loader initialized"), 1)
            rows = [json.loads(line) for line in proc.stdout.splitlines()]
            self.assertEqual([r["iteration"] for r in rows], [1, 2])
            self.assertEqual([r["result"]["text"] for r in rows], ["fixture", "fixture"])
