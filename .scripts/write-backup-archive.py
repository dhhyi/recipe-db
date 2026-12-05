#!/usr/bin/env python3
import os
import sys


def main():
    archive, existing, limit = sys.argv[1:]
    existing = int(existing)
    limit = int(limit) if limit else None
    headroom = 64 * 1024 * 1024
    written = 0
    try:
        with open(archive, "wb", buffering=0) as output:
            while True:
                chunk = sys.stdin.buffer.read1(65536)
                if not chunk:
                    break
                size = len(chunk)
                if limit is not None and existing + written + size + headroom > limit:
                    raise ValueError("snapshot exceeds configured staging limit")
                filesystem = os.fstatvfs(output.fileno())
                if filesystem.f_bavail * filesystem.f_frsize < size + headroom:
                    raise ValueError("snapshot filesystem lacks archive capacity plus 64 MiB headroom")
                view = memoryview(chunk)
                while view:
                    count = output.write(view)
                    if not count:
                        raise OSError("short archive write")
                    view = view[count:]
                written += size
                filesystem = os.fstatvfs(output.fileno())
                if filesystem.f_bavail * filesystem.f_frsize < headroom:
                    raise ValueError("snapshot filesystem lacks 64 MiB headroom")
    except (OSError, ValueError) as error:
        print(f"production: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
