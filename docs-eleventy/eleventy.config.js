import { readFileSync } from "node:fs";
import { slug } from "github-slugger";
import MarkdownIt from "markdown-it";
import markdownItAnchor from "markdown-it-anchor";

const markdown = new MarkdownIt({ html: true }).use(markdownItAnchor, {
  slugify: slug,
});
const renderFence = markdown.renderer.rules.fence;
markdown.renderer.rules.fence = (tokens, index, options, env, renderer) => {
  const token = tokens[index];
  if (token.info.trim().split(/\s+/)[0] === "mermaid") {
    return `<pre class="mermaid">${markdown.utils.escapeHtml(token.content)}</pre>\n`;
  }
  return renderFence(tokens, index, options, env, renderer);
};
markdown.renderer.rules.table_open = () =>
  '<div class="overflow-auto" role="region" aria-label="Scrollable table" tabindex="0"><table>\n';
markdown.renderer.rules.table_close = () => "</table></div>\n";

export function renderMarkdown(source) {
  return markdown.render(source);
}

const sources = {
  home: "../README.md",
  testing: "../docs/testing.md",
  mermaid: "fixtures/mermaid.md",
};

export default function (eleventyConfig) {
  eleventyConfig.addFilter("sourceMarkdown", (source) =>
    renderMarkdown(readFileSync(sources[source], "utf8")),
  );
  eleventyConfig.addGlobalData("base", () => {
    const value = process.env.SITE_BASE || "/";
    if (!/^\/(?:[A-Za-z0-9._~-]+\/)*$/.test(value)) {
      throw new Error("SITE_BASE must be an absolute path ending in /");
    }
    return value;
  });
  return {
    dir: { input: "src", output: "_site" },
    pathPrefix: process.env.SITE_BASE || "/",
  };
}
