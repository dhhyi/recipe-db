import {
  test as base,
  expect,
  waitForRecipeIndexed,
  waitForRecipePageText,
} from "./fixtures.js";

const test = base.extend({
  context: async ({ ownerIdentity }, use) => {
    await use(ownerIdentity.browserContext);
  },
  page: async ({ context }, use) => {
    const page = await context.newPage();
    await use(page);
    await page.close();
  },
});

test("a new recipe's first rotated photo saves the browser crop and appears in Browse", async ({
  page,
  request,
}) => {
  const name = "E2E rotated photo";
  await page.goto("/");
  await page.locator("[data-add-recipe]").click();
  await expect(page.getByRole("heading", { level: 1 })).toHaveText(
    "Neues Rezept",
  );
  await page.getByRole("textbox", { name: "Name", exact: true }).fill(name);
  await page.locator("#ingredient-amount-unit-0").fill("250 ml");
  await page.locator("#ingredient-name-0").fill("Milch");
  await page.locator("#method").fill("Milch erwärmen.");
  await page.getByRole("button", { name: "Speichern", exact: true }).click();
  await expect(page).toHaveURL(/\/edit\/[0-9a-f-]{36}$/);
  const recipe = { id: new URL(page.url()).pathname.split("/").at(-1), name };

  const jpeg = await page.evaluate(() => {
    const canvas = document.createElement("canvas");
    canvas.width = 1200;
    canvas.height = 900;
    const context = canvas.getContext("2d");
    for (const [color, x, y] of [
      ["#dc3c1e", 0, 0],
      ["#1e3cdc", 600, 0],
      ["#dcb41e", 0, 450],
      ["#1eb4dc", 600, 450],
    ]) {
      context.fillStyle = color;
      context.fillRect(x, y, 600, 450);
    }
    return canvas.toDataURL("image/jpeg", 0.95).split(",")[1];
  });
  const bytes = Buffer.from(jpeg, "base64");
  // EXIF orientation 6: rotate 90 degrees clockwise, without mirroring.
  const exif = Buffer.from(
    "ffe1002245786966000049492a0008000000010012010300010000000600000000000000",
    "hex",
  );
  const file = Buffer.concat([bytes.subarray(0, 2), exif, bytes.subarray(2)]);

  await waitForRecipeIndexed(request, recipe.id);
  const tileImage = page
    .getByRole("link", { name: `Bild von Rezept ${recipe.name}` })
    .getByRole("img", { name: recipe.name, exact: true });
  await page
    .getByRole("link", { name: "Zurück zum Rezept", exact: true })
    .click();
  const recipeImage = page
    .locator("recipe-image-carousel")
    .getByRole("img", { name: recipe.name, exact: true })
    .first();
  await expect(recipeImage).toHaveCount(0);

  await page.getByRole("button", { name: "Bearbeiten", exact: true }).click();
  await page
    .getByRole("link", { name: "Bilder bearbeiten", exact: true })
    .click();
  await expect(page).toHaveURL(`/images-edit/${recipe.id}`);
  await expect(page.locator("#gallery-heading")).toHaveText(
    `Bilder für ${recipe.name} verwalten`,
  );
  const galleryImages = page.getByRole("img", { name: /^Rezeptbild \d+$/ });
  await expect(
    page.getByText("Kein Bild vorhanden.", { exact: true }),
  ).toBeVisible();
  await expect(galleryImages).toHaveCount(0);
  const input = page.getByLabel("Bild hinzufügen");
  await expect(input).toBeEnabled();
  await input.setInputFiles({
    name: "phone.jpg",
    mimeType: "image/jpeg",
    buffer: file,
  });
  const source = page.getByTestId("crop-source");
  const selection = page.getByTestId("crop-selection");
  await expect(selection).toBeVisible();
  await expect(source).toHaveJSProperty("naturalWidth", 900);
  await expect(source).toHaveJSProperty("naturalHeight", 1200);

  const handle = page.getByTestId("crop-handle-se");
  await handle.scrollIntoViewIfNeeded();
  const box = await handle.boundingBox();
  expect(box).not.toBeNull();
  await page.mouse.move(box.x + box.width / 2, box.y + box.height / 2);
  await page.mouse.down();
  await page.mouse.move(
    box.x + box.width / 2 - 30,
    box.y + box.height / 2 - 22,
    {
      steps: 8,
    },
  );
  await page.mouse.up();

  const crop = await selection.evaluate((element) => {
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
  expect(crop.width).toBeLessThan(900);
  const expectedImage = await source.evaluate((image, selected) => {
    const canvas = document.createElement("canvas");
    canvas.width = 300;
    canvas.height = 225;
    const context = canvas.getContext("2d");
    context.drawImage(
      image,
      selected.x,
      selected.y,
      selected.width,
      selected.height,
      0,
      0,
      canvas.width,
      canvas.height,
    );
    return canvas.toDataURL();
  }, crop);

  const uploadResponsePromise = page.waitForResponse(
    (response) =>
      response.request().method() === "POST" &&
      new URL(response.url()).pathname === "/graphql" &&
      response
        .request()
        .headers()
        ["content-type"]?.includes("multipart/form-data"),
  );
  let uploadRequests = 0;
  const countUpload = (request) => {
    if (
      request.method() === "POST" &&
      new URL(request.url()).pathname === "/graphql" &&
      request.headers()["content-type"]?.includes("multipart/form-data")
    ) {
      uploadRequests++;
    }
  };
  page.on("request", countUpload);
  // Chromium omits multipart file bytes from Playwright's request postData.
  // Observe the FormData passed to XHR without replaying or changing the request.
  await page.evaluate(() => {
    const uploads = new WeakSet();
    const open = XMLHttpRequest.prototype.open;
    const send = XMLHttpRequest.prototype.send;
    XMLHttpRequest.prototype.open = function (method, url, ...args) {
      if (
        method.toUpperCase() === "POST" &&
        new URL(url, location.href).pathname === "/graphql"
      ) {
        uploads.add(this);
      }
      return open.call(this, method, url, ...args);
    };
    XMLHttpRequest.prototype.send = function (body) {
      if (
        uploads.has(this) &&
        body instanceof FormData &&
        body.get("0") instanceof File
      ) {
        window.__e2eUpload = body;
        XMLHttpRequest.prototype.open = open;
        XMLHttpRequest.prototype.send = send;
      }
      return send.call(this, body);
    };
  });
  await page.getByRole("button", { name: "Speichern", exact: true }).click();
  const uploadResponse = await uploadResponsePromise;
  expect(uploadRequests).toBe(1);
  page.off("request", countUpload);
  const uploaded = await page.evaluate(async (expectedBase64) => {
    const body = window.__e2eUpload;
    if (!body) return null;
    const image = body.get("0");
    const actual = new Uint8Array(await image.arrayBuffer());
    const expected = atob(expectedBase64);
    return {
      original:
        actual.length === expected.length &&
        actual.every((byte, index) => byte === expected.charCodeAt(index)),
      name: image.name,
      type: image.type,
      crop: JSON.parse(body.get("operations")).variables.crop,
      map: JSON.parse(body.get("map")),
    };
  }, file.toString("base64"));
  expect(uploaded).toEqual({
    original: true,
    name: "phone.jpg",
    type: "image/jpeg",
    crop,
    map: { 0: ["variables.file"] },
  });
  expect(uploadResponse.ok()).toBeTruthy();
  const uploadResult = await uploadResponse.json();
  expect(uploadResult.errors).toBeUndefined();
  const savedImage = uploadResult.data?.addImage;
  expect(savedImage).toMatchObject({
    url: expect.any(String),
    thumbUrl: expect.any(String),
  });
  await expect(
    page.getByRole("status").filter({ hasText: "Bild gespeichert." }),
  ).toBeVisible();
  await expect(selection).toHaveCount(0);
  await expect(
    page.getByText("Kein Bild vorhanden.", { exact: true }),
  ).toHaveCount(0);
  await expect(galleryImages).toHaveCount(1);
  await expect(page.getByText("Standardbild", { exact: true })).toHaveCount(1);
  const thumbnail = galleryImages.first();
  await expect(thumbnail).toBeVisible();
  await expect(thumbnail).toHaveAttribute("src", savedImage.thumbUrl);
  await expect
    .poll(() =>
      thumbnail.evaluate(async (image, expected) => {
        if (!image.complete || !image.naturalWidth) return null;
        const reference = new Image();
        reference.src = expected;
        await reference.decode();
        const canvas = document.createElement("canvas");
        canvas.width = image.naturalWidth;
        canvas.height = image.naturalHeight;
        const context = canvas.getContext("2d");
        context.drawImage(image, 0, 0);
        const actual = context.getImageData(
          0,
          0,
          canvas.width,
          canvas.height,
        ).data;
        context.drawImage(reference, 0, 0);
        const pixels = context.getImageData(
          0,
          0,
          canvas.width,
          canvas.height,
        ).data;
        let difference = 0;
        for (let i = 0; i < actual.length; i++) {
          difference += Math.abs(actual[i] - pixels[i]);
        }
        return {
          width: canvas.width,
          height: canvas.height,
          matches: difference / actual.length < 3,
        };
      }, expectedImage),
    )
    .toEqual({ width: 300, height: 225, matches: true });

  await waitForRecipePageText(request, recipe.id, savedImage.url);
  await page
    .getByRole("link", { name: "Zurück zum Rezept", exact: true })
    .click();
  await expect(recipeImage).toHaveAttribute("src", savedImage.url);
  await expect
    .poll(
      async () => {
        const response = await request.get("/");
        return (
          response.ok() && (await response.text()).includes(savedImage.thumbUrl)
        );
      },
      {
        message: "Browse overview reflects the new default image",
        timeout: 15_000,
      },
    )
    .toBe(true);
  await page.getByRole("link", { name: "Zur Startseite", exact: true }).click();
  await expect(tileImage).toHaveAttribute("src", savedImage.thumbUrl);
});
