import { createServer } from "node:http";
import { test, expect } from "../tests/fixtures.js";

test.use({ trace: "off", resetApplicationData: false });

async function listen(handler, host = "127.0.0.1") {
  const server = createServer(handler);
  await new Promise((resolve) => server.listen(0, host, resolve));
  const { port } = server.address();
  return {
    origin: `http://${host}:${port}`,
    close: () =>
      new Promise((resolve, reject) => {
        server.close((error) => (error ? reject(error) : resolve()));
      }),
  };
}

test("auth contexts isolate browser cookies and keep API bearer tokens on the app origin", async ({
  authContexts,
  viewport,
  colorScheme,
}) => {
  const summarize = (request) => {
    const cookie = (request.headers.cookie ?? "")
      .split("; ")
      .find((part) => part.startsWith("recipe_db_test_auth="));
    return {
      bearer: authContexts.identifyAuthorization(request.headers.authorization),
      cookie: cookie
        ? authContexts.identifyAuthorization(
            "Bearer " + cookie.slice("recipe_db_test_auth=".length),
          )
        : null,
      serverSession: (request.headers.cookie ?? "").includes(
        "server-session=isolated",
      ),
    };
  };
  const externalRequests = [];
  const external = await listen((request, response) => {
    externalRequests.push(summarize(request));
    response.end("external");
  }, "127.0.0.2");
  const sameHostRequests = [];
  const sameHost = await listen((request, response) => {
    sameHostRequests.push(summarize(request));
    response.end("same host");
  });
  const appRequests = [];
  const app = await listen((request, response) => {
    if (request.url === "/redirect") {
      response.writeHead(302, { location: `${external.origin}/capture` });
      response.end();
      return;
    }
    appRequests.push(summarize(request));
    if (request.url === "/set-cookie") {
      response.setHeader("set-cookie", "server-session=isolated; Path=/");
    }
    response.setHeader("content-type", "text/html");
    response.end("<!doctype html><title>Auth fixture</title>");
  });

  try {
    const anonymous = await authContexts.anonymous(app.origin);
    const memberOne = await authContexts.memberOne(app.origin);
    const memberTwo = await authContexts.memberTwo(app.origin);
    const owner = await authContexts.owner(app.origin);

    for (const [context, identity] of [
      [anonymous, null],
      [memberOne, "memberOne"],
      [memberTwo, "memberTwo"],
      [owner, "owner"],
    ]) {
      const response = await context.api.get(`${app.origin}/capture`);
      expect(response.ok()).toBe(true);
      expect(appRequests.at(-1)).toMatchObject({
        bearer: identity,
        cookie: null,
      });
      const page = await context.browserContext.newPage();
      await page.goto(`${app.origin}/capture`);
      expect(appRequests.at(-1)).toMatchObject({
        bearer: null,
        cookie: identity,
      });
      expect(
        await page.evaluate(() =>
          document.cookie.includes("recipe_db_test_auth="),
        ),
      ).toBe(false);
      await page.close();
    }
    await memberOne.api.get(`${app.origin}/set-cookie`);
    await memberOne.api.get(`${app.origin}/capture`);
    expect(appRequests.at(-1).serverSession).toBe(true);
    await memberTwo.api.get(`${app.origin}/capture`);
    expect(appRequests.at(-1).serverSession).toBe(false);

    const redirected = await memberOne.api.get(`${app.origin}/redirect`);
    expect(redirected.status()).toBe(302);
    await memberOne.api.get(`${external.origin}/capture`);
    expect(externalRequests.at(-1)).toMatchObject({
      bearer: null,
      cookie: null,
    });

    const cookieProperties = (cookie) => ({
      name: cookie.name,
      domain: cookie.domain,
      path: cookie.path,
      expires: cookie.expires,
      httpOnly: cookie.httpOnly,
      secure: cookie.secure,
      sameSite: cookie.sameSite,
    });
    const cookies = await memberOne.browserContext.cookies();
    expect(cookies.map(cookieProperties)).toEqual([
      {
        name: "recipe_db_test_auth",
        domain: "127.0.0.1",
        path: "/",
        expires: -1,
        httpOnly: true,
        secure: false,
        sameSite: "Lax",
      },
    ]);
    expect((await anonymous.browserContext.cookies()).length).toBe(0);

    const memberOnePage = await memberOne.browserContext.newPage();
    await memberOnePage.goto(`${sameHost.origin}/capture`);
    expect(sameHostRequests.at(-1)).toMatchObject({
      bearer: null,
      cookie: "memberOne",
    });
    await memberOnePage.goto(`${app.origin}/redirect`);
    expect(externalRequests.at(-1)).toMatchObject({
      bearer: null,
      cookie: null,
    });

    const port = new URL(sameHost.origin).port;
    const hostOwner = await authContexts.owner(`http://localhost:${port}`);
    const hostPage = await hostOwner.browserContext.newPage();
    await hostPage.goto(`http://localhost:${port}/capture`);
    expect(sameHostRequests.at(-1)).toMatchObject({
      bearer: null,
      cookie: "owner",
    });
    await hostPage.goto(`http://sub.localhost:${port}/capture`);
    expect(sameHostRequests.at(-1)).toMatchObject({
      bearer: null,
      cookie: null,
    });

    const ownerPage = await owner.browserContext.newPage();
    await ownerPage.goto(`${app.origin}/capture`);
    expect(ownerPage.viewportSize()).toEqual(viewport);
    expect(
      await ownerPage.evaluate(
        () => matchMedia("(prefers-color-scheme: dark)").matches,
      ),
    ).toBe(colorScheme === "dark");

    const httpsOwner = await authContexts.owner("https://example.test");
    const httpsCookies = await httpsOwner.browserContext.cookies();
    expect(httpsCookies.map(cookieProperties)).toEqual([
      {
        name: "recipe_db_test_auth",
        domain: "example.test",
        path: "/",
        expires: -1,
        httpOnly: true,
        secure: true,
        sameSite: "Lax",
      },
    ]);
    expect(
      (await httpsOwner.browserContext.cookies("http://example.test")).length,
    ).toBe(0);
  } finally {
    await Promise.all([app.close(), sameHost.close(), external.close()]);
  }
});
