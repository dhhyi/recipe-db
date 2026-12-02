import http.client
import json
import os
from pathlib import Path
import socket
import subprocess
import sys
import tempfile
import time


with tempfile.TemporaryDirectory(prefix="ratings-tco-test-") as directory:
    root = Path(directory)
    (root / "spin.toml").write_text(Path("wasm/spin.toml").read_text())
    component = Path(sys.argv[1]) if len(sys.argv) > 1 else Path("/tmp/ratings-tco.wasm")
    (root / "ratings.wasm").write_bytes(component.read_bytes())
    (root / "runtime.toml").write_text(
        '[sqlite_database.ratings]\ntype = "spin"\npath = '
        + json.dumps(str(root / "test.sqlite"))
        + "\n"
    )
    with socket.socket() as listener:
        listener.bind(("127.0.0.1", 0))
        port = listener.getsockname()[1]
    with (root / "spin.log").open("w+") as log:
        spin = subprocess.Popen(
            [
                "spin", "up", "--listen", f"127.0.0.1:{port}",
                "--runtime-config-file", str(root / "runtime.toml"),
                "--state-dir", str(root / "state"),
            ],
            cwd=root,
            # BuildKit's injected Unix OTLP endpoint is not supported by Spin.
            env={**os.environ, "OTEL_SDK_DISABLED": "true"},
            stdout=log,
            stderr=subprocess.STDOUT,
        )
        try:
            deadline = time.monotonic() + 30
            while True:
                if spin.poll() is not None:
                    raise RuntimeError(f"Spin exited unexpectedly: {spin.returncode}")
                if time.monotonic() >= deadline:
                    raise RuntimeError("Spin did not start")
                try:
                    with socket.create_connection(("127.0.0.1", port), timeout=1):
                        break
                except ConnectionRefusedError:
                    time.sleep(0.1)
            connection = http.client.HTTPConnection("127.0.0.1", port, timeout=15)
            connection.request("GET", "/")
            response = connection.getresponse()
            payload = json.loads(response.read())
            connection.close()
            expected = {
                "events": "AB",
                "sqlFailed": False,
                "fib": 55,
                "sum": 500500,
                "flow": [1, 3, 4, 10, 20, 30, 7, 8],
            }
            if response.status != 200 or payload != expected:
                raise RuntimeError(f"Unexpected VM test response: {response.status} {payload}")
        except (OSError, RuntimeError, ValueError, http.client.HTTPException):
            log.flush()
            log.seek(0)
            print(log.read())
            raise
        finally:
            spin.terminate()
            spin.wait(timeout=10)
