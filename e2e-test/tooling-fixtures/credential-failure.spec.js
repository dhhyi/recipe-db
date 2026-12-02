import { createServer } from "node:http";
import { test, expect } from "../tests/fixtures.js";

test.use({ resetApplicationData: false });

async function serverFor(handler) {
  const server = createServer(handler);
  await new Promise((resolve) => server.listen(0, "127.0.0.1", resolve));
  return {
    origin: `http://127.0.0.1:${server.address().port}`,
    close: () => new Promise((resolve) => server.close(resolve)),
  };
}

test("failed direct API request", async ({ authContexts }) => {
  const token = JSON.parse(process.env.E2E_AUTH_TOKENS).owner;
  let credentialReceived = false;
  const server = await serverFor((request, response) => {
    credentialReceived = request.headers.authorization === "Bearer " + token;
    response.writeHead(403);
    response.end(token);
  });
  try {
    const identity = await authContexts.owner(server.origin);
    await identity.api.get("/failure", { failOnStatusCode: true });
  } finally {
    await server.close();
    expect(credentialReceived).toBe(true);
    console.log("API_CREDENTIAL_REACHED_SERVER");
  }
});

test("failed browser navigation", async ({ authContexts }) => {
  const token = JSON.parse(process.env.E2E_AUTH_TOKENS).owner;
  let credentialReceived = false;
  const server = await serverFor((request) => {
    credentialReceived = (request.headers.cookie ?? "").includes(
      `recipe_db_test_auth=${token}`,
    );
    request.socket.destroy();
  });
  try {
    const identity = await authContexts.owner(server.origin);
    const page = await identity.browserContext.newPage();
    await page.goto(`${server.origin}/failure`);
  } finally {
    await server.close();
    expect(credentialReceived).toBe(true);
    console.log("BROWSER_CREDENTIAL_REACHED_SERVER");
  }
});
