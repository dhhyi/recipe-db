import { expect, test } from "@playwright/test";

test.use({ colorScheme: "dark", reducedMotion: "reduce" });

test("navigates and scrolls the testing table under a subpath", async ({
  page,
}) => {
  await page.goto("/manual/");
  await page.keyboard.press("Tab");
  await expect(
    page.getByRole("link", { name: "Home", exact: true }),
  ).toBeFocused();
  await page.keyboard.press("Tab");
  const testingLink = page.getByRole("link", { name: "Testing", exact: true });
  await expect(testingLink).toBeFocused();
  await expect(testingLink).toHaveCSS("text-decoration-line", "underline");
  await page.keyboard.press("Tab");
  const search = page.getByRole("textbox", { name: "Search" });
  await expect(search).toBeFocused();

  const colors = await search.evaluate((element) => {
    const style = getComputedStyle(element);
    const luminance = (color) => {
      const values = color
        .match(/\d+/g)
        .slice(0, 3)
        .map((value) => {
          const channel = Number(value) / 255;
          return channel <= 0.04045
            ? channel / 12.92
            : ((channel + 0.055) / 1.055) ** 2.4;
        });
      return values[0] * 0.2126 + values[1] * 0.7152 + values[2] * 0.0722;
    };
    const foreground = luminance(style.color);
    const background = luminance(style.backgroundColor);
    return { background, contrast: (foreground + 0.05) / (background + 0.05) };
  });
  expect(colors.background).toBeLessThan(0.1);
  expect(colors.contrast).toBeGreaterThan(4.5);
  await page.keyboard.type("screenshots");
  const result = page.locator('#search a[href="/manual/testing/"]');
  await expect(result).toHaveText("Testing guide");
  await page.keyboard.press("Tab");
  await page.keyboard.press("Tab");
  await expect(result).toBeFocused();
  await page.keyboard.press("Enter");
  await expect(page).toHaveURL(/\/manual\/testing\/$/);

  const region = page
    .getByRole("region", { name: "Scrollable table" })
    .filter({ hasText: "mobile-landscape" });
  await region.scrollIntoViewIfNeeded();
  const dimensions = await region.evaluate((element) => ({
    viewport: document.documentElement.clientWidth,
    pageWidth: document.documentElement.scrollWidth,
    tableWidth: element.scrollWidth,
    regionWidth: element.clientWidth,
  }));
  expect(dimensions.pageWidth).toBeLessThanOrEqual(dimensions.viewport);
  expect(dimensions.tableWidth).toBeGreaterThan(dimensions.regionWidth);
  await region.focus();
  await page.keyboard.press("ArrowRight");
  await expect
    .poll(() => region.evaluate((element) => element.scrollLeft))
    .toBeGreaterThan(0);
  await page.keyboard.press("ArrowLeft");
  await expect
    .poll(() => region.evaluate((element) => element.scrollLeft))
    .toBe(0);
});
