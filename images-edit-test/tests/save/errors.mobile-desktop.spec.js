import { test, expect } from "../../fixtures.js";
import { mouseDrag } from "../crop/crop.helpers.js";
import {
  crop,
  defaultCrop,
  graphqlMocks,
  identityHtml,
  imageMocks,
  images,
  source,
} from "./errors.mocks.js";

test.use({
  graphqlMocks: [graphqlMocks, { scope: "test" }],
  identityHtml,
  imageMocks,
});

const isUpload = (request) =>
  new URL(request.url()).pathname === "/graphql" &&
  request.headers()["content-type"]?.includes("multipart/form-data");

const selectedCrop = (selection) =>
  selection.evaluate((element) => {
    const stage = element.closest(".crop-stage");
    const scale = (value, size) =>
      Math.round((parseFloat(value) * Number(size)) / 100);
    return {
      x: scale(element.style.left, stage.dataset.width),
      y: scale(element.style.top, stage.dataset.height),
      width: scale(element.style.width, stage.dataset.width),
      height: scale(element.style.height, stage.dataset.height),
    };
  });

test("a rejected save keeps the adjusted crop and retries with it", async ({
  page,
}) => {
  let uploads = 0;
  page.on("request", (request) => {
    if (isUpload(request)) uploads += 1;
  });
  await page.goto("/images-edit/test-recipe");
  const add = page.getByLabel("Bild hinzufügen");
  const gallery = page
    .getByRole("list", { name: "Rezeptbilder" })
    .getByRole("img");
  const selection = page.getByTestId("crop-selection");
  const save = page.getByRole("button", { name: "Speichern", exact: true });
  await expect(gallery).toHaveAttribute("src", images.existing.thumbUrl);
  await expect(page.locator("#gallery-heading")).toBeVisible();
  await add.setInputFiles(source);
  await expect(selection).toBeVisible();
  expect(await selectedCrop(selection)).toEqual(defaultCrop);
  await mouseDrag(page, page.getByTestId("crop-handle-se"), -2000, -2000);
  await mouseDrag(page, selection, 2000, 2000);
  expect(await selectedCrop(selection)).toEqual(crop);

  await save.click();
  await expect(page.getByRole("alert")).toContainText(
    "Der Zuschnitt bleibt für einen erneuten Speicherversuch erhalten.",
  );
  await expect(selection).toBeVisible();
  expect(await selectedCrop(selection)).toEqual(crop);
  await expect(page.getByTestId("crop-source")).toBeVisible();
  await expect(add).toHaveCount(0);
  await expect(page.locator("#gallery-heading")).toHaveCount(0);
  await expect(page.getByRole("list", { name: "Rezeptbilder" })).toHaveCount(0);
  await expect(save).toHaveCount(0);
  const retry = page.getByRole("button", {
    name: "Erneut speichern",
    exact: true,
  });
  await expect(retry).toBeEnabled();
  expect(uploads).toBe(1);

  await selection.click();
  await expect(page.getByRole("alert")).toContainText(
    "Der Zuschnitt bleibt für einen erneuten Speicherversuch erhalten.",
  );
  await expect(retry).toBeEnabled();
  await mouseDrag(page, selection, 20, 20);
  expect(await selectedCrop(selection)).toEqual(crop);
  await expect(page.getByRole("alert")).toContainText(
    "Der Zuschnitt bleibt für einen erneuten Speicherversuch erhalten.",
  );
  await expect(retry).toBeEnabled();
  expect(uploads).toBe(1);

  // The fixture only answers an upload matching the exact file and crop.
  await retry.click();
  await expect(selection).toHaveCount(0);
  await expect(gallery).toHaveCount(2);
  await expect(gallery.first()).toHaveAttribute("src", images.saved.thumbUrl);
  await expect(gallery.nth(1)).toHaveAttribute("src", images.existing.thumbUrl);
  await expect(
    page.getByRole("status").filter({ hasText: "Bild gespeichert." }),
  ).toBeVisible();
  expect(uploads).toBe(2);
});

test("changing the crop clears failed save feedback and restores the save action", async ({
  page,
}) => {
  await page.goto("/images-edit/test-recipe");
  await page.getByLabel("Bild hinzufügen").setInputFiles(source);
  const selection = page.getByTestId("crop-selection");
  await expect(selection).toBeVisible();
  await mouseDrag(page, page.getByTestId("crop-handle-se"), -2000, -2000);
  await mouseDrag(page, selection, 2000, 2000);
  expect(await selectedCrop(selection)).toEqual(crop);
  const save = page.getByRole("button", { name: "Speichern", exact: true });
  await save.click();
  await expect(page.getByRole("alert")).toBeVisible();
  await expect(
    page.getByRole("button", { name: "Erneut speichern", exact: true }),
  ).toBeEnabled();

  await mouseDrag(page, selection, -20, -20);
  expect(await selectedCrop(selection)).not.toEqual(crop);
  await expect(page.getByRole("alert")).toHaveCount(0);
  await expect(save).toBeEnabled();
  await expect(
    page.getByRole("button", { name: "Erneut speichern", exact: true }),
  ).toHaveCount(0);
});

test("an unknown upload outcome keeps the crop and allows retry", async ({
  page,
}) => {
  let uploads = 0;
  page.on("request", (request) => {
    if (isUpload(request)) uploads += 1;
  });
  await page.goto("/images-edit/unknown-recipe");
  await page.getByLabel("Bild hinzufügen").setInputFiles(source);
  const selection = page.getByTestId("crop-selection");
  await expect(selection).toBeVisible();
  await page.getByRole("button", { name: "Speichern", exact: true }).click();
  const alert = page.getByRole("alert");
  await expect(alert).toContainText("Der Zuschnitt wurde ungültig übertragen");
  await expect(selection).toBeVisible();
  expect(await selectedCrop(selection)).toEqual(defaultCrop);
  const retry = page.getByRole("button", {
    name: "Erneut speichern",
    exact: true,
  });
  await expect(retry).toBeEnabled();
  await retry.click();
  await expect(selection).toHaveCount(0);
  expect(uploads).toBe(2);
});

for (const failure of ["network", "malformed", "malformed-error"]) {
  test(`a ${failure} upload failure can be retried`, async ({ page }) => {
    let uploads = 0;
    await page.route("**/graphql", async (route) => {
      if (!isUpload(route.request())) return route.fallback();
      uploads += 1;
      if (failure === "network" && uploads === 1) return route.abort();
      if (uploads > 1) {
        return route.fulfill({
          contentType: "application/json",
          body: JSON.stringify({
            data: {
              addImage: {
                url: "/images/saved.png",
                thumbUrl: images.saved.thumbUrl,
                size: 1234,
                width: 648,
                height: 486,
              },
            },
          }),
        });
      }
      return route.fulfill({
        contentType: "application/json",
        body:
          failure === "malformed-error"
            ? '{"errors":[null]}'
            : '{"data":{"addImage":null}}',
      });
    });
    await page.goto("/images-edit/unknown-recipe");
    await page.getByLabel("Bild hinzufügen").setInputFiles(source);
    await expect(page.getByTestId("crop-selection")).toBeVisible();
    await page.getByRole("button", { name: "Speichern", exact: true }).click();
    await expect(page.getByRole("alert")).toBeVisible();
    const retry = page.getByRole("button", {
      name: "Erneut speichern",
      exact: true,
    });
    await expect(retry).toBeEnabled();
    expect(uploads).toBe(1);
    await retry.click();
    await expect(page.getByTestId("crop-selection")).toHaveCount(0);
    expect(uploads).toBe(2);
  });
}
