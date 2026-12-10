import { LitElement, html } from "lit";
import { customElement } from "lit/decorators.js";

@customElement("footer-component")
export class FooterComponent extends LitElement {
  protected createRenderRoot() {
    this.replaceChildren();
    return this;
  }

  render() {
    return html`
      <hr />
      <footer class="mb-3 text-center">
        <a
          href="https://github.com/dhhyi/recipe-db/blob/main/README.md"
          class="secondary"
          >GitHub</a
        >
        <span class="px-2" style="color: var(--pico-muted-border-color);"
          >|</span
        >
        <a href="/design/" class="secondary">Design</a>
        <span class="px-2" style="color: var(--pico-muted-border-color);"
          >|</span
        >
        <a href="/documentation/" class="secondary">Documentation</a>
        <span class="px-2" style="color: var(--pico-muted-border-color);"
          >|</span
        >
        <a
          href="/monitoring/public-dashboards/cb40f8af-6e73-4e64-b5cc-0b8e3e3d2357/"
          class="secondary"
          >Monitoring</a
        >
      </footer>
    `;
  }
}
