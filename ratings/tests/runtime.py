from concurrent.futures import ThreadPoolExecutor
import fcntl
import http.client
import json
import math
import os
from pathlib import Path
import shutil
import signal
import socket
import subprocess
import tempfile
import time
import unittest


ROOT = Path(__file__).resolve().parents[1]


class RatingsRuntimeTest(unittest.TestCase):
    def setUp(self):
        self.directory = tempfile.TemporaryDirectory(prefix="ratings-runtime-")
        self.addCleanup(self.directory.cleanup)
        Path(self.directory.name).chmod(0o755)
        self.data = Path(self.directory.name) / "data"
        self.data.mkdir()

    def seed(self, recipe, votes):
        average = math.floor(sum(votes.values()) / len(votes) * 2 + 0.5) / 2
        content = f"{len(votes)}\n{average:g}\n"
        content += "".join(f"{rating}\t{user.encode().hex()}\n" for user, rating in votes.items())
        record = self.data / f"{recipe.encode().hex()}.rating"
        record.write_text(content)
        record.chmod(0o600)

    def start(self, mode="testing", port_only=False):
        with socket.socket() as listener, socket.socket() as h2_listener:
            listener.bind(("127.0.0.1", 0))
            self.port = listener.getsockname()[1]
            h2_listener.bind(("127.0.0.1", 0))
            self.h2_port = h2_listener.getsockname()[1]
        environment = dict(
            os.environ, DATA_LOCATION=str(self.data),
            LISTEN=str(self.port) if port_only else f"127.0.0.1:{self.port}",
            H2_LISTEN=str(self.h2_port) if port_only else f"127.0.0.1:{self.h2_port}",
            TMPDIR=self.directory.name,
        )
        if mode is None:
            environment.pop("MODE", None)
        else:
            environment["MODE"] = mode
        self.log = (Path(self.directory.name) / f"apache-{time.time_ns()}.log").open("w+")
        self.addCleanup(self.log.close)
        self.server = subprocess.Popen(
            ["/usr/bin/python3", str(ROOT / "start.py")], cwd=ROOT, env=environment,
            stdout=self.log, stderr=subprocess.STDOUT,
        )
        self.addCleanup(self.stop, self.server)
        deadline = time.monotonic() + 30
        while time.monotonic() < deadline:
            if self.server.poll() is not None:
                self.log.seek(0)
                self.fail(f"Apache exited {self.server.returncode}:\n{self.log.read()}")
            try:
                with socket.create_connection(("127.0.0.1", self.port), timeout=1):
                    return
            except ConnectionRefusedError:
                time.sleep(0.1)
        self.fail("Apache did not start")

    def stop(self, process):
        if process.poll() is None:
            process.terminate()
            self.assertEqual(process.wait(timeout=10), 0)

    def request(self, method, path, body=None, headers=None):
        private = path.startswith(("/health", "/maintenance")) or (
            method == "DELETE" and path in ("/ratings", "/ratings/")
        )
        if not private:
            command = [
                "curl", "--silent", "--show-error", "--http2-prior-knowledge",
                "--max-time", "15", "--request", method,
                "--write-out", "\n%{http_code}\n%{content_type}",
            ]
            for name, value in (headers or {}).items():
                command.extend(["--header", f"{name}: {value}"])
            if body is not None:
                command.extend(["--data-binary", "@-"])
                if isinstance(body, str):
                    body = body.encode()
            command.append(f"http://127.0.0.1:{self.h2_port}{path}")
            result = subprocess.run(command, input=body, stdout=subprocess.PIPE, check=True)
            payload, status, content_type = result.stdout.rsplit(b"\n", 2)
            return int(status), payload, content_type.decode() or None
        connection = http.client.HTTPConnection("127.0.0.1", self.port, timeout=15)
        try:
            connection.request(method, path, body, headers or {})
            response = connection.getresponse()
            self.assertEqual(response.getheader("Connection"), "close")
            if response.status >= 500:
                self.log.seek(0)
                print(self.log.read(), flush=True)
            return response.status, response.read(), response.getheader("content-type")
        finally:
            connection.close()

    def put(self, user="one", rating=4, recipe="recipe"):
        return self.request("PUT", f"/ratings/{recipe}", f"userId={user}&rating={rating}")

    def test_application_protocol_and_connection_reuse(self):
        self.start()
        for port in (self.port, self.h2_port):
            connection = http.client.HTTPConnection("127.0.0.1", port, timeout=15)
            connection.request("GET", "/ratings")
            response = connection.getresponse()
            self.assertEqual(response.status, 403)
            response.read()
            connection.close()

        url = f"http://127.0.0.1:{self.h2_port}/ratings"
        result = subprocess.run(
            ["curl", "--silent", "--show-error", "--fail", "--http2-prior-knowledge",
             "--max-time", "15", "--write-out", "%{http_version}:%{num_connects}\n",
             "--output", "/dev/null", url, "--output", "/dev/null", url],
            stdout=subprocess.PIPE, check=True, text=True,
        )
        self.assertEqual(result.stdout.splitlines(), ["2:1", "2:0"])
        result = subprocess.run(
            ["curl", "--silent", "--http2-prior-knowledge", "--max-time", "5",
             f"http://127.0.0.1:{self.port}/ratings"],
            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
        )
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(self.put()[0], 200)
        before = {p.name: p.read_bytes() for p in self.data.iterdir()}
        for reset_url in (url, url + "/"):
            result = subprocess.run(
                ["curl", "--silent", "--http2-prior-knowledge", "--request", "DELETE",
                 "--write-out", "%{http_code}", "--output", "/dev/null", reset_url],
                stdout=subprocess.PIPE, check=True, text=True,
            )
            self.assertEqual(result.stdout, "403")
            self.assertEqual({p.name: p.read_bytes() for p in self.data.iterdir()}, before)

    def test_port_only_listeners(self):
        self.start(port_only=True)
        self.assertEqual(self.request("GET", "/health")[0], 204)
        self.assertEqual(self.put()[0], 200)

    def test_testing_head_does_not_read_or_change_ratings(self):
        record = self.data / "726563697065.rating"
        record.write_text("invalid\n")
        self.start()
        self.assertEqual(self.request("HEAD", "/ratings")[0], 204)
        self.assertEqual(record.read_text(), "invalid\n")
        self.assertEqual(self.request("GET", "/health")[0], 500)

    def test_h2_form_body_without_content_length(self):
        self.start()
        result = subprocess.run(
            ["curl", "--silent", "--show-error", "--http2-prior-knowledge",
             "--max-time", "15", "--request", "PUT", "--header", "Content-Length:",
             "--data-binary", "rating=5&userId=stream",
             f"http://127.0.0.1:{self.h2_port}/ratings/stream"],
            stdout=subprocess.PIPE, check=True,
        )
        self.assertEqual(json.loads(result.stdout)["rating"], 5)
        self.assertEqual(json.loads(self.request("GET", "/ratings/stream?userId=stream")[1]),
                         {"rating": 5})

    def start_guest(self, source):
        app = Path(self.directory.name) / "app"
        app.mkdir()
        shutil.copyfile(ROOT / "request.cgi", app / "request.cgi")
        (app / "main.io").write_text(source)
        guest = subprocess.Popen(
            ["/usr/bin/python3", str(app / "request.cgi")],
            env=dict(os.environ, DATA_LOCATION=str(self.data), MODE="testing",
                     REQUEST_METHOD="PUT", REQUEST_URI="/ratings/recipe", CONTENT_LENGTH="0"),
            stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
        )
        self.addCleanup(self.stop, guest)
        return guest

    def test_writes_plaintext_and_replaces_existing_user(self):
        self.start()
        self.assertEqual(self.put()[0], 200)
        self.assertEqual(self.put("two", 5)[0], 200)
        self.assertEqual(self.put("one", 2)[0], 200)
        self.assertEqual(self.put("three", 1)[0], 200)
        self.assertEqual(self.put("two", 4)[0], 200)
        record = (self.data / "726563697065.rating").read_text().splitlines()
        self.assertEqual(record[:2], ["3", "2.5"])
        self.assertCountEqual(record[2:], ["2\t6f6e65", "4\t74776f", "1\t7468726565"])
        self.assertEqual(self.request("GET", "/health")[0], 204)

    def test_invalid_rating_reports_allowed_values(self):
        self.start()
        status, body, content_type = self.put(rating=6)
        self.assertEqual(status, 400)
        self.assertEqual(content_type, "application/problem+json")
        problem = json.loads(body)
        self.assertEqual(problem["detail"], "Rating must be one of 1, 2, 3, 4, or 5")
        self.assertEqual(problem["code"], "invalid-field")
        self.assertNotIn("field", problem)
        self.assertEqual(problem["errors"], [{"detail": problem["detail"], "formParameter": "rating"}])

    def test_missing_form_parameters(self):
        self.start()
        for body, name in [("", "rating"), ("rating=5", "userId")]:
            status, data, content_type = self.request("PUT", "/ratings/recipe", body)
            self.assertEqual((status, content_type), (400, "application/problem+json"))
            problem = json.loads(data)
            self.assertEqual(problem["code"], "missing-field")
            self.assertNotIn("field", problem)
            self.assertEqual(problem["errors"], [{"detail": problem["detail"], "formParameter": name}])

    def test_delete_own_vote_recomputes_aggregate_and_is_idempotent(self):
        self.seed("recipe", {"one": 5, "two": 1})
        self.start("production")
        original = {path.name: path.read_bytes() for path in self.data.iterdir()}
        status, body, content_type = self.request("DELETE", "/ratings/recipe")
        self.assertEqual(status, 400)
        self.assertEqual(content_type, "application/problem+json")
        self.assertEqual(json.loads(body)["code"], "missing-field")
        problem = json.loads(body)
        self.assertNotIn("field", problem)
        self.assertEqual(problem["errors"], [{"detail": problem["detail"], "queryParameter": "userId"}])
        self.assertEqual({path.name: path.read_bytes() for path in self.data.iterdir()}, original)

        status, body, _ = self.request("DELETE", "/ratings/recipe?userId=one")
        self.assertEqual(status, 200)
        self.assertEqual(json.loads(body), {"id": "recipe", "rating": 1, "count": 1})
        self.assertEqual(json.loads(self.request("GET", "/ratings/recipe?userId=one")[1]),
                         {"rating": None})
        self.assertEqual(json.loads(self.request("GET", "/ratings/recipe?userId=two")[1]),
                         {"rating": 1})
        self.assertEqual(json.loads(self.request("GET", "/ratings/recipe")[1]),
                         {"id": "recipe", "rating": 1, "count": 1})

        status, body, _ = self.request("DELETE", "/ratings/recipe?userId=one")
        self.assertEqual(status, 200)
        self.assertEqual(json.loads(body), {"id": "recipe", "rating": 1, "count": 1})
        self.assertEqual(self.request("DELETE", "/ratings/recipe?userId=one")[0], 200)

        status, body, _ = self.request("DELETE", "/ratings/recipe?userId=two")
        self.assertEqual(status, 200)
        self.assertEqual(json.loads(body), {"id": "recipe", "rating": 0, "count": 0})
        self.assertFalse((self.data / "726563697065.rating").exists())

        status, body, _ = self.request("DELETE", "/ratings/missing?userId=one")
        self.assertEqual(status, 200)
        self.assertEqual(json.loads(body), {"id": "missing", "rating": 0, "count": 0})
        self.assertFalse((self.data / "6d697373696e67.rating").exists())

    def test_delete_own_vote_is_denied_during_backup(self):
        self.seed("recipe", {"one": 5, "two": 1})
        self.start("backup")
        original = {path.name: path.read_bytes() for path in self.data.iterdir()}
        status, body, content_type = self.request("DELETE", "/ratings/recipe?userId=one")
        self.assertEqual(status, 503)
        self.assertEqual(content_type, "application/problem+json")
        self.assertEqual(json.loads(body)["code"], "maintenance-mode")
        self.assertEqual({path.name: path.read_bytes() for path in self.data.iterdir()}, original)
        self.assertEqual(json.loads(self.request("GET", "/ratings/recipe")[1]),
                         {"id": "recipe", "rating": 3, "count": 2})

    def test_aggregate_reads_use_only_the_stored_header(self):
        record = self.data / "726563697065.rating"
        record.write_text("3\n2.5\ninvalid vote data\n")
        self.start()
        expected = {"id": "recipe", "rating": 2.5, "count": 3}
        self.assertEqual(json.loads(self.request("GET", "/ratings/recipe")[1]), expected)
        self.assertEqual(json.loads(self.request("GET", "/ratings")[1]), [expected])
        self.assertEqual(json.loads(self.request("GET", "/ratings/missing")[1]),
                         {"id": "missing", "rating": 0, "count": 0})
        for path in ("/health", "/ratings/recipe?userId=one"):
            status, body, content_type = self.request("GET", path)
            self.assertEqual(status, 500)
            self.assertEqual(content_type, "application/problem+json")
            self.assertEqual(json.loads(body)["code"], "storage-error")
        self.assertEqual(self.put()[0], 500)
        self.assertEqual(record.read_text(), "3\n2.5\ninvalid vote data\n")

    def test_invalid_aggregate_headers_report_storage_failure(self):
        record = self.data / "726563697065.rating"
        self.start()
        for header in ("", "1\n", "1\n5", "bad\n5\n", "-1\n5\n", "1.5\n5\n",
                       "inf\n5\n", "1\nnan\n", "1\ninf\n", "1\n0\n", "1\n6\n",
                       "1\n2.25\n", "0\n5\n", "1x\n5\n", "1\n5x\n"):
            with self.subTest(header=header):
                record.write_text(header)
                status, body, content_type = self.request("GET", "/ratings/recipe")
                self.assertEqual(status, 500)
                self.assertEqual(content_type, "application/problem+json")
                self.assertEqual(json.loads(body)["code"], "storage-error")
                self.assertEqual(record.read_text(), header)
        record.write_text("0\n0\n")
        self.assertEqual(json.loads(self.request("GET", "/ratings/recipe")[1]),
                         {"id": "recipe", "rating": 0, "count": 0})

    def test_modes_reset_and_marker_preservation(self):
        self.seed("recipe", {"one": 5})
        marker = self.data / "storage-version"
        marker.write_text("2\n")
        marker.chmod(0o600)
        metadata = marker.stat()
        for mode, denied in ((None, 405), ("production", 405), ("backup", 503), ("testing", 204)):
            with self.subTest(mode=mode):
                self.start(mode)
                self.assertEqual(self.request("GET", "/health")[0], 204)
                before = {p.name: p.read_bytes() for p in self.data.iterdir()}
                for path in ("/ratings", "/ratings/"):
                    if mode == "testing":
                        self.seed("recipe", {"one": 5})
                        self.seed("another", {"two": 3})
                    self.assertEqual(self.request("DELETE", path)[0], denied)
                    if mode != "testing":
                        self.assertEqual({p.name: p.read_bytes() for p in self.data.iterdir()}, before)
                    else:
                        self.assertFalse((self.data / "726563697065.rating").exists())
                        self.assertFalse((self.data / "616e6f74686572.rating").exists())
                self.assertEqual(self.request("HEAD", "/ratings")[0], 204 if mode == "testing" else 405)
                self.assertEqual(marker.read_text(), "2\n")
                current = marker.stat()
                self.assertEqual((current.st_uid, current.st_gid, current.st_mode),
                                 (metadata.st_uid, metadata.st_gid, metadata.st_mode))
                self.stop(self.server)

    def test_utf8_form_compatibility_and_json_responses(self):
        self.start()
        for user in ("%C3%A9", "%E2%9C%93%F0%9F%98%80", "%00%09%0A%22%5C"):
            self.assertEqual(self.put(user)[0], 200)
            self.assertEqual(json.loads(self.request("GET", f"/ratings/recipe?userId={user}")[1]), {"rating": 4})
        for user in ("%FF", "%C0%AF", "%ED%A0%80", "%F4%90%80%80"):
            status, body, content_type = self.put(user)
            self.assertEqual(status, 400)
            self.assertEqual(content_type, "application/problem+json")
            self.assertEqual(json.loads(body)["code"], "invalid-input")

    def test_maintenance_text_and_idempotent_opaque_purge(self):
        identifiers = ['foo=%FF', 'slash/quote"\\\n', "café🚀", " padded \n"]
        for recipe in identifiers:
            self.seed(recipe, {"user": 3})
        self.seed("preserve", {"user": 5})
        marker = self.data / "storage-version"
        marker.write_text("2\n")
        self.start("backup")
        self.assertEqual(self.put()[0], 503)
        for suffix in ("", "/"):
            status, body, content_type = self.request("GET", "/maintenance/status" + suffix)
            self.assertEqual((status, content_type), (200, "application/json"))
            self.assertEqual(json.loads(body)["service"], "ratings")
            self.assertEqual(json.loads(body)["mode"], "backup")
            self.assertEqual(json.loads(self.request("GET", "/maintenance/recipe-ids" + suffix)[1]),
                             {"recipeIds": sorted([*identifiers, "preserve"])})
        remaining = set(identifiers)
        content_types = ["text/plain", "TEXT/PLAIN; CHARSET=UTF-8",
                         'text/plain; charset="Utf-8"', "text/plain; charset=utf-8"]
        for index, recipe in enumerate(identifiers):
            for _ in range(2):
                self.assertEqual(self.request("POST", "/maintenance/recipes/purge" + ("/" if index % 2 else ""),
                                             recipe.encode(), {"Content-Type": content_types[index]})[0], 204)
            remaining.remove(recipe)
            self.assertEqual(json.loads(self.request("GET", "/maintenance/recipe-ids")[1]),
                             {"recipeIds": sorted([*remaining, "preserve"])})
        self.assertEqual(json.loads(self.request("GET", "/maintenance/recipe-ids")[1]),
                         {"recipeIds": ["preserve"]})
        self.assertEqual(json.loads(self.request("GET", "/ratings/preserve")[1])["rating"], 5)
        self.assertEqual(marker.read_text(), "2\n")

    def test_invalid_maintenance_payloads_never_delete_data(self):
        self.seed("preserve", {"user": 5})
        self.start("backup")
        invalid = [b"", b"preserve\x00", b"\xff", b"\xc0\x80", b"\xed\xa0\x80", b"\xf0\x9f"]
        original = {p.name: p.read_bytes() for p in self.data.iterdir()}
        for body in invalid:
            with self.subTest(body=body):
                status, payload, content_type = self.request(
                    "POST", "/maintenance/recipes/purge", body, {"Content-Type": "text/plain"}
                )
                self.assertEqual(status, 400)
                self.assertEqual(content_type, "application/problem+json")
                self.assertEqual(json.loads(payload)["code"], "invalid-input")
                self.assertEqual({p.name: p.read_bytes() for p in self.data.iterdir()}, original)
        for headers in ({}, {"Content-Type": "application/octet-stream"},
                        {"Content-Type": "text/plain; charset=iso-8859-1"},
                        {"Content-Type": "text/plain; charset"},
                        {"Content-Type": "text/plain; charset="},
                        {"Content-Type": "text/plain; charset=utf-8; CHARSET=latin1"}):
            status, payload, content_type = self.request("POST", "/maintenance/recipes/purge", b"preserve", headers)
            self.assertEqual((status, content_type), (415, "application/problem+json"))
            self.assertEqual(json.loads(payload)["code"], "unsupported-content-type")
            self.assertEqual({p.name: p.read_bytes() for p in self.data.iterdir()}, original)
        self.stop(self.server)
        for mode in (None, "production", "testing"):
            self.start(mode)
            for suffix in ("", "/"):
                self.assertEqual(self.request("GET", "/maintenance/status" + suffix)[0], 404)
                self.assertEqual(self.request("GET", "/maintenance/recipe-ids" + suffix)[0], 404)
                self.assertEqual(self.request("POST", "/maintenance/recipes/purge" + suffix,
                                             b"preserve", {"Content-Type": "text/plain"})[0], 404)
            self.assertEqual({p.name: p.read_bytes() for p in self.data.iterdir()}, original)
            self.stop(self.server)

    def test_invalid_storage_reports_failure_without_mutation(self):
        record = self.data / "626164.rating"
        for contents in ("not a rating", "2\n4\n4\t75736572\n", "1\n1\n5\t75736572\n"):
            record.write_text(contents)
            self.start()
            status, body, content_type = self.request("GET", "/health")
            self.assertEqual(status, 500)
            self.assertEqual(content_type, "application/problem+json")
            self.assertEqual(json.loads(body)["code"], "storage-error")
            self.assertEqual(record.read_text(), contents)
            self.stop(self.server)

    def test_health_cache_expires_and_exposes_failed_refresh(self):
        self.seed("recipe", {"one": 5})
        self.start()
        self.assertEqual(self.request("GET", "/health")[0], 204)
        record = self.data / "726563697065.rating"
        record.write_text("invalid\n")
        for _ in range(10):
            self.assertEqual(self.request("GET", "/health")[0], 204)
        time.sleep(61)
        status, body, content_type = self.request("GET", "/health")
        self.assertEqual((status, content_type), (500, "application/problem+json"))
        self.assertEqual(json.loads(body)["code"], "storage-error")
        self.assertEqual(self.request("GET", "/health")[0], 500)
        self.seed("recipe", {"one": 5})
        self.assertEqual(self.request("GET", "/health")[0], 204)

    def test_reads_migrated_empty_identifiers_and_rounded_average(self):
        self.seed("", {"": 3})
        self.seed("thirds", {"": 1, "control\n\t\x00": 2, "unicode🚀": 5})
        self.start("backup")
        self.assertEqual(self.request("GET", "/health")[0], 204)
        self.assertCountEqual(
            json.loads(self.request("GET", "/ratings")[1]),
            [{"id": "", "rating": 3, "count": 1}, {"id": "thirds", "rating": 2.5, "count": 3}],
        )

    def test_restart_preserves_ratings(self):
        self.start()
        self.assertEqual(self.put()[0], 200)
        self.stop(self.server)
        self.start()
        self.assertEqual(json.loads(self.request("GET", "/ratings/recipe")[1])["count"], 1)

    def test_parallel_writes_retain_every_user_and_complete_reads(self):
        self.start()
        self.assertEqual(self.put("seed", recipe="parallel")[0], 200)
        with ThreadPoolExecutor(max_workers=8) as executor:
            writes, reads = [], []
            for index in range(20):
                writes.append(executor.submit(self.put, f"user{index}", index % 5 + 1, "parallel"))
                reads.append(executor.submit(self.request, "GET", "/ratings/parallel"))
            self.assertEqual([future.result()[0] for future in writes], [200] * 20)
            for future in reads:
                status, body, _ = future.result()
                self.assertEqual(status, 200)
                self.assertGreaterEqual(json.loads(body)["count"], 1)
        stored = json.loads(self.request("GET", "/ratings/parallel")[1])
        self.assertEqual(stored["count"], 21)
        self.assertEqual(stored["rating"], 3)
        for index in range(20):
            self.assertEqual(json.loads(self.request("GET", f"/ratings/parallel?userId=user{index}")[1]),
                             {"rating": index % 5 + 1})
        with ThreadPoolExecutor(max_workers=4) as executor:
            statuses = list(executor.map(lambda index: self.put(recipe=f"distinct{index}")[0], range(4)))
        self.assertEqual(statuses, [200] * 4)
        for index in range(4):
            self.assertEqual(json.loads(self.request("GET", f"/ratings/distinct{index}")[1])["count"], 1)
        self.stop(self.server)

    def test_reads_bypass_writer_lock_and_failed_writes_release_it(self):
        self.seed("recipe", {"one": 5})
        self.start()
        lock = os.open(self.data, os.O_RDONLY | os.O_DIRECTORY)
        try:
            fcntl.flock(lock, fcntl.LOCK_EX)
            with ThreadPoolExecutor(max_workers=4) as executor:
                write = executor.submit(self.put, "two", 1)
                try:
                    reads = [executor.submit(self.request, "GET", "/ratings/recipe") for _ in range(3)]
                    for read in reads:
                        self.assertEqual(json.loads(read.result(timeout=5)[1]),
                                         {"id": "recipe", "rating": 5, "count": 1})
                    self.assertFalse(write.done())
                finally:
                    fcntl.flock(lock, fcntl.LOCK_UN)
                self.assertEqual(write.result(timeout=5)[0], 200)
        finally:
            os.close(lock)
        self.assertEqual(self.put("invalid", 0)[0], 400)
        self.assertEqual(self.put("three", 3)[0], 200)
        self.assertEqual(json.loads(self.request("GET", "/ratings/recipe")[1]),
                         {"id": "recipe", "rating": 3, "count": 3})
        self.assertEqual(list(self.data.glob(".transaction-*")), [])

    def test_interrupted_guest_does_not_publish_and_releases_writer_lock(self):
        self.seed("recipe", {"one": 5})
        original = (self.data / "726563697065.rating").read_bytes()
        guest = self.start_guest(
            'file := File with("/transaction/726563697065.rating")\n'
            'file openForUpdating\nfile write("incomplete replacement")\n'
            'file flush\nfile close\nloop(nil)\n'
        )
        deadline = time.monotonic() + 10
        while not list(self.data.glob(".transaction-*/*.rating")):
            if guest.poll() is not None or time.monotonic() > deadline:
                self.fail("Io did not stage its replacement before interruption")
            time.sleep(0.01)
        guest.send_signal(signal.SIGTERM)
        response, errors = guest.communicate(timeout=5)
        self.assertEqual(guest.returncode, 0)
        self.assertIn(b"Status: 500", response)
        self.assertIn(b"RequestTerminated", errors)
        self.assertEqual((self.data / "726563697065.rating").read_bytes(), original)
        self.assertEqual(list(self.data.glob(".transaction-*")), [])
        self.start()
        self.assertEqual(self.put("two", 1)[0], 200)
        self.assertEqual(json.loads(self.request("GET", "/ratings/recipe")[1])["count"], 2)

    def test_guest_retains_writer_lock_after_launcher_is_killed(self):
        self.seed("recipe", {"one": 5})
        ready = self.data / "guest-ready"
        release = self.data / "release-guest"
        guest = self.start_guest(
            'file := File with("/data/guest-ready")\n'
            'file openForUpdating\nfile write("ready")\nfile close\n'
            'while(File with("/data/release-guest") exists not, System sleep(0.01))\n'
            'File with("/data/726563697065.rating") remove\n'
            '"Status: 204 No Content\\r\\n\\r\\n" print\n'
        )
        lock = os.open(self.data, os.O_RDONLY | os.O_DIRECTORY)
        try:
            deadline = time.monotonic() + 10
            while not ready.exists():
                if guest.poll() is not None or time.monotonic() > deadline:
                    self.fail("Io did not reach its critical section")
                time.sleep(0.01)
            guest.kill()
            self.assertEqual(guest.wait(timeout=5), -signal.SIGKILL)
            with self.assertRaises(BlockingIOError):
                fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            self.start()
            self.assertEqual(json.loads(self.request("GET", "/ratings/recipe")[1]),
                             {"id": "recipe", "rating": 5, "count": 1})
            with ThreadPoolExecutor(max_workers=1) as executor:
                write = executor.submit(self.put, "two", 1)
                release.touch()
                self.assertEqual(write.result(timeout=5)[0], 200)
            self.assertEqual(json.loads(self.request("GET", "/ratings/recipe")[1]),
                             {"id": "recipe", "rating": 1, "count": 1})
        finally:
            release.touch()
            os.close(lock)
            guest.communicate(timeout=5)

    def test_startup_rejects_invalid_modes(self):
        for mode in ("", "invalid"):
            result = subprocess.run(["/usr/bin/python3", str(ROOT / "start.py")],
                                    env=dict(os.environ, MODE=mode, DATA_LOCATION=str(self.data)),
                                    capture_output=True, timeout=10)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn(b"Invalid MODE", result.stderr)


if __name__ == "__main__":
    unittest.main(verbosity=2)
