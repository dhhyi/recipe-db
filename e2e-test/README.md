---
publish: true
eleventyNavigation:
  key: e2e-test
  parent: "Projects: Testing"
---

# `e2e-test`

These tests reset shared test data and **must run sequentially**. Keep the existing single-worker Playwright configuration. Do not overlap test invocations, other integration suites, or interactive users against the same testing stack. Otherwise, unexpected behaviour is expected. There is no stack locking; the test configuration prints this warning whenever it is loaded.

Start the testing stack, then run tests through the devcontainer:

```sh
mise run dev-up
mise run --raw in-devcontainer e2e-test integration
```

For browser history checks after a full-page link, wait for the destination URL to load and its main content to appear before calling `page.goBack()`. A completed click alone can precede the new document loading and race Chromium's navigation-history session.

## Related documents

- Tested projects: [`browse` project](../browse/README.md), [`documentation` project](../documentation/README.md), [`design` project](../design/README.md), [`recipes-edit` project](../recipes-edit/README.md), [`images-edit` project](../images-edit/README.md)
- [Project overview](../docs/projects.md)
- [Testing policy](../docs/guides/testing.md)
