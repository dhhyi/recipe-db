import { tagCategories } from "./tag-category-mocks.js";

export function recipeControls() {
  return {
    operationName: "RecipeControls",
    variables: {},
    response: {
      data: {
        maintenance: false,
        myCapabilities: {
          role: "anonymous",
          canManageRecipes: false,
          canManageImages: false,
        },
        recipeEditOnline: false,
        imagesOnline: true,
        imageEditOnline: false,
      },
    },
  };
}

export function detailFragments(id) {
  return [
    {
      operationName: "RecipeTags",
      variables: { id },
      response: {
        data: {
          maintenance: false,
          tagCategories,
          myCapabilities: { role: "anonymous", canManageRecipes: false },
          recipe: { id, tags: [] },
        },
      },
    },
    recipeControls(),
    {
      operationName: "RatingCapabilities",
      variables: { id },
      response: {
        data: {
          maintenance: false,
          myCapabilities: { role: "anonymous", canRate: false },
          rating: { recipeId: id, average: 0, count: 0 },
        },
      },
    },
  ];
}

export function recipeInspirations(id) {
  return {
    operationName: "RecipeInspirations",
    variables: { id },
    response: {
      data: { recipe: { id, inspirations: [] }, inspirationsOnline: true },
    },
  };
}

export function detailLazy(id) {
  return [
    recipeInspirations(id),
    {
      operationName: "SimilarRecipeIds",
      variables: { recipeId: id },
      response: { data: { similarRecipeIds: [] } },
    },
  ];
}
