const input = document.querySelector("#documentation-search-input");
const status = document.querySelector("#documentation-search-status");
const results = document.querySelector("#documentation-search-results");

let pagefind;
let requestId = 0;

function setStatus(message, kind) {
  status.replaceChildren();
  if (!message) return;

  const notice = document.createElement(kind === "error" ? "div" : "p");
  if (kind === "error") {
    notice.className = "feedback error";
    notice.setAttribute("role", "alert");
  } else if (kind === "loading") {
    notice.setAttribute("aria-busy", "true");
    notice.setAttribute("aria-label", "Search results are loading");
  }

  if (message) notice.append(document.createTextNode(message));
  status.append(notice);
}

function resultUrl(url) {
  if (url.startsWith("/")) return url;
  return new URL(url, `${window.location.origin}/documentation/`).href;
}

function addCard(title, excerpt, url) {
  const card = document.createElement("article");
  card.className = "card";

  const heading = document.createElement("h2");
  heading.className = "text-xl";
  const link = document.createElement("a");
  link.href = resultUrl(url);
  link.textContent = title || "Documentation";
  heading.append(link);

  const copy = document.createElement("p");
  copy.textContent = excerpt || "";

  card.append(heading, copy);
  results.append(card);
}

async function runSearch() {
  const query = input.value.trim();
  const currentRequest = ++requestId;
  results.replaceChildren();

  if (!query) {
    setStatus("");
    return;
  }

  if (!pagefind) {
    setStatus("", "loading");
  } else {
    setStatus("", "loading");
  }
  status.replaceChildren();
  const placeholder = document.createElement("div");
  placeholder.setAttribute("aria-busy", "true");
  placeholder.setAttribute("aria-label", "Search results are loading");
  status.append(placeholder);

  try {
    const search = await pagefind.search(query);
    if (currentRequest !== requestId) return;

    if (!search.results.length) {
      setStatus("No results found.");
      return;
    }

    setStatus("");
    for (const found of search.results) {
      const data = await found.data();
      if (currentRequest !== requestId) return;

      const subResults = data.sub_results?.length ? data.sub_results : [data];
      for (const subResult of subResults) {
        addCard(
          subResult.title || data.meta?.title || "Documentation",
          subResult.excerpt || data.excerpt,
          subResult.url || data.url,
        );
      }
    }
  } catch (error) {
    if (currentRequest !== requestId) return;
    setStatus("", "error");
    status.replaceChildren();

    const notice = document.createElement("div");
    notice.className = "feedback error";
    notice.setAttribute("role", "alert");

    const message = document.createElement("p");
    message.textContent = "The search index could not be loaded.";
    notice.append(message);

    const retry = document.createElement("button");
    retry.type = "button";
    retry.className = "outline";
    retry.textContent = "Retry";
    retry.addEventListener("click", async () => {
      retry.setAttribute("aria-busy", "true");
      retry.disabled = true;
      pagefind = undefined;
      await loadPagefind();
      retry.disabled = false;
      retry.removeAttribute("aria-busy");
      if (pagefind) runSearch();
    });
    notice.append(retry);
    status.append(notice);
  }
}

async function loadPagefind() {
  try {
    pagefind = await import("/documentation/pagefind/pagefind.js");
    await pagefind.init();
  } catch (error) {
    pagefind = undefined;
    setStatus("", "error");
    status.replaceChildren();
    const notice = document.createElement("div");
    notice.className = "feedback error";
    notice.setAttribute("role", "alert");
    notice.append(
      document.createTextNode("The search index could not be loaded."),
    );

    const retry = document.createElement("button");
    retry.type = "button";
    retry.className = "outline";
    retry.textContent = "Retry";
    retry.addEventListener("click", async () => {
      retry.setAttribute("aria-busy", "true");
      retry.disabled = true;
      await loadPagefind();
      retry.disabled = false;
      retry.removeAttribute("aria-busy");
      if (pagefind) runSearch();
    });
    notice.append(retry);
    status.append(notice);
  }
}

input.addEventListener("input", () => {
  clearTimeout(input._searchTimer);
  input._searchTimer = setTimeout(runSearch, 150);
});

loadPagefind();
