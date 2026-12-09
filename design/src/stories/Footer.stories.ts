import type { Meta, StoryObj } from "@storybook/web-components-vite";
import { html } from "lit";
import { expect, within } from "storybook/test";

import "../components/footer.ts";
import "../design.css";

const meta = {
  title: "Components/Footer",
  tags: ["autodocs"],
} satisfies Meta;

export default meta;
type Story = StoryObj;

export const ProjectReadme: Story = {
  play: async ({ canvasElement }) => {
    const link = within(canvasElement).getByRole("link", {
      name: "GitHub",
    });
    expect(link).toHaveAttribute(
      "href",
      "https://github.com/dhhyi/recipe-db/blob/main/README.md",
    );
    const designLink = within(canvasElement).getByRole("link", {
      name: "Design",
    });
    expect(designLink).toHaveAttribute("href", "/design/");
    const monitoringLink = within(canvasElement).getByRole("link", {
      name: "Monitoring",
    });
    expect(monitoringLink).toHaveAttribute(
      "href",
      "/monitoring/public-dashboards/cb40f8af-6e73-4e64-b5cc-0b8e3e3d2357/",
    );
  },
  render: () => html`<footer-component></footer-component>`,
};
