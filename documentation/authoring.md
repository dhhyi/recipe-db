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

Use ordinary relative links in Markdown and Mermaid `click` links. Published pages link to the site; other files and directories link to the repository's default branch on GitHub. Referenced local images are included in the site. The build checks local targets and anchors in published pages. External links are not checked during normal builds.

## Building and checking links

Run these commands in the documentation project's devcontainer:

```sh
pnpm build
pnpm check:external
```

The build writes static files to `_site`. The optional external check uses the links found by the most recent build; network failures or remote blocking can cause it to report failures.
