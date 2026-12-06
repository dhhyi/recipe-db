Feature: inspirations

  Background:
    * def graphqlApi = java.lang.System.getenv('GRAPHQL_API')
    * call read('graphql/reset-testing-data.feature')
    * url graphqlApi
    * configure headers = { Authorization: '#(ownerAuthorization)' }

  Scenario: should have no recipe
    * request { query: '#(read("graphql/all-recipes.graphql"))' }
    * method post
    * status 200
    * match response.data == { recipes: [] }

  Scenario: should have a recipe with extracted inspirations after adding one
    * def fixtureApi = java.lang.System.getenv('FIXTURE_API')
    * def pageUrl = fixtureApi + '/'
    * def canonicalUrl = fixtureApi + '/canonical'
    * def faviconUrl = fixtureApi + '/favicon.ico'
    * configure retry = { count: 30, interval: 1000 }
    * configure headers = {}
    * url pageUrl
    * retry until responseStatus == 200
    * method get
    * status 200
    * url graphqlApi
    * configure headers = { Authorization: '#(ownerAuthorization)' }
    * request { query: '#(read("graphql/create-recipe.graphql"))', variables: { value: { name: 'test', inspirations: ['#(pageUrl)'] } } }
    * method post
    * status 200
    * match response.data.createRecipe == { id: '#string', name: 'test', createdAt: '#string', updatedAt: '#string' }
    * def recipeId = response.data.createRecipe.id

    * request { query: '#(read("graphql/recipe-by-id-with-inspirations.graphql"))', variables: { id: '#(recipeId)' } }
    * method post
    * status 200
    * match response.data ==
      """
      {
        recipe: {
          name: 'test',
          inspirations: [
            {
              url: '#(pageUrl)',
              extracted: {
                canonical: '#(canonicalUrl)',
                description: 'Fixture page for GraphQL inspiration extraction',
                favicon: '#(faviconUrl)',
                inlinedFavicon: 'data:image/x-icon;base64,aWNvbg==',
                title: 'GraphQL Inspiration Fixture'
              }
            }
          ]
        }
      }
      """

  Scenario: invalid inspiration URLs are forwarded without changing stored inspirations
    * request { query: '#(read("graphql/create-recipe.graphql"))', variables: { value: { name: 'test', inspirations: ['https://original.example.com'] } } }
    * method post
    * status 200
    * def recipeId = response.data.createRecipe.id
    * request { query: '#(read("graphql/update-recipe.graphql"))', variables: { id: '#(recipeId)', value: { inspirations: ['https://example.com:65536', 'https://例え.テスト/食べ物', 'http://example.com/%xz'] } } }
    * method post
    * status 200
    * match response.errors[0].extensions contains { code: 'invalid-url', status: 422 }
    * match response.errors[0].extensions.errors[*].pointer == ['/inspirations/0', '/inspirations/2']
    * match response.errors[0].extensions.errors[*].argumentName == ['value', 'value']
    * match response.errors[0].extensions.errors[*].detail == ['Enter a port number between 0 and 65535.', 'Percent escapes must contain two hexadecimal digits.']
    * request { query: '#(read("graphql/recipe-inspirations-by-id.graphql"))', variables: { id: '#(recipeId)' } }
    * method post
    * status 200
    * match response.data.recipe.inspirations == [{ url: 'https://original.example.com' }]

  Scenario: replacing inspirations and updating another field preserve the intended URLs
    * request { query: '#(read("graphql/create-recipe.graphql"))', variables: { value: { name: 'test', inspirations: ['https://original.example.com'] } } }
    * method post
    * status 200
    * def recipeId = response.data.createRecipe.id
    * match recipeId == '#string'

    * request { query: '#(read("graphql/update-recipe.graphql"))', variables: { id: '#(recipeId)', value: { inspirations: ['https://replacement.example.com', 'https://second.example.com'] } } }
    * method post
    * status 200
    * match response.data.updateRecipe.id == recipeId
    * request { query: '#(read("graphql/recipe-inspirations-by-id.graphql"))', variables: { id: '#(recipeId)' } }
    * method post
    * status 200
    * match response.data.recipe.inspirations == [{ url: 'https://replacement.example.com' }, { url: 'https://second.example.com' }]

    * request { query: '#(read("graphql/update-recipe.graphql"))', variables: { id: '#(recipeId)', value: { name: 'renamed' } } }
    * method post
    * status 200
    * match response.data.updateRecipe.name == 'renamed'
    * request { query: '#(read("graphql/recipe-inspirations-by-id.graphql"))', variables: { id: '#(recipeId)' } }
    * method post
    * status 200
    * match response.data.recipe.inspirations == [{ url: 'https://replacement.example.com' }, { url: 'https://second.example.com' }]

  Scenario Outline: should be able to remove inspirations from recipe by sending <value>
    * request { query: '#(read("graphql/create-recipe.graphql"))', variables: { value: { name: 'test', inspirations: ['https://example.com'] } } }
    * method post
    * status 200
    * def recipeId = response.data.createRecipe.id
    * match recipeId == '#present'

    * request { query: '#(read("graphql/recipe-inspirations-by-id.graphql"))', variables: { id: '#(recipeId)' } }
    * method post
    * status 200
    * match response.data.recipe.inspirations == '#[1]'

    * request { query: '#(read("graphql/update-recipe.graphql"))', variables: { id: '#(recipeId)', value: { inspirations: <value> } } }
    * method post
    * status 200
    * match response.data.updateRecipe.id == '#present'

    * request { query: '#(read("graphql/recipe-inspirations-by-id.graphql"))', variables: { id: '#(recipeId)' } }
    * method post
    * status 200
    * match response.data.recipe.inspirations == '#[0]'

    Examples:
      | value |
      | null  |
      | []    |
