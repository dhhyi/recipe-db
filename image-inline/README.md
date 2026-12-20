---
publish: true
eleventyNavigation:
  key: image-inline
  parent: "Projects: Backend"
---

# `image-inline`

Convert an image URL to a data URL. Implemented in [Haskell](https://www.haskell.org/) using [Scotty](https://hackage.haskell.org/package/scotty) for the REST API.

`GET /image-inline/?url=<image-url>` returns the image as a data URL.

## Related documents

- [Project overview](../docs/projects.md)
- [`image-inline-test` suite](../image-inline-test/README.md)
- [API errors](../docs/guides/api-errors.md)
