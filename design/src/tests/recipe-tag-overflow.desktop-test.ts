import { afterEach, describe, expect, it } from "vitest";
import { userEvent } from "vitest/browser";

import "../design.css";

describe("recipe tag overflow link", () => {
  afterEach(() => {
    document.body.replaceChildren();
    delete document.documentElement.dataset.theme;
  });

  for (const theme of ["light", "dark"]) {
    it(`remains borderless and unadorned in ${theme} mode`, async () => {
      document.documentElement.dataset.theme = theme;
      document.body.innerHTML = `
        <a class="recipe-tag" data-tag-overflow href="/recipe/1">+4</a>
        <a class="recipe-tag" href="/tags/1">Tag</a>
      `;
      const overflow = document.querySelector<HTMLElement>(
        "[data-tag-overflow]",
      )!;
      const tag = document.querySelector<HTMLElement>(
        "a:not([data-tag-overflow])",
      )!;
      const style = () => getComputedStyle(overflow);

      expect(style().borderTopWidth).toBe("0px");
      expect(style().backgroundColor).toBe("rgba(0, 0, 0, 0)");
      expect(style().textDecorationLine).toBe("none");
      await userEvent.hover(overflow);
      expect(style().textDecorationLine).toBe("none");
      await userEvent.unhover(overflow);
      await userEvent.tab();
      expect(document.activeElement).toBe(overflow);
      expect(style().textDecorationLine).toBe("none");
      expect(style().outlineStyle).not.toBe("none");
      await userEvent.hover(tag);
      expect(getComputedStyle(tag).textDecorationLine).toBe("underline");
    });
  }
});
