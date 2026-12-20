---
publish: true
eleventyNavigation:
  key: ratings
  parent: "Projects: Backend"
---

# `ratings`

Stores per-user recipe ratings and provides averages. Implemented in [Io](https://iolanguage.org/) using WebAssembly run by [Wasmtime](https://wasmtime.dev/), with [Apache CGI](https://httpd.apache.org/docs/2.4/howto/cgi.html) serving application requests.

## API

Normal client data operations go through GraphQL; these REST endpoints are internal.

- `GET /ratings`: list recipe rating averages.
- `GET /ratings/:recipeId`: read a recipe's average, or a user's rating with the `userId` query parameter.
- `PUT /ratings/:recipeId`: set a user's rating from 1 to 5 using the `rating` and `userId` form fields.
- `DELETE /ratings/:recipeId`: delete a user's rating using the `userId` query parameter.

## Related documents

- [Project overview](../docs/projects.md)
- [`ratings-test` suite](../ratings-test/README.md)
- [API errors](../docs/guides/api-errors.md)
