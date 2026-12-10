# Eleventy documentation site proof of concept

This experiment builds a static site from the repository root README and `docs/testing.md` without editing or copying those source documents into the project. It is not the final publishing contract or a deployment.

**Contents:** [Build and preview](#build-and-preview) | [Rendering and limitations](#rendering-and-limitations)

## Build and preview

Run these commands from the repository root:

```sh
mise run --raw in-devcontainer docs-eleventy pnpm build
mise run --raw in-devcontainer docs-eleventy pnpm exec pagefind --site _site --serve
```

The build writes `docs-eleventy/_site`. Pagefind's server prints its local URL inside the devcontainer; forward its port to access it from the workstation. For a site mounted under `/manual/`, build with `mise run --raw in-devcontainer docs-eleventy env SITE_BASE=/manual/ pnpm build` and serve the output at that same path. `SITE_BASE` defaults to `/` and must start and end with `/`.

Run `mise run --raw in-devcontainer docs-eleventy test` to exercise Markdown rendering and the Chromium smoke tests for both base paths.

## Rendering and limitations

Eleventy uses Markdown-it with HTML enabled for these trusted repository sources and Markdown-it Anchor with GitHub-style heading IDs. Tables, fenced code, lists, links and raw HTML are supported. The shared `design/src/design.css` is compiled with this project's dependencies; the sources remain unchanged. Mermaid fenced code blocks render client-side as diagrams; the home page uses the example in `fixtures/mermaid.md`. Pagefind indexes the rendered content of both pages and provides static search.

The two source paths and navigation entries are explicit for the experiment. Source links and local assets are not translated or copied; links to other repository files can therefore be broken in this standalone site. Front matter discovery, link validation, asset handling and deployment are deferred. The shared dark-mode link color has approximately 3.05:1 contrast against the page background, below the 4.5:1 target for normal text.
