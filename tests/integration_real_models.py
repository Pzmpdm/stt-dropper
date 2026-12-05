"""Integration test with real models. Skipped unless explicitly enabled.

    STT_RUN_INTEGRATION=1 STT_TEST_AUDIO=/path/to/clip.wav \
      python3 -m unittest tests.integration_real_models -v
"""
from __future__ import annotations

import os
import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "server"))

import transcription as T  # noqa: E402


@unittest.skipUnless(os.environ.get("STT_RUN_INTEGRATION") == "1",
                     "set STT_RUN_INTEGRATION=1 to run with real models")
class RealModelIntegrationTests(unittest.TestCase):
    def test_all_available_engines(self):
        audio = os.environ.get("STT_TEST_AUDIO")
        self.assertTrue(audio, "STT_TEST_AUDIO must point at a real audio file")
        self.assertTrue(Path(audio).is_file(), audio)
        engines = T.build_engines()
        runner = T.TranscriptionRunner(engines)
        ran = []
        for name, engine in engines.items():
            if not engine.available():
                continue
            task = T.TranscriptionTask(T.TranscriptionRequest(audio, name))
            result = runner.run(task.request, task=task)
            self.assertEqual(task.state, "completed")
            self.assertTrue(result.text.strip(), f"{name} returned empty text")
            self.assertEqual(result.engine, name)
            self.assertIsNotNone(result.audio_seconds)
            self.assertGreater(result.audio_seconds, 0)
            if name == "sensevoice":
                self.assertIsNone(result.segments, "SenseVoice must not invent segments")
                with self.assertRaises(T.ExportError):
                    T.to_srt(result)
            else:
                self.assertTrue(result.segments, f"{name} should return real segments")
                self.assertTrue(T.to_srt(result).startswith("1\n"))
            print(f"\n[{name}] {result.language} {result.audio_seconds}s "
                  f"{result.infer_seconds}s | {result.text[:60]}")
            ran.append(name)
        self.assertTrue(ran, "no engine available")
        print(f"\nran: {', '.join(ran)}")


if __name__ == "__main__":
    unittest.main()
