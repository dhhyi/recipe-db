---
publish: true
eleventyNavigation:
  key: search-test
  parent: "Projects: Testing"
---

# `search-test`

Integration tests for recipe and tag search, implemented in [Python](https://www.python.org/) with [Behave](https://behave.readthedocs.io/).

Prepare local test identities with `mise run create-auth-test-fixture`; see [development identities](../docs/guides/authentication-and-authorization.md#development-identities) for the shared-role behavior. Then start a disposable development stack and run `mise run integration-tests -- --development search-test`. The suite deletes all recipes at startup, rebuilds search indexes and changes test data.

## Related documents

- [Tested project: `search`](../search/README.md)
- [Project overview](../docs/projects.md)
- [Testing policy](../docs/guides/testing.md)
