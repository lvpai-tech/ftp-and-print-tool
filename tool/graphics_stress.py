"""Windows-only isolated Flutter hot-restart stress test. No printer or network setup."""
import argparse
import json
import os
from pathlib import Path
import shutil
import subprocess
import threading
import time
from datetime import datetime


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--rounds", type=int, default=5)
    parser.add_argument("--warmup", type=int, default=10)
    parser.add_argument("--hardware", action="store_true")
    args = parser.parse_args()
    if os.name != "nt" or args.rounds < 1 or args.warmup < 0:
        parser.error("Requires Windows, positive rounds and nonnegative warmup")
    root = Path(__file__).resolve().parents[1]
    flutter = shutil.which("flutter.bat") or Path.home() / "develop/flutter/bin/flutter.bat"
    session = root.parent / ".local/pc-debug" / datetime.now().strftime("stress-%Y%m%d-%H%M%S-%f")
    session.mkdir(parents=True)
    print(session, flush=True)
    command = [flutter, "run", "--machine", "--debug", "--no-pub", "-d", "windows",
               "-t", "tool/graphics_stress.dart"]
    if args.hardware:
        command.append("--dart-entrypoint-args=--graphics-hardware")
    env = dict(os.environ, LVPAI_DEBUG_DIR=str(session), LVPAI_AX_STRESS="1")
    # The runner has a single-instance mutex. Never activate an existing session.
    if "lvpai_ftp_client.exe" in subprocess.check_output(
        ["tasklist", "/FI", "IMAGENAME eq lvpai_ftp_client.exe", "/FO", "CSV"]
    ).decode(errors="replace").lower():
        raise RuntimeError("Exit the running workstation first")
    watch = subprocess.Popen(["pwsh", "-NoProfile", "-File", root / "tool/watch-windows.ps1",
                              str(session), str(os.getpid())], cwd=root)
    proc = None
    started = threading.Event()
    replies = {}
    frames = session / "frames.log"

    def read():
        for line in proc.stdout:
            if "Failed to update ui::AXTree" in line:
                (session / "ax-error.log").touch()
            if "error C" in line or "Error:" in line:
                print(line.strip()[:300], flush=True)
            try:
                message, = json.loads(line)
                if message.get("event") == "app.started":
                    replies["app"] = message["params"]["appId"]
                    started.set()
                if "id" in message:
                    replies[message["id"]] = message
            except (ValueError, TypeError, AttributeError):
                continue

    def wait(condition, timeout):
        deadline = time.monotonic() + timeout
        while not condition():
            if (session / "ax-error.log").exists():
                raise RuntimeError("Windows AXTree update failed")
            if (session / "crash.dmp").exists() or proc.poll() is not None:
                raise RuntimeError("Process exited unexpectedly. Check process.log and crash.dmp")
            if time.monotonic() >= deadline:
                raise TimeoutError("No response from Flutter")
            time.sleep(0.1)

    def frame_count():
        return frames.read_text().count("semantics=true") if frames.exists() else 0

    try:
        proc = subprocess.Popen(command, cwd=root, env=env, stdin=subprocess.PIPE,
                                stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                                text=True, encoding="utf8", errors="replace")
        threading.Thread(target=read, daemon=True).start()
        wait(lambda: started.is_set() and frame_count() >= 1, 420)
        adapter = (session / "adapter.log").read_text().strip()
        print(adapter, flush=True)
        expected = "8086:b082 WARP=0" if args.hardware else "1414:008c WARP=1"
        if not adapter.endswith(expected):
            raise RuntimeError(f"Expected {expected}, got {adapter}")
        deadline = time.monotonic() + args.warmup
        wait(lambda: time.monotonic() >= deadline, args.warmup + 5)
        for n in range(1, args.rounds + 1):
            request = [{"id": n, "method": "app.restart",
                        "params": {"appId": replies["app"], "fullRestart": True}}]
            proc.stdin.write(json.dumps(request) + "\n")
            proc.stdin.flush()
            wait(lambda: n in replies, 90)
            if replies[n].get("result", {}).get("code") != 0:
                raise RuntimeError(f"Restart {n} failed")
            wait(lambda: frame_count() >= n + 1, 30)
            if "reset=true" not in frames.read_text().splitlines()[-1]:
                raise RuntimeError("Native semantics were not reset on restart")
            # The observed driver crash occurred almost nine seconds after startup.
            deadline = time.monotonic() + 12
            wait(lambda: time.monotonic() >= deadline, 15)
            print(f"Restart {n} survived", flush=True)
    finally:
        (session / "stop").touch()
        if proc is not None:
            try:
                proc.wait(timeout=15)
            except subprocess.TimeoutExpired:
                proc.terminate()
                proc.wait(timeout=10)
        (session / "flutter.log").write_text(f"flutter={proc and proc.returncode}\n")
        watch.wait(timeout=10)
    result = (session / "process.log").read_text()
    if "app=0 " not in result or (session / "crash.dmp").exists():
        raise RuntimeError(result)
    print(result)


if __name__ == "__main__":
    main()
