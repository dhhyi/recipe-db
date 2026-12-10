# Astro and Starlight documentation proof of concept

This prototype renders the repository's root `README.md` and `docs/testing.md` without editing either source. It also demonstrates Mermaid and Starlight's Pagefind search.

Run commands from the repository root in the project devcontainer:

```fish
mise run --raw in-devcontainer docs-astro pnpm dev
mise run --raw in-devcontainer docs-astro pnpm build
mise run --raw in-devcontainer docs-astro pnpm test
```

`pnpm dev` serves port 4321. Search is built only in production builds. The tests install Chromium and its system dependencies. To build for a subpath, run `mise run --raw in-devcontainer docs-astro env DOCS_BASE=/preview/ pnpm build`; serve `dist/` at `/preview/`.

The preparation step copies the two Markdown sources into `.generated/content`, adding Starlight frontmatter and removing their first heading because Starlight renders the page title. Restart the dev server to pick up source changes. The prototype intentionally does not rewrite repository links or provide deployment configuration; many links therefore do not resolve within this two-page site.

Astro's Sätteri Markdown renderer supports GitHub-flavored Markdown, including tables, lists and fenced code; Starlight adds heading anchors and syntax highlighting. The Mermaid integration renders the fenced example from `fixtures/mermaid.md` on the home page as a client-side diagram.
