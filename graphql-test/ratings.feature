Feature: ratings

  Background:
    * def graphqlApi = java.lang.System.getenv('GRAPHQL_API')
    * call read('graphql/reset-testing-data.feature')
    * url graphqlApi
    * configure headers = { Authorization: '#(ownerAuthorization)' }

  Scenario: should have no rating
    * request { query: '#(read("graphql/rating-by-id.graphql"))', variables: { id: '1' } }
    * method post
    * status 200
    * match response.data == { rating: { recipeId: '1', average: 0, count: 0 } }

  Scenario: should execute rate
    * configure headers = { Authorization: '#(memberOneAuthorization)' }
    * request { query: '#(read("graphql/rate.graphql"))', variables: { id: '1', rating: 2 } }
    * method post
    * status 200
    * match response.data == { rate: { average: 2, count: 1 } }

  Scenario: invalid rating forwards allowed values
    * configure headers = { Authorization: '#(memberOneAuthorization)' }
    * request { query: '#(read("graphql/rate.graphql"))', variables: { id: '1', rating: 6 } }
    * method post
    * status 200
    * match response.errors[0].message contains 'Rating must be one of 1, 2, 3, 4, or 5'
    * match response.errors[0].extensions contains { code: 'invalid-field', status: 400 }
    * match response.errors[0].extensions.field == '#notpresent'
    * match response.errors[0].extensions.errors == [{ argumentName: 'rating', detail: '#string' }]

  Scenario: denied own-vote fields preserve public GraphQL data and aliased error paths
    * request { query: '#(read("graphql/create-recipe.graphql"))', variables: { value: { name: 'Access partial GraphQL' } } }
    * method post
    * status 200
    * match response.errors == '#notpresent'
    * def recipe = response.data.createRecipe
    * configure headers = {}
    * request { query: 'query($id: ID!) { publicRecipe: recipe(id: $id) { name aggregate: rating { average count own: myRating } } }', variables: { id: '#(recipe.id)' } }
    * method post
    * status 200
    * match response.data == { publicRecipe: { name: '#(recipe.name)', aggregate: { average: 0, count: 0, own: null } } }
    * match response.errors == '#[1]'
    * match response.errors[0].path == ['publicRecipe', 'aggregate', 'own']
    * match response.errors[0].extensions contains { code: 'authentication-required', status: 401 }

    * configure headers = { Authorization: '#(memberOneAuthorization)' }
    * request { query: 'query($id: ID!) { rating(id: $id) { average count myRating } }', variables: { id: '#(recipe.id)' } }
    * method post
    * status 200
    * match response.errors == '#notpresent'
    * match response.data == { rating: { average: 0, count: 0, myRating: null } }

  Scenario: ratings are associated with the authenticated member
    * def ownRatingQuery = 'query($id: ID!) { rating(id: $id) { average count myRating } }'
    * def rateQuery = 'mutation($id: ID!, $rating: Int!) { rate(id: $id, rating: $rating) { myRating } }'
    * configure headers = { Authorization: '#(memberOneAuthorization)' }
    * request { query: '#(rateQuery)', variables: { id: '1', rating: 5 } }
    * method post
    * status 200
    * match response.data == { rate: { myRating: 5 } }

    * configure headers = { Authorization: '#(memberTwoAuthorization)' }
    * request { query: '#(ownRatingQuery)', variables: { id: '1' } }
    * method post
    * status 200
    * match response.data == { rating: { average: 5, count: 1, myRating: null } }

    * request { query: '#(rateQuery)', variables: { id: '1', rating: 2 } }
    * method post
    * status 200
    * match response.data == { rate: { myRating: 2 } }

    * configure headers = { Authorization: '#(memberOneAuthorization)' }
    * request { query: '#(rateQuery)', variables: { id: '1', rating: 3 } }
    * method post
    * status 200
    * match response.data == { rate: { myRating: 3 } }

    * request { query: '#(ownRatingQuery)', variables: { id: '1' } }
    * method post
    * status 200
    * match response.data == { rating: { average: 2.5, count: 2, myRating: 3 } }

    * configure headers = { Authorization: '#(memberTwoAuthorization)' }
    * request { query: '#(ownRatingQuery)', variables: { id: '1' } }
    * method post
    * status 200
    * match response.data == { rating: { average: 2.5, count: 2, myRating: 2 } }

    * configure headers = { Authorization: '#(ownerAuthorization)' }
    * request { query: '#(rateQuery)', variables: { id: '1', rating: 4 } }
    * method post
    * status 200
    * match response.data == { rate: { myRating: 4 } }

    * request { query: '#(ownRatingQuery)', variables: { id: '1' } }
    * method post
    * status 200
    * match response.data == { rating: { average: 3, count: 3, myRating: 4 } }

  Scenario: deleting a vote removes only the authenticated member's rating
    * def ownRatingQuery = 'query($id: ID!) { rating(id: $id) { average count myRating } }'
    * def deleteOwnRating = 'mutation($id: ID!) { deleteMyRating(id: $id) { recipeId average count myRating } }'
    * configure headers = { Authorization: '#(memberOneAuthorization)' }
    * request { query: 'mutation($id: ID!) { rate(id: $id, rating: 5) { count } }', variables: { id: '1' } }
    * method post
    * status 200
    * match response.errors == '#notpresent'
    * configure headers = { Authorization: '#(memberTwoAuthorization)' }
    * request { query: 'mutation($id: ID!) { rate(id: $id, rating: 2) { count } }', variables: { id: '1' } }
    * method post
    * status 200
    * match response.errors == '#notpresent'

    * configure headers = { Authorization: '#(memberOneAuthorization)' }
    * request { query: '#(deleteOwnRating)', variables: { id: '1' } }
    * method post
    * status 200
    * match response.errors == '#notpresent'
    * match response.data.deleteMyRating == { recipeId: '1', average: 2, count: 1, myRating: null }

    * request { query: '#(deleteOwnRating)', variables: { id: '1' } }
    * method post
    * status 200
    * match response.errors == '#notpresent'
    * match response.data.deleteMyRating == { recipeId: '1', average: 2, count: 1, myRating: null }

    * configure headers = { Authorization: '#(memberTwoAuthorization)' }
    * request { query: '#(ownRatingQuery)', variables: { id: '1' } }
    * method post
    * status 200
    * match response.errors == '#notpresent'
    * match response.data.rating == { average: 2, count: 1, myRating: 2 }

    * configure headers = { Authorization: '#(memberTwoAuthorization)' }
    * request { query: '#(ownRatingQuery)', variables: { id: '1' } }
    * method post
    * status 200
    * match response.errors == '#notpresent'
    * match response.data.rating == { average: 2, count: 1, myRating: 2 }

  Scenario: concurrent member ratings retain separate identities and exact aggregates
    * request { query: '#(read("graphql/create-recipe.graphql"))', variables: { value: { name: 'Concurrent ratings' } } }
    * method post
    * status 200
    * def recipeId = response.data.createRecipe.id
    * match recipeId == '#present'

    * configure headers = { Authorization: '#(memberOneAuthorization)' }
    * request { query: '#(read("graphql/rate.graphql"))', variables: { id: '#(recipeId)', rating: 5 } }
    * method post
    * status 200
    * match response.data == { rate: { average: 5, count: 1 } }

    * def runConcurrent = read('graphql/rating-concurrency.js')
    * def results = runConcurrent(graphqlApi, memberOneAuthorization, memberTwoAuthorization, recipeId)
    * match results == '#[8]'
    * match each results == { status: 200, body: { data: { rate: { average: '#number', count: '#number', myRating: '#number' } } } }

    * def ownRatingQuery = 'query($id: ID!) { rating(id: $id) { average count myRating } }'
    * request { query: '#(ownRatingQuery)', variables: { id: '#(recipeId)' } }
    * method post
    * status 200
    * match response.data == { rating: { average: 3, count: 2, myRating: 2 } }

    * configure headers = { Authorization: '#(memberTwoAuthorization)' }
    * request { query: '#(ownRatingQuery)', variables: { id: '#(recipeId)' } }
    * method post
    * status 200
    * match response.data == { rating: { average: 3, count: 2, myRating: 4 } }

    * configure headers = {}
    * request { query: '#(read("graphql/rating-by-id.graphql"))', variables: { id: '#(recipeId)' } }
    * method post
    * status 200
    * match response.data == { rating: { recipeId: '#(recipeId)', average: 3, count: 2 } }
