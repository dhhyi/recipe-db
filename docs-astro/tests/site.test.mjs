import { execFileSync } from "node:child_process";
import { createServer } from "node:http";
import { readFile, readdir, stat } from "node:fs/promises";
import { extname, resolve, sep } from "node:path";
import assert from "node:assert/strict";
import test from "node:test";
import { chromium } from "playwright";

async function serve(base) {
  const root = resolve("dist");
  const server = createServer(async (request, response) => {
    try {
      const path = new URL(request.url, "http://localhost").pathname;
      if (!path.startsWith(base)) throw new Error("Not found");
      const relative = path.slice(base.length);
      const file = resolve(
        root,
        relative.endsWith("/") || !relative
          ? `${relative}index.html`
          : relative,
      );
      if (!file.startsWith(`${root}${sep}`)) throw new Error("Not found");
      const type =
        {
          ".html": "text/html",
          ".js": "text/javascript",
          ".css": "text/css",
          ".json": "application/json",
          ".wasm": "application/wasm",
        }[extname(file)] || "application/octet-stream";
      response.writeHead(200, { "content-type": type });
      response.end(await readFile(file));
    } catch {
      response.writeHead(404);
      response.end();
    }
  });
  await new Promise((resolve) => server.listen(0, "127.0.0.1", resolve));
  return server;
}

