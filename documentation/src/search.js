const input = document.querySelector("#documentation-search-input");
const status = document.querySelector("#documentation-search-status");
const results = document.querySelector("#documentation-search-results");

let pagefind;
let pagefindInitialization;
let requestId = 0;

function showLoading() {
  status.replaceChildren();
  const placeholder = document.createElement("div");
  placeholder.setAttribute("aria-busy", "true");
  placeholder.setAttribute("aria-label", "Search results are loading");
  status.append(placeholder);
}

function showError() {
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
    pagefind = undefined;
    pagefindInitialization = undefined;
    try {
      await loadPagefind();
      await runSearch();
    } catch {
      showError();
    }
  });
  notice.append(retry);
  status.append(notice);
}

function resultUrl(url) {
  const resolved = new URL(url, `${window.location.origin}/documentation/`);
  if (!resolved.pathname.startsWith("/documentation/")) {
    resolved.pathname = `/documentation/${resolved.pathname.replace(/^\/+/, "")}`;
  }
  return `${resolved.pathname}${resolved.search}${resolved.hash}`;
}

function addCard(pageTitle, sectionTitle, excerpt, pageUrl, sectionUrl) {
  const card = document.createElement("article");
  card.className = "card";

  const heading = document.createElement("h2");
  const link = document.createElement("a");
  const hasSection = sectionTitle && sectionTitle !== pageTitle;
  link.href = resultUrl(hasSection ? pageUrl : sectionUrl);
  link.textContent = pageTitle;
  heading.append(link);
  card.append(heading);

  if (hasSection) {
    const subheading = document.createElement("h3");
    const sectionLink = document.createElement("a");
    sectionLink.href = resultUrl(sectionUrl);
    sectionLink.textContent = sectionTitle;
    subheading.append(sectionLink);
    card.append(subheading);
  }

  const copy = document.createElement("p");
  const template = document.createElement("template");
  template.innerHTML = excerpt || "";
  function appendExcerpt(parent, nodes) {
    for (const node of nodes) {
      if (node.nodeType === Node.TEXT_NODE) {
        parent.append(document.createTextNode(node.textContent));
      } else if (node.nodeType === Node.ELEMENT_NODE) {
        if (node.tagName === "MARK") {
          const mark = document.createElement("mark");
          appendExcerpt(mark, node.childNodes);
          parent.append(mark);
        } else {
          appendExcerpt(parent, node.childNodes);
        }
      }
    }
  }
  appendExcerpt(copy, template.content.childNodes);
  card.append(copy);
  results.append(card);
}

async function loadPagefind() {
  if (pagefindInitialization) return pagefindInitialization;
  pagefindInitialization = (async () => {
    pagefind = await import("/documentation/pagefind/pagefind.js");
    await pagefind.init();
  })();
  return pagefindInitialization;
}

async function runSearch() {
  const query = input.value.trim();
  const currentRequest = ++requestId;
  results.replaceChildren();

  const url = new URL(window.location.href);
  if (query) {
    url.searchParams.set("q", query);
  } else {
    url.searchParams.delete("q");
  }
  if (url.href !== window.location.href) {
    history.replaceState(history.state, "", url);
  }

  if (!query) {
    status.replaceChildren();
    return;
  }

  showLoading();
  try {
    await loadPagefind();
    const search = await pagefind.search(query);
    if (currentRequest !== requestId) return;

    if (!search.results.length) {
      status.replaceChildren();
      const message = document.createElement("p");
      message.textContent = "No results found.";
      status.append(message);
      return;
    }

    status.replaceChildren();
    for (const found of search.results) {
      const data = await found.data();
      if (currentRequest !== requestId) return;
      const subResults = data.sub_results?.length ? data.sub_results : [data];
      for (const subResult of subResults) {
        addCard(
          data.meta?.title || "Documentation",
          subResult.title,
          subResult.excerpt || data.excerpt,
          data.url,
          subResult.url || data.url,
        );
      }
    }
  } catch (error) {
    if (currentRequest === requestId) showError();
  }
}

input.addEventListener("input", () => {
  clearTimeout(input._searchTimer);
  input._searchTimer = setTimeout(runSearch, 150);
});

function restoreSearch() {
  clearTimeout(input._searchTimer);
  input.value = new URL(window.location.href).searchParams.get("q") ?? "";
  runSearch();
}

window.addEventListener("popstate", restoreSearch);
window.addEventListener("pageshow", (event) => {
  if (event.persisted) restoreSearch();
});

if (new URL(window.location.href).searchParams.get("q")?.trim()) {
  restoreSearch();
} else {
  showLoading();
  loadPagefind()
    .then(() => {
      if (!input.value.trim()) status.replaceChildren();
    })
    .catch(showError);
}
