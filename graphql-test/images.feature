Feature: images

  Background:
    * def graphqlApi = java.lang.System.getenv('GRAPHQL_API')
    * def webApi = java.lang.System.getenv('WEB_API') || graphqlApi
    * call read('graphql/reset-testing-data.feature')
    * url graphqlApi
    * configure headers = { Authorization: '#(ownerAuthorization)' }

  Scenario: recipe should have no image before one is uploaded
    * request { query: '#(read("graphql/create-recipe.graphql"))', variables: { value: { name: 'test' } } }
    * method post
    * status 200
    * def recipeId = response.data.createRecipe.id
    * match recipeId == '#present'

    * request { query: '#(read("graphql/recipe-image-by-id.graphql"))', variables: { id: '#(recipeId)' } }
    * method post
    * status 200
    * match response.data == { recipe: { image: null } }

  Scenario: should be able to upload an image for a recipe
    * request { query: '#(read("graphql/create-recipe.graphql"))', variables: { value: { name: 'test' } } }
    * method post
    * status 200
    * def recipeId = response.data.createRecipe.id
    * match recipeId == '#present'

    # the GraphQL multipart request spec requires a `null` placeholder for every Upload variable
    # the "map" part then overwrites - see graphql/src/images.rs for the server-side counterpart
    * def operations =
      """
      {
        "query": "mutation($id: ID!, $file: Upload!) { addImage(recipeId: $id, file: $file) { id url thumbUrl width height size } }",
        "variables": { "id": "#(recipeId)", "file": null }
      }
      """
    * multipart field operations = operations
    * multipart field map = '{"0":["variables.file"]}'
    * multipart file 0 = { read: 'fixtures/test.jpg', filename: 'test.jpg', contentType: 'image/jpeg' }
    * method post
    * status 200
    * match response.errors == '#notpresent'
    * def uploaded = response.data.addImage
    * match uploaded == { id: '#regex [0-9a-f]{64}', url: '#string', thumbUrl: '#string', width: '#number', height: '#number', size: '#number' }
    * match uploaded.width == 648
    * match uploaded.height == 486
    * match uploaded.size == '#? _ > 0'
    * match uploaded.url == '#regex /public/.+-[0-9a-f]{64}[.]png'
    * match uploaded.thumbUrl == '#regex /public/.+-[0-9a-f]{64}-thumb[.]png'

    * request { query: '#(read("graphql/recipe-image-by-id.graphql"))', variables: { id: '#(recipeId)' } }
    * method post
    * status 200
    * match response.data.recipe.image == uploaded

    * configure headers = {}
    * url java.net.URI.create(webApi).resolve(uploaded.url).toString()
    * method get
    * status 200
    * match header Content-Type contains 'image/png'
    * assert responseBytes.length == uploaded.size

    * url java.net.URI.create(webApi).resolve(uploaded.thumbUrl).toString()
    * method get
    * status 200
    * match header Content-Type contains 'image/png'
    * assert responseBytes.length > 0

  Scenario: crop validation errors preserve backend extensions
    * request { query: '#(read("graphql/create-recipe.graphql"))', variables: { value: { name: 'invalid crop' } } }
    * method post
    * status 200
    * def recipeId = response.data.createRecipe.id
    * def operations =
      """
      {
        "query": "mutation($id: ID!, $file: Upload!, $crop: ImageCropInput) { addImage(recipeId: $id, file: $file, crop: $crop) { url } }",
        "variables": { "id": "#(recipeId)", "file": null, "crop": { "x": -1, "y": 0, "width": 400, "height": 300 } }
      }
      """
    * multipart field operations = operations
    * multipart field map = '{"0":["variables.file"]}'
    * multipart file 0 = { read: 'fixtures/test.jpg', filename: 'test.jpg', contentType: 'image/jpeg' }
    * method post
    * status 200
    * match response.data == null
    * match response.errors == '#[1]'
    * match response.errors[0].message == '#string'
    * match response.errors[0].extensions contains { code: 'invalid-crop', status: 400 }
    * match response.errors[0].extensions.field == '#notpresent'
    * match response.errors[0].extensions.errors == [{ argumentName: 'crop', pointer: '/x', detail: '#string' }]

  Scenario: reorder and delete images through the real provider
    * request { query: '#(read("graphql/create-recipe.graphql"))', variables: { value: { name: 'image collection' } } }
    * method post
    * status 200
    * def recipeId = response.data.createRecipe.id
    * def operations =
      """
      {
        "query": "mutation($id: ID!, $file: Upload!, $crop: ImageCropInput) { addImage(recipeId: $id, file: $file, crop: $crop) { id url } }",
        "variables": { "id": "#(recipeId)", "file": null, "crop": { "x": 0, "y": 0, "width": 400, "height": 300 } }
      }
      """
    * multipart field operations = operations
    * multipart field map = '{"0":["variables.file"]}'
    * multipart file 0 = { read: 'fixtures/test.jpg', filename: 'test.jpg', contentType: 'image/jpeg' }
    * method post
    * status 200
    * match response.errors == '#notpresent'
    * def first = response.data.addImage
    * set operations.variables.crop.x = 400
    * multipart field operations = operations
    * multipart field map = '{"0":["variables.file"]}'
    * multipart file 0 = { read: 'fixtures/test.jpg', filename: 'test.jpg', contentType: 'image/jpeg' }
    * method post
    * status 200
    * match response.errors == '#notpresent'
    * def second = response.data.addImage
    * match second.id != first.id

    * def readImages = 'query($id: ID!) { recipe(id: $id) { image { id url } images { id url } } }'
    * request { query: '#(readImages)', variables: { id: '#(recipeId)' } }
    * method post
    * status 200
    * match response.data.recipe == { image: '#(second)', images: ['#(second)', '#(first)'] }

    * request { query: 'mutation($id: ID!, $images: [ID!]!) { reorderImages(recipeId: $id, imageIds: $images) { id url } }', variables: { id: '#(recipeId)', images: ['#(first.id)', '#(second.id)'] } }
    * method post
    * status 200
    * match response.errors == '#notpresent'
    * match response.data.reorderImages == ['#(first)', '#(second)']
    * request { query: '#(readImages)', variables: { id: '#(recipeId)' } }
    * method post
    * status 200
    * match response.data.recipe == { image: '#(first)', images: ['#(first)', '#(second)'] }

    * request { query: 'mutation($id: ID!, $image: ID!) { deleteImage(recipeId: $id, imageId: $image) }', variables: { id: '#(recipeId)', image: '#(first.id)' } }
    * method post
    * status 200
    * match response.errors == '#notpresent'
    * match response.data.deleteImage == true
    * request { query: '#(readImages)', variables: { id: '#(recipeId)' } }
    * method post
    * status 200
    * match response.data.recipe == { image: '#(second)', images: ['#(second)'] }

  Scenario: explicit crops change the saved composition and failed crops preserve metadata
    * request { query: '#(read("graphql/create-recipe.graphql"))', variables: { value: { name: 'crop test' } } }
    * method post
    * status 200
    * def recipeId = response.data.createRecipe.id
    * def operations =
      """
      {
        "query": "mutation($id: ID!, $file: Upload!, $crop: ImageCropInput) { addImage(recipeId: $id, file: $file, crop: $crop) { id url thumbUrl width height size } }",
        "variables": { "id": "#(recipeId)", "file": null, "crop": { "x": 0, "y": 0, "width": 400, "height": 300 } }
      }
      """
    * multipart field operations = operations
    * multipart field map = '{"0":["variables.file"]}'
    * multipart file 0 = { read: 'fixtures/test.jpg', filename: 'test.jpg', contentType: 'image/jpeg' }
    * method post
    * status 200
    * match response.errors == '#notpresent'
    * def first = response.data.addImage
    * match first.width == 648
    * match first.height == 486

    * set operations.variables.crop.x = 400
    * multipart field operations = operations
    * multipart field map = '{"0":["variables.file"]}'
    * multipart file 0 = { read: 'fixtures/test.jpg', filename: 'test.jpg', contentType: 'image/jpeg' }
    * method post
    * status 200
    * match response.errors == '#notpresent'
    * def uploaded = response.data.addImage
    * match uploaded.width == 648
    * match uploaded.height == 486
    * match uploaded.url != first.url
    * match uploaded.thumbUrl != first.thumbUrl

    * set operations.variables.crop.width = 404
    * multipart field operations = operations
    * multipart field map = '{"0":["variables.file"]}'
    * multipart file 0 = { read: 'fixtures/test.jpg', filename: 'test.jpg', contentType: 'image/jpeg' }
    * method post
    * status 200
    * match response.data == null
    * match response.errors == '#[1]'
    * match response.errors[0].message == '#string'
    * match response.errors[0].extensions == { code: 'crop-out-of-bounds', status: 400 }

    * request { query: '#(read("graphql/recipe-image-by-id.graphql"))', variables: { id: '#(recipeId)' } }
    * method post
    * status 200
    * match response.data.recipe.image == uploaded
