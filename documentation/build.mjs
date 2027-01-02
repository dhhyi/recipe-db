import {
  cp,
  lstat,
  mkdir,
  readFile,
  realpath,
  rm,
  stat,
  writeFile,
} from "node:fs/promises";
import path from "node:path";
import { spawnSync } from "node:child_process";
import { globby, isGitIgnored } from "globby";
import { parseDocument } from "yaml";
import MarkdownIt from "markdown-it";
import anchor from "markdown-it-anchor";
import { slug } from "github-slugger";
import { parseDocument as parseHtml } from "htmlparser2";
import serialize from "dom-serializer";

const args = process.argv.slice(2);
const checkLinks = args.includes("--check-links");
const checkExternal = args.includes("--external");
if (
  args.some((arg) => !["--check-links", "--external"].includes(arg)) ||
  (checkExternal && !checkLinks)
) {
  throw new Error("Usage: node build.mjs [--check-links [--external]]");
}
const root = await realpath(path.resolve(".."));
const prefix = "/documentation/";
const github = "https://github.com/dhhyi/recipe-db/blob/HEAD/";
const external = new Set();
const images = new Set();
const markdown = new MarkdownIt({ html: true }).use(anchor, { slugify: slug });
const fence = markdown.renderer.rules.fence;
markdown.renderer.rules.fence = (tokens, index, options, env, renderer) => {
  const token = tokens[index];
  if (token.info.trim().split(/\s+/)[0] !== "mermaid") {
    return fence(tokens, index, options, env, renderer);
  }
  const links = [];
  token.content.replace(
    /^\s*click\s+([^\s]+)\s+(?:href\s+)?["']([^"']+)["']/gm,
    (_, id, href) => {
      links.push({ id, href });
      return _;
    },
  );
  return `<pre class="mermaid" data-links="${markdown.utils.escapeHtml(JSON.stringify(links))}">${markdown.utils.escapeHtml(token.content)}</pre>\n`;
};
markdown.renderer.rules.table_open = () =>
  '<div class="overflow-auto" role="region" aria-label="Scrollable table" tabindex="0"><table>\n';
markdown.renderer.rules.table_close = () => "</table></div>\n";

function visit(node, callback) {
  if (node.type === "tag") callback(node);
  for (const child of node.children || []) visit(child, callback);
}

function route(source) {
  if (source.toLowerCase() === "readme.md") return "/";
  const name = source.replace(/\.md$/i, "").replace(/(^|\/)README$/i, "");
  return `/${name.replace(/\/$/, "")}/`;
}

function frontmatter(source, text) {
  const opening = text.match(/^\uFEFF?---[ \t]*\r?\n/);
  if (!opening) return { data: {}, body: text };
  const rest = text.slice(opening[0].length);
  const closing = /^---[ \t]*\r?$/m.exec(rest);
  if (!closing) throw new Error(`${source}: unclosed YAML front matter`);
  const document = parseDocument(rest.slice(0, closing.index), {
    uniqueKeys: true,
  });
  if (document.errors.length) {
    throw new Error(
      `${source}: ${document.errors.map((error) => error.message).join("; ")}`,
    );
  }
  const data = document.toJS();
  if (!data || typeof data !== "object" || Array.isArray(data)) {
    throw new Error(`${source}: YAML front matter must be a mapping`);
  }
  return {
    data,
    body: rest.slice(closing.index + closing[0].length).replace(/^\r?\n/, ""),
  };
}

const ignored = await isGitIgnored({ cwd: root });
const isExcluded = (target, directory = false) =>
  target !== "." &&
  target !== "" &&
  (target
    .split("/")
    .some((part) => part === ".git" || part === "node_modules") ||
    ignored(target) ||
    (directory && ignored(`${target}/`)));
