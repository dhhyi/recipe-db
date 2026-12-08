import { LitElement, css, html } from "lit";
import { customElement } from "lit/decorators.js";

const imageNotAvailableUrl = new URL(
  "../assets/image-not-available.svg?no-inline",
  import.meta.url,
).href;

@customElement("recipe-tile-component")
export class RecipeTile extends LitElement {
  private image?: HTMLImageElement;
  private tagResizeObserver?: ResizeObserver;

  static styles = css`
    :host {
      aspect-ratio: 4 / 3;
      --recipe-tile-title-background: var(--pico-card-background-color);
      --recipe-tile-title-color: var(--pico-h2-color);
      display: block;
      max-width: 100%;
      overflow: hidden;
      position: relative;
      border-radius: 1rem;
    }

    .tile {
      display: grid;
      grid-template-rows: minmax(0, 1fr) auto;
      height: 100%;
      width: 100%;
    }

    :host([aria-busy="true"])::before {
      left: 50%;
      position: absolute;
      top: 50%;
      transform: translate(-50%, -50%);
      z-index: 2;
    }

    .image {
      align-items: center;
      background: color-mix(in srgb, currentColor 8%, transparent);
      color: color-mix(in srgb, currentColor 62%, transparent);
      display: flex;
      justify-content: center;
      min-height: 0;
      overflow: hidden;
      position: relative;
      z-index: 0;
    }

    .fallback-image {
      height: 46%;
      max-height: 8rem;
      max-width: 8rem;
      width: 46%;
    }

    .fallback-image[hidden] {
      display: none;
    }

    ::slotted(img[slot="image"]) {
      display: block;
      height: 100%;
      object-fit: cover;
      width: 100%;
    }

    ::slotted(a[slot="image"]) {
      display: block;
      height: 100%;
      width: 100%;
    }

    ::slotted(a[slot="rating"]) {
      color: inherit !important;
      text-decoration: none !important;
    }

    .rating {
      background: rgb(0 0 0 / 65%);
      border-radius: 4px;
      color: white;
      padding: 0.25rem;
      position: absolute;
      right: 0.5rem;
      top: 0.5rem;
      z-index: 2;
    }

    .rating[hidden] {
      display: none;
    }

    .title {
      align-items: end;
      background: linear-gradient(
        to top,
        var(--recipe-tile-title-background),
        transparent 55%
      );
      display: flex;
      inset: 0;
      padding: 0 0.75rem;
      pointer-events: none;
      position: absolute;
      z-index: 1;
    }

    .tag-strip {
      align-items: center;
      display: flex;
      gap: 0.382rem;
      min-width: 0;
      overflow: hidden;
      padding: 0.382rem 0.5rem;
      white-space: nowrap;
    }

    .tag-strip[hidden] {
      display: none;
    }

    ::slotted(h2[slot="title"]),
    ::slotted(h3[slot="title"]) {
      color: var(--recipe-tile-title-color);
      overflow: hidden;
      padding-block-end: 0.1em !important;
      text-overflow: ellipsis;
      text-shadow: 0 1px 2px var(--recipe-tile-title-background);
      text-wrap: nowrap !important;
      white-space: nowrap !important;
      width: 100%;
    }

    ::slotted(a[slot="title"]) {
      align-items: end;
      display: flex;
      pointer-events: auto;
      text-decoration: none !important;
      width: 100%;
    }

    .image:has(> .fallback-image:not([hidden])) ::slotted(a[slot="title"]) {
      height: 100%;
    }
  `;

  private handleRatingSlotChange(event: Event) {
    const slot = event.currentTarget as HTMLSlotElement;
    slot.parentElement?.toggleAttribute(
      "hidden",
      slot.assignedElements().length === 0,
    );
  }

  private handleImageSlotChange(event: Event) {
    const slot = event.currentTarget as HTMLSlotElement;
    this.updateImageFallback(slot);
  }

  private handleTagSlotChange() {
    this.fitTags();
  }

  private handleImageLoad = (event: Event) => {
    this.markImageLoaded(event.currentTarget as HTMLImageElement);
  };

  private handleImageError = (event: Event) => {
    const image = event.currentTarget as HTMLImageElement;

    if (!this.hasImageSource(image)) {
      this.markImageLoading(image);
      return;
    }

    this.markImageFailed(image);
  };

  private markImageLoading(image: HTMLImageElement) {
    image.hidden = true;
    this.setAttribute("aria-busy", "true");
    this.setAttribute("aria-label", "Bild wird geladen");
    this.toggleImageFallback(false);
  }

  private markImageLoaded(image: HTMLImageElement) {
    image.hidden = false;
    this.removeAttribute("aria-busy");
    this.removeAttribute("aria-label");
    this.toggleImageFallback(false);
  }

  private markImageFailed(image: HTMLImageElement) {
    image.hidden = true;
    this.removeAttribute("aria-busy");
    this.removeAttribute("aria-label");
    this.toggleImageFallback(true);
  }

  private hasImageSource(image: HTMLImageElement) {
    return Boolean(image.getAttribute("src"));
  }

  private toggleImageFallback(visible: boolean) {
    this.shadowRoot
      ?.querySelector(".fallback-image")
      ?.toggleAttribute("hidden", !visible);
  }

