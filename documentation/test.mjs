import { test } from "node:test";
import assert from "node:assert/strict";
import {
  mkdtemp,
  mkdir,
  cp,
  readFile,
  rm,
  symlink,
  writeFile,
} from "node:fs/promises";
import path from "node:path";
import os from "node:os";
import { spawnSync } from "node:child_process";

test("local images are validated and published for each referencing page", async () => {
  const root = await mkdtemp(path.join(os.tmpdir(), "documentation-images-"));
  const project = path.join(root, "documentation");
  try {
    await mkdir(project);
    await mkdir(path.join(root, "docs/assets"), { recursive: true });
    await mkdir(path.join(root, "design/src/assets"), { recursive: true });
    for (const file of [
      "build.mjs",
      "eleventy.config.js",
      "package.json",
      "src",
    ]) {
      await cp(file, path.join(project, file), { recursive: true });
    }
    await symlink(
      path.resolve("node_modules"),
      path.join(project, "node_modules"),
    );
    await cp(
      "../design/src/assets/banner.svg",
      path.join(root, "design/src/assets/banner.svg"),
    );
    await writeFile(
      path.join(root, "README.md"),
      "# Home\n\n![Pi](docs/assets/pi.jpg)\n",
    );
    await writeFile(
      path.join(root, "docs/story.md"),
      '---\npublish: true\neleventyNavigation:\n  key: Story\n  parent: "Guides: Development"\n---\n\n# Story\n\n![Pi](assets/pi.jpg)\n',
    );
    const bytes = Buffer.from("image fixture");
    await writeFile(path.join(root, "docs/assets/pi.jpg"), bytes);
    const run = (...args) =>
      spawnSync(process.execPath, ["build.mjs", ...args], {
        cwd: project,
        encoding: "utf8",
      });

    const build = run();
    assert.equal(build.status, 0, build.stderr);
    for (const page of ["index.html", "docs/story/index.html"]) {
      assert.match(
        await readFile(path.join(project, "_site", page), "utf8"),
        /src="\/documentation\/_media\/docs\/assets\/pi\.jpg"/,
      );
    }
    assert.deepEqual(
      await readFile(path.join(project, "_site/_media/docs/assets/pi.jpg")),
      bytes,
    );
    assert.equal(run("--check-links").status, 0);

    await rm(path.join(root, "docs/assets/pi.jpg"));
    const missing = run("--check-links");
    assert.notEqual(missing.status, 0);
    assert.match(missing.stderr, /missing local target/);

    await writeFile(path.join(root, "secret.jpg"), bytes);
    await symlink(
      path.join(root, "secret.jpg"),
      path.join(root, "docs/assets/pi.jpg"),
    );
    const escaped = run("--check-links");
    assert.notEqual(escaped.status, 0);
    assert.match(escaped.stderr, /invalid local image/);
  } finally {
    await rm(root, { recursive: true, force: true });
  }
});
