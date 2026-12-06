import { render } from "lit";
import { describe, expect, it } from "vitest";
import { page } from "vitest/browser";
import type { StoryObj } from "@storybook/web-components-vite";

import { Bulleted, Ordered } from "../stories/Lists.stories.ts";

type Story = StoryObj;

async function assertListScreenshot(
  name: string,
  story: Story,
  markerType: "decimal" | "disc",
) {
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
  expect(lists.length).toBeGreaterThan(0);
  for (const list of lists) {
    expect(getComputedStyle(list).listStyleType).toBe(markerType);
    for (const item of list.children) {
      expect(getComputedStyle(item).listStyleType).toBe(markerType);
    }
  }
  await document.fonts.ready;
  await new Promise<void>((resolve) =>
    requestAnimationFrame(() => requestAnimationFrame(() => resolve())),
  );
  await expect(
    page.elementLocator(canvas.querySelector("main")!),
  ).toMatchScreenshot(`${name}-list`);
}

describe("shared list visual baselines", () => {
  it("matches the ordered list story", async () => {
    await page.viewport(800, 600);
    await assertListScreenshot("ordered", Ordered, "decimal");
  });

  it("matches the bulleted list story", async () => {
    await page.viewport(800, 600);
    await assertListScreenshot("bulleted", Bulleted, "disc");
  });

  it("preserves intentionally unmarked list layouts", () => {
    const main = document.createElement("main");
    const flexList = document.createElement("ul");
    flexList.className = "flex";
    const flexItem = document.createElement("li");
    flexItem.className = "flex";
    flexList.append(flexItem);

    const unmarkedList = document.createElement("ul");
    const unmarkedItem = document.createElement("li");
    unmarkedItem.className = "list-none";
    unmarkedList.append(unmarkedItem);
    const paragraph = document.createElement("p");
    main.append(paragraph, flexList, unmarkedList);
    document.body.replaceChildren(main);

    const paragraphStyles = getComputedStyle(paragraph);
    for (const list of [flexList, unmarkedList]) {
      const styles = getComputedStyle(list);
      expect(styles.marginBlockStart).toBe(paragraphStyles.marginBlockStart);
      expect(styles.marginBlockEnd).toBe(paragraphStyles.marginBlockEnd);
      expect(styles.paddingInlineStart).toBe("0px");
    }
    expect(getComputedStyle(flexList).listStyleType).toBe("none");
    expect(getComputedStyle(flexItem).display).toBe("flex");
    expect(getComputedStyle(unmarkedItem).listStyleType).toBe("none");
  });
});
