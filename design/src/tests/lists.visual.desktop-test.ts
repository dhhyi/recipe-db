import { render } from "lit";
import { describe, expect, it } from "vitest";
import { page } from "vitest/browser";

import { Bulleted, Ordered } from "../stories/Lists.stories.ts";

describe("shared list visual baselines", () => {
  it("matches the ordered and bulleted list stories", async () => {
    await page.viewport(800, 600);

    for (const [name, story] of [
      ["ordered", Ordered],
      ["bulleted", Bulleted],
    ] as const) {
      const canvas = document.createElement("div");
      document.body.replaceChildren(canvas);
      const storyRender = story.render;
      if (!storyRender) throw new Error(`Missing render function for ${name}`);
      render(
        storyRender(
          {} as Parameters<typeof storyRender>[0],
          {} as Parameters<typeof storyRender>[1],
        ),
        canvas,
      );
      const lists = canvas.querySelectorAll("main ol, main ul");
      const markerTypes =
        name === "ordered" ? ["decimal", "lower-alpha"] : ["disc", "circle"];
      for (const [index, list] of lists.entries()) {
        const styles = getComputedStyle(list);
        expect(styles.listStyleType).toBe(markerTypes[index]);
        expect(
          Number.parseFloat(styles.paddingInlineStart) /
            Number.parseFloat(styles.fontSize),
        ).toBe(1.5);
      }
      await document.fonts.ready;
      await new Promise<void>((resolve) =>
        requestAnimationFrame(() => requestAnimationFrame(() => resolve())),
      );
      await expect(
        page.elementLocator(canvas.querySelector("main")!),
      ).toMatchScreenshot(`${name}-list`);
    }
  });
});