for (const base of ["/", "/preview/"]) {
  test(`builds pages and search for ${base}`, async () => {
    execFileSync("pnpm", ["build"], {
      env: { ...process.env, DOCS_BASE: base },
      stdio: "pipe",
    });

    const home = await readFile("dist/index.html", "utf8");
    const testing = await readFile("dist/testing/index.html", "utf8");
    assert.match(home, /playground for a microservice architecture/);
    assert.match(testing, /Backend testing/);
    assert.match(testing, /<table/);
    assert.match(home, new RegExp(`href="${base}testing/"`));
    assert.match(testing, new RegExp(`href="${base}"`));
    await assert.rejects(stat("dist/mermaid/index.html"), { code: "ENOENT" });

    const assets = [...home.matchAll(/href="([^"]+\.css)"/g)].map(
      (match) => match[1],
    );
    assert.ok(assets.length);
    for (const asset of assets) {
      assert.ok(
        asset.startsWith(`${base}_astro/`),
        "stylesheet uses the base path",
      );
      await stat(`dist/${asset.slice(base.length)}`);
    }
    const styles = await Promise.all(
      assets.map((asset) =>
        readFile(`dist/${asset.slice(base.length)}`, "utf8"),
      ),
    );
    assert.ok(
      styles.some((css) => css.includes("#0a750f")),
      "shared design CSS is bundled",
    );
    const pagefind = await readdir("dist/pagefind");
    assert.ok(pagefind.includes("pagefind.js"));
    assert.ok(pagefind.includes("pagefind-entry.json"));

    const server = await serve(base);
    let browser;
    try {
      browser = await chromium.launch({ headless: true });
      const page = await browser.newPage();
      const url = `http://127.0.0.1:${server.address().port}${base}`;
      await page.goto(url);
      const diagram = page.locator(".mermaid svg");
      await diagram.waitFor();
      for (const label of ["Visitor", "Documentation", "Search"]) {
        assert.ok((await diagram.textContent()).includes(label));
      }
      await page
        .getByRole("button", { name: /search/i })
        .first()
        .click();
      const search = page.locator(".pagefind-ui__search-input");
      await search.fill("playground");
      await page.locator(`.pagefind-ui__result-link[href="${base}"]`).waitFor();
      await search.fill("rollback");
      await page
        .locator(`.pagefind-ui__result-link[href="${base}testing/"]`)
        .click();
      await page.waitForURL(`${url}testing/`);
      await page
        .getByRole("heading", { name: "Testing guide", exact: true })
        .waitFor();

      if (base === "/preview/") {
        const mobile = await browser.newPage({
          viewport: { width: 390, height: 844 },
          colorScheme: "dark",
        });
        await mobile.goto(url);
        assert.equal(
          await mobile.locator("html").getAttribute("data-theme"),
          "dark",
        );
        const colors = await mobile.evaluate(() => {
          const style = getComputedStyle(document.body);
          return { background: style.backgroundColor, text: style.color };
        });
        const luminance = (color) => {
          const channels = color
            .match(/\d+/g)
            .slice(0, 3)
            .map((value) => {
              const channel = Number(value) / 255;
              return channel <= 0.04045
                ? channel / 12.92
                : ((channel + 0.055) / 1.055) ** 2.4;
            });
          return (
            0.2126 * channels[0] + 0.7152 * channels[1] + 0.0722 * channels[2]
          );
        };
        const background = luminance(colors.background);
        const text = luminance(colors.text);
        assert.ok(background < 0.1, "dark mode renders a dark background");
        assert.ok(
          (text + 0.05) / (background + 0.05) >= 4.5,
          "body text has sufficient contrast",
        );
        const noHorizontalOverflow = async () => {
          assert.ok(
            await mobile.evaluate(
              () =>
                document.documentElement.scrollWidth <=
                document.documentElement.clientWidth,
            ),
          );
        };
        await noHorizontalOverflow();

        const menu = mobile.getByRole("button", { name: "Menu" });
        await menu.waitFor({ state: "visible" });
        for (
          let i = 0;
          i < 30 &&
          !(await menu.evaluate((el) => el === document.activeElement));
          i++
        ) {
          await mobile.keyboard.press("Tab");
        }
        assert.ok(
          await menu.evaluate((el) => el === document.activeElement),
          "menu reachable by Tab",
        );
        assert.ok(
          await menu.evaluate((el) => {
            const style = getComputedStyle(el);
            return (
              el.matches(":focus-visible") &&
              style.outlineStyle !== "none" &&
              parseFloat(style.outlineWidth) >= 2
            );
          }),
          "keyboard focus has a visible outline",
        );
        await mobile.keyboard.press("Enter");
        const theme = mobile.locator("#starlight__sidebar select");
        await theme.selectOption("light");
        assert.equal(
          await mobile.locator("html").getAttribute("data-theme"),
          "light",
        );
        await theme.selectOption("dark");
        assert.equal(
          await mobile.locator("html").getAttribute("data-theme"),
          "dark",
        );
        const testingLink = mobile.locator(
          '#starlight__sidebar a[href="/preview/testing/"]',
        );
        await testingLink.waitFor({ state: "visible" });
        for (
          let i = 0;
          i < 30 &&
          !(await testingLink.evaluate((el) => el === document.activeElement));
          i++
        ) {
          await mobile.keyboard.press("Tab");
        }
        assert.ok(
          await testingLink.evaluate((el) => el === document.activeElement),
          "navigation reachable by Tab",
        );
        await mobile.keyboard.press("Enter");
        await mobile.waitForURL(`${url}testing/`);
        await mobile
          .getByRole("heading", { name: "Testing guide", exact: true })
          .waitFor();
        await noHorizontalOverflow();
        await mobile.keyboard.press("Control+k");
        const mobileSearch = mobile.locator(".pagefind-ui__search-input");
        await mobileSearch.waitFor({ state: "visible" });
        await mobileSearch.fill("playground");
        const homeResult = mobile.locator(
          '.pagefind-ui__result-link[href="/preview/"]',
        );
        await homeResult.waitFor({ state: "visible" });
        for (
          let i = 0;
          i < 30 &&
          !(await homeResult.evaluate((el) => el === document.activeElement));
          i++
        ) {
          await mobile.keyboard.press("Tab");
        }
        assert.ok(
          await homeResult.evaluate((el) => el === document.activeElement),
          "search result reachable by Tab",
        );
        await mobile.keyboard.press("Enter");
        await mobile.waitForURL(url);
        await mobile.keyboard.press("Control+k");
        await mobileSearch.waitFor({ state: "visible" });
        await mobile.keyboard.press("Escape");
        await mobileSearch.waitFor({ state: "hidden" });
        await mobile.setViewportSize({ width: 320, height: 720 });
        await mobile.locator(".mermaid svg").waitFor();
        await noHorizontalOverflow();
        await mobile.close();
      }
    } finally {
      await browser?.close();
      await new Promise((resolve) => server.close(resolve));
    }
  });
}
