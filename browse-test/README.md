---
publish: true
eleventyNavigation:
  key: browse-test
  parent: "Projects: Testing"
---

# `browse-test`

Browser tests for Browse, implemented with [Playwright](https://playwright.dev/). They exercise the rendered frontend using controlled GraphQL responses.

Run the integration suite against a ready development stack with `mise run integration-tests -- --development browse-test`. The runner prepares the GraphQL mock routing.

## Related documents

- [Tested project: `browse`](../browse/README.md)
- [Project overview](../docs/projects.md)
- [Testing policy](../docs/guides/testing.md)
