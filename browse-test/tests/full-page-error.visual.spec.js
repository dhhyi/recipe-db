import { expect, test } from "./graphql-mocks.js";

test.use({ reducedMotion: "reduce" });

for (const role of ["anonymous", "member", "owner"]) {
  test(`${role}: styled full-page error`, async ({ page, graphqlMocks }) => {
    await graphqlMocks.add([
      {
        operationName: "BrowseIdentity",
        variables: {},
        response: {
          data: {
            maintenance: false,
            myCapabilities: { role },
            myEmail: null,
          },
        },
      },
    ]);

    const response = await page.goto("/does-not-exist");
    expect(response.status()).toBe(404);
    const header = page.locator("header-component");
    await expect(header).toHaveAttribute("auth-role", role);
    if ((await header.getAttribute("auth-enabled")) === null) {
      await expect(header.locator("a[href^='/oauth2/']")).toHaveCount(0);
      await expect(header.locator("details.dropdown")).toHaveCount(0);
    } else if (role === "anonymous") {
      const login = header.getByRole("link", { name: "Anmelden", exact: true });
      await expect(login).toBeVisible();
      await expect(login).toHaveAttribute("data-screenshot-hide", "");
    } else {
      const profile = header.locator("details.dropdown");
      await expect(profile).toBeVisible();
      await expect(profile).toHaveAttribute("data-screenshot-hide", "");
      await expect(profile.locator(".profile-menu")).toHaveAttribute(
        "data-screenshot-hide",
        "",
      );
    }
    await expect(page).toHaveTitle("Seite nicht gefunden | RezeptDB");
    await expect(header).toHaveCount(1);
    await expect(page.locator("main")).toHaveCount(1);
    await expect(page.locator("main > p")).toHaveText("Seite nicht gefunden.");
    await expect(page.locator("main")).toBeInViewport();
    await page.mouse.move(0, 0);
    await page.evaluate(async () => {
      window.scrollTo(0, 0);
      await document.fonts.ready;
    });
    await expect(page).toHaveScreenshot(
      role === "owner" ? "browse-error.png" : `${role}-browse-error.png`,
      { fullPage: true },
    );
  });
}
