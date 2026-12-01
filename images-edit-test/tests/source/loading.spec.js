import { test, expect } from "../../fixtures.js";
import { pngFile } from "../png.js";
import { graphqlMocks, identityHtml, imageMocks } from "./source.mocks.js";

test.use({
  graphqlMocks: [graphqlMocks, { scope: "test" }],
  identityHtml,
  imageMocks,
});

async function observeNativeImages(page) {
  await page.addInitScript(() => {
    window.failedImageDecodes = 0;
    window.nativeImageAttempts = 0;
    window.nativeDecodeAttempts = 0;
    window.Image = class extends Image {
      constructor(...args) {
        super(...args);
        window.nativeImageAttempts++;
        this.addEventListener("error", () => window.failedImageDecodes++);
      }

      decode() {
        window.nativeDecodeAttempts++;
        return super.decode();
      }
    };
  });
}

const nativeAttempts = (page) =>
  page.evaluate(() => ({
    images: window.nativeImageAttempts,
    decodes: window.nativeDecodeAttempts,
  }));

test("native image decode failure restores the gallery and permits another selection", async ({
  page,
}) => {
  await observeNativeImages(page);
  await page.goto("/images-edit/test-recipe");
  const add = page.getByLabel("Bild hinzufügen");
  const file = pngFile(1200, 900);
  // Keep the valid dimensions and container chunks, but omit pixel data so
  // metadata succeeds and the real browser image decoder rejects the source.
  await add.setInputFiles({
    ...file,
    buffer: Buffer.concat([
      file.buffer.subarray(0, 33),
      file.buffer.subarray(-12),
    ]),
  });
  await expect(page.getByRole("alert")).toContainText(
    "Das Bild konnte nicht gelesen werden.",
  );
  expect(await page.evaluate(() => window.failedImageDecodes)).toBe(1);
  await expect(page.getByTestId("crop-selection")).toHaveCount(0);
  await expect(
    page.getByRole("img", { name: "Rezeptbild 1" }),
  ).toHaveJSProperty("naturalWidth", 4);
  await expect(add).toBeEnabled();
  await add.setInputFiles(file);
  await expect(page.getByTestId("crop-source")).toHaveJSProperty(
    "naturalWidth",
    1200,
  );
  await expect(page.getByTestId("crop-selection")).toBeVisible();
});

test("a failed native source read unlocks the editor without decoding or writing", async ({
  page,
}) => {
  await observeNativeImages(page);
  await page.addInitScript(() => {
    const open = XMLHttpRequest.prototype.open;
    const send = XMLHttpRequest.prototype.send;
    const localReads = new WeakSet();
    let fail = true;
    XMLHttpRequest.prototype.open = function (method, url, ...rest) {
      if (/^(blob:|data:)/.test(String(url))) localReads.add(this);
      return open.call(this, method, url, ...rest);
    };
    XMLHttpRequest.prototype.send = function (...args) {
      if (fail && localReads.has(this)) {
        fail = false;
        queueMicrotask(() => this.dispatchEvent(new ProgressEvent("error")));
        return;
      }
      return send.apply(this, args);
    };
  });
  await page.goto("/images-edit/test-recipe");
  const add = page.getByLabel("Bild hinzufügen");
  const file = pngFile(1200, 900);
  await add.setInputFiles(file);
  await expect(page.getByRole("alert")).toContainText(
    "Das Bild konnte nicht gelesen werden.",
  );
  await expect(page.getByTestId("crop-source")).toHaveCount(0);
  await expect(add).toBeEnabled();
  expect(await nativeAttempts(page)).toEqual({ images: 0, decodes: 0 });

  // Declare an unsafe pixel count in a tiny source. Its pixel data must never
  // reach the native decoder.
  const oversized = pngFile(1, 1);
  oversized.buffer.writeUInt32BE(8001, 16);
  oversized.buffer.writeUInt32BE(5000, 20);
  await add.setInputFiles(oversized);
  await expect(page.getByRole("alert")).toContainText(
    "Erlaubt sind höchstens 40 Millionen Pixel.",
  );
  await expect(add).toBeEnabled();
  expect(await nativeAttempts(page)).toEqual({ images: 0, decodes: 0 });

  await add.setInputFiles(file);
  await expect(page.getByTestId("crop-source")).toHaveJSProperty(
    "naturalWidth",
    1200,
  );
  await expect(page.getByTestId("crop-selection")).toBeVisible();
  expect(await nativeAttempts(page)).toEqual({ images: 1, decodes: 1 });
});
