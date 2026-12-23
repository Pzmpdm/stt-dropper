"""End-to-end macOS queue fixture, using a fake model (no downloads or GPU).

Pass the built app executable, not the bundle. Each scenario creates an isolated
install, model, audio inputs, history, outputs and call log. The separate
--fixture-only mode smoke-tests the fake dependencies via CLI on any Unix host.
"""
import argparse
import json
import os
from pathlib import Path
import shutil
import signal
import subprocess
import sys
import tempfile
import wave

REPO = Path(__file__).resolve().parents[1]


def check(condition, message):
    if not condition:
        raise AssertionError(message)


def create_fixture(root):
    install = root / "installed"
    (install / ".venv/bin").mkdir(parents=True)
    (install / ".venv/bin/python").symlink_to(sys.executable)
    for name in ("server.py", "transcription.py"):
        shutil.copy2(REPO / "server" / name, install / name)
    model = install / "qwen3-asr-0.6b-8bit"
    model.mkdir()
    (model / "model.safetensors").touch()

    fake = root / "fake"
    pkg = fake / "mlx_audio/stt"
    pkg.mkdir(parents=True)
    (pkg.parent / "__init__.py").touch()
    (pkg / "__init__.py").touch()
    (pkg / "utils.py").write_text(
        """import os
import time
from pathlib import Path
from types import SimpleNamespace

def record(event):
    with open(os.environ["STT_FIXTURE_LOG"], "a", encoding="utf-8") as log:
        log.write(f"{os.getpid()}:{event}\\n")

def load_model(path):
    record("load")
    def generate(file, **kwargs):
        name = Path(file).stem
        record("generate:" + name)
        if name == "fail":
            raise RuntimeError("fixture expected error")
        if name == "slow":
            time.sleep(15)
        return SimpleNamespace(text="fixture:" + name, language="zh")
    return SimpleNamespace(generate=generate)
""",
        encoding="utf-8",
    )
    mlx = fake / "mlx"
    mlx.mkdir()
    (mlx / "__init__.py").touch()
    (mlx / "core.py").write_text("def synchronize(): pass\n", encoding="utf-8")

    probe = root / "ffprobe"
    probe.write_text("#!/bin/sh\nprintf '1.0\\n'\n", encoding="utf-8")
    probe.chmod(0o755)
    for name in ("first", "second", "fail", "slow"):
        with wave.open(str(root / (name + ".wav")), "wb") as audio:
            audio.setparams((1, 2, 16000, 0, "NONE", "not compressed"))
            audio.writeframes(bytes(32000))
    env = dict(os.environ)
    env.update(
        STT_ROOT=str(install),
        STT_MODELS_DIR=str(install),
        STT_QWEN_DIR=str(model),
        STT_HISTORY_ROOT=str(root / "history"),
        STT_FIXTURE_LOG=str(root / "calls.log"),
        PYTHONPATH=str(fake),
        FFPROBE=str(probe),
        HF_HUB_OFFLINE="1",
        TRANSFORMERS_OFFLINE="1",
    )
    return install, env


def calls(root):
    return [tuple(line.split(":", 1)) for line in
            (root / "calls.log").read_text(encoding="utf-8").splitlines()]


def records(root):
    documents = [json.loads(path.read_text(encoding="utf-8"))
                 for path in (root / "history/records").glob("*.json")]
    by_name = {record["filename"]: record for record in documents}
    check(len(by_name) == len(documents), "duplicate terminal records")
    return by_name


def launch_app(binary, root, env, names, extra=()):
    args = [str(binary), "--engine", "qwen", "--auto-quit",
            "--out-dir", str(root / "output")]
    for name in names:
        args += ["--file", str(root / (name + ".wav"))]
    args.extend(extra)
    # Limit timeout cleanup to the fixture app and descendants in its private
    # process group; never signal unrelated apps or workers.
    with (root / "app.log").open("w+") as log:
        process = subprocess.Popen(args, env=env, stdout=log, stderr=log,
                                   start_new_session=True)
        try:
            status = process.wait(timeout=45)
        except subprocess.TimeoutExpired as exc:
            try:
                os.killpg(process.pid, signal.SIGKILL)
            except ProcessLookupError:
                pass
            process.wait()
            log.seek(0)
            raise AssertionError("GUI queue hung: " + log.read()) from exc
        log.seek(0)
        check(status == 0, f"GUI exited {status}: {log.read()}")


