import { cp, mkdir, readFile, rm, writeFile } from "node:fs/promises";
import { spawnSync } from "node:child_process";

function run(command, args) {
  const result = spawnSync(command, args, { stdio: "inherit", shell: false });
  if (result.error) throw result.error;
  if (result.status !== 0) process.exit(result.status ?? 1);
}

await rm("_site", { recursive: true, force: true });
await mkdir(".cache", { recursive: true });
await mkdir("_site/assets", { recursive: true });
await writeFile(
  ".cache/design.css",
  await readFile("../design/src/design.css"),
);
await writeFile(".cache/tailwind-sources.css", '@source "../src";\n');
run("pnpm", ["exec", "eleventy"]);
run("pnpm", [
  "exec",
  "tailwindcss",
  "-i",
  ".cache/design.css",
  "-o",
  "_site/assets/design.css",
]);
run("pnpm", [
  "exec",
  "esbuild",
  "src/mermaid.js",
  "--bundle",
  "--format=esm",
  "--outfile=_site/assets/mermaid.js",
  "--minify",
]);
await cp("src/search.js", "_site/assets/search.js");
await cp("src/pagefind.css", "_site/assets/pagefind.css");
await cp("src/table-scroll.js", "_site/assets/table-scroll.js");
run("pnpm", ["exec", "pagefind", "--site", "_site"]);
