---
publish: true
eleventyNavigation:
  key: search
  parent: "Projects: API & Infrastructure"
---

# `search`

Provides recipe and tag search using [Zig](https://ziglang.org/) and [Typesense](https://typesense.org/). Its indexes are derived from data accessed through GraphQL; they are not the source of truth.

The private REST API provides `POST /search` for recipe search, `POST /search/tags` for tag search, `GET /search/schema` for the recipe index schema, and rebuild and status endpoints. Normal clients use GraphQL, not this API directly.

Recipe search accepts a flat object of Typesense options. It returns `hits`, `facetCounts`, `found`, `outOf`, `page`, `perPage` and boolean `searchCutoff`; each hit has `id`, `name`, `ratingAverage`, `ratingCount`, `tagIds` and nullable `thumbnailUrl`. The hit projection is fixed. Missing or invalid cutoff metadata fails the request rather than hiding incomplete results.

The defaults are `query_by=name,tag_names,method,ingredients` and `num_typos=2`. With the default search fields, three-value `num_typos`, `prefix`, `infix` and `query_by_weights` options retain their name/method/ingredients positions; a tag default is inserted, or the method weight for `query_by_weights`. Explicit `query_by` and four-value lists pass through unchanged.

Tag search accepts a string `query`, optional `excludedTagIds`, and an optional `mode` (`automatic`, `prefix`, or `infix`), returning ranked tag IDs. Errors use RFC 9457 Problem Details.

After changing GraphQL operations or the schema, synchronize and regenerate the search operations with `mise run sync` and `mise run --raw in-devcontainer search generate`.

## Related documents

- [Project overview](../docs/projects.md)
- [`search-test` suite](../search-test/)
- [Search and indexing guide](../docs/guides/search.md)
- [Search recovery cookbook](../docs/cookbooks/search-recovery.md)
