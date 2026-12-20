---
publish: true
eleventyNavigation:
  key: search-test
  parent: "Projects: Testing"
---

# `search-test`

Integration tests for recipe and tag search, implemented in [Python](https://www.python.org/) with [Behave](https://behave.readthedocs.io/).

Prepare the [local test identities](../docs/browser-authentication.md#local-credential-free-and-token-identities) before starting a disposable development stack, then run `mise run integration-tests -- --development search-test`. The suite deletes all recipes at startup, rebuilds search indexes and changes test data.

## Related documents

- [Tested project: `search`](../search/README.md)
- [Project overview](../docs/projects.md)
- [Testing policy](../docs/guides/testing.md)
