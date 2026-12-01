import { randomUUID } from "node:crypto";
import { expect, test } from "./graphql-mocks.js";
import {
  assignments,
  inventory,
  addTag,
  removeTag,
  setupTagRecipe,
  openTagDialog,
  tagOptions,
  expectTagQuery,
} from "./tag-editor.helpers.js";

test.use({ reducedMotion: "reduce" });

test("single-result click and Enter clear search; multi-result click preserves it", async ({
  page,
  graphqlMocks,
}) => {
  const id = randomUUID();
  const tags = ["E2E Einzig", "E2E Paar Eins", "E2E Paar Zwei"].map(
    (name, index) => ({ id: `keyboard-${index}`, category: "COURSE", name }),
  );
  const optionsFor = (assigned) => [assignments(id, assigned), inventory(tags)];
  await page.addInitScript(() => {
    document.startViewTransition = undefined;
  });
  await setupTagRecipe(page, graphqlMocks, id);
  await graphqlMocks.add([assignments(id), ...optionsFor([])]);
  const dialog = await openTagDialog(page);
  const search = dialog.getByRole("searchbox", { name: "Tag suchen" });
  const options = tagOptions(dialog);
  await expect(options).toHaveCount(3);
  await dialog.evaluate((element) => {
    window.testTagDialog = element;
    window.testTagSearch = element.querySelector("#recipe-tag-search");
  });

  await graphqlMocks.add(optionsFor([]));
  await search.fill("e2e einzig");
  await expectTagQuery(dialog, "e2e einzig");
  await expect(options).toHaveCount(1);
  await graphqlMocks.add([
    ...optionsFor([]),
    addTag(id, tags[0].id),
    assignments(id, [tags[0]]),
    ...optionsFor([tags[0]]),
  ]);
  await options.first().click();
  await expect(
    dialog.getByRole("button", { name: "E2E Einzig entfernen" }),
  ).toBeVisible();
  await expect(search).toHaveValue("");
  await expect(search).toBeFocused();
  await expect(
    dialog.getByRole("button", { name: "E2E Einzig", exact: true }),
  ).toHaveCount(0);
  await expectTagQuery(dialog, "");

  await graphqlMocks.add(optionsFor([tags[0]]));
  await search.fill("E2E Paar");
  await expectTagQuery(dialog, "E2E Paar");
  await expect(options).toHaveCount(2);
  await search.press("Enter");
  await expect(dialog.locator("[data-tag-remove]")).toHaveCount(1);
  await graphqlMocks.add([
    ...optionsFor([tags[0]]),
    addTag(id, tags[1].id),
    assignments(id, tags.slice(0, 2)),
    ...optionsFor(tags.slice(0, 2)),
  ]);
  await dialog
    .getByRole("button", { name: "E2E Paar Eins", exact: true })
    .click();
  await expect(
    dialog.getByRole("button", { name: "E2E Paar Eins entfernen" }),
  ).toBeVisible();
  await expect(search).toHaveValue("E2E Paar");
  await expect(options).toHaveCount(1);
  await expect(options).toHaveText("E2E Paar Zwei");
  await expect(search).toBeEnabled();
  await graphqlMocks.add([
    ...optionsFor(tags.slice(0, 2)),
    addTag(id, tags[2].id),
    assignments(id, tags),
    ...optionsFor(tags),
  ]);
  await search.press("Enter");
  await expect(
    dialog.getByRole("button", { name: "E2E Paar Zwei entfernen" }),
  ).toBeVisible();
  await expect(search).toHaveValue("");
  await expect(search).toBeFocused();
  await expect(
    dialog.getByText("Keine passenden Tags gefunden."),
  ).toBeVisible();
  await graphqlMocks.add([
    assignments(id, tags),
    removeTag(id, tags[2].id),
    assignments(id, tags.slice(0, 2)),
    ...optionsFor(tags.slice(0, 2)),
  ]);
  await dialog.getByRole("button", { name: "E2E Paar Zwei entfernen" }).click();
  await expect(
    dialog.getByRole("button", { name: "E2E Paar Zwei entfernen" }),
  ).toHaveCount(0);
  await expect(options).toHaveText("E2E Paar Zwei");
  expect(
    await dialog.evaluate(
      (element) =>
        element === window.testTagDialog &&
        element.querySelector("#recipe-tag-search") === window.testTagSearch,
    ),
  ).toBe(true);
});
