import { expect, test as base } from "@playwright/test";

const mockServer = process.env.GRAPHQL_MOCK_URL || "http://graphql-mock:4100";

async function postJson(request, path, data) {
  return request.post(`${mockServer}${path}`, { data });
}

async function withMockSession(request, use) {
  const created = await postJson(request, "/__mock/sessions", {});
  const body = await created.text();
  expect(created.status(), body).toBe(201);
  const { id } = JSON.parse(body);
  const path = `/__mock/sessions/${encodeURIComponent(id)}`;
  const errors = [];
  try {
    await use({
      id,
      add: async (expectations) => {
        const response = await postJson(request, `${path}/expectations`, {
          expectations: expectations.map((expectation) =>
            expectation.operationName === "BrowseSearch"
              ? {
                  ...expectation,
                  variables: {
                    tagId: "",
                    includeTag: false,
                    ...expectation.variables,
                  },
                }
              : expectation,
          ),
        });
        const details = await response.text();
        expect(response.status(), details).toBe(201);
      },
    });
  } catch (error) {
    errors.push(error);
  } finally {
    try {
      const verification = await postJson(request, `${path}/verify`, {});
      const details = await verification.text();
      expect(verification.status(), details).toBe(200);
    } catch (error) {
      errors.push(error);
    }
    try {
      const deletion = await request.delete(`${mockServer}${path}`);
      const details = await deletion.text();
      expect(deletion.status(), details).toBe(204);
    } catch (error) {
      errors.push(error);
    }
  }
  if (errors.length)
    throw new AggregateError(errors, "GraphQL mock session failed");
}

async function withMockContext(
  context,
  session,
  baseURL,
  extraHTTPHeaders,
  use,
) {
  const errors = [];
  try {
    await context.addCookies([
      {
        name: "recipe_db_mock_session",
        value: session.id,
        url: new URL(baseURL).origin,
      },
      {
        name: "recipe_db_mock_session",
        value: session.id,
        url: "http://browse:3000",
      },
    ]);
    await context.setExtraHTTPHeaders({
      ...extraHTTPHeaders,
      "Cache-Control": "no-cache, no-store",
    });
    await use(context);
  } catch (error) {
    errors.push(error);
  } finally {
    try {
      await context.close();
    } catch (error) {
      errors.push(error);
    }
  }
  if (errors.length) throw new AggregateError(errors, "Browser context failed");
}

const test = base.extend({
  graphqlMocks: [
    async ({ request }, use) => withMockSession(request, use),
    { auto: true },
  ],
  context: async ({ context, graphqlMocks, baseURL, extraHTTPHeaders }, use) =>
    withMockContext(context, graphqlMocks, baseURL, extraHTTPHeaders, use),
});

export { expect, test, withMockContext, withMockSession };
