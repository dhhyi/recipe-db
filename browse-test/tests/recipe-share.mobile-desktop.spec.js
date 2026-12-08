import { randomUUID } from "node:crypto";
import { expect, test } from "./graphql-mocks.js";
import { recipeById } from "./bring-link.helpers.js";
import { controls, identity } from "./degraded.helpers.js";
import { detailFragments, detailLazy } from "./detail-mocks.js";
import { manualSentinel, searchResults } from "./browse-search.helpers.js";

async function openRecipe(
  page,
  graphqlMocks,
  { role = "anonymous", name, editOnline = true } = {},
) {
  const id = randomUUID();
  const recipe = recipeById(id, []);
  recipe.response.data.recipe.name = name ?? 'Milchreis & "Zimt" <lecker>';
  const fragments = detailFragments(id);
  fragments[1] = controls(role, true);
  fragments[1].response.data.recipeEditOnline = editOnline;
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
  await expect(page.locator(`[hx-get="/recipe/${id}/controls"]`)).toHaveCount(
    0,
  );
  await expect(edit).toHaveCount(role === "owner" && editOnline ? 1 : 0);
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
  const { id, name, share } = await openRecipe(page, graphqlMocks, {
    name: `Milchreis ' " \\ & </script><script>window.shareInjection = true</script>`,
  });
  await expect(share).toHaveText("");
  await expect(share.locator("svg")).toHaveAttribute("aria-hidden", "true");
  await expect(share).toHaveClass(/outline/);
  await share.click();
  await page.keyboard.press("Tab");
  await page.keyboard.press("Shift+Tab");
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
  expect(await page.evaluate(() => window.shareInjection)).toBeUndefined();
});

test("shares the current recipe after HTMX navigation and history restoration", async ({
  page,
  graphqlMocks,
}) => {
  const ids = [randomUUID(), randomUUID()];
  const names = [`Erstes ' Rezept`, `Zweites " Rezept \\ </script>`];
  const listing = () => [
    searchResults("*", 1, ids.length, ids),
    controls("anonymous"),
    identity("anonymous"),
  ];
  await graphqlMocks.add([
    ...listing(),
    ...ids.flatMap((id, index) => {
      const recipe = recipeById(id, []);
      recipe.response.data.recipe.name = names[index];
      return [recipe, identity("anonymous"), ...detailFragments(id)];
    }),
    ...listing(),
  ]);
  await manualSentinel(page);
  await page.addInitScript(() => {
    window.shareCalls = [];
    window.historyEvents = [];
    document.addEventListener("htmx:historyCacheHit", () =>
      window.historyEvents.push("hit"),
    );
    Object.defineProperty(navigator, "share", {
      value: (data) => {
        window.shareCalls.push(data);
        return Promise.resolve();
      },
    });
  });
  await page.goto("/");
  const canonicalOrigin = new URL(
    await page.locator('meta[property="og:url"]').getAttribute("content"),
  ).origin;
  const expected = [];
  for (const [index, id] of ids.entries()) {
    await page
      .locator(`recipe-tile-component[data-recipe-id="${id}"] a[slot="title"]`)
      .click();
    await expect(page).toHaveURL(`/recipe/${id}`);
    await page.getByRole("button", { name: "Rezept teilen" }).click();
    expected.push({
      title: names[index],
      url: `${canonicalOrigin}/recipe/${id}`,
    });
    await expect
      .poll(() => page.evaluate(() => window.shareCalls))
      .toEqual(expected);
    if (id === ids[0]) {
      await page.getByRole("link", { name: "Zur Startseite" }).click();
      await expect(page).toHaveURL("/");
    }
  }
  await page.goBack();
  await expect(page).toHaveURL("/");
  await page.goForward();
  await expect(page).toHaveURL(`/recipe/${ids[1]}`);
  await expect
    .poll(() => page.evaluate(() => window.historyEvents))
    .toEqual(["hit", "hit"]);
  await page.getByRole("button", { name: "Rezept teilen" }).click();
  await expect
    .poll(() => page.evaluate(() => window.shareCalls))
    .toEqual([...expected, expected[1]]);
});

for (const [role, editOnline] of [
  ["anonymous", true],
  ["member", true],
  ["owner", true],
  ["owner", false],
]) {
  test(`${role}, editing ${editOnline ? "online" : "offline"}: compact share placement with a long title`, async ({
    page,
    graphqlMocks,
    isMobile,
  }) => {
    const { id, share, edit } = await openRecipe(page, graphqlMocks, {
      role,
      editOnline,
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
    if (role === "owner" && editOnline) {
      const dropdown = await edit.boundingBox();
      expect(Math.abs(button.height - dropdown.height)).toBeLessThan(1);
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
