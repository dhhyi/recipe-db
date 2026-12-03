Feature: Write authorization and browser-origin guards

  Background:
    * def graphqlApi = java.lang.System.getenv('GRAPHQL_API')
    * def apiUri = java.net.URI.create(graphqlApi)
    * def origin = apiUri.getScheme() + '://' + apiUri.getAuthority()
    * call read('graphql/reset-testing-data.feature')
    * url graphqlApi
    * configure headers = { Authorization: '#(ownerAuthorization)' }
    * request { query: '#(read("graphql/create-recipe.graphql"))', variables: { value: { name: 'Access write guards' } } }
    * method post
    * status 200
    * match response.errors == '#notpresent'
    * def recipeId = response.data.createRecipe.id
    * match recipeId == '#string'
    * def snapshotQuery = 'query($id: ID!) { recipes { id } recipe(id: $id) { name method ingredients { name } image { url } tags { id } rating { average count } } }'
    * configure headers = {}
    * request { query: '#(snapshotQuery)', variables: { id: '#(recipeId)' } }
    * method post
    * status 200
    * match response.errors == '#notpresent'
    * def before = response.data
    * def uploadOperations = { query: 'mutation($id: ID!, $file: Upload!) { addImage(recipeId: $id, file: $file) { url } }', variables: { id: '#(recipeId)', file: null } }

  Scenario Outline: <role> cannot <operation>, leaving stored recipe data unchanged
    * def authorization = <authorization>
    * configure headers = authorization ? { Authorization: authorization, Origin: origin } : { Origin: origin }
    * request { query: '<query>', variables: { id: '#(recipeId)' } }
    * method post
    * status 200
    * match response.errors == '#[1]'
    * match response.errors[0].extensions contains { code: '<code>', status: <status> }
    * configure headers = {}
    * request { query: '#(snapshotQuery)', variables: { id: '#(recipeId)' } }
    * method post
    * status 200
    * match response.errors == '#notpresent'
    * match response.data == before

    Examples:
      | role      | operation         | authorization          | query                                                                        | code                    | status |
      | anonymous | create            | null                   | mutation { createRecipe(value: {name: "Denied access recipe"}) { id } }      | authentication-required | 401    |
      | anonymous | update            | null                   | mutation($id: ID!) { updateRecipe(id: $id, value: {name: "Denied"}) { id } } | authentication-required | 401    |
      | anonymous | delete            | null                   | mutation($id: ID!) { deleteRecipe(id: $id) }                                 | authentication-required | 401    |
      | anonymous | rate              | null                   | mutation($id: ID!) { rate(id: $id, rating: 1) { count } }                    | authentication-required | 401    |
      | anonymous | delete own rating | null                   | mutation($id: ID!) { deleteMyRating(id: $id) { count } }                     | authentication-required | 401    |
      | member    | create            | memberOneAuthorization | mutation { createRecipe(value: {name: "Denied access recipe"}) { id } }      | forbidden               | 403    |
      | member    | update            | memberOneAuthorization | mutation($id: ID!) { updateRecipe(id: $id, value: {name: "Denied"}) { id } } | forbidden               | 403    |
      | member    | delete            | memberOneAuthorization | mutation($id: ID!) { deleteRecipe(id: $id) }                                 | forbidden               | 403    |

  Scenario Outline: <role> multipart upload denial leaves stored recipe data unchanged
    * def authorization = <authorization>
    * def requestOrigin = <requestOrigin>
    * configure headers = authorization ? { Authorization: authorization, Origin: requestOrigin } : { Origin: requestOrigin }
    * multipart field operations = uploadOperations
    * multipart field map = '{"0":["variables.file"]}'
    * multipart file 0 = { read: 'fixtures/test.jpg', filename: 'test.jpg', contentType: 'image/jpeg' }
    * method post
    * status 200
    * match response.errors == '#[1]'
    * match response.errors[0].extensions contains { code: '<code>', status: <status> }
    * configure headers = {}
    * request { query: '#(snapshotQuery)', variables: { id: '#(recipeId)' } }
    * method post
    * status 200
    * match response.errors == '#notpresent'
    * match response.data == before

    Examples:
      | role      | authorization          | requestOrigin           | code                    | status |
      | anonymous | null                   | origin                  | authentication-required | 401    |
      | member    | memberOneAuthorization | origin                  | forbidden               | 403    |
      | owner     | ownerAuthorization     | 'https://attacker.test' | csrf-forbidden          | 403    |

  Scenario Outline: owner JSON writes reject <requestOrigin> without changing stored data
    * configure headers = { Authorization: '#(ownerAuthorization)', Origin: '<requestOrigin>' }
    * request { query: 'mutation($id: ID!) { updateRecipe(id: $id, value: {name: "Cross-origin"}) { id } }', variables: { id: '#(recipeId)' } }
    * method post
    * status 200
    * match response.errors == '#[1]'
    * match response.errors[0].extensions contains { code: 'csrf-forbidden', status: 403 }
    * configure headers = {}
    * request { query: '#(snapshotQuery)', variables: { id: '#(recipeId)' } }
    * method post
    * status 200
    * match response.errors == '#notpresent'
    * match response.data == before

    Examples:
      | requestOrigin         |
      | https://attacker.test |
      | null                  |

  Scenario Outline: owner updates persist <originMode>
    * def writeHeaders = (<writeHeaders>)
    * configure headers = writeHeaders
    * request { query: 'mutation($id: ID!) { updateRecipe(id: $id, value: {method: "Allowed"}) { id } }', variables: { id: '#(recipeId)' } }
    * method post
    * status 200
    * match response.errors == '#notpresent'
    * configure headers = {}
    * request { query: '#(snapshotQuery)', variables: { id: '#(recipeId)' } }
    * method post
    * status 200
    * match response.errors == '#notpresent'
    * match response.data.recipe.method == 'Allowed'

    Examples:
      | originMode        | writeHeaders                                          |
      | without an Origin | { Authorization: ownerAuthorization }                 |
      | with same Origin  | { Authorization: ownerAuthorization, Origin: origin } |

  Scenario: same-origin owner upload persists an image
    * configure headers = { Authorization: '#(ownerAuthorization)', Origin: '#(origin)' }
    * multipart field operations = uploadOperations
    * multipart field map = '{"0":["variables.file"]}'
    * multipart file 0 = { read: 'fixtures/test.jpg', filename: 'test.jpg', contentType: 'image/jpeg' }
    * method post
    * status 200
    * match response.errors == '#notpresent'
    * def imageUrl = response.data.addImage.url
    * match imageUrl == '#regex /public/.+'
    * configure headers = {}
    * request { query: '#(snapshotQuery)', variables: { id: '#(recipeId)' } }
    * method post
    * status 200
    * match response.errors == '#notpresent'
    * match response.data.recipe.image.url == imageUrl

  Scenario: same-origin member vote persists
    * configure headers = { Authorization: '#(memberOneAuthorization)', Origin: '#(origin)' }
    * request { query: 'mutation($id: ID!) { rate(id: $id, rating: 5) { average count myRating } }', variables: { id: '#(recipeId)' } }
    * method post
    * status 200
    * match response.errors == '#notpresent'
    * match response.data == { rate: { average: 5, count: 1, myRating: 5 } }
    * request { query: 'query($id: ID!) { rating(id: $id) { average count myRating } }', variables: { id: '#(recipeId)' } }
    * method post
    * status 200
    * match response.errors == '#notpresent'
    * match response.data == { rating: { average: 5, count: 1, myRating: 5 } }
