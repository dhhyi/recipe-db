import type { Meta, StoryObj } from "@storybook/web-components-vite";
import { html } from "lit";

import "../design.css";

const meta = {
  title: "Blades/Lists",
  tags: ["autodocs"],
} satisfies Meta;

export default meta;
type Story = StoryObj;

export const Ordered: Story = {
  render: () => html`
    <main class="container">
      <h1>Preparation</h1>
      <ol>
        <li>
          Prepare the dough
          <ol>
            <li>Mix the dry ingredients</li>
            <li>Add the wet ingredients</li>
          </ol>
        </li>
        <li>Bake until golden</li>
      </ol>
    </main>
  `,
};

export const Bulleted: Story = {
  render: () => html`
    <main class="container">
      <h1>Ingredients</h1>
      <ul>
        <li>
          For the dough
          <ul>
            <li>Flour</li>
            <li>Butter</li>
          </ul>
        </li>
        <li>For serving</li>
      </ul>
    </main>
  `,
};
