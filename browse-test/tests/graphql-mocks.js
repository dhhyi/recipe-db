import { expect, test as base } from "@playwright/test";

const mockServer = process.env.GRAPHQL_MOCK_URL || "http://graphql-mock:4100";

async function postJson(request, path, data) {
  return request.post(`${mockServer}${path}`, { data });
}

const test = base.extend({
  graphqlMocks: async ({ request }, use) => {
    const reset = await postJson(request, "/__mock/reset", {});
    expect(reset.status()).toBe(204);
    try {
      await use({
        add: async (expectations) => {
          const response = await postJson(request, "/__mock/expectations", {
            expectations,
          });
          const body = await response.text();
          expect(response.status(), body).toBe(201);
        },
      });
    } finally {
      const verification = await postJson(request, "/__mock/verify", {});
      const details = await verification.text();
      expect(verification.status(), details).toBe(200);
    }
  },
});

export { expect, test };