  private updateImageFallback(slot: HTMLSlotElement) {
    const image = slot
      .assignedElements()
      .flatMap((element) =>
        element instanceof HTMLAnchorElement
          ? Array.from(element.querySelectorAll("img"))
          : [element],
      )
      .find(
        (element): element is HTMLImageElement =>
          element instanceof HTMLImageElement,
      );

    if (this.image !== image) {
      this.image?.removeEventListener("load", this.handleImageLoad);
      this.image?.removeEventListener("error", this.handleImageError);
      this.image = image;
      image?.addEventListener("load", this.handleImageLoad);
      image?.addEventListener("error", this.handleImageError);
    }

    if (!image) {
      this.removeAttribute("aria-busy");
      this.removeAttribute("aria-label");
      this.toggleImageFallback(true);
      return;
    }

    if (image.complete && this.hasImageSource(image)) {
      if (image.naturalWidth > 0) {
        this.markImageLoaded(image);
      } else {
        this.markImageFailed(image);
      }
      return;
    }

    this.markImageLoading(image);
  }

  constructor() {
    super();
    // History snapshots must not keep the entry marker, or restores replay the fade.
    this.addEventListener("animationend", (event) => {
      if (event.target === this && event.animationName === "recipe-card-enter")
        this.removeAttribute("data-recipe-enter");
    });
  }

  protected firstUpdated() {
    const imageSlot =
      this.shadowRoot?.querySelector<HTMLSlotElement>('slot[name="image"]');
    if (imageSlot) {
      this.updateImageFallback(imageSlot);
    }
    const tagStrip = this.shadowRoot?.querySelector(".tag-strip");
    if (tagStrip) {
      this.tagResizeObserver = new ResizeObserver(() => this.fitTags());
      this.tagResizeObserver.observe(this);
      this.fitTags();
    }
  }

  disconnectedCallback() {
    this.tagResizeObserver?.disconnect();
    super.disconnectedCallback();
  }

  private fitTags() {
    const strip = this.shadowRoot?.querySelector<HTMLElement>(".tag-strip");
    const slot = strip?.querySelector<HTMLSlotElement>('slot[name="tags"]');
    const assigned = slot?.assignedElements() ?? [];
    const tags = assigned.filter(
      (element): element is HTMLElement =>
        element instanceof HTMLElement &&
        element.hasAttribute("data-recipe-tag"),
    );
    const unavailable = assigned.some(
      (element) =>
        element instanceof HTMLElement &&
        element.hasAttribute("data-tag-unavailable"),
    );
    const overflow = assigned.find(
      (element): element is HTMLElement =>
        element instanceof HTMLElement &&
        element.hasAttribute("data-tag-overflow"),
    );
    if (!strip) {
      return;
    }
    if (tags.length === 0) {
      strip.hidden = !unavailable;
      if (unavailable) {
        const message = assigned.find(
          (element): element is HTMLElement =>
            element instanceof HTMLElement &&
            element.hasAttribute("data-tag-unavailable"),
        );
        if (message) {
          message.hidden = false;
        }
      }
      return;
    }
    if (!overflow) {
      return;
    }

    strip.hidden = false;
    tags.forEach((tag) => (tag.hidden = false));
    overflow.hidden = true;
    const gap = Number.parseFloat(getComputedStyle(strip).columnGap) || 0;
    const available = strip.clientWidth;
    const maxVisible = Math.min(3, tags.length);
    let visible = -1;

    for (let count = maxVisible; count >= 0; count -= 1) {
      const needsOverflow = count < tags.length;
      if (needsOverflow) {
        overflow.textContent = `+${tags.length - count}`;
        overflow.setAttribute(
          "aria-label",
          `Weitere Tags: ${tags.length - count}`,
        );
        overflow.hidden = false;
      }
      const tagWidth = tags
        .slice(0, count)
        .reduce((width, tag) => width + tag.getBoundingClientRect().width, 0);
      const overflowWidth = needsOverflow
        ? overflow.getBoundingClientRect().width
        : 0;
      const style = getComputedStyle(strip);
      const padding =
        (Number.parseFloat(style.paddingLeft) || 0) +
        (Number.parseFloat(style.paddingRight) || 0);
      const used =
        tagWidth +
        overflowWidth +
        gap * Math.max(0, count + Number(needsOverflow) - 1);
      if (used <= available - padding) {
        visible = count;
        break;
      }
    }

    tags.forEach((tag, index) => (tag.hidden = index >= visible));
    overflow.hidden = visible < 0 || visible === tags.length;
    strip.hidden = visible < 0;
  }

  render() {
    return html`
      <div class="tile">
        <div class="image">
          <img
            alt="Image not available"
            class="fallback-image"
            hidden
            src=${imageNotAvailableUrl}
          />
          <slot name="image" @slotchange=${this.handleImageSlotChange}></slot>
          <div class="rating" hidden>
            <slot
              name="rating"
              @slotchange=${this.handleRatingSlotChange}
            ></slot>
          </div>
          <div class="title"><slot name="title"></slot></div>
        </div>
        <div class="tag-strip" hidden>
          <slot name="tags" @slotchange=${this.handleTagSlotChange}></slot>
        </div>
      </div>
    `;
  }
}
