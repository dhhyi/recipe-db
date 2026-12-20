---
publish: true
eleventyNavigation:
  key: inspirations
  parent: "Projects: Backend"
---

# `inspirations`

Stores recipe inspiration links. Implemented in [Lua](https://www.lua.org/) using [Milua](https://github.com/MiguelMJ/Milua) for the REST API.

## API

Normal client data operations go through GraphQL; these REST endpoints are internal.

- `GET /inspirations/:recipeId`: read a recipe's inspiration links.
- `PUT /inspirations/:recipeId`: replace a recipe's inspiration links with a JSON array of URLs.
- `DELETE /inspirations/:recipeId`: delete a recipe's inspiration links.

## Related documents

- [Project overview](../docs/projects.md)
- [`inspirations-test` suite](../inspirations-test/README.md)
- [API errors](../docs/guides/api-errors.md)
