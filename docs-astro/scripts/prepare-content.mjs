import { mkdir, readFile, rm, writeFile } from "node:fs/promises";

const output = new URL("../.generated/content/", import.meta.url);
await rm(output, { recursive: true, force: true });
await mkdir(output, { recursive: true });

const mermaid = await readFile(
  new URL("../fixtures/mermaid.md", import.meta.url),
  "utf8",
);
for (const [source, target, title] of [
  ["../../README.md", "index.md", "Recipe DB"],
  ["../../docs/testing.md", "testing.md", "Testing guide"],
]) {
  const markdown = await readFile(new URL(source, import.meta.url), "utf8");
  const example =
    target === "index.md" ? `\n## Mermaid example\n\n${mermaid}` : "";
  await writeFile(
    new URL(target, output),
    `---\ntitle: ${title}\n---\n\n${markdown.replace(/^# [^\n]+\n/, "")}${example}`,
  );
}
