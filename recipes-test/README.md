---
publish: true
eleventyNavigation:
  key: recipes-test
  parent: "Projects: Testing"
---

# `recipes-test`

Integration tests for the recipes service, implemented with [Rest-Assured](https://rest-assured.io/) and [JUnit 5](https://junit.org/junit5/).

Run the tests against a ready, disposable development stack:

```sh
mise run integration-tests -- --development recipes-test
```

The Surefire report is retained under `target/`.

## Related documents

- [Tested project: `recipes`](../recipes/README.md)
- [Project overview](../docs/projects.md)
- [Testing policy](../docs/guides/testing.md)
