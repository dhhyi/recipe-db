from concurrent.futures import ThreadPoolExecutor
import http.client
import json
from pathlib import Path
import shutil
import socket
import sqlite3
import subprocess
import sys
import tempfile
import time
import unittest


COMPONENT = Path(sys.argv.pop(1)).resolve()
MANIFEST = Path("wasm/spin.toml").resolve()
SCHEMA = """CREATE TABLE Ratings (
    key varchar(100) NOT NULL,
    userId varchar(500) NOT NULL,
    value int NOT NULL,
    CONSTRAINT pk PRIMARY KEY (key, userId)
)"""


class RatingsRuntimeTest(unittest.TestCase):
    def setUp(self):
        self.directory = tempfile.TemporaryDirectory(prefix="ratings-runtime-test-")
        self.addCleanup(self.directory.cleanup)
        self.root = Path(self.directory.name)
        self.database = self.root / "ratings.sqlite"
        shutil.copy(COMPONENT, self.root / "ratings.wasm")
        shutil.copy(MANIFEST, self.root / "spin.toml")
        (self.root / "runtime.toml").write_text(
            '[sqlite_database.ratings]\ntype = "spin"\npath = '
            + json.dumps(str(self.database))
            + "\n"
        )

    def start(self, mode):
        with socket.socket() as listener:
            listener.bind(("127.0.0.1", 0))
            self.port = listener.getsockname()[1]
        self.log = (self.root / "spin.log").open("w+")
        self.addCleanup(self.log.close)
        self.spin = subprocess.Popen(
            [
                "spin", "up", "-e", "MODE=" + mode,
                "--listen", f"127.0.0.1:{self.port}",
                "--runtime-config-file", str(self.root / "runtime.toml"),
                "--state-dir", str(self.root / "state"),
            ],
            cwd=self.root,
            stdout=self.log,
            stderr=subprocess.STDOUT,
        )
        self.addCleanup(self.stop, self.spin, self.log)
        deadline = time.monotonic() + 30
        while time.monotonic() < deadline:
            if self.spin.poll() is not None:
                self.fail(f"Spin exited during startup: {self.spin.returncode}")
            try:
                with socket.create_connection(("127.0.0.1", self.port), timeout=1):
                    return
            except ConnectionRefusedError:
                time.sleep(0.1)
        self.fail("Spin did not start")

    def stop(self, spin, log):
        if spin.poll() is None:
            spin.terminate()
            spin.wait(timeout=10)
        if not self._outcome.success:
            log.flush()
            log.seek(0)
            print(log.read(), file=sys.stderr)

    def request(self, method, path, body=None, headers=None):
        connection = http.client.HTTPConnection("127.0.0.1", self.port, timeout=15)
        try:
            connection.request(method, path, body, headers or {})
            response = connection.getresponse()
            return response.status, response.read()
        finally:
            connection.close()

    def initialize(self):
        return self.request("POST", "/__ratings_startup")

    def prepare(self, schema=SCHEMA, rows=()):
        with sqlite3.connect(self.database) as database:
            database.execute(schema)
            if rows:
                database.executemany("INSERT INTO Ratings VALUES (?, ?, ?)", rows)

    def test_existing_database_and_testing_reset(self):
        self.prepare(rows=[("recipe", "one", 4), ("recipe", "two", 5)])
        marker = self.root / "storage-version"
        marker.write_text("1\n")
        self.start("testing")
        self.assertEqual(self.initialize()[0], 204)
        self.assertEqual(self.request("GET", "/health")[0], 204)
        self.assertEqual(self.request("GET", "/maintenance/status")[0], 404)
        status, body = self.request("GET", "/ratings/recipe")
        self.assertEqual(status, 200)
        self.assertEqual(json.loads(body), {"id": "recipe", "rating": 4.5, "count": 2})
        status, body = self.request(
            "PUT", "/ratings/recipe", "userId=three&rating=2",
            {"Content-Type": "application/x-www-form-urlencoded"},
        )
        self.assertEqual(status, 200)
        self.assertEqual(json.loads(body), {"id": "recipe", "rating": 3.5, "count": 3})
        self.assertEqual(self.request("HEAD", "/ratings")[0], 204)
        for path in ("/ratings", "/ratings/"):
            self.assertEqual(
                self.request("PUT", "/ratings/reset", "userId=user&rating=1")[0], 200
            )
            self.assertEqual(self.request("DELETE", path)[0], 204)
            with sqlite3.connect(self.database) as database:
                self.assertEqual(database.execute("SELECT COUNT(*) FROM Ratings").fetchone()[0], 0)
        self.assertEqual(marker.read_text(), "1\n")

    def test_invalid_utf8_returns_problem_without_writing(self):
        self.prepare()
        self.start("testing")
        self.assertEqual(self.initialize()[0], 204)
        requests = [
            ("PUT", "/ratings/test", b"userId=%FF&rating=5"),
            ("PUT", "/ratings/test", b"userId=%C0%AF&rating=5"),
            ("PUT", "/ratings/test", b"userId=%ED%A0%80&rating=5"),
            ("PUT", "/ratings/test", b"userId=%F4%90%80%80&rating=5"),
            ("PUT", "/ratings/test", b"userId=\xff&rating=5"),
            ("GET", "/ratings/test?userId=%FF", None),
        ]
        for method, path, body in requests:
            with self.subTest(path=path, body=body):
                connection = http.client.HTTPConnection("127.0.0.1", self.port, timeout=15)
                try:
                    connection.request(method, path, body)
                    response = connection.getresponse()
                    self.assertEqual(response.status, 400)
                    self.assertEqual(response.getheader("content-type"), "application/problem+json")
                    self.assertEqual(json.loads(response.read())["code"], "invalid-input")
                finally:
                    connection.close()
        with sqlite3.connect(self.database) as database:
            self.assertEqual(database.execute("SELECT COUNT(*) FROM Ratings").fetchone()[0], 0)
        self.assertEqual(self.request("PUT", "/ratings/test", "userId=%C3%A9&rating=5")[0], 200)
        status, body = self.request("GET", "/ratings/test?userId=%C3%A9")
        self.assertEqual(status, 200)
        self.assertEqual(json.loads(body), {"rating": 5})
        user = "%E2%9C%93%F0%9F%98%80"
        self.assertEqual(self.request("PUT", "/ratings/test", f"userId={user}&rating=4")[0], 200)
        status, body = self.request("GET", f"/ratings/test?userId={user}")
        self.assertEqual(status, 200)
        self.assertEqual(json.loads(body), {"rating": 4})

    def test_backup_maintenance_and_denied_mutations(self):
        self.prepare(rows=[("preserve", "one", 5), ("purge", "two", 2)])
        self.start("backup")
        self.assertEqual(self.initialize()[0], 204)
        self.assertEqual(self.request("GET", "/health")[0], 204)
        self.assertEqual(self.request("GET", "/maintenance/status")[0], 200)
        status, body = self.request("GET", "/maintenance/recipe-ids")
        self.assertEqual(status, 200)
        self.assertEqual(json.loads(body), {"recipeIds": ["preserve", "purge"]})
        self.assertEqual(self.request("PUT", "/ratings/preserve", "userId=one&rating=1")[0], 503)
        for path in ("/ratings", "/ratings/"):
            self.assertEqual(self.request("DELETE", path)[0], 503)
        with sqlite3.connect(self.database) as database:
            self.assertEqual(database.execute("SELECT value FROM Ratings WHERE key='preserve'").fetchone()[0], 5)
        for body, content_type, expected in (
            ("{}", "text/plain", 415),
            ("{", "application/json", 400),
            ('{"recipeId":"purge","extra":1}', "application/json", 400),
        ):
            self.assertEqual(
                self.request("POST", "/maintenance/recipes/purge", body, {"Content-Type": content_type})[0],
                expected,
            )
        for _ in range(2):
            status, _ = self.request(
                "POST", "/maintenance/recipes/purge", '{"recipeId":"purge"}',
                {"Content-Type": "application/json"},
            )
            self.assertEqual(status, 204)
        with sqlite3.connect(self.database) as database:
            self.assertEqual(database.execute("SELECT key FROM Ratings").fetchall(), [("preserve",)])

    def test_backup_purge_accepts_opaque_id_with_form_like_text(self):
        self.prepare(rows=[("foo=%FF", "user", 5), ("other", "user", 3)])
        self.start("backup")
        self.assertEqual(self.initialize()[0], 204)
        status, _ = self.request(
            "POST", "/maintenance/recipes/purge", '{"recipeId":"foo=%FF"}',
            {"Content-Type": "application/json"},
        )
        self.assertEqual(status, 204)
        with sqlite3.connect(self.database) as database:
            self.assertEqual(database.execute("SELECT * FROM Ratings").fetchall(), [("other", "user", 3)])

    def test_health_fails_and_recovers_with_storage_in_every_mode(self):
        self.prepare(rows=[("preserve", "user", 5)])
        for mode in ("production", "testing", "backup"):
            with self.subTest(mode=mode):
                self.start(mode)
                self.assertEqual(self.initialize()[0], 204)
                self.assertEqual(self.request("GET", "/health")[0], 204)
                with sqlite3.connect(self.database) as database:
                    self.assertEqual(database.execute("SELECT * FROM Ratings").fetchall(), [("preserve", "user", 5)])
                    database.execute("DROP TABLE Ratings")
                status, body = self.request("GET", "/health")
                self.assertEqual(status, 500)
                self.assertEqual(json.loads(body)["code"], "storage-error")
                with sqlite3.connect(self.database) as database:
                    database.execute(SCHEMA)
                    database.execute("INSERT INTO Ratings VALUES ('preserve', 'user', 5)")
                self.assertEqual(self.request("GET", "/health")[0], 204)
                self.spin.terminate()
                self.spin.wait(timeout=10)

    def test_fresh_database_and_concurrent_writes_survive_restart(self):
        self.start("production")
        self.assertEqual(self.initialize()[0], 204)
        self.assertEqual(self.request("GET", "/health")[0], 204)
        self.assertEqual(self.request("HEAD", "/ratings")[0], 405)

        def write(index):
            return self.request(
                "PUT", "/ratings/concurrent", f"userId=user{index}&rating=4",
                {"Content-Type": "application/x-www-form-urlencoded"},
            )[0]

        with ThreadPoolExecutor(max_workers=12) as executor:
            self.assertEqual(list(executor.map(write, range(12))), [200] * 12)
        for path in ("/ratings", "/ratings/"):
            self.assertEqual(self.request("DELETE", path)[0], 405)
        self.assertEqual(self.request("GET", "/maintenance/status")[0], 404)
        self.spin.terminate()
        self.spin.wait(timeout=10)
        self.start("production")
        self.assertEqual(self.initialize()[0], 204)
        status, body = self.request("GET", "/ratings/concurrent")
        self.assertEqual(status, 200)
        self.assertEqual(json.loads(body), {"id": "concurrent", "rating": 4, "count": 12})
        with sqlite3.connect(self.database) as database:
            self.assertEqual(database.execute("PRAGMA integrity_check").fetchone()[0], "ok")

    def test_missing_table_in_backup_does_not_initialize(self):
        with sqlite3.connect(self.database) as database:
            database.execute("CREATE TABLE unrelated (value TEXT)")
            database.execute("INSERT INTO unrelated VALUES ('preserve')")
        self.start("backup")
        self.assertEqual(self.initialize()[0], 500)
        with sqlite3.connect(self.database) as database:
            self.assertEqual(database.execute("SELECT value FROM unrelated").fetchall(), [("preserve",)])
            self.assertEqual(
                database.execute("SELECT name FROM sqlite_master WHERE name='Ratings'").fetchall(), []
            )

    def test_incompatible_schema_fails_without_modifying_rows(self):
        with sqlite3.connect(self.database) as database:
            database.execute("CREATE TABLE Ratings (key TEXT, value INTEGER)")
            database.execute("INSERT INTO Ratings VALUES ('preserve', 5)")
        self.start("production")
        self.assertEqual(self.initialize()[0], 500)
        with sqlite3.connect(self.database) as database:
            self.assertEqual(database.execute("SELECT * FROM Ratings").fetchall(), [("preserve", 5)])

    def test_missing_value_column_fails_without_modifying_rows(self):
        with sqlite3.connect(self.database) as database:
            database.execute("CREATE TABLE Ratings (key TEXT, userId TEXT, PRIMARY KEY (key, userId))")
            database.execute("INSERT INTO Ratings VALUES ('preserve', 'user')")
        self.start("production")
        self.assertEqual(self.initialize()[0], 500)
        with sqlite3.connect(self.database) as database:
            self.assertEqual(database.execute("SELECT * FROM Ratings").fetchall(), [("preserve", "user")])

    def test_missing_composite_key_fails_without_modifying_rows(self):
        with sqlite3.connect(self.database) as database:
            database.execute("CREATE TABLE Ratings (key TEXT, userId TEXT, value INTEGER)")
            database.execute("INSERT INTO Ratings VALUES ('preserve', 'user', 5)")
        self.start("backup")
        self.assertEqual(self.initialize()[0], 500)
        with sqlite3.connect(self.database) as database:
            self.assertEqual(database.execute("SELECT * FROM Ratings").fetchall(), [("preserve", "user", 5)])

    def test_incompatible_extra_constraints_fail_without_modifying_rows(self):
        with sqlite3.connect(self.database) as database:
            database.execute(
                "CREATE TABLE Ratings (key TEXT, userId TEXT, value INTEGER, extra TEXT NOT NULL, "
                "PRIMARY KEY (key, userId))"
            )
            database.execute("INSERT INTO Ratings VALUES ('preserve', 'user', 5, 'extra')")
        self.start("production")
        self.assertEqual(self.initialize()[0], 500)
        with sqlite3.connect(self.database) as database:
            self.assertEqual(
                database.execute("SELECT * FROM Ratings").fetchall(), [("preserve", "user", 5, "extra")]
            )

    def test_extra_column_with_default_remains_usable(self):
        with sqlite3.connect(self.database) as database:
            database.execute(
                "CREATE TABLE Ratings (key TEXT, userId TEXT, value INTEGER, "
                "extra TEXT NOT NULL DEFAULT 'default', PRIMARY KEY (key, userId))"
            )
        self.start("production")
        self.assertEqual(self.initialize()[0], 204)
        self.assertEqual(self.request("PUT", "/ratings/test", "userId=user&rating=5")[0], 200)
        with sqlite3.connect(self.database) as database:
            self.assertEqual(database.execute("SELECT extra FROM Ratings").fetchall(), [("default",)])

    def test_extra_primary_key_column_fails_without_modifying_rows(self):
        with sqlite3.connect(self.database) as database:
            database.execute(
                "CREATE TABLE Ratings (key TEXT, userId TEXT, value INTEGER, extra TEXT, "
                "PRIMARY KEY (key, userId, extra))"
            )
            database.execute("INSERT INTO Ratings VALUES ('preserve', 'user', 5, 'extra')")
        self.start("production")
        self.assertEqual(self.initialize()[0], 500)
        with sqlite3.connect(self.database) as database:
            self.assertEqual(
                database.execute("SELECT * FROM Ratings").fetchall(), [("preserve", "user", 5, "extra")]
            )

    def test_non_binary_primary_key_fails_without_modifying_rows(self):
        with sqlite3.connect(self.database) as database:
            database.execute(
                "CREATE TABLE Ratings (key TEXT COLLATE NOCASE, userId TEXT, value INTEGER, "
                "PRIMARY KEY (key, userId))"
            )
            database.execute("INSERT INTO Ratings VALUES ('Preserve', 'user', 5)")
        self.start("production")
        self.assertEqual(self.initialize()[0], 500)
        with sqlite3.connect(self.database) as database:
            self.assertEqual(database.execute("SELECT * FROM Ratings").fetchall(), [("Preserve", "user", 5)])

    def test_corrupt_database_fails_without_modifying_file(self):
        self.database.write_bytes(b"not a sqlite database")
        self.start("production")
        self.assertEqual(self.initialize()[0], 500)
        self.assertEqual(self.database.read_bytes(), b"not a sqlite database")

    def test_storage_errors_do_not_become_successful_empty_results(self):
        self.prepare()
        self.start("production")
        self.assertEqual(self.initialize()[0], 204)
        with sqlite3.connect(self.database) as database:
            database.execute("DROP TABLE Ratings")
        status, body = self.request("GET", "/ratings")
        self.assertEqual(status, 500)
        self.assertEqual(json.loads(body)["code"], "storage-error")


if __name__ == "__main__":
    unittest.main(verbosity=2)
