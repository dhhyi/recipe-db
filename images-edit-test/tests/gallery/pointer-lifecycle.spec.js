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
const cardBounds = (row) => bounds(row.locator("[data-gallery-card]"));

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
  const handle = page.locator(`[data-gallery-handle="${second.id}"]`);
  const card = page.locator(`[data-gallery-id="${second.id}"] article`);
  return { rows, handle, card, writes };
}

async function expectOriginal(rows, writes) {
  await expect(rows.first().getByRole("img")).toHaveAttribute(
    "src",
    first.thumbUrl,
  );
  await expect
    .poll(
      async () =>
        (await cardBounds(rows.nth(1))).y - (await cardBounds(rows.first())).y,
    )
    .toBeGreaterThan(0);
  expect(writes).toEqual([]);
}

async function expectPreview(rows) {
  await expect
    .poll(
      async () =>
        (await cardBounds(rows.nth(1))).y - (await cardBounds(rows.first())).y,
    )
    .toBeLessThan(0);
}

async function rendered(page) {
  await page.evaluate(
    () =>
      new Promise((resolve) => {
        requestAnimationFrame(() => requestAnimationFrame(resolve));
      }),
  );
}

test("mouse activation needs 5px and preview swaps at 65% card overlap without motion", async ({
  page,
}) => {
  const { rows, handle, card, writes } = await openGallery(page);
  const start = center(await bounds(handle));
  const before = await bounds(card);
  const target = await cardBounds(rows.first());
  await page.mouse.move(start.x, start.y);
  await page.mouse.down();
  await page.mouse.move(start.x, start.y - 4);
  await rendered(page);
  expect((await bounds(card)).y).toBeCloseTo(before.y, 0);
  await page.mouse.move(start.x, start.y - 5);
  await expect
    .poll(async () => (await bounds(card)).y)
    .toBeCloseTo(before.y - 5, 0);

  const grab = start.y - before.y;
  await page.mouse.move(start.x, target.y + target.height * 0.36 + grab);
  await expect
    .poll(async () => (await bounds(card)).y)
    .toBeCloseTo(target.y + target.height * 0.36, 0);
  await expectOriginal(rows, writes);
  expect((await cardBounds(rows.first())).y).toBeCloseTo(target.y, 0);
  await page.mouse.move(start.x, target.y + target.height * 0.34 + grab);
  await expectPreview(rows);
  await expect
    .poll(async () => (await bounds(card)).y)
    .toBeCloseTo(target.y + target.height * 0.34, 0);
  expect(
    await rows.evaluateAll(
      (elements) =>
        elements
          .flatMap((row) => row.getAnimations({ subtree: true }))
          .filter((animation) => animation.playState === "running").length,
    ),
  ).toBe(0);
  await page.keyboard.press("Escape");
  await page.mouse.up();
  await expectOriginal(rows, writes);
});

