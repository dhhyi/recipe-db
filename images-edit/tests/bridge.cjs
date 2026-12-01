const assert = require("node:assert/strict");
const fs = require("node:fs");
const test = require("node:test");
const vm = require("node:vm");

const html = fs.readFileSync("index.html", "utf8");
const script = [...html.matchAll(/<script>([\s\S]*?)<\/script>/gi)]
  .map((match) => match[1])
  .find((source) => source.includes("Elm.Main.init"));

function harness(options = {}) {
  const events = [];
  const metadata = [];
  const revoked = [];
  const created = [];
  const decoded = [];
  const header = { inert: false };
  const windowListeners = new Map();
  const documentListeners = new Map();
  const navigations = [];
  const input = {
    value: "selected",
    files: [],
    focus: (options) => (input.focusOptions = options),
  };
  const galleryEvents = [];
  let receive;
  const app = {
    ports: {
      editorCommand: { subscribe: (fn) => (receive = fn) },
      editorEvent: {
        send: (event) =>
          (event.kind === "source-url" ? metadata : events).push(event),
      },
    },
  };
  class Image {
    constructor() {
      decoded.push(this);
      this.naturalWidth = options.width ?? 1200;
      this.naturalHeight = options.height ?? 900;
    }
    decode() {
      return options.decode ? options.decode() : Promise.resolve();
    }
  }
  vm.runInNewContext(script, {
    Elm: { Main: { init: () => app } },
    document: {
      visibilityState: options.visibilityState ?? "visible",
      startViewTransition: options.startViewTransition,
      querySelector: (selector) =>
        selector === "header-component"
          ? header
          : selector === "main.image-editor"
            ? { dispatchEvent: (event) => galleryEvents.push(event) }
            : {},
      getElementById: () => input,
      addEventListener: (name, listener) =>
        documentListeners.set(name, listener),
    },
    window: {
      matchMedia: () => ({ matches: options.reducedMotion ?? false }),
      location: {
        href: "http://recipe.test/images/123",
        assign: (url) => navigations.push(url),
      },
      confirm: (message) =>
        typeof options.confirm === "function"
          ? options.confirm(message)
          : (options.confirm ?? true),
      addEventListener: (name, listener) => windowListeners.set(name, listener),
      removeEventListener: (name) => windowListeners.delete(name),
    },
    URL: class extends URL {
      static createObjectURL(file) {
        if (options.urlFailure) throw new Error("Cannot create source URL");
        created.push(file);
        return "blob:original";
      }
      static revokeObjectURL(url) {
        revoked.push(url);
      }
    },
    Image,
    CSS: { supports: () => options.transitionSupported ?? true },
    requestAnimationFrame: (callback) => setImmediate(callback),
    CustomEvent: class {
      constructor(type, options) {
        this.type = type;
        this.detail = options.detail;
      }
    },
  });
  return {
    events,
    galleryEvents,
    metadata,
    revoked,
    created,
    decoded,
    header,
    input,
    windowListeners,
    navigations,
    dispatch: (name, event) => documentListeners.get(name)?.(event),
    click(url, extra = {}) {
      let prevented = false;
      const anchor = {
        matches: (selector) => selector === "a[href]",
        href: url,
        target: "",
        hasAttribute: () => false,
      };
      documentListeners.get("click")({
        composedPath: () => [{}, anchor],
        button: 0,
        preventDefault: () => {
          prevented = true;
        },
        stopImmediatePropagation() {},
        ...extra,
      });
      return prevented;
    },
    receive: (message) => receive(message),
    async load(size = { width: 1200, height: 900 }) {
      input.files = [{ type: "image/jpeg" }];
      receive({ action: "prepare", token: 1 });
      await new Promise(setImmediate);
      if (metadata.length && options.authorize !== false) {
        receive({ action: "decode", token: 1, ...size });
        await new Promise(setImmediate);
      }
    },
  };
}

test("gallery reconciliation falls back when transitions cannot run", () => {
  for (const options of [
    {},
    { startViewTransition: () => assert.fail(), reducedMotion: true },
    { startViewTransition: () => assert.fail(), visibilityState: "hidden" },
    { startViewTransition: () => assert.fail(), transitionSupported: false },
  ]) {
    const bridge = harness(options);
    bridge.receive({ action: "transition-gallery", token: 7 });
    assert.equal(bridge.galleryEvents[0].type, "apply-gallery");
    assert.equal(bridge.galleryEvents[0].detail, 7);
  }
});

test("gallery reconciliation happens inside the view transition update", async () => {
  let update;
  const bridge = harness({
    startViewTransition: (options) => {
      assert.deepEqual(Array.from(options.types), ["gallery-change"]);
      update = options.update;
    },
  });
  bridge.receive({ action: "transition-gallery", token: 4 });
  assert.equal(bridge.galleryEvents.length, 0);
  await update();
  assert.equal(bridge.galleryEvents[0].type, "apply-gallery");
  assert.equal(bridge.galleryEvents[0].detail, 4);
});

