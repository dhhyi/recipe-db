import { randomUUID } from "node:crypto";
import { expect, test } from "./graphql-mocks.js";
import { recipeById } from "./bring-link.helpers.js";
import { controls, identity } from "./degraded.helpers.js";
import { detailFragments, detailLazy } from "./detail-mocks.js";

async function openRecipe(
  page,
  graphqlMocks,
  { role = "anonymous", name } = {},
) {
  const id = randomUUID();
  const recipe = recipeById(id, []);
  recipe.response.data.recipe.name = name ?? 'Milchreis & "Zimt" <lecker>';
  const fragments = detailFragments(id);
  fragments[1] = controls(role, true);
  await graphqlMocks.add([
    identity(role),
    recipe,
    ...fragments,
    ...detailLazy(id),
  ]);
  const controlsLoaded = page.waitForResponse(
    (response) => new URL(response.url()).pathname === `/recipe/${id}/controls`,
  );
  await page.goto(`/recipe/${id}?source=search#ingredients`);
  await (await controlsLoaded).finished();
  const edit = page.getByRole("button", { name: "Bearbeiten", exact: true });
  await expect(
    page.locator(`[hx-get="/recipe/${id}/controls"]`),
  ).not.toHaveClass(/htmx-request/);
  await expect(edit).toHaveCount(role === "owner" ? 1 : 0);
  return {
    id,
    name: recipe.response.data.recipe.name,
    share: page.getByRole("button", { name: "Rezept teilen", exact: true }),
    edit,
  };
}

test("shares only the recipe title and canonical URL by click and keyboard", async ({
  page,
  graphqlMocks,
}) => {
  await page.addInitScript(() => {
    window.shareCalls = [];
    Object.defineProperty(navigator, "share", {
      value: (data) => {
        window.shareCalls.push(data);
        return Promise.resolve();
      },
    });
  });
  const { id, name, share } = await openRecipe(page, graphqlMocks);
  await expect(share).toHaveText("");
  await expect(share.locator("svg")).toHaveAttribute("aria-hidden", "true");
  await expect(share).toHaveClass(/outline/);
  await share.click();
  await share.focus();
  await expect(share).toBeFocused();
  const focusStyle = await share.evaluate((button) => {
    const style = getComputedStyle(button);
    return {
      visible: style.outlineStyle !== "none" && style.outlineWidth !== "0px",
      shadow: style.boxShadow,
    };
  });
  expect(focusStyle.visible || focusStyle.shadow !== "none").toBe(true);
  await share.press("Enter");
  await share.press("Space");
  const canonicalURL = await page
    .locator('meta[property="og:url"]')
    .getAttribute("content");
  expect(new URL(canonicalURL).pathname).toBe(`/recipe/${id}`);
  expect(new URL(canonicalURL).search).toBe("");
  expect(new URL(canonicalURL).hash).toBe("");
  await expect
    .poll(() => page.evaluate(() => window.shareCalls))
    .toEqual(Array(3).fill({ title: name, url: canonicalURL }));
});

for (const role of ["anonymous", "member", "owner"]) {
  test(`${role}: compact share placement with a long title`, async ({
    page,
    graphqlMocks,
    isMobile,
  }) => {
    const { id, share, edit } = await openRecipe(page, graphqlMocks, {
      role,
      name: `Ein besonders langes Rezept ${"Milchreis".repeat(25)}`,
    });
    const title = await page.getByRole("heading", { level: 1 }).boundingBox();
    const button = await share.boundingBox();
    expect(button.width).toBeLessThan(80);
    expect(button.x).toBeGreaterThanOrEqual(title.x + title.width);
    expect(Math.abs(button.y - title.y)).toBeLessThan(2);
    expect(
      await page.evaluate(
        () => document.documentElement.scrollWidth <= window.innerWidth,
      ),
    ).toBe(true);
    await expect(page.locator("main rating-component")).toHaveCount(1);
    if (role === "owner") {
      const dropdown = await edit.boundingBox();
      if (isMobile) {
        const group = await page.locator("hgroup").boundingBox();
        const main = await page.locator("main").boundingBox();
        expect(dropdown.y).toBeGreaterThanOrEqual(group.y + group.height);
        expect(Math.abs(dropdown.width - main.width)).toBeLessThan(2);
      } else {
        expect(dropdown.x).toBeGreaterThan(button.x + button.width);
        expect(dropdown.x - button.x - button.width).toBeLessThan(40);
        expect(Math.abs(dropdown.y - button.y)).toBeLessThan(2);
      }
      await edit.click();
      await expect(
        page.getByRole("link", { name: "Rezept bearbeiten", exact: true }),
      ).toHaveAttribute("href", `/edit/${id}`);
      await edit.click();
      await expect(
        page.getByRole("link", { name: "Rezept bearbeiten", exact: true }),
      ).not.toBeVisible();
    }
    await expect(
      page.getByRole("link", { name: "Zur Startseite", exact: true }),
    ).toHaveAttribute("href", "/");
  });
}

for (const failure of ["cancel", "reject", "throw", "missing"]) {
  test(`${failure}: sharing fails silently and leaves the page usable`, async ({
    page,
    graphqlMocks,
  }) => {
    const errors = [];
    const dialogs = [];
    page.on("pageerror", (error) => errors.push(error.message));
    page.on("dialog", async (dialog) => {
      dialogs.push(dialog.message());
      await dialog.dismiss();
    });
    await page.addInitScript((failure) => {
      Object.defineProperty(navigator, "share", {
        configurable: true,
        value:
          failure === "missing"
            ? undefined
            : () => {
                if (failure === "throw") throw new Error("Sharing failed");
                return Promise.reject(
                  failure === "cancel"
                    ? new DOMException("Cancelled", "AbortError")
                    : new Error("Sharing failed"),
                );
              },
      });
    }, failure);
    const { share, edit } = await openRecipe(page, graphqlMocks, {
      role: "owner",
    });
    const before = await page.locator("main").innerText();
    await share.click();
    await expect(page.locator("main")).toHaveText(before, {
      useInnerText: true,
    });
    await edit.click();
    await expect(
      page.getByRole("link", { name: "Rezept bearbeiten", exact: true }),
    ).toBeVisible();
    await edit.click();
    await share.click();
    await expect(share).toBeEnabled();
    expect(errors).toEqual([]);
    expect(dialogs).toEqual([]);
  });
}
