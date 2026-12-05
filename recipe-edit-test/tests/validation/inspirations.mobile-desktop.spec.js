import { test, expect } from "../../fixtures.js";
import { graphqlMocks, identityHtml } from "./inspirations.mocks.js";

test.use({
  graphqlMocks: [graphqlMocks, { scope: "test" }],
  identityHtml,
  returnDocument: "<title>Return destination</title>",
});

async function createUnresolvedIngredients(page) {
  await page.goto("/edit/new");
  const name = page.getByRole("textbox", { name: "Name", exact: true });
  const inspiration = page.locator("#inspiration-0");
  await name.fill("New soup");
  await inspiration.fill("https://");
  await page.getByRole("button", { name: "Speichern" }).click();
  await expect(page).toHaveURL(/\/edit\/created-1$/);
  await name.fill("New soup revised");
  await inspiration.fill("https://example.net");
  await page.getByRole("button", { name: "Erneut speichern" }).click();
  await expect(page.getByRole("alert")).toContainText("could not be loaded");
}

for (const reducedMotion of ["no-preference", "reduce"]) {
  test(`inline URL errors map filtered rows with ${reducedMotion} motion`, async ({
    page,
    graphqlGates,
  }) => {
    await page.emulateMedia({ reducedMotion });
    await page.goto("/edit/recipe-1");
    const first = page.locator("#inspiration-0");
    await expect(first).toHaveValue("https://example.com");
    await page.locator("#inspiration-1").fill("https://");
    await page.locator("#inspiration-2").fill("http://bad");
    await first.fill("");
    await page.evaluate(() => {
      window.inspirationTransitions = [];
      window.inspirationHeights = [];
      document.addEventListener("transitionrun", (event) => {
        if (
          event.target.classList.contains("inspiration-error") &&
          event.propertyName === "grid-template-rows"
        ) {
          window.inspirationTransitions.push(event.propertyName);
          const animation = event.target
            .getAnimations()
            .find((item) => item.transitionProperty === "grid-template-rows");
          if (animation) {
            animation.pause();
            const heights = [0, 100, 200].map((time) => {
              animation.currentTime = time;
              return event.target.getBoundingClientRect().height;
            });
            window.inspirationHeights.push(heights);
            animation.play();
          }
        }
      });
    });
    const gate = graphqlGates.hold("UpdateRecipe");
    const submittedInput = page.locator("#inspiration-2");
    await submittedInput.focus();
    await submittedInput.press("Enter");
    await gate.started;
    await expect(submittedInput).toHaveAttribute("readonly", "");
    await expect(submittedInput).toBeFocused();
    await expect(submittedInput).not.toBeEditable();
    await page.evaluate(() => window.scrollTo(0, 100));
    const scrollBeforeReveal = await page.evaluate(() => window.scrollY);
    expect(scrollBeforeReveal).toBeGreaterThan(0);
    gate.release();

    const invalid = page.locator('input[aria-invalid="true"]');
    await expect(invalid).toHaveCount(2);
    await expect(submittedInput).toBeFocused();
    await expect(first).not.toHaveAttribute("aria-invalid", "true");
    await expect(page.locator("#inspiration-1")).toHaveAccessibleDescription(
      /gültige HTTP- oder HTTPS-URL.*multi-label domain name/,
    );
    await expect(page.locator("#inspiration-2")).toHaveAccessibleDescription(
      /gültige HTTP- oder HTTPS-URL.*multi-label domain name/,
    );
    await expect(page.locator("#inspiration-3")).not.toHaveAttribute(
      "aria-invalid",
      "true",
    );
    await expect(page.getByRole("alert").last()).toContainText(
      "/inspirations/9: Unknown row.",
    );
    if (reducedMotion === "no-preference") {
      await expect
        .poll(() => page.evaluate(() => window.inspirationTransitions.length))
        .toBeGreaterThan(0);
      const [start, middle, end] = await page.evaluate(
        () => window.inspirationHeights[0],
      );
      expect(middle).toBeGreaterThan(start);
      expect(end).toBeGreaterThan(middle);
    } else {
      expect(await page.evaluate(() => window.inspirationTransitions)).toEqual(
        [],
      );
    }
    await page
      .locator(".inspiration-error")
      .nth(1)
      .evaluate(async (element) => {
        await new Promise(requestAnimationFrame);
        await Promise.all(
          element.getAnimations().map((animation) => animation.finished),
        );
      });
    expect(await page.evaluate(() => window.scrollY)).toBeCloseTo(
      scrollBeforeReveal,
      0,
    );
    const firstRow = await page.locator("#inspiration-1").boundingBox();
    const helper = await page.locator("#inspiration-helper-1").boundingBox();
    const secondRow = await page.locator("#inspiration-2").boundingBox();
    expect(helper.y).toBeGreaterThanOrEqual(firstRow.y + firstRow.height);
    expect(secondRow.y).toBeGreaterThanOrEqual(helper.y + helper.height);
    await expect(page.locator(".inspiration-error").nth(1)).toHaveCSS(
      "transition-duration",
      reducedMotion === "reduce" ? "0s" : "0.2s",
    );

    await page.locator("#inspiration-1").focus();
    const scrollBefore = await page.evaluate(() => window.scrollY);
    const transitionsBeforeCollapse = await page.evaluate(
      () => window.inspirationHeights.length,
    );
    await page.locator("#inspiration-1").fill("");
    await expect(page.locator("#inspiration-1")).toBeFocused();
    await expect(invalid).toHaveCount(0);
    await expect(page.locator("#inspiration-2")).toHaveValue("http://bad");
    if (reducedMotion === "no-preference") {
      await expect
        .poll(() => page.evaluate(() => window.inspirationHeights.length))
        .toBeGreaterThan(transitionsBeforeCollapse);
      const [start, middle, end] = await page.evaluate(
        (index) => window.inspirationHeights[index],
        transitionsBeforeCollapse,
      );
      expect(middle).toBeLessThan(start);
      expect(end).toBeLessThan(middle);
    } else {
      expect(await page.evaluate(() => window.inspirationTransitions)).toEqual(
        [],
      );
    }
    await page
      .locator(".inspiration-error")
      .nth(1)
      .evaluate(async (element) => {
        await new Promise(requestAnimationFrame);
        await Promise.all(
          element.getAnimations().map((animation) => animation.finished),
        );
      });
    expect(await page.evaluate(() => window.scrollY)).toBeCloseTo(
      scrollBefore,
      0,
    );
  });
}

