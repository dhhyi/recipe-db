---
publish: true
eleventyNavigation:
  key: tags
  parent: "Projects: Backend"
---

# `tags`

Stores categorized recipe tags and their assignments. Implemented in [OCaml](https://ocaml.org/) using [Dream](https://aantron.github.io/dream/) and [SQLite](https://www.sqlite.org/).

## API

Normal client data operations go through GraphQL; these REST endpoints are internal.

- `GET /tags/categories`: list tag categories.
- `GET /tags`, `POST /tags`: list or create tags.
- `GET /tags/:tagId`, `DELETE /tags/:tagId`: read or delete a tag.
- `GET /tags/recipes/:recipeId`, `PATCH /tags/recipes/:recipeId`: read or update recipe tag assignments.
- `PUT /tags/recipes/:recipeId/assignments/:tagId`, `DELETE /tags/recipes/:recipeId/assignments/:tagId`: add or remove an assignment.

## Related documents

- [Project overview](../docs/projects.md)
- [`tags-test` suite](../tags-test/README.md)
- [API errors](../docs/guides/api-errors.md)
