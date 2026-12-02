import { test, expect } from "../../fixtures.js";
import { graphqlMocks, identityHtml } from "./crop.mocks.js";
import {
  bounds,
  expectSameCrop,
  mouseDrag,
  openCropEditor,
} from "./crop.helpers.js";

test.use({ graphqlMocks: [graphqlMocks, { scope: "test" }], identityHtml });

test("crop coordinates stay anchored to the starting image bounds through a layout shift and final release", async ({
  page,
}) => {
  const { source, selection, crop } = await openCropEditor(page);
  await mouseDrag(page, page.getByTestId("crop-handle-se"), -130, -98);
  await selection.scrollIntoViewIfNeeded();
  const image = await bounds(source);
  const before = await crop();
  const box = await bounds(selection);
  const x = box.x + box.width / 2;
  const y = box.y + box.height / 2;
  await page.mouse.move(x, y);
  await page.mouse.down();
  await page.mouse.move(x + 10, y + 10);
  await expect.poll(async () => (await crop()).x).toBeGreaterThan(before.x);
  await source.locator("..").evaluate((stage) => {
    stage.style.transform = "translate(40px, 30px)";
  });
  await page.mouse.move(x + 25, y + 20);
  await expect
    .poll(async () =>
      Math.abs((await crop()).x - before.x - (25 * 1200) / image.width),
    )
    .toBeLessThanOrEqual(1);
  await page.mouse.up();
  const after = await crop();
  expectSameCrop(after, {
    ...before,
    x: before.x + (25 * 1200) / image.width,
    y: before.y + (20 * 900) / image.height,
  });
  await source.locator("..").evaluate((stage) => {
    stage.style.transform = "";
  });
  expectSameCrop(await crop(), after);
});

test("crop blur ends a drag without saving and leaves resize and cancel controls usable", async ({
  page,
}) => {
  const writes = [];
  page.on("request", (request) => {
    if (
      request.url().endsWith("/graphql") &&
      /\bmutation\b/.test(request.postData() ?? "")
    ) {
      writes.push(request.postData());
    }
  });
  const { selection, crop } = await openCropEditor(page);
  await mouseDrag(page, page.getByTestId("crop-handle-se"), -65, -48);
  const box = await bounds(selection);
  await page.mouse.move(box.x + box.width / 2, box.y + box.height / 2);
  await page.mouse.down();
  await page.mouse.move(
    box.x + box.width / 2 + 10,
    box.y + box.height / 2 + 10,
  );
  await page.evaluate(() => window.dispatchEvent(new Event("blur")));
  const cancelled = await crop();
  await page.mouse.move(1, 1);
  await page.mouse.up();
  expectSameCrop(await crop(), cancelled);
  await mouseDrag(page, page.getByTestId("crop-handle-e"), -20, 0);
  expect((await crop()).width).toBeLessThan(cancelled.width - 1);
  await page.getByRole("button", { name: "Abbrechen", exact: true }).click();
  await expect(selection).toHaveCount(0);
  await expect(page.getByLabel("Bild hinzufügen")).toBeEnabled();
  expect(writes).toEqual([]);
});
