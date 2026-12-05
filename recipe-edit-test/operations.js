const editableRecipe = `fragment EditableRecipe on Recipe {
  id
  name
  method
  inspirations {
    url
  }
  ingredients {
    amount
    unit
    name
    optional
  }
}`;

export const recipeQuery = `query RecipeById($id: ID!) {
  recipe(id: $id) {
    ...EditableRecipe
  }
  inspirationsOnline: isServiceOnline(name: "inspirations")
}
${editableRecipe}`;

export const updateRecipe = `mutation UpdateRecipe($id: ID!, $input: RecipeInput!) {
  updateRecipe(id: $id, value: $input) {
    ...EditableRecipe
  }
}
${editableRecipe}`;

export const createRecipe = `mutation CreateRecipe($input: RecipeInput!) {
  createRecipe(value: $input) {
    ...EditableRecipe
  }
}
${editableRecipe}`;