test("a validation response does not steal focus moved during saving", async ({
  page,
  graphqlGates,
}) => {
  await page.goto("/edit/recipe-1");
  await expect(page.locator("#inspiration-0")).toHaveValue(
    "https://example.com",
  );
  await page.locator("#inspiration-1").fill("https://");
  await page.locator("#inspiration-2").fill("http://bad");
  await page.locator("#inspiration-0").fill("");
  const gate = graphqlGates.hold("UpdateRecipe");
  await page.locator("#inspiration-2").press("Enter");
  await gate.started;
  await page.locator("body").evaluate((body) => {
    const button = document.createElement("button");
    button.textContent = "Andere Aktion";
    body.appendChild(button);
    button.focus();
  });
  gate.release();
  await expect(page.locator("#inspiration-2")).toHaveAttribute(
    "aria-invalid",
    "true",
  );
  await expect(
    page.getByRole("button", { name: "Andere Aktion" }),
  ).toBeFocused();
});

test("partial creation retains inputs and retries the existing recipe", async ({
  page,
  graphqlGates,
}) => {
  await page.goto("/edit/new");
  await page
    .getByRole("textbox", { name: "Name", exact: true })
    .fill("  Padded soup  ");
  const amount = page.locator("#ingredient-amount-unit-0");
  const ingredient = page.locator("#ingredient-name-0");
  await amount.fill("2 g");
  await ingredient.fill("  Salt  ");
  const inspiration = page.locator("#inspiration-0");
  await inspiration.fill("https://");
  const gate = graphqlGates.hold("CreateRecipe");
  await inspiration.press("Enter");
  await gate.started;
  await expect(inspiration).toHaveAttribute("readonly", "");
  await expect(inspiration).toBeFocused();
  await expect(inspiration).not.toBeEditable();
  gate.release();
  await expect(page).toHaveURL(/\/edit\/created-padded$/);
  await expect(inspiration).toHaveValue("https://");
  await expect(inspiration).toBeFocused();
  await expect(inspiration).toHaveAccessibleDescription(
    /multi-label domain name/,
  );
  await expect(page.getByRole("alert").last()).toContainText(
    "Das Rezept wurde erstellt. Die Inspirationen wurden nicht gespeichert.",
  );
  await inspiration.fill("https://example.com");
  await ingredient.fill("");
  await page.getByRole("button", { name: "Erneut speichern" }).click();
  await expect(amount).toHaveValue("2 g");
  await expect(ingredient).toHaveAccessibleDescription(
    "Zutat darf nicht leer sein.",
  );
  await expect(page.getByRole("alert").last()).toContainText(
    "Die Inspirationen wurden gespeichert. Die Änderungen am Rezept wurden nicht gespeichert.",
  );
  await expect(ingredient).toBeEditable();
  await expect(inspiration).toHaveValue("https://example.com");
  await ingredient.fill(" Pepper ");
  await page.getByRole("button", { name: "Erneut speichern" }).click();
  await expect(page.getByRole("status")).toHaveText("Gespeichert");
  await expect(ingredient).toHaveValue("Pepper");
  await ingredient.fill("Unsaved");
  await page.getByRole("button", { name: "Änderungen verwerfen" }).click();
  await expect(ingredient).toHaveValue("Pepper");
  await expect(amount).toHaveValue("2 g");
});

