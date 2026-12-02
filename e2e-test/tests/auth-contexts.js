import { request as apiRequest } from "@playwright/test";

const API_METHODS = ["delete", "fetch", "get", "head", "patch", "post", "put"];

export async function createAuthIdentity(
  browser,
  identity,
  token,
  appOrigin,
  contextOptions = {},
) {
  const origin = new URL(appOrigin).origin;
  const browserContext = await browser.newContext(contextOptions);
  if (token) {
    await browserContext.addCookies([
      {
        name: "recipe_db_test_auth",
        value: token,
        url: origin,
        httpOnly: true,
        secure: new URL(origin).protocol === "https:",
        sameSite: "Lax",
      },
    ]);
  }

  let apiContext;
  try {
    apiContext = await apiRequest.newContext({
      baseURL: origin,
      maxRedirects: 0,
    });
  } catch (error) {
    await browserContext.close();
    throw error;
  }
  let closed = false;
  const api = Object.fromEntries(
    API_METHODS.map((method) => [
      method,
      (url, options = {}) => {
        const headers = new Headers(options.headers);
        headers.delete("authorization");
        if (new URL(url, origin).origin === origin && token) {
          headers.set("authorization", "Bearer " + token);
        }
        return apiContext[method](url, {
          ...options,
          headers: Object.fromEntries(headers),
          maxRedirects: 0,
        });
      },
    ]),
  );

  return {
    identity,
    api,
    browserContext,
    async close() {
      if (closed) return;
      closed = true;
      await Promise.all([apiContext.dispose(), browserContext.close()]);
    },
  };
}
