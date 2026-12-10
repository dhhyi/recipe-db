import { execFileSync } from "node:child_process";
import { cp, mkdir, readFile, rm } from "node:fs/promises";
import { createServer } from "node:http";
import { extname, resolve, sep } from "node:path";

const output = ".cache/browser-site";
await rm(output, { recursive: true, force: true });
await mkdir(output, { recursive: true });
for (const [base, directory] of [
  ["/", "root"],
  ["/manual/", "manual"],
]) {
  execFileSync("node", ["build.mjs"], {
    env: { ...process.env, SITE_BASE: base },
    stdio: "inherit",
  });
  await cp("_site", `${output}/${directory}`, { recursive: true });
}

const types = {
  ".html": "text/html",
  ".css": "text/css",
  ".js": "text/javascript",
  ".json": "application/json",
  ".pagefind": "application/wasm",
};
createServer(async (request, response) => {
  const url = new URL(request.url, "http://127.0.0.1");
  const manual = url.pathname.startsWith("/manual/");
  let path = manual
    ? url.pathname.slice("/manual/".length)
    : url.pathname.slice(1);
  if (!path || path.endsWith("/")) path += "index.html";
  const root = resolve(output, manual ? "manual" : "root");
  const file = resolve(root, path);
  if (!file.startsWith(`${root}${sep}`)) return response.writeHead(404).end();
  try {
    const body = await readFile(file);
    response
      .writeHead(200, {
        "Content-Type": types[extname(file)] || "application/octet-stream",
      })
      .end(body);
  } catch {
    response.writeHead(404).end();
  }
}).listen(41763, "127.0.0.1");