test("correcting a partial creation saves the existing recipe", async ({
  page,
}) => {
  await page.goto("/edit/new");
  await page
    .getByRole("textbox", { name: "Name", exact: true })
    .fill("New soup");
  const inspiration = page.locator("#inspiration-0");
  await inspiration.fill("https://");
  await page.getByRole("button", { name: "Speichern" }).click();
  await expect(page).toHaveURL(/\/edit\/created-1$/);
  await inspiration.fill("https://example.com");
  await page.getByRole("button", { name: "Erneut speichern" }).click();
  await expect(inspiration).toHaveValue("https://example.com");
  await expect(page.getByRole("status")).toHaveText("Gespeichert");
});

test("retry preserves unnamed ingredient values after partial update", async ({
  page,
}) => {
  await page.goto("/edit/recipe-1");
  const name = page.getByRole("textbox", { name: "Name", exact: true });
  await expect(name).toHaveValue("Soup");
  await name.fill("");
  const method = page.getByRole("textbox", { name: "Zubereitung" });
  await method.fill("Changed method");
  const amount = page.locator("#ingredient-amount-unit-0");
  const ingredient = page.locator("#ingredient-name-0");
  await amount.fill("2 g");
  await page.getByRole("button", { name: "Speichern" }).click();
  await expect(name).toHaveAttribute("aria-invalid", "true");
  await expect(name).toHaveAccessibleDescription("Name darf nicht leer sein.");
  await expect(ingredient).toHaveAccessibleDescription(
    "Zutat darf nicht leer sein.",
  );
  await expect(ingredient).toBeEditable();
  await expect(method).toHaveValue("Changed method");
  await expect(page.locator("#inspiration-0")).toHaveValue(
    "https://example.com",
  );
  await expect(page.getByRole("alert").last()).toContainText(
    "Die Inspirationen wurden gespeichert. Die Änderungen am Rezept wurden nicht gespeichert.",
  );
  await expect(
    page.getByRole("button", { name: "Erneut speichern" }),
  ).toBeEnabled();
  await name.fill("Stew");
  await page.getByRole("button", { name: "Erneut speichern" }).click();
  await expect(amount).toHaveValue("2 g");
  await expect(ingredient).toHaveAccessibleDescription(
    "Zutat darf nicht leer sein.",
  );
  await expect(ingredient).toBeEditable();
  await ingredient.fill(" Pepper ");
  await page.getByRole("button", { name: "Erneut speichern" }).click();
  await expect(page.getByRole("status")).toHaveText("Gespeichert");
  await expect(ingredient).toHaveValue("Pepper");
  await ingredient.fill("Unsaved");
  await page.getByRole("button", { name: "Änderungen verwerfen" }).click();
  await expect(ingredient).toHaveValue("Pepper");
  await expect(amount).toHaveValue("2 g");
});

