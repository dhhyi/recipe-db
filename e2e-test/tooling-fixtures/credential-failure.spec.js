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

test("failed assertion on echoed API response", async ({ authContexts }) => {
  const token = JSON.parse(process.env.E2E_AUTH_TOKENS).owner;
  const server = await serverFor((request, response) => {
    response.setHeader("x-echoed-credential", token);
    response.end(`response prefix ${token} response suffix`);
  });
  try {
    const identity = await authContexts.owner(server.origin);
    const response = await identity.api.get("/echo");
    const body = await response.text();
    expect(body.includes(token)).toBe(true);
    expect(response.headers()["x-echoed-credential"] === token).toBe(true);
    process.stdout.write(token.slice(0, 7));
    process.stdout.write(`${token.slice(7)} stdout echo\n`);
    process.stderr.write(token.slice(0, 9));
    process.stderr.write(`${token.slice(9)} stderr echo\n`);
    await new Promise((resolve) =>
      process.stdout.write("stdout callback complete\n", resolve),
    );
    await new Promise((resolve) =>
      process.stderr.write("stderr callback complete\n", resolve),
    );
    expect(body).toBe("different response");
  } finally {
    await server.close();
  }
});

test("failed assertion on echoed API header", async ({ authContexts }) => {
  const token = JSON.parse(process.env.E2E_AUTH_TOKENS).owner;
  const server = await serverFor((request, response) => {
    response.setHeader("x-echoed-credential", token);
    response.end("response");
  });
  try {
    const identity = await authContexts.owner(server.origin);
    const response = await identity.api.get("/echo");
    expect(response.headers()["x-echoed-credential"] === token).toBe(true);
    expect(response.headers()["x-echoed-credential"]).toBe("different header");
  } finally {
    await server.close();
  }
});

test("failed assertion with echoed response as expected value", async ({
  authContexts,
}) => {
  const token = JSON.parse(process.env.E2E_AUTH_TOKENS).owner;
  const server = await serverFor((request, response) => {
    response.end(`response prefix ${token} response suffix`);
  });
  try {
    const identity = await authContexts.owner(server.origin);
    const response = await identity.api.get("/echo");
    const body = await response.text();
    expect(body.includes(token)).toBe(true);
    expect("different response").toBe(body);
  } finally {
    await server.close();
  }
});
