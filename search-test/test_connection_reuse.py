"""Opt-in real-Traefik transport check with a controlled Typesense dependency.

Run with SEARCH_REUSE_URL pointing to the isolated Traefik Search route and
SEARCH_REUSE_DEPENDENCY_PORT set to the port used by Search's TYPESENSE_URL.
Search must run in testing mode with an unavailable NATS_URL so its workers
cannot rebuild indexes or affect application data.
Capture the Traefik-to-Search traffic separately to verify backend socket reuse;
client-side persistence alone is not evidence of backend reuse.
"""
import concurrent.futures
import http.client
import http.server
import json
import os
import threading
import unittest
import urllib.parse


@unittest.skipUnless(
    os.environ.get("SEARCH_REUSE_URL") and
    os.environ.get("SEARCH_REUSE_DEPENDENCY_PORT"),
    "requires isolated Search, Traefik, and a controlled Typesense endpoint",
)
class ConnectionReuseTest(unittest.TestCase):
    def test_overlapping_pairs_and_repeated_bodies(self):
        barrier = threading.Barrier(2, timeout=4)
        lock = threading.Lock()
        dependency_requests = []
        failures = []

        class Typesense(http.server.BaseHTTPRequestHandler):
            def do_GET(self):
                try:
                    if self.path != "/collections/recipes":
                        raise AssertionError(self.path)
                    with lock:
                        number = len(dependency_requests)
                        dependency_requests.append(self.path)
                    barrier.wait()
                    body = json.dumps({
                        "name": "recipes",
                        "fields": [{"name": f"pair-{number // 2}-{number % 2}",
                                    "type": "string"}],
                    }).encode()
                    self.send_response(200)
                    self.send_header("Content-Type", "application/json")
                    self.send_header("Content-Length", str(len(body)))
                    self.end_headers()
                    self.wfile.write(body)
                except Exception as error:
                    with lock:
                        failures.append(error)
                    self.close_connection = True

            def log_message(self, *_):
                pass

        url = urllib.parse.urlsplit(os.environ["SEARCH_REUSE_URL"])
        self.assertEqual("http", url.scheme)
        dependency = http.server.ThreadingHTTPServer(
            ("0.0.0.0", int(os.environ["SEARCH_REUSE_DEPENDENCY_PORT"])),
            Typesense,
        )
        dependency.daemon_threads = True
        server_thread = threading.Thread(target=dependency.serve_forever)
        server_thread.start()
        clients = [http.client.HTTPConnection(url.hostname, url.port, timeout=8)
                   for _ in range(2)]

        def request(client, method, path, body, label, status):
            client.request(method, path, body, {
                "Content-Type": "application/json", "X-Reuse-Case": label,
            })
            response = client.getresponse()
            payload = response.read()
            self.assertEqual(status, response.status, (label, payload))
            self.assertEqual(11, response.version, label)
            self.assertEqual(len(payload), int(response.getheader("Content-Length")))
            self.assertFalse(response.will_close, label)
            return json.loads(payload)

        try:
            with concurrent.futures.ThreadPoolExecutor(max_workers=2) as pool:
                for pair in range(2):
                    pending = [
                        pool.submit(request, client, "GET", "/search/schema", None,
                                    f"overlap-{pair}-{index}", 200)
                        for index, client in enumerate(clients)
                    ]
                    responses = [future.result() for future in pending]
                    self.assertCountEqual(
                        responses,
                        [{"name": "recipes", "fields": [{
                            "name": f"pair-{pair}-{index}", "type": "string",
                        }]} for index in range(2)],
                    )
            # These handlers reject before reading their bodies. Reuse must
            # consume each body without treating it as the next request.
            for iteration in range(100):
                client = clients[iteration % 2]
                result = request(
                    client, "POST", "/search/schema",
                    json.dumps({"ignored": "x" * (iteration + 1)}),
                    f"body-error-{iteration}", 405,
                )
                self.assertEqual("method-not-allowed", result["code"])
                self.assertEqual(405, result["status"])
                result = request(
                    client, "GET", f"/search/reindex/{iteration + 2}", None,
                    f"matched-error-{iteration}", 404,
                )
                self.assertEqual("job-not-found", result["code"])
                self.assertEqual(404, result["status"])
            self.assertEqual(4, len(dependency_requests))
            self.assertEqual([], failures)
            print("Two overlapping schema pairs and 200 matched body/error "
                  "responses passed without retries; inspect backend capture "
                  "for HTTP/1.1 and reuse of both socket tuples.")
        finally:
            for client in clients:
                client.close()
            dependency.shutdown()
            server_thread.join()
            dependency.server_close()


if __name__ == "__main__":
    unittest.main()
