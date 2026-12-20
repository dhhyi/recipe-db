---
publish: true
eleventyNavigation:
  key: recipe-edit-test
  parent: "Projects: Testing"
---

# `recipe-edit-test`

Browser tests for the real Recipes Edit application with isolated GraphQL mocks, implemented in [Playwright](https://playwright.dev/).

With the development stack running, run from the repository root:

```sh
mise run integration-tests -- --development recipe-edit-test
```

Other integration projects can change development data. Selecting this project alone does not reset or seed backend data.

Check the test declarations with:

```sh
mise run --raw in-devcontainer recipe-edit-test check
```

## Related documents

- [Tested project: `recipes-edit`](../recipes-edit/README.md)
- [Project overview](../docs/projects.md)
- [Testing placement and validation policy](../docs/guides/testing.md)