const files = await globby("**/*.md", {
  cwd: root,
  gitignore: true,
  dot: true,
  caseSensitiveMatch: false,
  followSymbolicLinks: false,
  ignore: [
    "**/node_modules/**",
    "**/.git/**",
    "documentation/_site/**",
    "documentation/.generated/**",
  ],
});
const pages = new Map();
const keys = new Map();
const routes = new Map();
const navigationGroups = new Map([
  ["Guides", { order: 2 }],
  ["Guides: Development", { title: "Development", parent: "Guides", order: 1 }],
  ["Guides: Frontend", { title: "Frontend", parent: "Guides", order: 2 }],
  [
    "Guides: Architecture & APIs",
    { title: "Architecture & APIs", parent: "Guides", order: 3 },
  ],
  ["Guides: Operations", { title: "Operations", parent: "Guides", order: 4 }],
  ["Cookbooks", { order: 3 }],
  [
    "Cookbooks: Development",
    { title: "Development", parent: "Cookbooks", order: 1 },
  ],
  [
    "Cookbooks: Operations",
    { title: "Operations", parent: "Cookbooks", order: 2 },
  ],
  ["Projects: Frontend", { title: "Frontend", parent: "Projects", order: 1 }],
  [
    "Projects: API & Infrastructure",
    { title: "API & Infrastructure", parent: "Projects", order: 2 },
  ],
  ["Projects: Backend", { title: "Backend", parent: "Projects", order: 3 }],
  ["Projects: Testing", { title: "Testing", parent: "Projects", order: 4 }],
]);
for (const source of files.sort()) {
  const absolute = path.join(root, source);
  if ((await lstat(absolute)).isSymbolicLink()) {
    throw new Error(`${source}: symlinked Markdown sources are not supported`);
  }
  const resolved = await realpath(absolute);
  if (resolved !== root && !resolved.startsWith(`${root}${path.sep}`)) {
    throw new Error(`${source}: Markdown source resolves outside repository`);
  }
  const realRelative = path.relative(root, resolved).split(path.sep).join("/");
  if (isExcluded(source) || isExcluded(realRelative)) {
    throw new Error(
      `${source}: Markdown source resolves to an ignored or private path`,
    );
  }
  const { data: frontmatterData, body } = frontmatter(
    source,
    await readFile(resolved, "utf8"),
  );
  const data =
    source.toLowerCase() === "readme.md"
      ? {
          publish: true,
          eleventyNavigation: { key: "Home", order: 1 },
        }
      : frontmatterData;
  if (data.publish !== true) continue;
  const nav = data.eleventyNavigation;
  if (
    !nav ||
    typeof nav !== "object" ||
    Array.isArray(nav) ||
    typeof nav.key !== "string" ||
    !nav.key.trim() ||
    (nav.parent !== undefined &&
      (typeof nav.parent !== "string" || !nav.parent.trim())) ||
    (nav.order !== undefined &&
      (typeof nav.order !== "number" || !Number.isFinite(nav.order))) ||
    (nav.title !== undefined &&
      (typeof nav.title !== "string" || !nav.title.trim()))
  ) {
    throw new Error(
      `${source}: invalid eleventyNavigation (key required; parent, title and numeric order optional)`,
    );
  }
  if (
    (nav.parent === undefined && !["Home", "Projects"].includes(nav.key)) ||
    (nav.parent !== undefined &&
      nav.parent !== "Projects" &&
      !navigationGroups.has(nav.parent))
  ) {
    throw new Error(
      `${source}: navigation must be Home or Projects, or belong to Guides, Cookbooks, Projects, or a navigation subcategory`,
    );
  }
  if (keys.has(nav.key) || navigationGroups.has(nav.key))
    throw new Error(`${source}: duplicate navigation key ${nav.key}`);
  const url = route(source);
  if (routes.has(url.toLowerCase()))
    throw new Error(
      `${source}: route ${url} collides with ${routes.get(url.toLowerCase())}`,
    );
  if (
    url === "/_find/" ||
    url.startsWith("/_find/") ||
    url === "/_media/" ||
    url.startsWith("/_media/")
  ) {
    throw new Error(
      `${source}: route ${url} collides with a reserved documentation route`,
    );
  }
  const page = { source, body, nav, url };
  pages.set(source, page);
  keys.set(nav.key, page);
  routes.set(url.toLowerCase(), source);
}
for (const page of pages.values()) {
  const seen = new Set([page.nav.key]);
  let parent = page.nav.parent;
  let depth = 1;
  let rootKey = page.nav.key;
  while (parent !== undefined) {
    if (seen.has(parent))
      throw new Error(`${page.source}: navigation cycle at ${parent}`);
    seen.add(parent);
    const ancestor = keys.get(parent)?.nav ?? navigationGroups.get(parent);
    if (!ancestor)
      throw new Error(`${page.source}: missing navigation parent ${parent}`);
    depth++;
    rootKey = parent;
    parent = ancestor.parent;
  }
  const maximumDepth = ["Guides", "Cookbooks", "Projects"].includes(rootKey)
    ? 3
    : 2;
  if (depth > maximumDepth)
    throw new Error(
      `${page.source}: navigation exceeds ${maximumDepth} levels for ${rootKey}`,
    );
}

for (const page of pages.values()) {
  page.html = markdown.render(page.body);
  page.anchors = new Set();
  visit(parseHtml(page.html), (node) => {
    if (node.attribs.id) page.anchors.add(node.attribs.id);
    if (node.name === "a" && node.attribs.name)
      page.anchors.add(node.attribs.name);
  });
}

