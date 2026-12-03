import { expect, test } from "./graphql-mocks.js";

test("installs session and cache headers before browser requests", async ({
  page,
  graphqlMocks,
}) => {
  let headers;
  await page.route("**/fixture-probe", async (route) => {
    headers = await route.request().allHeaders();
    await route.fulfill({ status: 200, body: "ok" });
  });
  await page.goto("/fixture-probe");
  expect(headers.cookie).toContain(`recipe_db_mock_session=${graphqlMocks.id}`);
  expect(headers["cache-control"]).toBe("no-cache, no-store");
});
