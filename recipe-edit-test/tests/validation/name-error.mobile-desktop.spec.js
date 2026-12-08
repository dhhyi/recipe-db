import { test, expect } from "../../fixtures.js";
import { graphqlMocks, identityHtml } from "./name-error.mocks.js";

test.use({ graphqlMocks: [graphqlMocks, { scope: "test" }], identityHtml });

test("a required-name error can be corrected and saved", async ({ page }) => {
  await page.setViewportSize({ ...page.viewportSize(), height: 320 });
  await page.goto("/edit/recipe-1");

  const name = page.getByRole("textbox", { name: "Name", exact: true });
  const save = page.getByRole("button", {
    name: /^(Speichern|Erneut speichern)$/,
  });
  await expect(name).toHaveValue("Soup");
  await name.fill("");
  await save.scrollIntoViewIfNeeded();
  await expect(name).not.toBeInViewport();
  await save.click();

  await expect(name).toHaveAttribute("aria-invalid", "true");
  await expect(page.getByRole("alert")).toHaveText(
    "Name darf nicht leer sein. Name must not be empty.",
  );
  await expect(page.getByRole("alert")).toBeInViewport();
  await expect(name).toHaveAccessibleDescription(
    "Name darf nicht leer sein. Name must not be empty.",
  );
  await expect(name).toHaveValue("");
  await expect(page.getByRole("status")).toHaveText(
    "Ungespeicherte Änderungen.",
  );
  await expect(save).toHaveText("Erneut speichern");
  await expect(save).toBeEnabled();

  await name.fill("Soup corrected");
  await expect(name).not.toHaveAttribute("aria-invalid", "true");
  await expect(page.getByRole("alert")).toHaveCount(0);
  await save.click();
  await expect(page.getByRole("status")).toHaveText("Gespeichert");
});

test("name feedback does not hide other validation errors", async ({
  page,
  graphqlGates,
}) => {
  await page.setViewportSize({ ...page.viewportSize(), height: 320 });
  await page.goto("/edit/recipe-1");

  const name = page.getByRole("textbox", { name: "Name", exact: true });
  const save = page.getByRole("button", { name: "Speichern" });
  await name.fill("");
  await page.getByRole("textbox", { name: "Zubereitung" }).fill("Stir");
  await save.click();

  await expect(name).toHaveAttribute("aria-invalid", "true");
  await expect(name).toHaveAccessibleDescription(
    "Name darf nicht leer sein. Name must not be empty.",
  );
  const errors = page.getByRole("alert");
  await expect(errors).toHaveCount(2);
  await expect(errors.nth(1)).toHaveText(
    "/legacy: Unknown property.; /other: Unknown property.",
  );
  await expect(errors.first()).toBeInViewport();
  await expect(errors.nth(1)).not.toBeInViewport();
  await expect(name).toHaveValue("");
  await expect(page.getByRole("textbox", { name: "Zubereitung" })).toHaveValue(
    "Stir",
  );
  await expect(page.getByRole("status")).toHaveText(
    "Ungespeicherte Änderungen.",
  );

  const gate = graphqlGates.hold("UpdateRecipe");
  const retry = page.getByRole("button", { name: "Erneut speichern" });
  await retry.scrollIntoViewIfNeeded();
  await expect(errors.first()).not.toBeInViewport();
  await retry.click();
  await gate.started;
  await expect(name).not.toBeInViewport();
  gate.release();
  await expect(errors).toHaveCount(2);
  await expect(errors.first()).toBeInViewport();

  await name.fill("Soup corrected");
  await expect(name).not.toHaveAttribute("aria-invalid", "true");
  await expect(errors).toHaveCount(1);
  await expect(errors.first()).toContainText("/legacy");
  await expect(errors.first()).toContainText("/other");
});

test("the first error is not left behind the sticky header", async ({
  page,
  graphqlGates,
}) => {
  await page.setViewportSize({ ...page.viewportSize(), height: 320 });
  await page.goto("/edit/recipe-1");
  const name = page.getByRole("textbox", { name: "Name", exact: true });
  await name.fill("");
  await expect(
    page.getByRole("button", { name: "Speichern", exact: true }),
  ).toBeEnabled();
  await name.press("Enter");
  const error = page.getByRole("alert");
  await expect(error).toContainText("Name must not be empty.");
  const errorY = await error.evaluate(
    (element) => element.getBoundingClientRect().top + window.scrollY,
  );
  const gate = graphqlGates.hold("UpdateRecipe");
  await name.press("Enter");
  await gate.started;
  await page.evaluate(async (y) => {
    window.scrollTo(0, y + 100);
    await new Promise(requestAnimationFrame);
    window.scrollTo(0, y - 10);
    await new Promise(requestAnimationFrame);
    await new Promise(requestAnimationFrame);
  }, errorY);
  const header = page.locator("header-component > header");
  await expect(header).not.toHaveAttribute("data-scroll-hidden");
  const [scrollY, headerBounds] = await Promise.all([
    page.evaluate(() => window.scrollY),
    header.boundingBox(),
  ]);
  expect(errorY - scrollY).toBeGreaterThanOrEqual(0);
  expect(errorY - scrollY).toBeLessThan(headerBounds.y + headerBounds.height);
  gate.release();
  await expect(error).toContainText("Name must not be empty.");
  await expect
    .poll(async () => {
      const [errorBounds, headerBounds] = await Promise.all([
        error.boundingBox(),
        header.boundingBox(),
      ]);
      return errorBounds.y >= headerBounds.y + headerBounds.height;
    })
    .toBe(true);
});
