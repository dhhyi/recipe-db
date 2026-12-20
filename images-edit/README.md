---
publish: true
eleventyNavigation:
  key: images-edit
  parent: "Projects: Frontend"
---

# `images-edit`

The ordered thumbnail gallery and single-file crop editor are implemented in [Elm](https://elm-lang.org/) using [elm-graphql](https://github.com/dillonkearns/elm-graphql). Images can be deleted individually from the gallery after native confirmation; the gallery reloads the authoritative order. Saving closes the crop editor and reloads the gallery.

## Related documents

- [Project overview](../docs/projects.md)
- [`e2e-test` suite](../e2e-test/README.md)
