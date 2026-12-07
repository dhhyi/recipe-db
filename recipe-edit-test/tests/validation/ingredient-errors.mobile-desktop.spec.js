import { test, expect } from "../../fixtures.js";

const ingredient = (amount) => ({
  name: "",
  amount,
  unit: "g",
  optional: false,
});
const entries = [
  {
    argumentName: "value",
    pointer: "/ingredients/0/name",
    detail: "too short",
  },
  {
    argumentName: "value",
    pointer: "/ingredients/1/name",
    detail: "too short",
  },
  {
    argumentName: "value",
    pointer: "/ingredients/1/amount",
    detail: "bad amount",
  },
  { argumentName: "value", pointer: "/ingredients/1/unit", detail: "bad unit" },
];
test.use({
  identityHtml: '<header-component auth-role="owner"></header-component>',
  graphqlMocks: [
    [
      {
        operationName: "MyCapabilities",
        variables: {},
        response: {
          data: {
            maintenance: false,
            myCapabilities: { role: "owner", canManageRecipes: true },
          },
        },
      },
      {
        operationName: "RecipeById",
        variables: { id: "recipe-1" },
        response: {
          data: {
            recipe: {
              id: "recipe-1",
              name: "Soup",
              method: "Mix",
              inspirations: [],
              ingredients: [ingredient("1"), ingredient("2")],
            },
            inspirationsOnline: false,
          },
        },
      },
      {
        operationName: "UpdateRecipe",
        variables: {
          id: "recipe-1",
          input: {
            name: "Soup",
            method: "Stir",
            ingredients: [ingredient("1"), ingredient("2")],
          },
        },
        response: {
          data: { updateRecipe: null },
          errors: [
            {
              message: "Invalid recipe",
              extensions: {
                code: "schema-validation-failed",
                status: 422,
                errors: entries,
              },
            },
          ],
        },
      },
    ],
    { scope: "test" },
  ],
});

for (const motion of ["no-preference", "reduce"]) {
  test(`inline validation layout and ${motion} motion`, async ({
    page,
    graphqlGates,
  }) => {
    await page.emulateMedia({ reducedMotion: motion });
    await page.addInitScript(() => {
      window.validationTransitions = [];
      document.addEventListener("transitionrun", (event) => {
        if (
          event.target.classList.contains("ingredient-error") &&
          event.propertyName === "grid-template-rows"
        ) {
          const animation = event.target.getAnimations()[0];
          if (animation) {
            animation.pause();
            window.validationTransitions.push(animation);
          }
        }
      });
    });
    await page.goto("/edit/recipe-1");
    await page.getByRole("textbox", { name: "Zubereitung" }).fill("Stir");
    const first = page.locator("#ingredient-name-0");
    const second = page.locator("#ingredient-name-1");
    const amount = page.locator("#ingredient-amount-unit-1");
    const before = await second.boundingBox();
    const gate = graphqlGates.hold("UpdateRecipe");
    await first.focus();
    await first.press("Enter");
    await gate.started;
    await expect(first).toBeFocused();
    await expect(first).toHaveAttribute("readonly", "");
    await expect(
      page.getByRole("button", { name: "Speichern" }),
    ).toBeDisabled();
    gate.release();
    await expect(first).toHaveAccessibleDescription(
      "Zutat darf nicht leer sein. too short",
    );
    await expect(second).toHaveAccessibleDescription(
      "Zutat darf nicht leer sein. too short",
    );
    await expect(amount).toHaveAccessibleDescription("bad amount bad unit");
    await expect(first).toBeFocused();
    if (motion === "no-preference") {
      await expect
        .poll(() => page.evaluate(() => window.validationTransitions.length))
        .toBeGreaterThan(0);
    }
    const info = await page.evaluate(() => {
      const first = document.querySelector("#ingredient-name-0");
      const helper = document.querySelector("#ingredient-name-0-helper");
      const second = document.querySelector("#ingredient-name-1");
      const animations = window.validationTransitions;
      const details = animations.map((a) => ({
        duration: a.effect.getTiming().duration,
        playState: a.playState,
      }));
      animations.forEach((a) => {
        a.pause();
        a.currentTime = 100;
      });
      return {
        viewport: innerWidth,
        docWidth: document.documentElement.scrollWidth,
        input: first.getBoundingClientRect().toJSON(),
        helper: helper.getBoundingClientRect().toJSON(),
        second: second.getBoundingClientRect().toJSON(),
        animations: details,
      };
    });
    expect(info.docWidth).toBeLessThanOrEqual(info.viewport);
    expect(info.helper.left).toBeGreaterThanOrEqual(info.input.left - 1);
    expect(info.helper.right).toBeLessThanOrEqual(info.input.right + 1);
    expect(info.helper.top).toBeGreaterThanOrEqual(info.input.bottom - 1);
    if (motion === "no-preference") {
      expect(info.animations.some((a) => a.duration === 200)).toBeTruthy();
      expect(info.second.top).toBeGreaterThan(before.y);
    } else {
      expect(info.animations).toHaveLength(0);
      expect(info.second.top).toBeGreaterThan(before.y);
    }
    await page.evaluate(() =>
      document.getAnimations().forEach((a) => a.finish()),
    );
    await page.evaluate(() => {
      window.validationTransitions = [];
    });
    await first.fill("Salt");
    await expect(first).toBeFocused();
    await expect(first).toHaveValue("Salt");
    await expect(second).toHaveAccessibleDescription(
      "Zutat darf nicht leer sein. too short",
    );
    await expect(amount).toHaveAccessibleDescription("bad amount bad unit");
    if (motion === "no-preference") {
      await expect
        .poll(() => page.evaluate(() => window.validationTransitions.length))
        .toBeGreaterThan(0);
      expect(
        await page.evaluate(
          () => window.validationTransitions[0].effect.getTiming().duration,
        ),
      ).toBe(200);
    } else {
      expect(
        await page.evaluate(() => window.validationTransitions.length),
      ).toBe(0);
    }
    await page.evaluate(() => {
      const animate = Element.prototype.animate;
      Element.prototype.animate = function (...args) {
        const animation = animate.apply(this, args);
        animation.pause();
        return animation;
      };
    });
    await page.getByRole("button", { name: "Zutat entfernen" }).first().click();
    if (motion === "no-preference") {
      const ghost = page.locator("body > [aria-hidden][inert]");
      await expect(ghost).toHaveCount(1);
      await expect(ghost.locator("[id]")).toHaveCount(0);
    }
    await expect(
      page.locator("#ingredient-name-0"),
    ).toHaveAccessibleDescription("Zutat darf nicht leer sein. too short");
  });
}