test("retry with failed inspirations read discards to the confirmed submitted list", async ({
  page,
}) => {
  await page.goto("/edit/new");
  await page
    .getByRole("textbox", { name: "Name", exact: true })
    .fill("New soup");
  const inspiration = page.locator("#inspiration-0");
  await inspiration.fill("https://");
  await page.getByRole("button", { name: "Speichern" }).click();
  await expect(page).toHaveURL(/\/edit\/created-1$/);
  await inspiration.fill("https://example.org");
  await page.getByRole("button", { name: "Erneut speichern" }).click();
  await expect(page.getByRole("alert")).toContainText("could not be loaded");
  await expect(inspiration).toHaveValue("https://example.org");
  await inspiration.fill("https://example.net");
  await page.getByRole("button", { name: "Änderungen verwerfen" }).click();
  await expect(inspiration).toHaveValue("https://example.org");
  await expect(page.getByRole("status")).toHaveCount(0);
});

test("discard after another nested read error preserves unresolved fields", async ({
  page,
}) => {
  await page.goto("/edit/new");
  const name = page.getByRole("textbox", { name: "Name", exact: true });
  const inspiration = page.locator("#inspiration-0");
  await name.fill("New soup");
  await inspiration.fill("https://");
  await page.getByRole("button", { name: "Speichern" }).click();
  await expect(page).toHaveURL(/\/edit\/created-1$/);
  await name.fill("New soup revised");
  await inspiration.fill("https://example.net");
  await page.getByRole("button", { name: "Erneut speichern" }).click();
  await expect(page.getByRole("alert")).toContainText("could not be loaded");
  await expect(name).toHaveValue("New soup revised");
  await name.fill("Draft name");
  await page.locator("#ingredient-name-0").fill("Draft ingredient");
  await page.getByRole("button", { name: "Änderungen verwerfen" }).click();
  await expect(name).toHaveValue("New soup revised");
  await expect(inspiration).toHaveValue("https://example.net");
  await expect(page.locator("#ingredient-name-0")).toHaveValue(
    "Draft ingredient",
  );
  await expect(page.getByRole("alert")).toContainText("could not be loaded");
  await expect(
    page.getByRole("button", { name: "Erneut speichern" }),
  ).toBeEnabled();
});

test("offline inspiration read errors keep unresolved links visible through discard", async ({
  page,
}) => {
  await page.goto("/edit/offline");
  const name = page.getByRole("textbox", { name: "Name", exact: true });
  await expect(name).toHaveValue("Soup");
  await name.fill("Offline soup");
  await page.getByRole("button", { name: "Speichern" }).click();
  const inspiration = page.locator("#inspiration-0");
  await expect(inspiration).toHaveValue("https://old.example");
  await page.getByRole("button", { name: "Erneut speichern" }).click();
  await expect(page.getByRole("alert")).toContainText(
    "its inspirations could not be loaded",
  );
  await inspiration.fill("https://entered.example");
  await page.getByRole("button", { name: "Änderungen verwerfen" }).click();
  await expect(inspiration).toHaveValue("https://entered.example");
  await expect(
    page.getByText(/Diese Eingaben bleiben beim Verwerfen erhalten/),
  ).toBeVisible();
  await page.getByRole("button", { name: "Erneut speichern" }).click();
  await expect(
    page.getByText(/offline inspirations were not saved/),
  ).toBeVisible();
  await expect(inspiration).toBeVisible();
  await expect(inspiration).toHaveValue("https://entered.example");
  await expect(
    page.getByText(/Diese Eingaben bleiben beim Verwerfen erhalten/),
  ).toHaveCount(0);
  await expect(page.getByText("https://confirmed.example")).toBeVisible();
  await expect(
    page.getByRole("button", { name: "Speichern", exact: true }),
  ).toBeDisabled();
  await page
    .getByRole("button", {
      name: "Eigene Inspirationen verwenden und gespeicherte ersetzen",
    })
    .click();
  await inspiration.fill("https://corrected.example");
  await page.getByRole("button", { name: "Speichern" }).click();
  await expect(page.getByRole("status")).toHaveText("Gespeichert");
  await expect(inspiration).toHaveValue("https://corrected.example");
  await expect(page.getByRole("button", { name: "Speichern" })).toBeDisabled();
});

