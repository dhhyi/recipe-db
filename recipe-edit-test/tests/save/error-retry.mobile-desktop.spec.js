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
  await expect(
    page.getByRole("button", { name: "Speichern", exact: true }),
  ).toBeEnabled();
  await page.evaluate(() => {
    document.body.style.paddingBottom = `${window.innerHeight}px`;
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
    graphqlGates,
  }) => {
    await page.setViewportSize({ ...page.viewportSize(), height: 320 });
    await page.goto("/edit/recipe-1");
    const name = page.getByRole("textbox", { name: "Name", exact: true });
    await name.fill("Soup updated");
    await expect(
      page.getByRole("button", { name: "Speichern", exact: true }),
    ).toBeEnabled();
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
          bounds.y >= Math.max(0, header.y + header.height) - 1 &&
          bounds.y < page.viewportSize().height
        );
      })
      .toBe(true);
    await page.evaluate(() => {
      document.body.style.paddingBottom = "3000px";
    });
    const errorY = await error.evaluate(
      (element) => element.getBoundingClientRect().top + window.scrollY,
    );
    const gate = graphqlGates.hold("UpdateRecipe");
    await page.getByRole("button", { name: "Erneut speichern" }).click();
    await gate.started;
    await page.evaluate(async (y) => {
      window.scrollTo(0, y + 400);
      await new Promise(requestAnimationFrame);
      window.scrollTo(0, y + 500);
    }, errorY);
    const header = page.locator("header-component > header");
    await expect(header).toHaveAttribute("data-scroll-hidden");
    gate.release();
    await expect(error).toContainText("Server validation failed.");
    await expect(header).not.toHaveAttribute("data-scroll-hidden");
    await header.evaluate(async (element) => {
      await new Promise(requestAnimationFrame);
      await Promise.all(
        element.getAnimations().map((animation) => animation.finished),
      );
    });
    await expect
      .poll(async () => {
        const [bounds, headerBounds] = await Promise.all([
          error.boundingBox(),
          header.boundingBox(),
        ]);
        return bounds.y >= headerBounds.y + headerBounds.height - 1;
      })
      .toBe(true);
  });
});
