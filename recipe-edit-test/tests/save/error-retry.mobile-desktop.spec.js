import { test, expect } from "../../fixtures.js";
import {
  graphqlMocks,
  identityHtml,
  longErrorMocks,
} from "./error-retry.mocks.js";

test.use({ graphqlMocks: [graphqlMocks, { scope: "test" }], identityHtml });

test("a failed save preserves edits and succeeds on retry", async ({
  page,
}) => {
  await page.setViewportSize({ ...page.viewportSize(), height: 320 });
  await page.goto("/edit/recipe-1");

  const name = page.getByRole("textbox", { name: "Name", exact: true });
  const save = page.getByRole("button", {
    name: /^(Speichern|Erneut speichern)$/,
  });
  await expect(name).toHaveValue("Soup");
  await name.fill("Soup updated");
  expect((await save.boundingBox()).y).toBeGreaterThan(
    page.viewportSize().height + 100,
  );
  await name.press("Enter");

  await expect(page.getByRole("alert")).toContainText(
    "Server validation failed",
  );
  await expect(page.getByRole("alert")).toBeInViewport();
  await expect(save).toHaveText("Erneut speichern");
  await expect(save).toBeEnabled();
  await expect(page.getByRole("status")).toHaveText(
    "Ungespeicherte Änderungen.",
  );
  await expect(name).toHaveValue("Soup updated");

  await save.click();
  await expect(page.getByRole("status")).toHaveText("Gespeichert");
  await expect(page.getByRole("alert")).toHaveCount(0);
});

test("save errors respect a reduced visual viewport", async ({ page }) => {
  await page.goto("/edit/recipe-1");
  const name = page.getByRole("textbox", { name: "Name", exact: true });
  await expect(name).toHaveValue("Soup");
  await name.fill("Soup updated");
  await page.evaluate(() => {
    Object.defineProperties(window.visualViewport, {
      height: { configurable: true, value: 300 },
      offsetTop: { configurable: true, value: 100 },
    });
  });
  await name.press("Enter");
  const error = page.getByRole("alert");
  await expect(error).toContainText("Server validation failed");
  await expect
    .poll(async () => {
      const bounds = await error.boundingBox();
      return bounds.y >= 100 && bounds.y + bounds.height <= 400;
    })
    .toBe(true);
  await expect(name).toHaveValue("Soup updated");
});

test.describe("long save errors", () => {
  test.use({ graphqlMocks: [longErrorMocks, { scope: "test" }] });

  test("reveal the beginning of a message taller than the viewport", async ({
    page,
  }) => {
    await page.setViewportSize({ ...page.viewportSize(), height: 320 });
    await page.goto("/edit/recipe-1");
    const name = page.getByRole("textbox", { name: "Name", exact: true });
    await name.fill("Soup updated");
    await name.press("Enter");
    const error = page.getByRole("alert");
    await expect(error).toContainText("Server validation failed.");
    await expect
      .poll(async () => {
        const [bounds, header] = await Promise.all([
          error.boundingBox(),
          page.locator("header-component > header").boundingBox(),
        ]);
        return (
          bounds.height > page.viewportSize().height &&
          bounds.y >= Math.max(0, header.y + header.height) &&
          bounds.y < page.viewportSize().height
        );
      })
      .toBe(true);
  });
});