for (const choice of ["stored", "draft"]) {
  test(`initial offline draft requires explicit ${choice} reconciliation`, async ({
    page,
  }) => {
    await page.goto("/edit/offline-missing");
    const inspiration = page.locator("#inspiration-0");
    await expect(inspiration).toBeVisible();
    await inspiration.fill("https://draft.example");
    await page.getByRole("button", { name: "Speichern", exact: true }).click();
    await expect(
      page.getByRole("heading", {
        name: "Gespeicherte Inspirationen gefunden",
      }),
    ).toBeVisible();
    await expect(page.getByText("https://stored.example")).toBeVisible();
    await expect(inspiration).toHaveValue("https://draft.example");
    await expect(
      page.getByRole("button", { name: "Speichern", exact: true }),
    ).toBeDisabled();
    await inspiration.fill("https://stored.example");
    const confirmation = page.waitForEvent("dialog");
    const navigation = page
      .getByRole("link", { name: "Zurück zum Rezept" })
      .click();
    const dialog = await confirmation;
    expect(dialog.type()).toBe("confirm");
    await dialog.dismiss();
    await navigation;
    await inspiration.fill("https://draft.example");
    if (choice === "stored") {
      await page
        .getByRole("button", { name: "Gespeicherte Inspirationen übernehmen" })
        .click();
      await expect(inspiration).toHaveValue("https://stored.example");
      await expect(
        page.getByRole("button", { name: "Speichern", exact: true }),
      ).toBeDisabled();
    } else {
      await page
        .getByRole("button", {
          name: "Eigene Inspirationen verwenden und gespeicherte ersetzen",
        })
        .click();
      await expect(inspiration).toHaveValue("https://draft.example");
      await page
        .getByRole("button", { name: "Speichern", exact: true })
        .click();
      await expect(page.getByRole("status")).toHaveText("Gespeichert");
      await expect(inspiration).toHaveValue("https://draft.example");
    }
  });
}

test("validation and discard keep the unresolved-fields notice", async ({
  page,
}) => {
  await createUnresolvedIngredients(page);
  const name = page.getByRole("textbox", { name: "Name", exact: true });
  const ingredient = page.locator("#ingredient-name-0");
  await ingredient.fill("Draft ingredient");
  await name.fill("");
  await page.getByRole("button", { name: "Erneut speichern" }).click();
  await expect(name).toHaveAttribute("aria-invalid", "true");
  const notice = page.getByText(
    /Diese Eingaben bleiben beim Verwerfen erhalten/,
  );
  await expect(notice).toBeVisible();
  await page.getByRole("button", { name: "Änderungen verwerfen" }).click();
  await expect(name).toHaveValue("New soup revised");
  await expect(ingredient).toHaveValue("Draft ingredient");
  await expect(notice).toBeVisible();
});

for (const [retryName, heading] of [
  ["Auth retry", "Anmeldung erforderlich"],
  ["Forbidden retry", "Keine Berechtigung"],
  ["Maintenance retry", "Wartungsarbeiten"],
]) {
  test(`unresolved fields stay visible after ${retryName}`, async ({
    page,
  }) => {
    await createUnresolvedIngredients(page);
    const name = page.getByRole("textbox", { name: "Name", exact: true });
    const ingredient = page.locator("#ingredient-name-0");
    await ingredient.fill("Draft ingredient");
    await name.fill(retryName);
    await page.getByRole("button", { name: "Erneut speichern" }).click();
    await expect(page.getByRole("heading", { name: heading })).toBeVisible();
    await expect(name).toHaveValue(retryName);
    await expect(ingredient).toHaveValue("Draft ingredient");
    await expect(
      page.getByText(/Diese Eingaben bleiben beim Verwerfen erhalten/),
    ).toBeVisible();
    await expect(
      page.getByRole("button", { name: /^(Speichern|Erneut speichern)$/ }),
    ).toBeDisabled();
  });
}

