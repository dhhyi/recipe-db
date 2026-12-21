---
publish: true
eleventyNavigation:
  key: images
  parent: "Projects: Backend"
---

# `images`

Image server for recipe-db, implemented in [Nim](https://nim-lang.org/) using [Jester](https://github.com/dom96/jester) and [Pixie](https://github.com/treeform/pixie).

## API

Normal client data operations go through GraphQL; the REST data endpoints are internal. Public images are served directly under `/public/`. See [Image handling](../docs/guides/image-handling.md) for the image and collection contracts.

| Route | Description |
| --- | --- |
| `POST /images/:recipeId` | Upload an image with an optional crop. |
| `GET /images/:recipeId/meta` | Read the ordered image collection. |
| `GET /images/:recipeId/meta/0` | Read the default image. |
| `PUT /images/:recipeId/order` | Reorder the image collection. |
| `DELETE /images/:recipeId/:imageId` | Remove an image from the collection. |
| `DELETE /images/:recipeId` | Delete all image data for one recipe. |
| `DELETE /images` or `DELETE /images/` | Delete all image data in testing mode only. |
| `GET /public/:file` | Serve a published PNG. |
| `GET /health` | Returns `204`. |

## Configuration

| Variable | Default | Description |
| --- | --- | --- |
| `PORT` | `8000` | Port to listen on. |
| `DATA_LOCATION` | `public` | Persistent image data directory. |
| `MAX_UPLOAD_BYTES` | `10485760` | Rejected request bodies above this size. |
| `MAX_PIXELS` | `40000000` | Rejected images above this pixel count. |
| `MODE` | `production` | Runtime mode: `production`, `testing` or `backup`. Empty or unsupported values fail startup. |
| `VERBOSE` | unset | Set to `true` for info level logging. |

## Testing

Integration testing uses [Hurl](https://hurl.dev/). Run project-local tests with `mise run --raw in-devcontainer images test`.

## Related documents

- [Project overview](../docs/projects.md)
- [`images-test` suite](../images-test/README.md)
- [Image handling](../docs/guides/image-handling.md)
- [API errors](../docs/guides/api-errors.md)
- [Contributor checks, tests and formatting](../CONTRIBUTING.md#project-checks-tests-and-formatting)
