const nav = document.querySelector('nav[aria-label="Documentation"]');
const menus = [...nav.querySelectorAll("details.dropdown")];
const mobile = matchMedia("(width < 576px)");
const main = document.querySelector("main");

function activeMenu() {
  return mobile.matches ? menus.find((menu) => menu.open) : undefined;
}

function updateBackground() {
  const active = activeMenu();
  main.inert = Boolean(active);
  nav.firstElementChild.inert = Boolean(active);
  for (const item of nav.lastElementChild.children) {
    item.inert = Boolean(active && !item.contains(active));
  }
  document.documentElement.classList.toggle("overflow-hidden", Boolean(active));
  if (active && !active.contains(document.activeElement)) {
    active.querySelector("summary").focus();
  }
}

for (const menu of menus) {
  menu.addEventListener("toggle", updateBackground);
}
mobile.addEventListener("change", updateBackground);
updateBackground();

nav.addEventListener("keydown", (event) => {
  const active = activeMenu();
  if (!active) return;
  if (event.key === "Escape") {
    event.preventDefault();
    active.open = false;
    active.querySelector("summary").focus();
  } else if (event.key === "Tab") {
    const controls = [...active.querySelectorAll("summary, a[href]")].filter(
      (element) => element.getClientRects().length,
    );
    const first = controls[0];
    const last = controls.at(-1);
    if (event.shiftKey && document.activeElement === first) {
      event.preventDefault();
      last.focus();
    } else if (!event.shiftKey && document.activeElement === last) {
      event.preventDefault();
      first.focus();
    }
  }
});
