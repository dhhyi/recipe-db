import assert from "node:assert/strict";
import { execFile } from "node:child_process";
import { createServer } from "node:http";
import { mkdtemp, readFile, rm, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { createRequire } from "node:module";
import { test } from "node:test";
import { promisify } from "node:util";

const execFileAsync = promisify(execFile);
const require = createRequire(import.meta.url);

test("Playwright retries create fresh sessions and close pages before verification", async () => {
  const directory = await mkdtemp(join(tmpdir(), "browse-fixture-"));
  const closedFile = join(directory, "closed");
  const events = [];
  let next = 0;
  const server = createServer(async (request, response) => {
    const path = new URL(request.url, "http://localhost").pathname;
    if (path === "/__mock/sessions") {
      const id = `attempt-${++next}`;
      events.push(`create:${id}`);
      response.writeHead(201).end(JSON.stringify({ id }));
    } else if (path.endsWith("/expectations")) {
      events.push("add");
      response.writeHead(201).end();
    } else if (path.endsWith("/verify")) {
      const closed = await readFile(closedFile, "utf8").catch(() => "");
      events.push(`verify:${closed.trim().split("\n").filter(Boolean).length}`);
      response.writeHead(200).end("{}");
    } else if (request.method === "DELETE") {
      events.push(`delete:${path.split("/").pop()}`);
      response.writeHead(204).end();
    } else {
      events.push(
        `browser:${request.headers.cookie}:${request.headers["cache-control"]}`,
      );
      response.writeHead(200).end("ok");
    }
  });
  try {
    await new Promise((resolve) => server.listen(0, "127.0.0.1", resolve));
    const origin = `http://127.0.0.1:${server.address().port}`;
    const fixture = new URL("./tests/graphql-mocks.js", import.meta.url).href;
    await writeFile(
      join(directory, "playwright.config.cjs"),
      `module.exports = { testDir: ${JSON.stringify(directory)}, retries: 1, workers: 1, use: { baseURL: ${JSON.stringify(origin)} } };\n`,
    );
    await writeFile(
      join(directory, "fixture.spec.mjs"),
      `import { appendFileSync } from "node:fs";
import { test, expect } from ${JSON.stringify(fixture)};
test("attempt", async ({ page, graphqlMocks }, info) => {
  page.on("close", () => appendFileSync(${JSON.stringify(closedFile)}, "closed\\n"));
  await graphqlMocks.add([]);
  await page.goto("/probe");
  expect(graphqlMocks.id).toBe("attempt-" + (info.retry + 1));
  if (info.retry === 0) throw new Error("force retry");
});\n`,
    );
    await execFileAsync(
      process.execPath,
      [
        require.resolve("@playwright/test/cli"),
        "test",
        "--config",
        join(directory, "playwright.config.cjs"),
        "--reporter=line",
      ],
      {
        cwd: directory,
        env: { ...process.env, GRAPHQL_MOCK_URL: origin, CI: "" },
        timeout: 60_000,
      },
    );
    assert.deepEqual(events, [
      "create:attempt-1",
      "add",
      "browser:recipe_db_mock_session=attempt-1:no-cache, no-store",
      "verify:1",
      "delete:attempt-1",
      "create:attempt-2",
      "add",
      "browser:recipe_db_mock_session=attempt-2:no-cache, no-store",
      "verify:2",
      "delete:attempt-2",
    ]);
  } finally {
    await new Promise((resolve) => server.close(resolve));
    await rm(directory, { recursive: true, force: true });
  }
});
