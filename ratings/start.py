import os
from pathlib import Path
import pwd
import signal
import subprocess
import sys
import tempfile


def main():
    mode = os.environ.get("MODE", "production")
    if mode not in ("production", "testing", "backup"):
        print("Invalid MODE: expected production, testing or backup", file=sys.stderr)
        return 1
    data = Path(os.environ.get("DATA_LOCATION", "/data")).resolve()
    if mode == "backup":
        if not data.is_dir():
            print("Ratings data directory missing in backup mode", file=sys.stderr)
            return 1
    else:
        data.mkdir(parents=True, exist_ok=True)
    uid, gid = os.getuid(), os.getgid()
    if uid == 0:
        account = pwd.getpwnam("www-data")
        uid, gid = account.pw_uid, account.pw_gid
        os.chown(data, uid, gid)
        for record in data.glob("*.rating"):
            if record.is_file() and not record.is_symlink():
                os.chown(record, uid, gid, follow_symlinks=False)
    root = Path(__file__).resolve().parent
    listen = os.environ.get("LISTEN", "0.0.0.0:8456")
    h2_listen = os.environ.get("H2_LISTEN", "0.0.0.0:8457")
    if ":" not in listen:
        listen = f"0.0.0.0:{listen}"
    if ":" not in h2_listen:
        h2_listen = f"0.0.0.0:{h2_listen}"
    with tempfile.TemporaryDirectory(prefix="ratings-apache-") as directory:
        os.chmod(directory, 0o755)
        cache = Path(directory) / "cache"
        cache.mkdir()
        if os.getuid() == 0:
            os.chown(cache, uid, gid)
        environment = dict(
            os.environ, MODE=mode, DATA_LOCATION=str(data), RATINGS_ROOT=str(root),
            RATINGS_RUN=directory, LISTEN=listen, H2_LISTEN=h2_listen,
            APACHE_USER=f"#{uid}", APACHE_GROUP=f"#{gid}",
        )
        stopping = False
        server = None

        def stop(signum, frame):
            nonlocal stopping
            stopping = True
            if server is not None:
                os.killpg(server.pid, signal.SIGTERM)

        for signum in (signal.SIGTERM, signal.SIGINT, signal.SIGQUIT):
            signal.signal(signum, stop)
        server = subprocess.Popen(
            ["/usr/sbin/apache2", "-f", str(root / "apache.conf"), "-DFOREGROUND"],
            env=environment, start_new_session=True,
        )
        if stopping:
            os.killpg(server.pid, signal.SIGTERM)
        status = server.wait()
        return 0 if stopping else status


if __name__ == "__main__":
    sys.exit(main())
