function searchResults(query, page, found, ids, sortBy = "") {
  return {
    operationName: "BrowseSearch",
    variables: {
      options: {
        q: query,
        page,
        per_page: 24,
        ...(sortBy && { sort_by: sortBy }),
      },
    },
    response: {
      data: {
        ratingsOnline: false,
        searchRecipes: {
          hits: ids.map((id) => ({
            id,
            name: `Recipe ${id}`,
            tags: [],
            thumbnailUrl: null,
            rating: null,
          })),
          found,
          page,
          perPage: 24,
        },
      },
    },
  };
}

function initialBrowse() {
  return [
    searchResults("*", 1, 0, []),
    {
      operationName: "BrowseControls",
      variables: {},
      response: {
        data: {
          maintenance: false,
          myCapabilities: {
            role: "owner",
            canManageRecipes: true,
            canManageImages: true,
          },
          recipeEditOnline: true,
        },
      },
    },
    {
      operationName: "BrowseIdentity",
      variables: {},
      response: {
        data: {
          maintenance: false,
          myCapabilities: { role: "owner" },
          myEmail: null,
        },
      },
    },
  ];
}

async function manualSentinel(page) {
  await page.addInitScript(() => {
    const observers = [];
    window.IntersectionObserver = class {
      constructor(callback) {
        this.callback = callback;
        this.targets = new Set();
        observers.push(this);
      }
      observe(target) {
        this.targets.add(target);
      }
      unobserve(target) {
        this.targets.delete(target);
      }
      disconnect() {
        this.targets.clear();
      }
    };
    window.triggerBrowseSentinel = () => {
      for (const observer of observers) {
        observer.callback(
          [...observer.targets].map((target) => ({
            target,
            isIntersecting: true,
          })),
          observer,
        );
      }
    };
  });
}

export { initialBrowse, manualSentinel, searchResults };
