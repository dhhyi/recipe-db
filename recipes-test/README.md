---
publish: true
eleventyNavigation:
  key: recipes-test
  parent: "Projects: Testing"
---

# `recipes-test`

Integration tests for the recipes service, implemented with [Rest-Assured](https://rest-assured.io/) and [JUnit 5](https://junit.org/junit5/).

Run the tests with:

```sh
mise run integration-tests -- --development recipes-test
```

The standalone job image prefetches Maven dependencies during build and runs the suite offline. Its Surefire report is retained under `target/`.

## Related documents

- [Tested project: `recipes`](../recipes/README.md)
- [Project overview](../docs/projects.md)
- [Testing policy](../docs/guides/testing.md)
