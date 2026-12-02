import { afterEach, describe, expect, it } from "vitest";

import "../design.css";

function rgb(color: string) {
  const canvas = document.createElement("canvas");
  canvas.width = canvas.height = 1;
  const context = canvas.getContext("2d")!;
  context.fillStyle = color;
  context.fillRect(0, 0, 1, 1);
  return Array.from(context.getImageData(0, 0, 1, 1).data.slice(0, 3));
}

function luminance(color: number[]) {
  const linear = color.map((value) => {
    const channel = value / 255;
    return channel <= 0.04045
      ? channel / 12.92
      : ((channel + 0.055) / 1.055) ** 2.4;
  });
  return 0.2126 * linear[0] + 0.7152 * linear[1] + 0.0722 * linear[2];
}

describe("recipe tag colors", () => {
  afterEach(() => {
    document.body.replaceChildren();
    delete document.documentElement.dataset.theme;
  });

  for (const theme of ["light", "dark"]) {
    it(`keeps colorful category tags readable in ${theme} mode`, () => {
      document.documentElement.dataset.theme = theme;
      const tag = document.createElement("span");
      tag.className = "recipe-tag";
      document.body.append(tag);

      for (const color of [
        "#93c5fd",
        "#86efac",
        "#d8b4fe",
        "#9ca3af",
        "#000000",
        "#ffffff",
        "#ff0000",
      ]) {
        tag.style.setProperty("--category-color", color);
        const style = getComputedStyle(tag);
        const background = rgb(style.backgroundColor);
        const text = rgb(style.color);
        const [lighter, darker] = [luminance(background), luminance(text)].sort(
          (a, b) => b - a,
        );
        expect(
          (lighter + 0.05) / (darker + 0.05),
          color,
        ).toBeGreaterThanOrEqual(4.5);
        if (color === "#93c5fd") {
          const surface = theme === "light" ? 255 : 0;
          expect(
            Math.max(
              ...background.map((channel) => Math.abs(channel - surface)),
            ),
          ).toBeGreaterThan(40);
        }
      }
    });
  }
});
