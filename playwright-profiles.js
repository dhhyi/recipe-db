export function playwrightProfiles(devices) {
  const common = {
    locale: "de-DE",
    timezoneId: "Europe/Berlin",
    colorScheme: "light",
  };
  return {
    mobile: {
      ...devices["Pixel 7"],
      ...common,
      viewport: { width: 390, height: 844 },
    },
    "mobile-landscape": {
      ...devices["Pixel 7 landscape"],
      ...common,
      viewport: { width: 844, height: 390 },
    },
    tablet: {
      ...devices["Desktop Chrome"],
      ...common,
      viewport: { width: 768, height: 1024 },
      hasTouch: true,
      colorScheme: "dark",
    },
    desktop: {
      ...devices["Desktop Chrome"],
      ...common,
      viewport: { width: 1280, height: 900 },
    },
  };
}

export function playwrightProjects(devices, { visuals = false } = {}) {
  return Object.entries(playwrightProfiles(devices))
    .filter(([name]) => visuals || name === "mobile" || name === "desktop")
    .map(([name, use]) => ({
      name,
      use,
      testMatch: [
        ...(visuals ? ["**/*.visual.spec.js"] : []),
        ...(name === "mobile"
          ? ["**/*.mobile.spec.js", "**/*.mobile-desktop.spec.js"]
          : []),
        ...(name === "desktop"
          ? ["**/*.desktop.spec.js", "**/*.mobile-desktop.spec.js"]
          : []),
      ],
    }));
}
