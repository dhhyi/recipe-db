import assert from "node:assert/strict";
import test from "node:test";
import { renderMarkdown } from "../eleventy.config.js";

test("renders Mermaid fences safely and leaves other code fences intact", () => {
  const html = renderMarkdown(
    "```mermaid\ngraph LR\n    A --> B\n    B --> <script>\n```\n\n```js\nconst a = 1;\n```",
  );
  assert.ok(html.includes('<pre class="mermaid">graph LR\n    A --&gt; B'));
  assert.ok(html.includes("B --&gt; &lt;script&gt;"));
  assert.ok(html.includes('<code class="language-js">'));
});

test("assigns unique GitHub-style heading IDs separately for each document", () => {
  const input = "# Repeated\n\n# Repeated\n\n# Repeated-1\n\n# Repeated\n";
  const ids = (html) =>
    Array.from(html.matchAll(/<h1 id="([^"]+)"/g), (match) => match[1]);
  assert.deepEqual(ids(renderMarkdown(input)), [
    "repeated",
    "repeated-1",
    "repeated-1-1",
    "repeated-2",
  ]);
  assert.deepEqual(ids(renderMarkdown(input)), [
    "repeated",
    "repeated-1",
    "repeated-1-1",
    "repeated-2",
  ]);
});