test("clean unresolved values remain guarded after discard", async ({
  page,
}) => {
  await createUnresolvedIngredients(page);
  const notice = page.getByText(
    /Diese Eingaben bleiben beim Verwerfen erhalten/,
  );
  await expect(notice).toBeVisible();
  await page.getByRole("button", { name: "Änderungen verwerfen" }).click();
  await expect(notice).toBeVisible();
  const confirmation = page.waitForEvent("dialog");
  const navigation = page
    .getByRole("link", { name: "Zurück zum Rezept" })
    .click();
  const dialog = await confirmation;
  expect(dialog.type()).toBe("confirm");
  await dialog.dismiss();
  await navigation;
  await expect(page).toHaveURL(/\/edit\/created-1$/);
});

test("clean partial creation guards navigation until discarded", async ({
  page,
}) => {
  await page.goto("/edit/new");
  await page
    .getByRole("textbox", { name: "Name", exact: true })
    .fill("No links");
  await page.getByRole("button", { name: "Speichern" }).click();
  await expect(page).toHaveURL(/\/edit\/created-clean$/);
  await expect(page.getByRole("status")).toHaveText(
    "Ungespeicherte Änderungen.",
  );
  const confirmation = page.waitForEvent("dialog");
  const navigation = page
    .getByRole("link", { name: "Zurück zum Rezept" })
    .click();
  const dialog = await confirmation;
  expect(dialog.type()).toBe("confirm");
  await dialog.dismiss();
  await navigation;
  await expect(page).toHaveURL(/\/edit\/created-clean$/);
  await page.getByRole("button", { name: "Änderungen verwerfen" }).click();
  await expect(page.getByRole("status")).toHaveCount(0);
  await page.getByRole("link", { name: "Zurück zum Rezept" }).click();
  await expect(page).toHaveURL(/\/recipe\/created-clean$/);
});

test("discard after partial creation restores only the saved core", async ({
  page,
}) => {
  await page.goto("/edit/new");
  const name = page.getByRole("textbox", { name: "Name", exact: true });
  const amount = page.locator("#ingredient-amount-unit-0");
  const ingredient = page.locator("#ingredient-name-0");
  await name.fill("  Padded soup  ");
  await amount.fill("2 g");
  await ingredient.fill("  Salt  ");
  await page.locator("#inspiration-0").fill("https://");
  await page.getByRole("button", { name: "Speichern" }).click();
  await expect(page).toHaveURL(/\/edit\/created-padded$/);
  await expect(name).toHaveValue("  Padded soup  ");
  await expect(amount).toHaveValue("2 g");
  await expect(page.getByRole("status")).toContainText(
    "Ungespeicherte Änderungen.",
  );
  await amount.fill("3 g");
  await ingredient.fill("Unsaved");
  await page.getByRole("button", { name: "Änderungen verwerfen" }).click();
  await expect(name).toHaveValue("Padded soup");
  await expect(amount).toHaveValue("2 g");
  await expect(ingredient).toHaveValue("Salt");
  await expect(page.locator("#inspiration-0")).toHaveValue("");
  await expect(page.getByRole("status")).toHaveCount(0);
});

test("partial authorization failure preserves editable values without permitting a save", async ({
  page,
}) => {
  await page.goto("/edit/new");
  await page
    .getByRole("textbox", { name: "Name", exact: true })
    .fill("Denied soup");
  await page.locator("#inspiration-0").fill("https://");
  await page.getByRole("button", { name: "Speichern" }).click();
  await expect(page).toHaveURL(/\/edit\/created-denied$/);
  await expect(
    page.getByRole("heading", { name: "Keine Berechtigung" }),
  ).toBeVisible();
  await expect(page.locator("#inspiration-0")).toHaveValue("https://");
  await expect(page.getByRole("alert").last()).toContainText(
    "Das Rezept wurde erstellt. Die Inspirationen wurden nicht gespeichert.",
  );
  await page.locator("#inspiration-0").fill("https://example.com");
  await expect(
    page.getByRole("button", { name: "Erneut speichern" }),
  ).toBeDisabled();
});
