import navigation from "@11ty/eleventy-navigation";

export default function (config) {
  config.setUseGitIgnore(false);
  config.addPlugin(navigation);
  return {
    dir: {
      input: ".generated",
      includes: "../src",
      output: "_site",
    },
    pathPrefix: "/documentation/",
  };
}
