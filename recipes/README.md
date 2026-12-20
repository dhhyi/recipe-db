---
publish: true
eleventyNavigation:
  key: recipes
  parent: "Projects: Backend"
---

# `recipes`

Recipe storage service implemented in [Elixir](https://elixir-lang.org/) with [Plug](https://hexdocs.pm/plug/), [Bandit](https://hexdocs.pm/bandit/), and [SQLite](https://sqlite.org/) through [Exqlite](https://hexdocs.pm/exqlite/).

Recipes are stored as JSON documents and identified by UUID v4 IDs. Writes validate editable documents against the recipe schema; existing documents are left unchanged until a successful update. The service exposes the following endpoints on port 5000:

- `GET /health`
- `GET /recipes`
- `POST /recipes`
- `DELETE /recipes` or `DELETE /recipes/` (only with explicit `MODE=testing`)
- `GET /recipes/:id`
- `PATCH /recipes/:id`
- `DELETE /recipes/:id`

Create requests use `application/json`. Updates implement JSON Merge Patch (RFC 7396) and require `application/merge-patch+json`. Writes trim the recipe name and ingredient name, amount, and unit strings and validate the complete editable document against [`priv/recipe.schema.json`](priv/recipe.schema.json); a patch must also repair any invalid existing values before it can be saved. Errors use Problem Details (RFC 9457); validation failures include an `errors` array with JSON Pointer locations.

The database defaults to `db/recipes.sqlite3`. Set `DATA_LOCATION` to change its directory.

Run unit tests with:

```sh
mise run in-devcontainer recipes test
```

Integration testing in the [`recipes-test` suite](../recipes-test/README.md) uses [Venom](https://github.com/ovh/venom).

## Related documents

- [Project overview](../docs/projects.md)

Still open: versioning of recipe data and rollback of edits.
