---
publish: true
eleventyNavigation:
  key: images-test
  parent: "Projects: Testing"
---

# `images-test`

Integration tests for the images service, implemented in [Hurl](https://hurl.dev/).

The images service is reached on two Traefik entrypoints, so the tests use two variables: `REST_API` for `/images` on `rest-internal` and `WEB_API` for `/public` on `web`.

Thumbnail dimensions are asserted on the raw PNG bytes. After the 8 byte signature the IHDR chunk follows, whose payload starts with width and height as 32 bit big endian integers, so a single `bytes startsWith hex,...;` covers both.

Run this suite against a ready development stack with `mise run integration-tests -- --development images-test`.

## Related documents

- [Tested project: `images`](../images/README.md)
- [Project overview](../docs/projects.md)
- [Testing policy](../docs/guides/testing.md)
