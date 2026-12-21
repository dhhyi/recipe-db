---
publish: true
eleventyNavigation:
  key: tags-test
  parent: "Projects: Testing"
---

# `tags-test`

Integration tests for the tags service, implemented in [Groovy](https://groovy-lang.org/) with [Spock](https://spockframework.org/) and [REST Assured](https://rest-assured.io/).

Run the integration tests through VS Code tasks inside the project's devcontainer against a ready, disposable development stack. The tests delete all existing tags and recipe-tag assignments before each test.

## Related documents

- [Tested project: `tags`](../tags/README.md)
- [Project overview](../docs/projects.md)
- [Testing policy](../docs/guides/testing.md)
