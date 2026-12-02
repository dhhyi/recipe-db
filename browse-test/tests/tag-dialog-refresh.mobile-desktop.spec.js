import { randomUUID } from "node:crypto";
import { expect, test } from "./graphql-mocks.js";
import {
  assignments,
  inventory,
  setupTagRecipe,
  openTagDialog,
  tagOptions,
  expectTagQuery,
} from "./tag-editor.helpers.js";
import { tagCategory } from "./tag-category-mocks.js";

test.use({ reducedMotion: "reduce" });

test("Escape, close button, and light dismiss refresh tags; reopening clears search", async ({
  page,
  graphqlMocks,
}) => {
  const id = randomUUID();
  const tag = {
    id: "fresh",
    category: tagCategory("course"),
    name: "E2E Frisch",
  };
  await page.addInitScript(() => {
    document.startViewTransition = undefined;
  });
  await setupTagRecipe(page, graphqlMocks, id);
  const reopened = [
    assignments(id, [tag]),
    assignments(id, [tag]),
    inventory([tag]),
  ];
  await graphqlMocks.add([
    assignments(id),
    assignments(id),
    inventory([tag]),
    assignments(id),
    inventory([tag]),
    assignments(id, [tag]),
    ...reopened,
    assignments(id, [tag]),
    ...reopened,
    assignments(id, [tag]),
  ]);
  const dialog = await openTagDialog(page);
  const search = dialog.getByRole("searchbox", { name: "Tag suchen" });
  await search.fill("Frisch");
  await expectTagQuery(dialog, "Frisch");
  await expect(tagOptions(dialog)).toHaveCount(1);
  const refresh = () =>
    page.waitForResponse(
      (response) =>
        new URL(response.url()).pathname === `/recipe/${id}/tags` &&
        response.request().method() === "GET" &&
        !new URL(response.url()).searchParams.has("edit"),
    );
  const escaped = refresh();
  await dialog.getByRole("button", { name: "Schließen" }).press("Escape");
  await expect(dialog).toBeHidden();
  expect((await escaped).status()).toBe(200);
  await expect(page.locator("#recipe-tags [data-recipe-tag]")).toHaveText(
    tag.name,
  );
  await openTagDialog(page);
  await expect(search).toHaveValue("");
  await expect(
    dialog.getByRole("button", { name: `${tag.name} entfernen` }),
  ).toBeVisible();
  const beforeClose = await page.locator("#recipe-tags").elementHandle();
  const closed = refresh();
  await dialog.getByRole("button", { name: "Schließen" }).click();
  await expect(dialog).toBeHidden();
  expect((await closed).status()).toBe(200);
  await expect
    .poll(() => beforeClose.evaluate((element) => element.isConnected))
    .toBe(false);
  await openTagDialog(page);
  const dismissed = refresh();
  await page.mouse.click(1, 1);
  await expect(dialog).toBeHidden();
  expect((await dismissed).status()).toBe(200);
});
