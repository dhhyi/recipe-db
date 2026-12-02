import { Worker } from "node:worker_threads";

const API_METHODS = ["delete", "fetch", "get", "head", "patch", "post", "put"];

export async function createPrivateApi(origin, token) {
  // Keep Playwright's credential-bearing API call logs outside the test runner.
  const worker = new Worker(new URL("./api-worker.js", import.meta.url), {
    env: { ...process.env, DEBUG: "", NODE_DEBUG: "", PWDEBUG: "0" },
    stdout: true,
    stderr: true,
  });
  worker.stdout.resume();
  worker.stderr.resume();
  const pending = new Map();
  let nextId = 0;
  let stopped = false;
  const failure = () =>
    new Error(
      "Private API request failed; details withheld to protect credentials.",
    );
  worker.on("message", ({ id, result, failed }) => {
    const request = pending.get(id);
    if (!request) return;
    pending.delete(id);
    if (failed) request.reject(failure());
    else request.resolve(result);
  });
  const rejectPending = () => {
    stopped = true;
    for (const { reject } of pending.values()) reject(failure());
    pending.clear();
  };
  worker.on("error", rejectPending);
  worker.on("exit", rejectPending);
  const call = (action, args = {}) =>
    new Promise((resolve, reject) => {
      if (stopped) {
        reject(failure());
        return;
      }
      const id = nextId++;
      pending.set(id, { resolve, reject });
      try {
        worker.postMessage({ id, action, args });
      } catch {
        pending.delete(id);
        reject(failure());
      }
    });

  try {
    await call("init", { origin, token });
  } catch (error) {
    await worker.terminate();
    throw error;
  }
  const api = Object.fromEntries(
    API_METHODS.map((method) => [
      method,
      async (url, options = {}) => {
        const headers = Object.fromEntries(new Headers(options.headers));
        const data = await call("request", {
          method,
          url: String(url),
          options: { ...options, headers },
        });
        const body = async () =>
          Buffer.from(await call("body", { responseId: data.responseId }));
        return {
          ok: () => data.status >= 200 && data.status <= 299,
          status: () => data.status,
          statusText: () => data.statusText,
          url: () => data.url,
          headers: () => data.headers,
          headersArray: () => data.headersArray,
          body,
          text: async () => (await body()).toString("utf8"),
          json: () => call("json", { responseId: data.responseId }),
          dispose: () =>
            call("disposeResponse", { responseId: data.responseId }),
        };
      },
    ]),
  );
  return {
    api,
    async close() {
      try {
        if (!stopped) await call("close");
      } finally {
        await worker.terminate();
      }
    },
  };
}
