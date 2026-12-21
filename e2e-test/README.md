---
publish: true
eleventyNavigation:
  key: e2e-test
  parent: "Projects: Testing"
---

# `e2e-test`

Real-stack end-to-end tests using [Playwright](https://playwright.dev/) to verify cross-application journeys and integration between the frontends and services.

Start the testing stack, then run tests through the devcontainer:

```sh
mise run dev-up
mise run --raw in-devcontainer e2e-test integration
```

## Related documents

- Tested projects:
  - [`browse` project](../browse/README.md)
  - [`documentation` project](../documentation/README.md)
  - [`design` project](../design/README.md)
  - [`recipes-edit` project](../recipes-edit/README.md)
  - [`images-edit` project](../images-edit/README.md)
- [Project overview](../docs/projects.md)
- [Testing policy](../docs/guides/testing.md)
