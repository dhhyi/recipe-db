---
publish: true
eleventyNavigation:
  key: ratings-test
  parent: "Projects: Testing"
---

# `ratings-test`

Integration tests for the ratings service, implemented in [Karate](https://www.karatelabs.io/).

This suite deletes existing ratings. Run it against a ready, disposable development stack with `mise run integration-tests -- --development ratings-test`.

## Related documents

- [Tested project: `ratings`](../ratings/README.md)
- [Project overview](../docs/projects.md)
- [Testing policy](../docs/guides/testing.md)
