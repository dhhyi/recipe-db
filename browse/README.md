---
publish: true
eleventyNavigation:
  key: browse
  parent: "Projects: Frontend"
---

# `browse`

The `browse` frontend serves recipe browsing, discovery and detail pages.

Implemented using [Go](https://go.dev/), [templ](https://templ.guide/) for type-safe HTML templates and [htmx](https://htmx.org/) for server-driven interactivity without a custom client-side controller.

The frontend pages are annotated with HTML microdata for better SEO and structured data support. (i.e. using [Recipe](https://schema.org/Recipe), [AggregateRating](https://schema.org/AggregateRating), ...)

## Related documents

- [Project overview](../docs/projects.md)
- [Browse caching guide](../docs/guides/browse-caching.md)
- [Search and indexing guide](../docs/guides/search.md)
- [Shared styling guide](../docs/guides/shared-styling.md)
- [`browse-test` suite](../browse-test/README.md)
- [`e2e-test` suite](../e2e-test/README.md)
