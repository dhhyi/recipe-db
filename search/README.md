---
publish: true
eleventyNavigation:
  key: search
  parent: "Projects: API & Infrastructure"
---

# `search`

Provides recipe and tag search using [Zig](https://ziglang.org/) and [Typesense](https://typesense.org/). Its indexes are derived from data accessed through GraphQL; they are not the source of truth.

The private REST API provides `POST /search` for recipe search, `POST /search/tags` for tag search, `GET /search/schema` for the recipe index schema, and rebuild and status endpoints. Normal clients use GraphQL, not this API directly.

## Related documents

- [Project overview](../docs/projects.md)
- [`search-test` suite](../search-test/README.md)
- [Search and indexing guide](../docs/guides/search.md)
- [Search recovery cookbook](../docs/cookbooks/search-recovery.md)
- [API errors](../docs/guides/api-errors.md)
