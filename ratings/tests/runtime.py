from concurrent.futures import ThreadPoolExecutor
import http.client
import json
import math
import os
from pathlib import Path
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
        self.data = Path(self.directory.name) / "data"
        self.data.mkdir()

    def seed(self, recipe, votes):
        average = math.floor(sum(votes.values()) / len(votes) * 2 + 0.5) / 2
        content = f"{len(votes)}\n{average:g}\n"
        content += "".join(f"{rating}\t{user.encode().hex()}\n" for user, rating in votes.items())
        (self.data / f"{recipe.encode().hex()}.rating").write_text(content)

    def start(self, mode="testing"):
        with socket.socket() as listener:
            listener.bind(("127.0.0.1", 0))
            self.port = listener.getsockname()[1]
        environment = dict(
            os.environ, DATA_LOCATION=str(self.data), LISTEN=f"127.0.0.1:{self.port}",
            TMPDIR=self.directory.name, PATH="/nonexistent",
        )
        if mode is None:
            environment.pop("MODE", None)
        else:
            environment["MODE"] = mode
        self.log = (Path(self.directory.name) / f"spin-{time.time_ns()}.log").open("w+")
        self.addCleanup(self.log.close)
        self.spin = subprocess.Popen(
            ["/bin/busybox", "sh", str(ROOT / "start.sh")], cwd=ROOT, env=environment,
            stdout=self.log, stderr=subprocess.STDOUT,
        )
        self.addCleanup(self.stop, self.spin)
        deadline = time.monotonic() + 30
        while time.monotonic() < deadline:
            if self.spin.poll() is not None:
                self.log.seek(0)
                self.fail(f"Spin exited {self.spin.returncode}:\n{self.log.read()}")
            try:
                with socket.create_connection(("127.0.0.1", self.port), timeout=1):
                    return
            except ConnectionRefusedError:
                time.sleep(0.1)
        self.fail("Spin did not start")

    def stop(self, process):
        if process.poll() is None:
            process.terminate()
            self.assertEqual(process.wait(timeout=10), 0)

    def request(self, method, path, body=None, headers=None):
        connection = http.client.HTTPConnection("127.0.0.1", self.port, timeout=15)
        try:
            connection.request(method, path, body, headers or {})
            response = connection.getresponse()
            if response.status >= 500:
                self.log.seek(0)
                print(self.log.read(), flush=True)
            return response.status, response.read(), response.getheader("content-type")
        finally:
            connection.close()

    def put(self, user="one", rating=4, recipe="recipe"):
        return self.request("PUT", f"/ratings/{recipe}", f"userId={user}&rating={rating}")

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
        for mode, denied in ((None, 405), ("production", 405), ("backup", 503), ("testing", 204)):
            with self.subTest(mode=mode):
                self.start(mode)
                self.assertEqual(self.request("GET", "/health")[0], 204)
                before = {p.name: p.read_bytes() for p in self.data.iterdir()}
                self.assertEqual(self.request("DELETE", "/ratings")[0], denied)
                if mode != "testing":
                    self.assertEqual({p.name: p.read_bytes() for p in self.data.iterdir()}, before)
                else:
                    self.assertEqual(self.request("DELETE", "/ratings/")[0], 204)
                self.assertEqual(self.request("HEAD", "/ratings")[0], 204 if mode == "testing" else 405)
                self.assertEqual(marker.read_text(), "2\n")
                self.stop(self.spin)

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

    def test_maintenance_json_and_idempotent_opaque_purge(self):
        identifiers = ['foo=%FF', 'slash/quote"\\\n', "café🚀"]
        for recipe in identifiers:
            self.seed(recipe, {"user": 3})
        self.seed("preserve", {"user": 5})
        self.start("backup")
        self.assertEqual(self.put()[0], 503)
        self.assertEqual(json.loads(self.request("GET", "/maintenance/recipe-ids")[1]),
                         {"recipeIds": sorted([*identifiers, "preserve"])})
        bodies = [
            json.dumps({"recipeId": identifiers[0]}),
            json.dumps({"recipeId": identifiers[1]}),
            ' { "recipe\\u0049d" : "caf\\u00e9\\ud83d\\ude80" } \n',
        ]
        for body in bodies:
            for _ in range(2):
                self.assertEqual(self.request("POST", "/maintenance/recipes/purge", body,
                                             {"Content-Type": "application/json"})[0], 204)
        self.assertEqual(json.loads(self.request("GET", "/maintenance/recipe-ids")[1]),
                         {"recipeIds": ["preserve"]})
        self.assertEqual(json.loads(self.request("GET", "/ratings/preserve")[1])["rating"], 5)

    def test_invalid_maintenance_payloads_never_delete_data(self):
        self.seed("preserve", {"user": 5})
        self.start("backup")
        invalid = [
            "", "{", "{}", "[]", '{"recipeId":1}', '{"recipeId":null}',
            '{"recipeId":""}', '{"other":"preserve"}', '{"recipeId":"preserve","other":"x"}',
            '{"recipeId":"preserve","recipeId":"preserve"}',
            '{"recipeId":"preserve"}garbage', '{"recipeId":"\\q"}',
            '{"recipeId":"\\ud800"}', '{"recipeId":"\\udc00"}', '{"recipeId":"\\u0000"}',
            '{"recipeId":"unclosed}', '{"recipeId":"raw\nnewline"}',
        ]
        original = {p.name: p.read_bytes() for p in self.data.iterdir()}
        for body in invalid:
            with self.subTest(body=body):
                status, payload, content_type = self.request(
                    "POST", "/maintenance/recipes/purge", body, {"Content-Type": "application/json"}
                )
                self.assertEqual(status, 400)
                self.assertEqual(content_type, "application/problem+json")
                self.assertEqual(json.loads(payload)["code"], "invalid-input")
                self.assertEqual({p.name: p.read_bytes() for p in self.data.iterdir()}, original)
        self.assertEqual(self.request("POST", "/maintenance/recipes/purge", "{}")[0], 415)
        self.stop(self.spin)
        for mode in ("production", "testing"):
            self.start(mode)
            self.assertEqual(self.request("GET", "/maintenance/status")[0], 404)
            self.assertEqual(self.request("GET", "/maintenance/recipe-ids")[0], 404)
            self.assertEqual(self.request("POST", "/maintenance/recipes/purge",
                                         '{"recipeId":"preserve"}',
                                         {"Content-Type": "application/json"})[0], 404)
            self.assertEqual({p.name: p.read_bytes() for p in self.data.iterdir()}, original)
            self.stop(self.spin)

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
            self.stop(self.spin)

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
        self.stop(self.spin)
        self.start()
        self.assertEqual(json.loads(self.request("GET", "/ratings/recipe")[1])["count"], 1)

    @unittest.skip("Concurrency coverage is pending review for best-effort rating storage.")
    def test_parallel_writes_are_best_effort(self):
        self.start()
        with ThreadPoolExecutor(max_workers=4) as executor:
            statuses = list(executor.map(lambda index: self.put(f"user{index}", recipe="parallel")[0], range(4)))
        self.assertEqual(statuses, [200] * 4)
        stored = json.loads(self.request("GET", "/ratings/parallel")[1])
        self.assertTrue(1 <= stored["count"] <= 4)
        self.assertEqual(stored["rating"], 4)
        with ThreadPoolExecutor(max_workers=4) as executor:
            statuses = list(executor.map(lambda index: self.put(recipe=f"distinct{index}")[0], range(4)))
        self.assertEqual(statuses, [200] * 4)
        for index in range(4):
            self.assertEqual(json.loads(self.request("GET", f"/ratings/distinct{index}")[1])["count"], 1)
        self.stop(self.spin)

    def test_startup_rejects_invalid_modes(self):
        for mode in ("", "invalid"):
            result = subprocess.run(["/bin/busybox", "sh", str(ROOT / "start.sh")],
                                    env=dict(os.environ, MODE=mode, DATA_LOCATION=str(self.data)),
                                    capture_output=True, timeout=10)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn(b"Invalid MODE", result.stderr)


if __name__ == "__main__":
    unittest.main(verbosity=2)
