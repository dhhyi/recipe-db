---
publish: true
eleventyNavigation:
  key: link-extract
  parent: "Projects: Backend"
---

# `link-extract`

Extracts favicon, title, description and canonical link of a URL.

Implemented in [Crystal](https://crystal-lang.org/) using the standard HTTP, XML, and JSON libraries.

`GET /link-extract?url=<url>` returns the extracted metadata. This REST endpoint is internal; normal client data operations go through GraphQL.

## Related documents

- [Project overview](../docs/projects.md)
- [`link-extract-test` suite](../link-extract-test/README.md)
- [API errors](../docs/guides/api-errors.md)
