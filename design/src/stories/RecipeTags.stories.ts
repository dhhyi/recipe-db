import type { Meta, StoryObj } from "@storybook/web-components-vite";
import { html } from "lit";

import "../design.css";

const meta = {
  title: "Components/Recipe Tags",
  tags: ["autodocs"],
} satisfies Meta;

export default meta;
type Story = StoryObj;

const pills = () => html`
  <div class="flex flex-wrap gap-1">
    <span
      class="recipe-tag"
      style="--category-color: #93c5fd"
      aria-label="Küche: Deutsch"
      >Deutsch</span
    >
    <span
      class="recipe-tag"
      style="--category-color: #86efac"
      aria-label="Ernährungsweise: Vegetarisch"
      >Vegetarisch</span
    >
    <span
      class="recipe-tag"
      style="--category-color: #d8b4fe"
      aria-label="Gang: Hauptgericht"
      >Hauptgericht</span
    >
    <span
      class="recipe-tag"
      style="--category-color: #9ca3af"
      aria-label="Sonstiges: Allgemein"
      >Allgemein</span
    >
  </div>
`;

const legend = () => html`
  <ul class="flex flex-wrap gap-2" aria-label="Tag-Kategorien">
    <li class="flex items-center gap-1">
      <span
        class="recipe-tag"
        style="--category-color: #93c5fd"
        aria-hidden="true"
      ></span>
      <span>Küche</span>
    </li>
    <li class="flex items-center gap-1">
      <span
        class="recipe-tag"
        style="--category-color: #86efac"
        aria-hidden="true"
      ></span>
      <span>Ernährungsweise</span>
    </li>
    <li class="flex items-center gap-1">
      <span
        class="recipe-tag"
        style="--category-color: #d8b4fe"
        aria-hidden="true"
      ></span>
      <span>Gang</span>
    </li>
    <li class="flex items-center gap-1">
      <span
        class="recipe-tag"
        style="--category-color: #9ca3af"
        aria-hidden="true"
      ></span>
      <span>Sonstiges</span>
    </li>
  </ul>
`;

export const Populated: Story = {
  render: () => html`
    <section class="recipe-tags-detail flex flex-col gap-2">
      ${pills()} ${legend()}
    </section>
  `,
};

export const Empty: Story = {
  render: () => html`<section class="recipe-tags-detail"></section>`,
};

export const LongNames: Story = {
  render: () => html`
    <section class="recipe-tags-detail flex flex-col gap-2">
      <div class="flex flex-wrap gap-1">
        <span
          class="recipe-tag"
          style="--category-color: #93c5fd"
          aria-label="Küche: Eine besonders lange Küchenbezeichnung"
          >Eine besonders lange Küchenbezeichnung für ein traditionelles
          Gericht</span
        >
        <span
          class="recipe-tag"
          style="--category-color: #d8b4fe"
          aria-label="Gang: Hauptgericht"
          >Hauptgericht</span
        >
      </div>
      ${legend()}
    </section>
  `,
};
