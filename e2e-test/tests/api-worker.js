import { parentPort } from "node:worker_threads";
import { request } from "@playwright/test";

let context;
let origin;
let token;
let nextResponse = 0;
const responses = new Map();

function restoreBuffers(value) {
  if (value instanceof Uint8Array) return Buffer.from(value);
  if (Array.isArray(value)) return value.map(restoreBuffers);
  if (value && typeof value === "object") {
    return Object.fromEntries(
      Object.entries(value).map(([key, item]) => [key, restoreBuffers(item)]),
    );
  }
  return value;
}

parentPort.on("message", async ({ id, action, args }) => {
  try {
    let result;
    if (action === "init") {
      ({ origin, token } = args);
      context = await request.newContext({ baseURL: origin, maxRedirects: 0 });
    } else if (action === "request") {
      const { method, url, options } = args;
      const headers = new Headers(options.headers);
      headers.delete("authorization");
      if (new URL(url, origin).origin === origin && token) {
        headers.set("authorization", "Bearer " + token);
      }
      const response = await context[method](url, {
        ...restoreBuffers(options),
        headers: Object.fromEntries(headers),
        maxRedirects: 0,
      });
      const responseId = nextResponse++;
      responses.set(responseId, response);
      result = {
        responseId,
        status: response.status(),
        statusText: response.statusText(),
        url: response.url(),
        headers: response.headers(),
        headersArray: response.headersArray(),
      };
    } else if (action === "body") {
      result = await responses.get(args.responseId).body();
    } else if (action === "json") {
      result = await responses.get(args.responseId).json();
    } else if (action === "disposeResponse") {
      const response = responses.get(args.responseId);
      responses.delete(args.responseId);
      await response.dispose();
    } else if (action === "close") {
      await context.dispose();
    } else {
      throw new Error("Unknown API action");
    }
    parentPort.postMessage({ id, result });
  } catch {
    parentPort.postMessage({ id, failed: true });
  }
});
