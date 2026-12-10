# Documentation site authoring

This guide explains how to publish repository Markdown on the documentation site. The source files remain usable on GitHub.

**Contents:** [Publishing](#publishing) | [Links and diagrams](#links-and-diagrams) | [Building and checking links](#building-and-checking-links)

## Publishing

Add YAML front matter to a Markdown file:

```yaml
---
publish: true
eleventyNavigation:
  key: Recipes
  parent: Projects
  order: 1
---
```

`key` is a unique navigation label. `parent` refers to another published page's key and is optional; navigation supports at most two levels. `order` is an optional number. A parent page is linked as Overview in its dropdown. Unpublished documents do not appear in navigation.

The root `README.md` becomes `/documentation/`. Other paths retain their repository location without the `.md` suffix, and directory `README.md` files become the directory route. For example, `docs/testing.md` becomes `/documentation/docs/testing/` and `recipes/README.md` becomes `/documentation/recipes/`.

## Links and diagrams

Use ordinary relative links in Markdown and Mermaid `click` links. Published pages link to the site; other files and directories link to the repository's default branch on GitHub. Local embedded images and other assets are not supported. The link check validates local targets and anchors in published pages. External links are checked only when requested.

## Building and checking links

Build in the documentation project's devcontainer:

```sh
pnpm build
```

The build writes static files to `_site`. From the repository root, run `mise run --raw check-documentation-links` to check local links, or add `--external` to check external URLs too. Network failures or remote blocking can cause the external check to report failures. CI runs the local link check before publication.
