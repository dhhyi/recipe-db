const mermaid = globalThis.mermaid;

const diagrams = [...document.querySelectorAll("pre.mermaid")].map(
  (element) => ({
    element,
    source: element.textContent,
    links: JSON.parse(element.dataset.links || "[]"),
  }),
);
const dark = matchMedia("(prefers-color-scheme: dark)");
let generation = 0;

async function render() {
  const current = ++generation;
  mermaid.initialize({
    startOnLoad: false,
    securityLevel: "strict",
    theme: dark.matches ? "dark" : "default",
  });
  for (const [index, diagram] of diagrams.entries()) {
    try {
      const renderId = `diagram-${current}-${index}`;
      const { svg } = await mermaid.render(renderId, diagram.source);
      if (current !== generation) return;
      const wrapper = document.createElement("div");
      wrapper.innerHTML = svg;
      const graphic = wrapper.querySelector("svg");
      for (const { id, href } of diagram.links) {
        const node = [...graphic.querySelectorAll(".node")].find((candidate) =>
          candidate.id.startsWith(`${renderId}-flowchart-${id}-`),
        );
        if (!node) continue;
        let link = node.parentElement;
        if (link.tagName.toLowerCase() !== "a") {
          link = document.createElementNS("http://www.w3.org/2000/svg", "a");
          node.replaceWith(link);
          link.append(node);
        }
        link.setAttribute("href", href);
        link.setAttribute("tabindex", "0");
        link.setAttribute("role", "link");
        link.setAttribute("aria-label", node.textContent.trim() || id);
      }
      diagram.element.replaceChildren(graphic);
    } catch (error) {
      diagram.element.textContent = diagram.source;
      console.error("Could not render Mermaid diagram", error);
    }
  }
}

dark.addEventListener("change", render);
render();
