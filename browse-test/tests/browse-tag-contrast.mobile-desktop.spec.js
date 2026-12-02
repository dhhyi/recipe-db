import { expect, test } from "./graphql-mocks.js";
import { browseServices, searchResults } from "./browse-search.helpers.js";
import { controls, identity } from "./degraded.helpers.js";
import { tagCategories } from "./tag-category-mocks.js";

const colors = [
  ...tagCategories.map((category) => category.color),
  "#000000",
  "#ffffff",
];

for (const { name, preference, explicit, dark } of [
  { name: "automatic light", preference: "light", explicit: null, dark: false },
  { name: "automatic dark", preference: "dark", explicit: null, dark: true },
  {
    name: "explicit light",
    preference: "dark",
    explicit: "light",
    dark: false,
  },
  { name: "explicit dark", preference: "light", explicit: "dark", dark: true },
]) {
  test.describe(name, () => {
    test.use({ colorScheme: preference });

    test("category colors remain distinguishable and readable", async ({
      page,
      graphqlMocks,
    }) => {
      const listing = searchResults("*", 1, colors.length, []);
      listing.response.data.searchRecipes.recipes = colors.map(
        (color, index) => ({
          id: `recipe-${index}`,
          name: `Recipe ${index}`,
          tags: [
            {
              id: `tag-${index}`,
              name: `Tag ${index}`,
              category: {
                id: `category-${index}`,
                name: `Category ${index}`,
                color,
              },
            },
          ],
          image: null,
          rating: null,
        }),
      );
      await graphqlMocks.add([
        browseServices(),
        listing,
        controls("anonymous"),
        identity("anonymous"),
      ]);
      await page.goto("/");
      if (explicit) {
        await page.evaluate((theme) => {
          document.documentElement.dataset.theme = theme;
        }, explicit);
      }
      const pills = page.locator("[data-recipe-tag]");
      await expect(pills).toHaveCount(colors.length);
      for (const [index, color] of colors.entries()) {
        await expect(pills.nth(index)).toHaveAttribute(
          "aria-label",
          `Category ${index}: Tag ${index}`,
        );
        await expect(pills.nth(index)).toHaveAttribute(
          "style",
          new RegExp(color),
        );
      }
      const results = await pills.evaluateAll(async (elements) => {
        await Promise.all(
          elements.flatMap((element) =>
            element.getAnimations().map((animation) => animation.finished),
          ),
        );
        const context = document.createElement("canvas").getContext("2d");
        function color(value) {
          context.clearRect(0, 0, 1, 1);
          context.fillStyle = value;
          context.fillRect(0, 0, 1, 1);
          const [red, green, blue, alpha] = context.getImageData(
            0,
            0,
            1,
            1,
          ).data;
          const linear = [red, green, blue].map((part) => {
            const channel = part / 255;
            return channel <= 0.04045
              ? channel / 12.92
              : ((channel + 0.055) / 1.055) ** 2.4;
          });
          return {
            luminance:
              0.2126 * linear[0] + 0.7152 * linear[1] + 0.0722 * linear[2],
            alpha,
          };
        }
        return elements.map((element) => {
          const style = getComputedStyle(element);
          const foreground = color(style.color);
          const background = color(style.backgroundColor);
          const [lighter, darker] = [
            foreground.luminance,
            background.luminance,
          ].sort((a, b) => b - a);
          return {
            background: style.backgroundColor,
            text: style.color,
            backgroundLuminance: background.luminance,
            alpha: background.alpha,
            contrast: (lighter + 0.05) / (darker + 0.05),
          };
        });
      });
      for (const [index, result] of results.entries()) {
        expect(result.alpha, colors[index]).toBe(255);
        expect(result.contrast, colors[index]).toBeGreaterThanOrEqual(4.5);
      }
      expect(new Set(results.map((result) => result.background)).size).toBe(
        colors.length,
      );
      expect(new Set(results.map((result) => result.text)).size).toBe(
        colors.length,
      );
      const blackBackground =
        results[colors.indexOf("#000000")].backgroundLuminance;
      if (dark) expect(blackBackground).toBeLessThan(0.2);
      else expect(blackBackground).toBeGreaterThan(0.2);
    });
  });
}
