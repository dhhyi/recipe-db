import { test, expect } from "./fixtures.js";

// Keep in E2E: verify the shared page shell across Browse and both editors.
for (const { app, path } of [
  { app: "Browse", path: "/?q=page-shell-no-results" },
  { app: "recipe editor", path: "/edit/new" },
  { app: "image editor", path: "/images-edit/missing-recipe" },
]) {
  test(`${app} page shell keeps the footer below the content`, async ({
    authContexts,
  }) => {
    const identity = await authContexts.anonymous();
    const page = await identity.browserContext.newPage();
    try {
      await page.setViewportSize({ width: 1280, height: 1200 });
      await page.goto(path);
      await expect(page.getByRole("heading", { level: 1 })).toBeVisible();
      await expect(page.locator("footer")).toBeVisible();

      const shortLayout = await page.evaluate(() => {
        const body = document.body.getBoundingClientRect();
        const footer = document.querySelector("footer");
        return {
          height: body.height,
          footerBottom:
            footer.getBoundingClientRect().bottom +
            parseFloat(getComputedStyle(footer).marginBottom),
        };
      });
      expect(Math.abs(shortLayout.height - 1200)).toBeLessThanOrEqual(1);
      expect(Math.abs(shortLayout.footerBottom - 1200)).toBeLessThanOrEqual(1);

      const longLayout = await page.locator("main").evaluate((main) => {
        const content = document.createElement("div");
        content.style.height = "2000px";
        main.append(content);
        try {
          return {
            mainBottom: main.getBoundingClientRect().bottom,
            footerTop: document.querySelector("footer").getBoundingClientRect()
              .top,
          };
        } finally {
          content.remove();
        }
      });
      expect(longLayout.footerTop).toBeGreaterThan(1200);
      expect(longLayout.footerTop).toBeGreaterThanOrEqual(
        longLayout.mainBottom,
      );
    } finally {
      await page.close();
    }
  });
}
