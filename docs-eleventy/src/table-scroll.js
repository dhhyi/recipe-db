document.addEventListener("keydown", (event) => {
  const region = event.target;
  if (
    !(region instanceof HTMLElement) ||
    !region.matches('[role="region"].overflow-auto') ||
    !["ArrowLeft", "ArrowRight"].includes(event.key) ||
    region.scrollWidth <= region.clientWidth
  ) {
    return;
  }
  event.preventDefault();
  region.scrollLeft += event.key === "ArrowRight" ? 40 : -40;
});
