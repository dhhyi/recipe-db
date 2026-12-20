---
publish: true
eleventyNavigation:
  key: recipes-edit
  parent: "Projects: Frontend"
---

# `recipes-edit`

Recipe creation and editing application, implemented in [ClojureScript](https://clojurescript.org/) with [Reagent](https://github.com/reagent-project/reagent), [re-frame](https://github.com/day8/re-frame), and [re-graph](https://github.com/oliyh/re-graph).

`/edit/new` creates a recipe and `/edit/:id` edits an existing recipe. Browser queries and mutations go through GraphQL at `/graphql`.

## Related documents

- [Project overview](../docs/projects.md)
- [`recipe-edit-test` suite](../recipe-edit-test/README.md)
- [`e2e-test` suite](../e2e-test/README.md)
- [Shared styling](../docs/guides/shared-styling.md)
- [API errors](../docs/guides/api-errors.md)