test("gallery focus does not scroll the page", async () => {
  const bridge = harness();
  bridge.receive({ action: "focus-without-scroll", id: "move-down-image" });
  await new Promise(setImmediate);
  assert.equal(bridge.input.focusOptions.preventScroll, true);
});

test("saving locks shared header navigation and clean state removes unload listener", () => {
  const bridge = harness();
  bridge.receive({ action: "guard", dirty: true, saving: true });
  assert.equal(bridge.header.inert, true);
  bridge.header.inert = false;
  bridge.dispatch("htmx:afterSwap");
  assert.equal(bridge.header.inert, true);
  let prevented = false;
  const event = {
    preventDefault: () => {
      prevented = true;
    },
  };
  bridge.windowListeners.get("beforeunload")(event);
  assert.equal(prevented, true);
  assert.equal(event.returnValue, "");
  bridge.receive({ action: "guard", dirty: false, saving: false });
  assert.equal(bridge.header.inert, false);
  assert.equal(bridge.windowListeners.has("beforeunload"), false);
});

test("saving capture guard blocks in-app anchors, including composed paths", () => {
  const bridge = harness();
  bridge.receive({ action: "guard", dirty: true, saving: true });
  assert.equal(bridge.click("http://recipe.test/"), true);
  assert.equal(bridge.click("https://external.test/"), false);
  assert.equal(bridge.windowListeners.has("beforeunload"), true);
});

test("gallery writes block in-app navigation without adding an unload dialog", () => {
  const bridge = harness();
  bridge.receive({ action: "guard", dirty: false, saving: true });
  assert.equal(bridge.header.inert, true);
  assert.equal(bridge.click("http://recipe.test/"), true);
  assert.equal(bridge.windowListeners.has("beforeunload"), false);
});

test("dirty state leaves external and new-tab links to native behavior", () => {
  const bridge = harness({ confirm: false });
  bridge.receive({ action: "guard", dirty: true, saving: false });
  assert.equal(bridge.click("http://recipe.test/", { ctrlKey: true }), false);
  assert.equal(bridge.click("https://external.test/"), false);
  assert.equal(bridge.windowListeners.has("beforeunload"), true);
});

test("accepted navigation does not notify Elm and rearm its unload guard", () => {
  for (const navigate of [false, true]) {
    const bridge = harness();
    bridge.receive({ action: "guard", dirty: true, saving: false });
    if (navigate)
      bridge.receive({ action: "navigate", dirty: true, url: "/recipe/123" });
    else assert.equal(bridge.click("http://recipe.test/recipe/123"), false);
    assert.deepEqual(bridge.events, []);
    assert.equal(bridge.windowListeners.has("beforeunload"), false);
  }
});

test("the native boundary only notifies Elm when window focus is lost", () => {
  const bridge = harness();
  for (const name of [
    "pointerdown",
    "pointermove",
    "pointerup",
    "pointercancel",
    "lostpointercapture",
    "keydown",
  ])
    bridge.dispatch(name, {});
  assert.deepEqual(bridge.events, []);
  bridge.windowListeners.get("blur")();
  assert.deepEqual(
    bridge.events.map((event) => event.kind),
    ["cancel-drag"],
  );
  assert.equal(bridge.windowListeners.has("resize"), false);
  assert.doesNotMatch(
    script,
    /getBoundingClientRect|setPointerCapture|galleryPosition|galleryFrame/,
  );
});

test("native decode uses the original object URL without re-encoding", async () => {
  const bridge = harness();
  await bridge.load();
  assert.equal(bridge.events[0].kind, "loaded");
  assert.equal(bridge.events[0].width, 1200);
  assert.equal(bridge.events[0].height, 900);
  assert.equal(bridge.decoded[0].src, "blob:original");
  assert.equal(bridge.created[0], bridge.input.files[0]);
});

test("object URL creation failure reports an unreadable source without decoding", () => {
  const bridge = harness({ urlFailure: true });
  bridge.receive({ action: "prepare", token: 7 });
  assert.equal(bridge.events[0].kind, "failed");
  assert.equal(bridge.events[0].token, 7);
  assert.equal(bridge.input.value, "");
  assert.equal(bridge.decoded.length, 0);
  assert.deepEqual(bridge.metadata, []);
});

test("clearing a file rejected by Elm neither reads nor decodes it", async () => {
  const bridge = harness();
  bridge.receive({ action: "clear" });
  bridge.receive({ action: "decode", token: 1 });
  assert.deepEqual(bridge.events, []);
  assert.deepEqual(bridge.metadata, []);
  assert.equal(bridge.decoded.length, 0);
});

