import { defineConfig } from "astro/config";
import starlight from "@astrojs/starlight";
import mermaid from "astro-mermaid";
import tailwindcss from "@tailwindcss/vite";

export default defineConfig({
  base: process.env.DOCS_BASE || "/",
  integrations: [
    mermaid({ enableLog: false }),
    starlight({
      title: "Recipe DB",
      customCss: ["./src/styles/design.css"],
      sidebar: [
        { label: "Home", link: "/" },
        { label: "Testing guide", link: "/testing/" },
      ],
    }),
  ],
  vite: { plugins: [tailwindcss()] },
});