def expect_success(root, name, record):
    check(record["status"] == "completed", f"{name}: unexpected record {record}")
    check(record["engine"] == "qwen", f"{name}: wrong engine")
    text = (root / "output" / (name + ".txt")).read_text(encoding="utf-8")
    check(text.strip() == "fixture:" + name, f"{name}: wrong written output")
    result = root / "history/results" / (record["task_id"] + ".json")
    payload = json.loads(result.read_text(encoding="utf-8"))
    check(payload["text"] == "fixture:" + name, f"{name}: wrong saved history result")


def warm_test(binary, root):
    _, env = create_fixture(root)
    launch_app(binary, root, env, ("first", "second"))
    log = calls(root)
    check([event for _, event in log] ==
          ["load", "generate:first", "generate:second"], f"warm ordering: {log}")
    check(len({pid for pid, _ in log}) == 1, f"model not reused: {log}")
    history = records(root)
    check(set(history) == {"first.wav", "second.wav"}, f"wrong history: {history}")
    for name in ("first", "second"):
        expect_success(root, name, history[name + ".wav"])


def error_test(binary, root):
    _, env = create_fixture(root)
    launch_app(binary, root, env, ("fail", "second"))
    log = calls(root)
    check([event for _, event in log] ==
          ["load", "generate:fail", "load", "generate:second"], f"recovery log: {log}")
    check(log[0][0] != log[2][0], f"failed worker not replaced: {log}")
    history = records(root)
    check(set(history) == {"fail.wav", "second.wav"}, f"wrong history: {history}")
    failure = history["fail.wav"]
    check(failure["status"] == "failed", f"wrong failure: {failure}")
    check(not (root / "output/fail.txt").exists(), "failed file got output")
    check(not (root / "history/results" / (failure["task_id"] + ".json")).exists(),
          "failed file got a saved result")
    expect_success(root, "second", history["second.wav"])


def cancel_test(binary, root):
    _, env = create_fixture(root)
    launch_app(binary, root, env, ("slow", "second"), ("--cancel-after", "2.5"))
    log = calls(root)
    check([event for _, event in log] ==
          ["load", "generate:slow", "load", "generate:second"], f"cancel recovery: {log}")
    check(log[0][0] != log[2][0], f"cancelled worker not replaced: {log}")
    history = records(root)
    check(set(history) == {"second.wav"}, f"cancelled item persisted in history: {history}")
    check(not (root / "output/slow.txt").exists(), "cancelled file got output")
    expect_success(root, "second", history["second.wav"])


def fixture_only(root):
    install, env = create_fixture(root)
    result = subprocess.run([sys.executable, str(install / "server.py"),
                             "--cli", str(root / "first.wav"), "--engine", "qwen", "--json"],
                            env=env, text=True, capture_output=True, timeout=15)
    check(result.returncode == 0, f"fake dependencies failed: {result.stderr} {result.stdout}")
    check(json.loads(result.stdout)["text"] == "fixture:first", "incorrect fake transcript")
    check([event for _, event in calls(root)] ==
          ["load", "generate:first"], "incorrect fake model call log")

    requests = "\n".join(json.dumps({
        "task_id": name, "audio_path": str(root / (name + ".wav")), "engine": "qwen",
    }) for name in ("first", "second")) + "\n"
    worker = subprocess.run([sys.executable, str(install / "server.py"), "--queue-worker"],
                            input=requests, env=env, text=True, capture_output=True, timeout=15)
    check(worker.returncode == 0, f"fake worker failed: {worker.stderr} {worker.stdout}")
    events = [json.loads(line) for line in worker.stdout.splitlines()]
    outputs = [(row["task_id"], row["result"]["text"]) for row in events if row["type"] == "result"]
    check(outputs == [("first", "fixture:first"), ("second", "fixture:second")],
          f"incorrect worker transcripts: {outputs}")
    batch = calls(root)[2:]
    check([event for _, event in batch] ==
          ["load", "generate:first", "generate:second"] and len({pid for pid, _ in batch}) == 1,
          f"fake worker did not reuse its model: {batch}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("binary", type=Path, nargs="?")
    parser.add_argument("--fixture-only", action="store_true")
    args = parser.parse_args()
    if args.fixture_only:
        with tempfile.TemporaryDirectory(prefix="stt-gui-fixture-") as root:
            fixture_only(Path(root))
        print("GUI warm queue fixture: portable dependency smoke check passed")
        return
    if sys.platform != "darwin" or not args.binary:
        parser.error("provide the macOS STTDropper executable, or use --fixture-only")
    binary = args.binary.resolve(strict=True)
    for scenario in (warm_test, error_test, cancel_test):
        with tempfile.TemporaryDirectory(prefix="stt-gui-fixture-") as root:
            scenario(binary, Path(root))
        print(f"GUI warm queue: {scenario.__name__} passed")


if __name__ == "__main__":
    main()