test("normal motion slides the other card while the grabbed card tracks directly and drop matches preview", async ({
  page,
}) => {
  await page.emulateMedia({ reducedMotion: "no-preference" });
  await page.addInitScript(() => {
    document.addEventListener("transitionrun", (event) => {
      if (
        event.propertyName === "transform" &&
        event.target.matches("[data-gallery-card]")
      ) {
        for (const animation of event.target.getAnimations()) {
          if (animation instanceof CSSTransition) animation.pause();
        }
      }
    });
  });
  const { rows, handle, card, writes } = await openGallery(page);
  const sibling = rows.first().locator("[data-gallery-card]");
  const siblingBefore = await bounds(sibling);
  const start = center(await bounds(handle));
  const grabbed = await bounds(card);
  const target = center(siblingBefore);
  await page.mouse.move(start.x, start.y);
  await page.mouse.down();
  await page.mouse.move(target.x, target.y);
  await expect
    .poll(() => sibling.evaluate((element) => element.getAnimations().length))
    .toBeGreaterThan(0);

  const slide = await sibling.evaluate((element) => {
    const transition = element
      .getAnimations()
      .find(
        (animation) =>
          animation instanceof CSSTransition &&
          animation.transitionProperty === "transform",
      );
    const duration = transition.effect.getComputedTiming().duration;
    transition.currentTime = duration / 2;
    const halfway = element.getBoundingClientRect().top;
    transition.finish();
    return {
      duration,
      halfway,
      finished: element.getBoundingClientRect().top,
    };
  });
  expect(slide.duration).toBeGreaterThan(0);
  expect(slide.halfway).toBeGreaterThan(siblingBefore.y + 1);
  expect(slide.halfway).toBeLessThan(slide.finished - 1);
  await expect
    .poll(async () => (await bounds(card)).y)
    .toBeCloseTo(target.y - (start.y - grabbed.y), 0);
  expect(await card.evaluate((element) => element.getAnimations().length)).toBe(
    0,
  );
  await expectPreview(rows);
  expect(writes).toEqual([]);

  await page.keyboard.press("Escape");
  await page.mouse.up();
  await expect(page.getByLabel("Bild hinzufügen")).toBeEnabled();
  await expect(card).toHaveCSS("transform", "none");
  await expectOriginal(rows, writes);

  const again = center(await bounds(handle));
  const destination = center(await cardBounds(rows.first()));
  await page.mouse.move(again.x, again.y);
  await page.mouse.down();
  await page.mouse.move(destination.x, destination.y);
  await expect
    .poll(() => sibling.evaluate((element) => element.getAnimations().length))
    .toBeGreaterThan(0);
  await sibling.evaluate((element) => {
    for (const animation of element.getAnimations()) animation.finish();
  });
  await expectPreview(rows);
  await page.mouse.up();
  await expect.poll(() => writes.length).toBe(1);
  expect(writes[0]).toEqual({
    recipeId: "test-recipe",
    imageIds: [second.id, first.id],
  });
  await expect(rows.first().getByRole("img")).toHaveAttribute(
    "src",
    second.thumbUrl,
  );
});

test("unrelated pointer leave and release events cannot cancel the primary drag", async ({
  page,
}) => {
  const { rows, handle, card, writes } = await openGallery(page);
  const start = center(await bounds(handle));
  const grabbed = await bounds(card);
  const target = center(await cardBounds(rows.first()));
  await page.mouse.move(start.x, start.y);
  await page.mouse.down();
  await page.mouse.move(target.x, target.y);
  await expectPreview(rows);
  await page.locator(".drag-capture").dispatchEvent("pointerleave", {
    pointerId: 99,
    pointerType: "touch",
    isPrimary: false,
    relatedTarget: null,
  });
  await page.locator("main").dispatchEvent("pointermove", {
    pointerId: 99,
    pointerType: "touch",
    isPrimary: false,
    buttons: 0,
    clientX: target.x,
    clientY: target.y,
  });
  await rendered(page);
  await expect(page.getByLabel("Bild hinzufügen")).toBeDisabled();
  await page.mouse.move(target.x, target.y + 10);
  await expect
    .poll(async () => (await bounds(card)).y)
    .toBeCloseTo(target.y + 10 - (start.y - grabbed.y), 0);
  await expectPreview(rows);
  await page.keyboard.press("Escape");
  await page.mouse.up();
  await expect(page.getByLabel("Bild hinzufügen")).toBeEnabled();
  await expectOriginal(rows, writes);
});

test("non-primary and non-left pointer starts do not lock the next pen drag", async ({
  page,
  context,
}) => {
  const { rows, handle, writes } = await openGallery(page);
  const start = center(await bounds(handle));
  const end = center(await cardBounds(rows.first()));
  for (const invalid of [
    { isPrimary: false, button: 0 },
    { isPrimary: true, button: 2 },
  ]) {
    await handle.dispatchEvent("pointerdown", {
      pointerId: 99,
      pointerType: "pen",
      clientX: start.x,
      clientY: start.y,
      buttons: 1,
      ...invalid,
    });
    await expect(page.getByLabel("Bild hinzufügen")).toBeEnabled();
  }
  const client = await context.newCDPSession(page);
  try {
    await client.send("Input.dispatchMouseEvent", {
      type: "mousePressed",
      ...start,
      button: "left",
      buttons: 1,
      clickCount: 1,
      pointerType: "pen",
    });
    await client.send("Input.dispatchMouseEvent", {
      type: "mouseMoved",
      ...end,
      button: "left",
      buttons: 1,
      pointerType: "pen",
    });
    await expectPreview(rows);
    await client.send("Input.dispatchMouseEvent", {
      type: "mouseReleased",
      ...end,
      button: "left",
      buttons: 0,
      clickCount: 1,
      pointerType: "pen",
    });
    await expect.poll(() => writes.length).toBe(1);
    expect(writes[0]).toEqual({
      recipeId: "test-recipe",
      imageIds: [second.id, first.id],
    });
  } finally {
    await client.detach();
  }
});

