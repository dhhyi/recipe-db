import http.client
import json
import os
from pathlib import Path
import signal
import socket
import subprocess
import sys
import tempfile
import time


stopping = False


def stop(_signal, _frame):
    global stopping
    stopping = True


def main():
    mode = os.environ.get("MODE", "production")
    if mode not in ("production", "testing", "backup"):
        raise RuntimeError("Invalid MODE: expected production, testing or backup")

    location = os.environ.get("DATA_LOCATION") or "data"
    database = Path(location if location.endswith(".sqlite") else location + "/db.sqlite")
    if mode == "backup":
        if not database.is_file():
            raise RuntimeError("Database missing; backup mode cannot initialize")
    else:
        database.parent.mkdir(parents=True, exist_ok=True)

    processes = []
    with tempfile.TemporaryDirectory(prefix="ratings-") as directory:
        config = Path(directory) / "runtime.toml"
        config.write_text(
            '[sqlite_database.ratings]\ntype = "spin"\npath = '
            + json.dumps(str(database.absolute()), ensure_ascii=False)
            + "\n"
        )
        try:
            spin = subprocess.Popen(
                [
                    "spin", "up", "-e", "MODE=" + mode,
                    "--listen", "127.0.0.1:8457",
                    "--runtime-config-file", str(config),
                    "--state-dir", directory,
                ]
            )
            processes.append(spin)
            deadline = time.monotonic() + 30
            while not stopping:
                if spin.poll() is not None:
                    raise RuntimeError(f"Spin exited during startup: {spin.returncode}")
                if time.monotonic() >= deadline:
                    raise RuntimeError("Timed out initializing Ratings storage")
                try:
                    with socket.create_connection(("127.0.0.1", 8457), timeout=1):
                        pass
                except (ConnectionRefusedError, TimeoutError):
                    time.sleep(0.1)
                    continue
                conn = http.client.HTTPConnection("127.0.0.1", 8457, timeout=5)
                conn.request("POST", "/__ratings_startup")
                response = conn.getresponse()
                body = response.read()
                conn.close()
                if response.status != 204:
                    raise RuntimeError(f"Ratings initialization failed: {response.status} {body!r}")
                break

            if stopping:
                return 0
            nginx = subprocess.Popen(["nginx", "-c", "/app/nginx.conf", "-g", "daemon off;"])
            processes.append(nginx)
            while not stopping:
                for process in processes:
                    if process.poll() is not None:
                        raise RuntimeError(f"Service process exited unexpectedly: {process.returncode}")
                time.sleep(0.2)
            return 0
        finally:
            for process in reversed(processes):
                if process.poll() is None:
                    process.terminate()
            for process in reversed(processes):
                process.wait()


signal.signal(signal.SIGTERM, stop)
signal.signal(signal.SIGQUIT, stop)
signal.signal(signal.SIGINT, stop)
try:
    sys.exit(main())
except (OSError, RuntimeError) as error:
    print(f"Ratings startup or runtime failure: {error}", file=sys.stderr, flush=True)
    sys.exit(1)
