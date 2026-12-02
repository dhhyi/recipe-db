from concurrent.futures import ThreadPoolExecutor
import http.client
import json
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
        content = f"{len(votes)}\n{sum(votes.values()) / len(votes)}\n"
        content += "".join(f"{rating}\t{user.encode().hex()}\n" for user, rating in votes.items())
        (self.data / f"{recipe.encode().hex()}.rating").write_text(content)

    def start(self, mode="testing"):
        with socket.socket() as listener:
            listener.bind(("127.0.0.1", 0))
            self.port = listener.getsockname()[1]
        environment = dict(os.environ, DATA_LOCATION=str(self.data), LISTEN=f"127.0.0.1:{self.port}")
        if mode is None:
            environment.pop("MODE", None)
        else:
            environment["MODE"] = mode
        self.log = (Path(self.directory.name) / f"spin-{time.time_ns()}.log").open("w+")
        self.addCleanup(self.log.close)
        self.spin = subprocess.Popen(
            ["sh", str(ROOT / "start.sh")], cwd=ROOT, env=environment,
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

    def test_api_rounding_replacement_and_plaintext(self):
        self.start()
        self.assertEqual(self.request("GET", "/health")[0], 204)
        self.assertEqual(json.loads(self.request("GET", "/ratings/missing")[1]),
                         {"id": "missing", "rating": 0, "count": 0})
        self.assertEqual(self.put()[0], 200)
        self.assertEqual(self.put("two", 5)[0], 200)
        self.assertEqual(json.loads(self.put("one", 2)[1]),
                         {"id": "recipe", "rating": 3.5, "count": 2})
        self.assertEqual(json.loads(self.request("GET", "/ratings/recipe?userId=one")[1]), {"rating": 2})
        self.assertEqual(json.loads(self.request("GET", "/ratings/recipe?userId=absent")[1]), {"rating": None})
        self.assertEqual(json.loads(self.request("GET", "/ratings")[1]),
                         [{"id": "recipe", "rating": 3.5, "count": 2}])
        record = (self.data / "726563697065.rating").read_text().splitlines()
        self.assertEqual(record[:2], ["2", "3.5"])
        self.assertCountEqual(record[2:], ["2\t6f6e65", "5\t74776f"])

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
        self.assertEqual(self.put("%252f", 5)[0], 200)
        self.assertEqual(self.put("%2F", 1)[0], 200)
        self.assertEqual(json.loads(self.request("GET", "/ratings/recipe?userId=%2f")[1]), {"rating": 5})
        self.assertEqual(json.loads(self.request("GET", "/ratings/recipe?userId=%2F")[1]), {"rating": 1})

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

    def test_reads_migrated_empty_identifiers_and_full_precision_average(self):
        self.seed("", {"": 3})
        self.seed("thirds", {"": 1, "control\n\t\x00": 2, "unicode🚀": 5})
        self.start("backup")
        self.assertEqual(self.request("GET", "/health")[0], 204)
        self.assertCountEqual(
            json.loads(self.request("GET", "/ratings")[1]),
            [{"id": "", "rating": 3, "count": 1}, {"id": "thirds", "rating": 2.5, "count": 3}],
        )

    def test_restart_and_parallel_writes_are_best_effort(self):
        self.start()
        self.assertEqual(self.put()[0], 200)
        self.stop(self.spin)
        self.start()
        self.assertEqual(json.loads(self.request("GET", "/ratings/recipe")[1])["count"], 1)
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

    def test_startup_rejects_invalid_modes_and_unmigrated_storage(self):
        for mode in ("", "invalid"):
            result = subprocess.run(["sh", str(ROOT / "start.sh")],
                                    env=dict(os.environ, MODE=mode, DATA_LOCATION=str(self.data)),
                                    capture_output=True, timeout=10)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn(b"Invalid MODE", result.stderr)
        database = self.data / "db.sqlite"
        database.write_bytes(b"existing database")
        result = subprocess.run(["sh", str(ROOT / "start.sh")],
                                env=dict(os.environ, MODE="production", DATA_LOCATION=str(self.data)),
                                capture_output=True, timeout=10)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn(b"migrator", result.stderr)
        self.assertEqual(database.read_bytes(), b"existing database")


if __name__ == "__main__":
    unittest.main(verbosity=2)
