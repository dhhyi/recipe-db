---
publish: true
eleventyNavigation:
  key: recipes
  parent: "Projects: Backend"
---

# `recipes`

Recipe storage service implemented in [Elixir](https://elixir-lang.org/) with [Plug](https://hexdocs.pm/plug/), [Bandit](https://hexdocs.pm/bandit/), and [SQLite](https://sqlite.org/) through [Exqlite](https://hexdocs.pm/exqlite/).

## API

Normal client data operations go through GraphQL; these REST endpoints are internal and listen on port 5000. Recipes are JSON documents identified by UUID v4 IDs.

- `GET /health`
- `GET /recipes`
- `POST /recipes`
- `DELETE /recipes` or `DELETE /recipes/` (only with explicit `MODE=testing`)
- `GET /recipes/:id`
- `PATCH /recipes/:id`
- `DELETE /recipes/:id`

Create requests use `application/json`. Updates implement JSON Merge Patch (RFC 7396) and require `application/merge-patch+json`. Writes trim the recipe name and ingredient name, amount, and unit strings and validate the complete editable document against [`priv/recipe.schema.json`](priv/recipe.schema.json); a patch must also repair any invalid existing values before it can be saved. Existing documents remain unchanged until a successful update.

## Configuration

The database defaults to `db/recipes.sqlite3`. Set `DATA_LOCATION` to change its directory.

## Testing

Run unit tests with:

```sh
mise run --raw in-devcontainer recipes test
```

## Related documents

- [Project overview](../docs/projects.md)
- [`recipes-test` suite](../recipes-test/README.md)
- [API errors](../docs/guides/api-errors.md)
