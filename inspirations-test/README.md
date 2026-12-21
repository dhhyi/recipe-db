---
publish: true
eleventyNavigation:
  key: inspirations-test
  parent: "Projects: Testing"
---

# `inspirations-test`

Integration tests for the inspirations service, implemented in [Venom](https://github.com/ovh/venom) with [Tavern Executor](https://github.com/intercloud/venom/tree/executor-tavern/executors/tavern).

Run this suite against a ready development stack with `mise run integration-tests -- --development inspirations-test`.

## Related documents

- [Tested project: `inspirations`](../inspirations/README.md)
- [Project overview](../docs/projects.md)
- [Testing policy](../docs/guides/testing.md)
