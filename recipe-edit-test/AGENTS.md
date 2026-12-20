# Recipe editor browser-test agent instructions

Follow the [testing guide](../docs/guides/testing.md) for test placement and validation.

- Import `test` and `expect` from the project's `fixtures.js`, not directly from Playwright.
- For new tests, declare `graphqlMocks` and `identityHtml` in an adjacent `<test>.mocks.js`. Keep responses test-specific; do not introduce shared default responses or a shared mock catalogue.
- Register array-valued mocks with the fixture-definition wrapper:

  ```js
  test.use({ graphqlMocks: [graphqlMocks, { scope: "test" }], identityHtml });
  ```

- Match mocked GraphQL operation names and variables to the requests. When supplying `query`, match the operation document too.
- Supply `MyCapabilities` for editor startup, plus `ServiceOnline` for the new-recipe route or `RecipeById` for the edit route. Supply test-specific `identityHtml` for identity requests.
- For tests that leave the editor, supply a test-specific `returnDocument` rather than allowing Browse to make server-side GraphQL requests.
- Do not use Playwright's API request context for backend requests; it bypasses the browser mock routing.
