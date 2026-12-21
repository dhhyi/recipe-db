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
  copy.textContent = excerpt ? excerpt.replace(/<[^>]*>/g, "") : "";
  card.append(heading, copy);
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
          subResult.title || data.meta?.title || "Documentation",
          subResult.excerpt || data.excerpt,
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

loadPagefind().catch(showError);
