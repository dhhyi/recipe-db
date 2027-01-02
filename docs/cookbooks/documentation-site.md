---
publish: true
eleventyNavigation:
  key: Documentation site
  parent: "Cookbooks: Development"
  order: 1
---

# Documentation site cookbook

This cookbook explains how to publish repository Markdown on the documentation site. The source files remain usable on GitHub.

## Contents

1. [Publish an existing document](#publish-an-existing-document)
   1. [Choose the page](#1-choose-the-page)
   2. [Opt in to publishing](#2-opt-in-to-publishing)
   3. [Check local links](#3-check-local-links)
2. [Links and diagrams](#links-and-diagrams)
3. [Build and serve the site](#build-and-serve-the-site)
   1. [Enter the documentation project](#1-enter-the-documentation-project)
   2. [Build](#2-build)
   3. [Rebuild after a change](#3-rebuild-after-a-change)
4. [Recover from publication failures](#recover-from-publication-failures)

## Publish an existing document

### 1. Choose the page

Choose the repository Markdown file that is the dedicated source for the reader-facing document. Update the source instead of creating a published copy.

### 2. Opt in to publishing

Add YAML front matter at the start of the Markdown file:

```yaml
---
publish: true
eleventyNavigation:
  key: my-project
  parent: "Projects: Backend"
  order: 1
---
```

`key` is a unique navigation label. Guide pages use `"Guides: Development"`, `"Guides: Frontend"`, `"Guides: Architecture & APIs"`, or `"Guides: Operations"`. Cookbook pages use `"Cookbooks: Development"` or `"Cookbooks: Operations"`. Project pages use `"Projects: Frontend"`, `"Projects: Backend"`, `"Projects: API & Infrastructure"`, or `"Projects: Testing"`; categories appear without their prefix. Guides, Cookbooks and Projects support three navigation levels. `order` is an optional number. The Projects overview is linked as Overview in its dropdown. Unpublished documents do not appear in navigation.

Published pages show breadcrumbs above their title using this hierarchy, except on Home and the Projects overview. Home is omitted from trails, categories without a page remain unlinked, and the current document is unlinked. Breadcrumbs are generated automatically; do not add them to source Markdown.

The root `README.md` is published automatically as Home and does not need front matter.

The root `README.md` becomes `/documentation/`. Other paths retain their repository location without the `.md` suffix, and directory `README.md` files become the directory route. For example, `docs/guides/testing.md` becomes `/documentation/docs/guides/testing/` and `recipes/README.md` becomes `/documentation/recipes/`.

### 3. Check local links

Use ordinary relative links for repository targets. Check the source on GitHub and run:

```sh
mise run --raw check-documentation-links
```

A successful check reports no missing local targets or invalid published-page anchors. Stop and repair a reported link before publication.

For an explicit external-link check:

```sh
mise run --raw check-documentation-links --external
```

Network failures or remote blocking can produce external-check failures. Do not run this check automatically as part of normal builds or CI.

## Links and diagrams

Use the same relative-link format in Mermaid `click` links. Published pages link to the site; other files and directories link to the repository's default branch on GitHub. Local JPEG, PNG and WebP images in `docs/assets/` can be embedded using relative Markdown image links. Other local embedded assets are not supported.

## Build and serve the site

### 1. Enter the documentation project

Open the documentation project's devcontainer or run project commands through the repository devcontainer task.

### 2. Build

```sh
mise run --raw in-devcontainer documentation pnpm build
```

Confirm that the command completes and writes static files to `_site`.

### 3. Rebuild after a change

In the devcontainer, saving Markdown, templates or scripts rebuilds and publishes the site. After deleting or renaming files, run:

```sh
mise run --raw in-devcontainer documentation pnpm publish:dev
```

Confirm that the old route is removed and the new route is served. The devcontainer serves the site at `/documentation/` on port 80.

## Recover from publication failures

- Missing local target: add or restore the target, or replace the broken link with the correct repository-relative link.
- Invalid published-page anchor: add or correct the target heading or section identifier.
- Missing navigation key or invalid parent: set a unique key and an existing published parent.
- Deleted or renamed route: rebuild and run `mise run --raw in-devcontainer documentation pnpm publish:dev`, then verify the old route is no longer served.