test("a same-turn move and release uses release coordinates, not stale measurements", async ({
  page,
}) => {
  const { rows, handle, writes } = await openGallery(page);
  const start = center(await bounds(handle));
  const end = center(await cardBounds(rows.first()));
  // Dispatch a browser event burst in one task, before async DOM measurements
  // can finish. No application ports or internal state are involved.
  await handle.evaluate(
    (element, { start, end }) => {
      const send = (type, point, buttons) =>
        element.dispatchEvent(
          new PointerEvent(type, {
            bubbles: true,
            pointerId: 71,
            pointerType: "mouse",
            isPrimary: true,
            button: 0,
            buttons,
            clientX: point.x,
            clientY: point.y,
          }),
        );
      send("pointerdown", start, 1);
      send("pointermove", end, 1);
      send("pointerup", start, 0);
    },
    { start, end },
  );
  await rendered(page);
  await expect(page.getByLabel("Bild hinzufügen")).toBeEnabled();
  await expectOriginal(rows, writes);

  await handle.evaluate(
    (element, { start, end }) => {
      for (const [type, point, buttons] of [
        ["pointerdown", start, 1],
        ["pointermove", start, 1],
        ["pointerup", end, 0],
      ]) {
        element.dispatchEvent(
          new PointerEvent(type, {
            bubbles: true,
            pointerId: 72,
            pointerType: "mouse",
            isPrimary: true,
            button: 0,
            buttons,
            clientX: point.x,
            clientY: point.y,
          }),
        );
      }
    },
    { start, end },
  );
  await expect.poll(() => writes.length).toBe(1);
  expect(writes[0]).toEqual({
    recipeId: "test-recipe",
    imageIds: [second.id, first.id],
  });
  await expect(page.getByLabel("Bild hinzufügen")).toBeEnabled();
});

for (const reason of ["resize", "blur", "outside-window", "released-outside"]) {
  test(`${reason} cancels preview without writes and permits a fresh drag`, async ({
    page,
  }) => {
    const { rows, handle, writes } = await openGallery(page);
    const start = center(await bounds(handle));
    const end = center(await cardBounds(rows.first()));
    await page.mouse.move(start.x, start.y);
    await page.mouse.down();
    await page.mouse.move(end.x, end.y);
    await expectPreview(rows);
    if (reason === "resize") {
      const size = page.viewportSize();
      await page.setViewportSize({ ...size, width: size.width - 20 });
    } else if (reason === "blur") {
      await page.evaluate(() => window.dispatchEvent(new Event("blur")));
    } else if (reason === "outside-window") {
      await page.mouse.move(-10, -10);
    } else {
      await page.locator("main").dispatchEvent("pointermove", {
        pointerId: 1,
        pointerType: "mouse",
        isPrimary: true,
        buttons: 0,
        clientX: end.x,
        clientY: end.y,
      });
    }
    await page.mouse.up();
    if (reason === "outside-window") {
      await page.mouse.move(start.x, start.y);
    }
    await expect(page.getByLabel("Bild hinzufügen")).toBeEnabled();
    await expectOriginal(rows, writes);
    const again = center(await bounds(handle));
    await page.mouse.move(again.x, again.y);
    await page.mouse.down();
    const destination = center(await cardBounds(rows.first()));
    await page.mouse.move(destination.x, destination.y);
    await expectPreview(rows);
    await page.keyboard.press("Escape");
    await page.mouse.up();
    await expectOriginal(rows, writes);
  });
}
