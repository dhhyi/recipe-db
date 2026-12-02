import { randomUUID } from "node:crypto";
import { expect, test } from "./graphql-mocks.js";
import { expectCarouselReady, setupCarousel } from "./carousel.helpers.js";

test("swiping advances the carousel", async ({ page, graphqlMocks }) => {
  const id = randomUUID();
  const images = [
    { id: "first-image", url: "/images/first.png" },
    { id: "second-image", url: "/images/second.png" },
  ];
  await setupCarousel(page, graphqlMocks, id, images);
  const carousel = page.locator("recipe-image-carousel");
  await expectCarouselReady(carousel);
  const box = await carousel.locator(".swiper").boundingBox();
  const session = await page.context().newCDPSession(page);
  try {
    await session.send("Input.dispatchTouchEvent", {
      type: "touchStart",
      touchPoints: [
        { x: box.x + box.width * 0.75, y: box.y + box.height / 2, id: 1 },
      ],
    });
    for (let step = 1; step <= 8; step += 1) {
      await session.send("Input.dispatchTouchEvent", {
        type: "touchMove",
        touchPoints: [
          {
            x: box.x + box.width * (0.75 - (0.65 * step) / 8),
            y: box.y + box.height / 2,
            id: 1,
          },
        ],
      });
      await page.waitForTimeout(20);
    }
    await session.send("Input.dispatchTouchEvent", {
      type: "touchEnd",
      touchPoints: [],
    });
  } finally {
    await session.detach();
  }
  await expect(carousel.locator(".swiper-slide-active img")).toHaveAttribute(
    "data-image-id",
    "second-image",
  );
});
