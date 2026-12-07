#!/usr/bin/python3
import fcntl
import json
import os
from pathlib import Path
import re
import signal
import subprocess
import sys
import tempfile


ROOT = Path(__file__).resolve().parent
DATA = Path(os.environ["DATA_LOCATION"])


class RequestTerminated(Exception):
    pass


def interrupted(signum, frame):
    # subprocess.run kills/reaps Io before the writer lock is released.
    raise RequestTerminated("CGI request terminated")


signal.signal(signal.SIGTERM, interrupted)


def invoke(staging=None, lock=None):
    environment = {
        "MODE": os.environ["MODE"],
        "REQUEST_METHOD": os.environ["REQUEST_METHOD"],
        "PATH_INFO": os.environ["REQUEST_URI"].split("?", 1)[0],
        "QUERY_STRING": os.environ.get("QUERY_STRING", ""),
    }
    if os.environ.get("CONTENT_TYPE"):
        environment["HTTP_CONTENT_TYPE"] = os.environ["CONTENT_TYPE"]
    command = [
        "/usr/local/bin/wasmtime", "run", "-C", "cache=n", "--allow-precompiled",
        "--dir", f"{ROOT}::/app", "--dir", f"{DATA}::/data",
    ]
    if staging is not None:
        command.extend(["--dir", f"{staging}::/transaction"])
    for key, value in environment.items():
        command.extend(["--env", f"{key}={value}"])
    command.extend(["/opt/io.cwasm", "/app/main.io"])
    length = os.environ.get("CONTENT_LENGTH") or None
    if length:
        length = int(length)
        if length < 0:
            raise ValueError("Invalid content length")
    result = subprocess.run(
        command, input=sys.stdin.buffer.read(length if length is not None else -1), stdout=subprocess.PIPE,
        timeout=30, check=True, pass_fds=() if lock is None else (lock,),
    )
    if re.match(rb"Status: [1-5][0-9]{2} [^\r\n]+\r\n", result.stdout) is None:
        raise ValueError("Invalid Io CGI response")
    if staging is not None and result.stdout.startswith(b"Status: 2"):
        files = list(staging.iterdir())
        if len(files) > 1:
            raise ValueError("Multiple staged rating files")
        for staged in files:
            if re.fullmatch(r"(?:[0-9a-f]{2})*\.rating", staged.name) is None:
                raise ValueError("Invalid staged rating filename")
            # Io moveTo unlinks first; host rename preserves complete unlocked reads.
            os.replace(staged, DATA / staged.name)
    return result.stdout


def handle():
    if os.environ["REQUEST_METHOD"] in ("GET", "HEAD", "OPTIONS"):
        return invoke()
    # Lock the persistent directory inode, never a replaceable rating file.
    lock = os.open(DATA, os.O_RDONLY | os.O_DIRECTORY)
    try:
        fcntl.flock(lock, fcntl.LOCK_EX)
        with tempfile.TemporaryDirectory(prefix=".transaction-", dir=DATA) as directory:
            # Keep the lock in Io too, even if the launcher is forcibly killed.
            return invoke(Path(directory), lock)
    finally:
        os.close(lock)


try:
    response = handle()
except (OSError, ValueError, subprocess.SubprocessError, RequestTerminated) as error:
    print(f"Ratings CGI execution failed: {type(error).__name__}", file=sys.stderr)
    body = json.dumps({
        "type": "about:blank", "title": "Internal Server Error", "status": 500,
        "detail": "Cannot access rating storage", "code": "storage-error",
    }).encode()
    response = b"Status: 500 Internal Server Error\r\nContent-Type: application/problem+json\r\n\r\n" + body
sys.stdout.buffer.write(response)
