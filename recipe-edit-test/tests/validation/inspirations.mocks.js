export const identityHtml =
  '<header-component auth-role="owner"></header-component>';

const capability = {
  operationName: "MyCapabilities",
  variables: {},
  response: {
    data: {
      maintenance: false,
      myCapabilities: { role: "owner", canManageRecipes: true },
    },
  },
};

const recipe = {
  id: "recipe-1",
  name: "Soup",
  method: "Mix",
  ingredients: [],
  inspirations: [{ url: "https://example.com" }],
};

const invalidUrlDetail =
  "Enter a valid HTTP or HTTPS URL with a multi-label domain name and no credentials.";

export const graphqlMocks = [
  capability,
  {
    operationName: "ServiceOnline",
    variables: {},
    response: { data: { inspirationsOnline: true } },
  },
  {
    operationName: "RecipeById",
    variables: { id: "recipe-1" },
    response: { data: { recipe, inspirationsOnline: true } },
  },
  {
    operationName: "RecipeById",
    variables: { id: "offline" },
    response: {
      data: {
        recipe: {
          ...recipe,
          id: "offline",
          inspirations: [{ url: "https://old.example" }],
        },
        inspirationsOnline: false,
      },
    },
  },
  {
    operationName: "RecipeById",
    variables: { id: "offline-missing" },
    response: {
      data: {
        recipe: { ...recipe, id: "offline-missing", inspirations: null },
        inspirationsOnline: false,
      },
      errors: [
        {
          message: "Inspirations unavailable",
          path: ["recipe", "inspirations"],
          extensions: {
            code: "service-unavailable",
            status: 503,
            service: "inspirations",
          },
        },
      ],
    },
  },
  {
    operationName: "UpdateRecipe",
    variables: {
      id: "offline-missing",
      input: { name: "Soup", method: "Mix", ingredients: [] },
    },
    response: {
      data: {
        updateRecipe: {
          id: "offline-missing",
          name: "Soup",
          method: "Mix",
          ingredients: [],
          inspirations: [{ url: "https://stored.example" }],
        },
      },
    },
  },
  {
    operationName: "UpdateRecipe",
    variables: {
      id: "offline-missing",
      input: {
        name: "Soup",
        method: "Mix",
        ingredients: [],
        inspirations: ["https://draft.example"],
      },
    },
    response: {
      data: {
        updateRecipe: {
          id: "offline-missing",
          name: "Soup",
          method: "Mix",
          ingredients: [],
          inspirations: [{ url: "https://draft.example" }],
        },
      },
    },
  },
  {
    operationName: "UpdateRecipe",
    variables: {
      id: "offline",
      input: { name: "Offline soup", method: "Mix", ingredients: [] },
    },
    responses: [
      {
        data: {
          updateRecipe: {
            id: "offline",
            name: "Offline soup",
            method: null,
            ingredients: [],
            inspirations: null,
          },
        },
        errors: [
          { message: "Method unavailable", path: ["updateRecipe", "method"] },
          {
            message: "Inspirations unavailable",
            path: ["updateRecipe", "inspirations"],
          },
        ],
      },
      {
        data: {
          updateRecipe: {
            id: "offline",
            name: "Offline soup",
            method: "Mix",
            ingredients: [],
            inspirations: null,
          },
        },
        errors: [
          {
            message: "Inspirations unavailable",
            path: ["updateRecipe", "inspirations"],
          },
        ],
      },
      {
        data: {
          updateRecipe: {
            id: "offline",
            name: "Offline soup",
            method: "Mix",
            ingredients: [],
            inspirations: [{ url: "https://confirmed.example" }],
          },
        },
      },
    ],
  },
  {
    operationName: "UpdateRecipe",
    variables: {
      id: "offline",
      input: {
        name: "Offline soup",
        method: "Mix",
        ingredients: [],
        inspirations: ["https://corrected.example"],
      },
    },
    response: {
      data: {
        updateRecipe: {
          id: "offline",
          name: "Offline soup",
          method: "Mix",
          ingredients: [],
          inspirations: [{ url: "https://corrected.example" }],
        },
      },
    },
  },
  {
    operationName: "UpdateRecipe",
    variables: {
      id: "recipe-1",
      input: {
        name: "Soup",
        method: "Mix",
        ingredients: [],
        inspirations: ["https://", "http://bad"],
      },
    },
    response: {
      data: { updateRecipe: null },
      errors: [
        {
          message: "Inspiration URL validation failed.",
          extensions: {
            code: "schema-validation-failed",
            status: 422,
            errors: [
              { pointer: "/inspirations/0", detail: invalidUrlDetail },
              { pointer: "/inspirations/1", detail: invalidUrlDetail },
              // Synthetic unmappable pointer exercises form-level fallback.
              { pointer: "/inspirations/9", detail: "Unknown row." },
            ],
          },
        },
      ],
    },
  },
  {
    operationName: "CreateRecipe",
    variables: {
      input: {
        name: "New soup",
        method: null,
        ingredients: [],
        inspirations: ["https://"],
      },
    },
    response: {
      data: { createRecipe: null },
      errors: [
        {
          message: "Inspiration URL validation failed.",
          extensions: {
            code: "schema-validation-failed",
            status: 422,
            recipeId: "created-1",
            completedSteps: ["recipe-created"],
            outcome: "partial",
            errors: [{ pointer: "/inspirations/0", detail: invalidUrlDetail }],
          },
        },
      ],
    },
  },
  {
    operationName: "CreateRecipe",
    variables: {
      input: {
        name: "  Padded soup  ",
        method: null,
        ingredients: [
          { name: "  Salt  ", amount: "2", unit: "g", optional: false },
        ],
        inspirations: ["https://"],
      },
    },
    response: {
      data: { createRecipe: null },
      errors: [
        {
          message: "Inspiration URL validation failed.",
          extensions: {
            code: "schema-validation-failed",
            status: 422,
            recipeId: "created-padded",
            completedSteps: ["recipe-created"],
            outcome: "partial",
            errors: [{ pointer: "/inspirations/0", detail: invalidUrlDetail }],
          },
        },
      ],
    },
  },
  {
    operationName: "CreateRecipe",
    variables: {
      input: {
        name: "No links",
        method: null,
        ingredients: [],
        inspirations: [],
      },
    },
    response: {
      data: { createRecipe: null },
      errors: [
        {
          message: "Inspirations unavailable",
          extensions: {
            code: "service-unavailable",
            recipeId: "created-clean",
            completedSteps: ["recipe-created"],
            outcome: "partial",
          },
        },
      ],
    },
  },
  {
    operationName: "CreateRecipe",
    variables: {
      input: {
        name: "Denied soup",
        method: null,
        ingredients: [],
        inspirations: ["https://"],
      },
    },
    response: {
      data: { createRecipe: null },
      errors: [
        {
          message: "Forbidden",
          extensions: {
            code: "forbidden",
            status: 403,
            recipeId: "created-denied",
            completedSteps: ["recipe-created"],
            outcome: "partial",
          },
        },
      ],
    },
  },
  {
    operationName: "UpdateRecipe",
    variables: {
      id: "created-1",
      input: {
        name: "New soup",
        method: null,
        ingredients: [],
        inspirations: ["https://example.com"],
      },
    },
    response: {
      data: {
        updateRecipe: {
          id: "created-1",
          name: "New soup",
          method: null,
          ingredients: [],
          inspirations: [{ url: "https://example.com" }],
        },
      },
    },
  },
  {
    operationName: "UpdateRecipe",
    variables: {
      id: "created-1",
      input: {
        name: "New soup revised",
        method: null,
        ingredients: [],
        inspirations: ["https://example.net"],
      },
    },
    response: {
      data: {
        updateRecipe: {
          id: "created-1",
          name: "New soup revised",
          method: null,
          ingredients: null,
          inspirations: [{ url: "https://example.net" }],
        },
      },
      errors: [
        {
          message: "Ingredients could not be loaded",
          path: ["updateRecipe", "ingredients"],
        },
      ],
    },
  },
  {
    operationName: "UpdateRecipe",
    variables: {
      id: "created-1",
      input: {
        name: "",
        method: null,
        ingredients: [{ name: "Draft ingredient", optional: false }],
        inspirations: ["https://example.net"],
      },
    },
    response: {
      data: { updateRecipe: null },
      errors: [
        {
          message: "Recipe validation failed.",
          extensions: {
            code: "schema-validation-failed",
            errors: [{ pointer: "/name", detail: "Name required." }],
          },
        },
      ],
    },
  },
  ...[
    ["Auth retry", "authentication-required", 401],
    ["Forbidden retry", "forbidden", 403],
    ["Maintenance retry", "maintenance-mode", 503],
  ].map(([name, code, status]) => ({
    operationName: "UpdateRecipe",
    variables: {
      id: "created-1",
      input: {
        name,
        method: null,
        ingredients: [{ name: "Draft ingredient", optional: false }],
        inspirations: ["https://example.net"],
      },
    },
    response: {
      data: { updateRecipe: null },
      errors: [{ message: "Denied", extensions: { code, status } }],
    },
  })),
  {
    operationName: "UpdateRecipe",
    variables: {
      id: "created-padded",
      input: {
        name: "  Padded soup  ",
        method: null,
        ingredients: [{ name: "", amount: "2", unit: "g", optional: false }],
        inspirations: ["https://example.com"],
      },
    },
    response: {
      data: { updateRecipe: null },
      errors: [
        {
          message: "Invalid recipe",
          extensions: {
            code: "schema-validation-failed",
            status: 422,
            recipeId: "created-padded",
            completedSteps: ["inspirations-updated"],
            outcome: "partial",
            errors: [
              { pointer: "/ingredients/0/name", detail: "Must not be empty." },
            ],
          },
        },
      ],
    },
  },
  {
    operationName: "UpdateRecipe",
    variables: {
      id: "created-padded",
      input: {
        name: "  Padded soup  ",
        method: null,
        ingredients: [
          { name: " Pepper ", amount: "2", unit: "g", optional: false },
        ],
        inspirations: ["https://example.com"],
      },
    },
    response: {
      data: {
        updateRecipe: {
          id: "created-padded",
          name: "Padded soup",
          method: null,
          ingredients: [
            { name: "Pepper", amount: "2", unit: "g", optional: false },
          ],
          inspirations: [{ url: "https://example.com" }],
        },
      },
    },
  },
  {
    operationName: "UpdateRecipe",
    variables: {
      id: "created-1",
      input: {
        name: "New soup",
        method: null,
        ingredients: [],
        inspirations: ["https://example.org"],
      },
    },
    response: {
      data: {
        updateRecipe: {
          id: "created-1",
          name: "New soup",
          method: null,
          ingredients: [],
          inspirations: null,
        },
      },
      errors: [
        {
          message: "Inspirations unavailable",
          path: ["updateRecipe", "inspirations"],
          extensions: { code: "service-unavailable", status: 503 },
        },
      ],
    },
  },
  {
    operationName: "UpdateRecipe",
    variables: {
      id: "recipe-1",
      input: {
        name: "Stew",
        method: "Changed method",
        ingredients: [{ name: "", amount: "2", unit: "g", optional: false }],
        inspirations: ["https://example.com"],
      },
    },
    response: {
      data: { updateRecipe: null },
      errors: [
        {
          message: "Invalid recipe",
          extensions: {
            code: "schema-validation-failed",
            status: 422,
            recipeId: "recipe-1",
            completedSteps: ["inspirations-updated"],
            outcome: "partial",
            errors: [
              { pointer: "/ingredients/0/name", detail: "Must not be empty." },
            ],
          },
        },
      ],
    },
  },
  {
    operationName: "UpdateRecipe",
    variables: {
      id: "recipe-1",
      input: {
        name: "Stew",
        method: "Changed method",
        ingredients: [
          { name: " Pepper ", amount: "2", unit: "g", optional: false },
        ],
        inspirations: ["https://example.com"],
      },
    },
    response: {
      data: {
        updateRecipe: {
          id: "recipe-1",
          name: "Stew",
          method: "Changed method",
          ingredients: [
            { name: "Pepper", amount: "2", unit: "g", optional: false },
          ],
          inspirations: [{ url: "https://example.com" }],
        },
      },
    },
  },
  {
    operationName: "UpdateRecipe",
    variables: {
      id: "recipe-1",
      input: {
        name: "",
        method: "Changed method",
        ingredients: [{ name: "", amount: "2", unit: "g", optional: false }],
        inspirations: ["https://example.com"],
      },
    },
    response: {
      data: { updateRecipe: null },
      errors: [
        {
          message: "Invalid recipe",
          extensions: {
            code: "schema-validation-failed",
            status: 422,
            recipeId: "recipe-1",
            completedSteps: ["inspirations-updated"],
            outcome: "partial",
            errors: [
              { pointer: "/name", detail: "Name required." },
              { pointer: "/ingredients/0/name", detail: "Must not be empty." },
            ],
          },
        },
      ],
    },
  },
];
