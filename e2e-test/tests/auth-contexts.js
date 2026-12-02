import { createPrivateApi } from "./private-api.js";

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
    apiContext = await createPrivateApi(origin, token);
  } catch (error) {
    await browserContext.close();
    throw error;
  }
  let closed = false;

  return {
    identity,
    api: apiContext.api,
    browserContext,
    async close() {
      if (closed) return;
      closed = true;
      await Promise.all([apiContext.close(), browserContext.close()]);
    },
  };
}
