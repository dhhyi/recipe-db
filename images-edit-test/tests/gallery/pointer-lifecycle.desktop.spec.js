import { test, expect } from "../../fixtures.js";
import { bounds } from "../crop/crop.helpers.js";
import {
  graphqlMocks,
  identityHtml,
  imageMocks,
  images,
} from "./drag.mocks.js";

test.use({
  graphqlMocks: [graphqlMocks, { scope: "test" }],
  identityHtml,
  imageMocks,
});

const { first, second } = images;
const center = (box) => ({
  x: box.x + box.width / 2,
  y: box.y + box.height / 2,
});

async function openGallery(page) {
  const writes = [];
  page.on("request", (request) => {
    if (/\breorderImages\b/.test(request.postData() ?? "")) {
      writes.push(request.postDataJSON().variables);
    }
  });
  await page.goto("/images-edit/test-recipe");
  const rows = page.getByRole("list", { name: "Rezeptbilder" }).locator("li");
  await expect(rows).toHaveCount(2);
  return { rows, writes };
}

async function startDrag(page, rows) {
  const start = center(
    await bounds(rows.nth(1).locator("[data-gallery-handle]")),
  );
  const end = center(await bounds(rows.first()));
  await page.mouse.move(start.x, start.y);
  await page.mouse.down();
  await page.mouse.move(end.x, end.y);
  await expect(rows.first().getByRole("img")).toHaveAttribute(
    "src",
    second.thumbUrl,
  );
}

for (const reason of ["resize", "blur", "pointercancel"]) {
  test(`${reason} cancels the preview without a write and allows another drag`, async ({
    page,
  }) => {
    const { rows, writes } = await openGallery(page);
    await startDrag(page, rows);
    if (reason === "resize") {
      const size = page.viewportSize();
      await page.setViewportSize({ ...size, width: size.width - 20 });
    } else if (reason === "blur") {
      await page.evaluate(() => window.dispatchEvent(new Event("blur")));
    } else {
      await page.locator(".gallery-list").dispatchEvent("pointercancel", {
        pointerId: 1,
        pointerType: "mouse",
      });
    }
    await expect(rows.first().getByRole("img")).toHaveAttribute(
      "src",
      first.thumbUrl,
    );
    await expect(page.getByLabel("Bild hinzufügen")).toBeEnabled();
    await page.mouse.up();
    expect(writes).toEqual([]);

    await startDrag(page, rows);
    await page.keyboard.press("Escape");
    await page.mouse.up();
    await expect(rows.first().getByRole("img")).toHaveAttribute(
      "src",
      first.thumbUrl,
    );
    expect(writes).toEqual([]);
  });
}

test("an unrelated pointer cannot cancel an active drag", async ({ page }) => {
  const { rows, writes } = await openGallery(page);
  await startDrag(page, rows);
  await page.locator(".gallery-list").dispatchEvent("pointercancel", {
    pointerId: 99,
    pointerType: "touch",
    isPrimary: false,
  });
  await expect(page.getByLabel("Bild hinzufügen")).toBeDisabled();
  await page.mouse.up();
  await expect.poll(() => writes.length).toBe(1);
  expect(writes[0]).toEqual({
    recipeId: "test-recipe",
    imageIds: [second.id, first.id],
  });
});