test("preparing a source cannot allocate pixels until Elm authorizes decoding", async () => {
  const bridge = harness({ authorize: false });
  await bridge.load();
  assert.equal(bridge.metadata[0].url, "blob:original");
  assert.equal(bridge.decoded.length, 0);
  assert.equal(bridge.input.value, "");
  assert.deepEqual(bridge.events, []);
  bridge.receive({ action: "release", token: 1 });
  bridge.receive({ action: "decode", token: 1, width: 1200, height: 900 });
  assert.equal(bridge.decoded.length, 0);
  assert.deepEqual(bridge.revoked, ["blob:original"]);
});

test("decoder failure revokes the candidate URL", async () => {
  const bridge = harness({
    decode: () => Promise.reject(new Error("Corrupt")),
  });
  await bridge.load();
  assert.equal(bridge.events[0].kind, "failed");
  assert.deepEqual(bridge.revoked, ["blob:original"]);
});

test("native dimensions are reported for Elm to validate orientation", async () => {
  const bridge = harness();
  await bridge.load({ width: 900, height: 1200 });
  assert.equal(bridge.events[0].kind, "loaded");
  assert.equal(bridge.events[0].width, 900);
  assert.equal(bridge.events[0].height, 1200);
  assert.equal(bridge.events[0].naturalWidth, 1200);
  assert.equal(bridge.events[0].naturalHeight, 900);
});

test("duplicate authorization decodes a source only once", async () => {
  const bridge = harness();
  await bridge.load();
  bridge.receive({ action: "decode", token: 1 });
  await new Promise(setImmediate);
  assert.equal(bridge.decoded.length, 1);
  assert.equal(bridge.events.length, 1);
});

test("abandoned metadata read cannot authorize a released source", async () => {
  const bridge = harness({ authorize: false });
  await bridge.load();
  bridge.receive({ action: "release", token: 1 });
  bridge.receive({ action: "decode", token: 1, width: 1200, height: 900 });
  await new Promise(setImmediate);
  assert.deepEqual(bridge.events, []);
  assert.equal(bridge.decoded.length, 0);
  assert.deepEqual(bridge.revoked, ["blob:original"]);
});

test("abandoned pending decode cannot restore a released source", async () => {
  let complete;
  const bridge = harness({
    decode: () => new Promise((resolve) => (complete = resolve)),
  });
  await bridge.load();
  bridge.receive({ action: "release", token: 1 });
  complete();
  await new Promise(setImmediate);
  assert.deepEqual(bridge.events, []);
  assert.deepEqual(bridge.revoked, ["blob:original"]);
  assert.equal(bridge.decoded[0].src, "");
});

test("accepted Back abandons pending decode immediately", async () => {
  let complete;
  const bridge = harness({
    decode: () => new Promise((resolve) => (complete = resolve)),
  });
  await bridge.load();
  bridge.receive({ action: "navigate", dirty: false, url: "/recipe/123" });
  complete();
  await new Promise(setImmediate);
  assert.deepEqual(bridge.events, []);
  assert.deepEqual(bridge.revoked, ["blob:original"]);
  assert.deepEqual(bridge.navigations, ["/recipe/123"]);
});

test("declined discard keeps pending source and navigation unchanged", async () => {
  let complete;
  const bridge = harness({
    confirm: false,
    decode: () => new Promise((resolve) => (complete = resolve)),
  });
  await bridge.load();
  bridge.receive({ action: "navigate", dirty: true, url: "/recipe/123" });
  complete();
  await new Promise(setImmediate);
  assert.equal(bridge.events[0].kind, "loaded");
  assert.deepEqual(bridge.revoked, []);
  assert.deepEqual(bridge.navigations, []);
});

test("native image confirmation returns the opaque ID and gallery session", () => {
  let prompt;
  const bridge = harness({
    confirm: (message) => {
      prompt = message;
      return true;
    },
  });
  bridge.receive({
    action: "confirm-delete",
    imageId: "opaque/id?with#reserved",
    session: 7,
    message: "Das erste Bild löschen?",
  });
  assert.equal(prompt, "Das erste Bild löschen?");
  assert.equal(
    JSON.stringify(bridge.events[0]),
    JSON.stringify({
      kind: "delete-confirmation",
      imageId: "opaque/id?with#reserved",
      session: 7,
      accepted: true,
    }),
  );
});

test("dismissed native image confirmation returns no accepted deletion", () => {
  const bridge = harness({ confirm: false });
  bridge.receive({
    action: "confirm-delete",
    imageId: "opaque-image-id",
    session: 9,
    message: "Dieses Bild löschen?",
  });
  assert.equal(
    JSON.stringify(bridge.events[0]),
    JSON.stringify({
      kind: "delete-confirmation",
      imageId: "opaque-image-id",
      session: 9,
      accepted: false,
    }),
  );
});