async function target(page, raw, image = false) {
  if (!raw) return raw;
  if (/^(?:https?:)?\/\//i.test(raw)) {
    external.add(raw.startsWith("//") ? `https:${raw}` : raw);
    return raw;
  }
  if (/^[a-z][a-z\d+.-]*:/i.test(raw)) {
    if (!/^(?:mailto|tel):/i.test(raw))
      throw new Error(`${page.source}: unsupported link ${raw}`);
    return raw;
  }
  const match = /^([^?#]*)(\?[^#]*)?(#.*)?$/.exec(raw);
  if (!match) throw new Error(`${page.source}: invalid link ${raw}`);
  const [, pathname, query = "", hash = ""] = match;
  let decoded;
  try {
    decoded = decodeURIComponent(pathname);
  } catch {
    throw new Error(`${page.source}: invalid link encoding ${raw}`);
  }
  const relative = pathname
    ? path.posix.normalize(
        path.posix.join(
          pathname.startsWith("/") ? "" : path.posix.dirname(page.source),
          decoded,
        ),
      )
    : page.source;
  if (
    relative === ".." ||
    relative.startsWith("../") ||
    path.posix.isAbsolute(relative)
  ) {
    throw new Error(`${page.source}: link outside repository ${raw}`);
  }
  if (image && image !== "image") {
    throw new Error(
      `${page.source}: local embedded assets are not supported: ${raw}`,
    );
  }
  if (
    image &&
    (!relative.startsWith("docs/assets/") ||
      !/\.(?:jpe?g|png|webp)$/i.test(relative))
  ) {
    throw new Error(`${page.source}: unsupported local image ${raw}`);
  }
  if (isExcluded(relative)) {
    throw new Error(
      `${page.source}: ignored or private local target ${raw} (${relative})`,
    );
  }
  if (checkLinks || image || /\.md$/i.test(relative)) {
    const absolute = path.join(root, relative);
    let info;
    let resolved;
    try {
      info = await stat(absolute);
      resolved = await realpath(absolute);
    } catch (error) {
      if (error.code !== "ENOENT" && error.code !== "ENOTDIR") throw error;
      throw new Error(`${page.source}: missing local target ${raw}`);
    }
    if (resolved !== root && !resolved.startsWith(`${root}${path.sep}`)) {
      throw new Error(`${page.source}: local target outside repository ${raw}`);
    }
    const realRelative = path
      .relative(root, resolved)
      .split(path.sep)
      .join("/");
    if (
      isExcluded(relative, info.isDirectory()) ||
      (realRelative && isExcluded(realRelative, info.isDirectory()))
    ) {
      throw new Error(
        `${page.source}: ignored or private local target ${raw} (resolves to ${realRelative})`,
      );
    }
    if (image && (!info.isFile() || !realRelative.startsWith("docs/assets/"))) {
      throw new Error(`${page.source}: invalid local image ${raw}`);
    }
  }
  if (image) {
    images.add(relative);
    const repositoryPath = relative
      .split("/")
      .map(encodeURIComponent)
      .join("/");
    return `${prefix}_media/${repositoryPath}${query}${hash}`;
  }
  const destination = pages.get(relative);
  if (destination) {
    if (hash) {
      let id;
      try {
        id = decodeURIComponent(hash.slice(1));
      } catch {
        throw new Error(`${page.source}: invalid anchor encoding ${raw}`);
      }
      if (id && !destination.anchors.has(id))
        throw new Error(`${page.source}: missing anchor ${raw}`);
    }
    return `${prefix}${destination.url.slice(1)}${query}${hash}`;
  }
  const repositoryPath = relative.split("/").map(encodeURIComponent).join("/");
  return `${github}${repositoryPath}${query}${hash}`;
}

async function checkSrcset(page, value) {
  let rest = value;
  while (rest) {
    rest = rest.replace(/^[\s,]+/, "");
    if (!rest) break;
    const token = /^\S+/.exec(rest)[0];
    rest = rest.slice(token.length);
    await target(page, token.replace(/,+$/, ""), true);
    if (!token.endsWith(",")) {
      const separator = rest.indexOf(",");
      rest = separator < 0 ? "" : rest.slice(separator + 1);
    }
  }
}

for (const page of pages.values()) {
  const html = parseHtml(page.html, { decodeEntities: true });
  const nodes = [];
  visit(html, (node) => nodes.push(node));
  for (const node of nodes) {
    if (node.name === "a" && node.attribs.href !== undefined) {
      node.attribs.href = await target(page, node.attribs.href);
    }
    if (
      ["img", "source", "video", "audio", "iframe", "embed", "track"].includes(
        node.name,
      ) &&
      node.attribs.src !== undefined
    ) {
      node.attribs.src = await target(
        page,
        node.attribs.src,
        node.name === "img" ? "image" : true,
      );
    }
    if (
      ["img", "source"].includes(node.name) &&
      node.attribs.srcset !== undefined
    ) {
      await checkSrcset(page, node.attribs.srcset);
    }
    if (node.name === "video" && node.attribs.poster !== undefined) {
      node.attribs.poster = await target(page, node.attribs.poster, true);
    }
    if (node.name === "object" && node.attribs.data !== undefined) {
      node.attribs.data = await target(page, node.attribs.data, true);
    }
    if (
      node.name === "input" &&
      node.attribs.type?.toLowerCase() === "image" &&
      node.attribs.src !== undefined
    ) {
      node.attribs.src = await target(page, node.attribs.src, true);
    }
    if (node.name === "image") {
      for (const attribute of ["href", "xlink:href"]) {
        if (node.attribs[attribute] !== undefined) {
          node.attribs[attribute] = await target(
            page,
            node.attribs[attribute],
            true,
          );
        }
      }
    }
    if (node.name === "pre" && node.attribs.class === "mermaid") {
      const links = JSON.parse(node.attribs["data-links"]);
      for (const link of links) link.href = await target(page, link.href);
      node.attribs["data-links"] = JSON.stringify(links);
    }
  }
  page.rendered = serialize(html);
}
if (checkLinks) {
  if (checkExternal) {
    let failures = 0;
    for (const url of [...external].sort()) {
      try {
        const response = await fetch(url, {
          signal: AbortSignal.timeout(10000),
        });
        if (!response.ok) throw new Error(`HTTP ${response.status}`);
        console.log(`OK ${url}`);
      } catch (error) {
        failures++;
        console.error(`FAIL ${url}: ${error.message}`);
      }
    }
    if (failures) process.exitCode = 1;
  }
} else {
  await rm(".generated", { recursive: true, force: true });
  await rm("_site", { recursive: true, force: true });
  await mkdir(".generated", { recursive: true });
  for (const [key, nav] of navigationGroups) {
    const basename = `navigation-${slug(key)}`;
    await writeFile(
      `.generated/${basename}.json`,
      JSON.stringify({
        permalink: false,
        eleventyNavigation: { key, ...nav },
      }),
    );
    await writeFile(`.generated/${basename}.njk`, "");
  }
  let index = 0;
  for (const page of pages.values()) {
    const basename = `page-${index++}`;
    await writeFile(
      `.generated/${basename}.json`,
      JSON.stringify({
        layout: "layout.njk",
        permalink:
          page.url === "/" ? "index.html" : `${page.url.slice(1)}index.html`,
        eleventyNavigation: page.nav,
        rendered: page.rendered,
      }),
    );
    await writeFile(`.generated/${basename}.njk`, "{{ rendered | safe }}");
  }
  await writeFile(
    ".generated/search.json",
    JSON.stringify({
      layout: "layout.njk",
      permalink: "_find/index.html",
      eleventyNavigation: { key: "Search" },
      eleventyExcludeFromCollections: true,
      searchPage: true,
    }),
  );
  await writeFile(
    ".generated/search.njk",
    '<section class="documentation-search" aria-labelledby="documentation-search-heading">\n  <h1 id="documentation-search-heading" class="mb-4">Search documentation</h1>\n  <form role="search" class="mb-6" onsubmit="return false">\n    <input id="documentation-search-input" type="search" aria-label="Search documentation" placeholder="Search documentation" autocomplete="off">\n  </form>\n  <noscript><p class="feedback warning" role="status">JavaScript is required to search the documentation index.</p></noscript>\n  <div id="documentation-search-status" class="mb-4" role="status" aria-live="polite"></div>\n  <div id="documentation-search-results" class="grid gap-4"></div>\n</section>\n',
  );
  function run(command, args) {
    const result = spawnSync(command, args, { stdio: "inherit" });
    if (result.error) throw result.error;
    if (result.status !== 0) process.exit(result.status ?? 1);
  }
  run("pnpm", ["exec", "eleventy"]);
  run("pnpm", ["exec", "pagefind", "--site", "_site", "--glob", "**/*.html"]);
  for (const image of images) {
    const destination = path.join("_site", "_media", image);
    await mkdir(path.dirname(destination), { recursive: true });
    await cp(path.join(root, image), destination);
  }
  await mkdir("_site/assets", { recursive: true });
  await cp(
    "node_modules/mermaid/dist/mermaid.min.js",
    "_site/assets/mermaid-lib.js",
  );
  await cp("src/mermaid.js", "_site/assets/mermaid.js");
  await cp("src/navigation.js", "_site/assets/navigation.js");
  await cp("src/search.js", "_site/assets/search.js");
}
