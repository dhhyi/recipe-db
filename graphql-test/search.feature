@parallel=false
Feature: search recipes

  Background:
    * def graphqlApi = java.lang.System.getenv('GRAPHQL_API')
    * call read('graphql/reset-testing-data.feature')
    * url graphqlApi
    * def searchToken = java.util.UUID.randomUUID().toString().replace("-", "")
    * configure headers = { Authorization: '#(ownerAuthorization)' }
    * configure retry = { count: 30, interval: 1000 }

    * request { query: '#(read("graphql/create-recipe.graphql"))', variables: { value: { name: '#(searchToken + " Kartoffelsuppe")', method: 'Kartoffeln mit Zwiebeln kochen.', ingredients: [{ name: 'Kartoffeln', amount: '500', unit: 'g' }] } } }
    * method post
    * status 200
    * def soupId = response.data.createRecipe.id
    * request { query: '#(read("graphql/rate.graphql"))', variables: { id: '#(soupId)', rating: 5 } }
    * method post
    * status 200
    * match response.data.rate.average == 5

    * request { query: '#(read("graphql/create-recipe.graphql"))', variables: { value: { name: '#(searchToken + " Kartoffelsalat")', ingredients: [{ name: 'Kartoffeln' }] } } }
    * method post
    * status 200
    * def saladId = response.data.createRecipe.id
    * request { query: '#(read("graphql/rate.graphql"))', variables: { id: '#(saladId)', rating: 3 } }
    * method post
    * status 200
    * match response.data.rate.average == 3

    * request { query: '#(read("graphql/create-recipe.graphql"))', variables: { value: { name: '#(searchToken + " Apfelkuchen")', ingredients: [{ name: 'Apfel' }] } } }
    * method post
    * status 200
    * def cakeId = response.data.createRecipe.id
    * request { query: '#(read("graphql/rate.graphql"))', variables: { id: '#(cakeId)', rating: 4 } }
    * method post
    * status 200
    * match response.data.rate.average == 4

    * call read('graphql/rebuild-search-index.feature')
    * url graphqlApi

  Scenario: search schema exposes live collection metadata without credentials
    * request { query: '{ searchSchema }' }
    * method post
    * status 200
    * match response.errors == '#notpresent'
    * def schema = response.data.searchSchema
    * match schema.name == 'recipes'
    * assert schema.num_documents >= 3
    * match schema.fields == '#array'
    * def fieldsNamed = function(name){ return karate.filter(schema.fields, function(field){ return field.name == name }) }
    * match fieldsNamed('name')[0] contains { type: 'string' }
    * match fieldsNamed('tag_ids')[0] contains { type: 'string[]', facet: true }
    * match fieldsNamed('rating_average')[0] contains { type: 'float', facet: true }
    * def hasSensitiveKey = function(value){ if (value == null || typeof value != 'object') return false; return Object.keys(value).some(function(key){ return /api.?key|secret|password|credential|token/i.test(key) || hasSensitiveKey(value[key]) }) }
    * assert !hasSensitiveKey(schema)

  Scenario: German search returns ordered recipes with full GraphQL fields
    * request { query: '#(read("graphql/search-recipes.graphql"))', variables: { options: { q: '#(searchToken + " Kartoffel")', query_by: 'name', sort_by: '_text_match:desc,rating_average:desc' } } }
    * retry until response.data != null && response.data.searchRecipes.found == 2 && response.data.searchRecipes.recipes.length == 2 && response.data.searchRecipes.recipes[0].id == soupId && response.data.searchRecipes.recipes[1].id == saladId
    * method post
    * status 200
    * match response.errors == '#notpresent'
    * match response.data.searchRecipes.recipes[0] ==
      """
      {
        id: '#(soupId)',
        name: '#(searchToken + " Kartoffelsuppe")',
        method: 'Kartoffeln mit Zwiebeln kochen.',
        ingredients: [{ name: 'Kartoffeln', amount: '500', unit: 'g', optional: null }],
        rating: { average: 5, count: 1 },
        image: null,
        inspirations: []
      }
      """
    * match response.data.searchRecipes.recipes[1].name == '#(searchToken + " Kartoffelsalat")'

  Scenario: Indexed hits expose ordered card data and enriched tags
    * def tagName = searchToken + ' tag'
    * request { query: 'mutation($category: ID!, $name: String!) { createTag(category: $category, name: $name) { id name category { id } } }', variables: { category: 'other', name: '#(tagName)' } }
    * method post
    * status 200
    * match response.errors == '#notpresent'
    * def tag = response.data.createTag
    * request { query: 'mutation($recipe: ID!, $tag: ID!) { addRecipeTag(recipeId: $recipe, tagId: $tag) }', variables: { recipe: '#(soupId)', tag: '#(tag.id)' } }
    * method post
    * status 200
    * match response.data.addRecipeTag == true
    * def operations = { query: 'mutation($id: ID!, $file: Upload!) { addImage(recipeId: $id, file: $file) { thumbUrl } }', variables: { id: '#(soupId)', file: null } }
    * multipart field operations = operations
    * multipart field map = '{"0":["variables.file"]}'
    * multipart file 0 = { read: 'fixtures/test.jpg', filename: 'test.jpg', contentType: 'image/jpeg' }
    * method post
    * status 200
    * match response.errors == '#notpresent'
    * def thumbnail = response.data.addImage.thumbUrl
    * def hitQuery = 'query($options: JSON!) { searchRecipes(options: $options) { found hits { id name rating { ...RatingFields } thumbnailUrl tags { id name category { id } } } } } fragment RatingFields on Rating { recipeId average count }'
    * request { query: '#(hitQuery)', variables: { options: { q: '#(searchToken + " Kartoffel")', query_by: 'name', sort_by: 'rating_average:desc' } } }
    * retry until response.data != null && response.data.searchRecipes != null && response.data.searchRecipes.hits.length == 2 && response.data.searchRecipes.hits[0].thumbnailUrl == thumbnail && response.data.searchRecipes.hits[0].tags != null && response.data.searchRecipes.hits[0].tags.length == 1
    * method post
    * status 200
    * match response.errors == '#notpresent'
    * match response.data.searchRecipes ==
      """
      { found: 2, hits: [
        { id: '#(soupId)', name: '#(searchToken + " Kartoffelsuppe")', rating: { recipeId: '#(soupId)', average: 5, count: 1 }, thumbnailUrl: '#(thumbnail)', tags: ['#(tag)'] },
        { id: '#(saladId)', name: '#(searchToken + " Kartoffelsalat")', rating: { recipeId: '#(saladId)', average: 3, count: 1 }, thumbnailUrl: null, tags: [] }
      ] }
      """
    * request { query: 'mutation($recipe: ID!, $tag: ID!) { addRecipeTag(recipeId: $recipe, tagId: $tag) }', variables: { recipe: '#(saladId)', tag: '#(tag.id)' } }
    * method post
    * status 200
    * match response.data.addRecipeTag == true
    * call read('graphql/rebuild-search-index.feature')
    * url graphqlApi
    * def advancedQuery = 'query($options: JSON!) { searchRecipes(options: $options) { found page perPage facets hits { id name rating { average count } tags { id name category { id } } } } }'
    * def filter = 'tag_ids:=[`' + tag.id + '`] && rating_average:>=3'
    * request { query: '#(advancedQuery)', variables: { options: { q: '#(searchToken + " Kartoffel")', query_by: 'name', filter_by: '#(filter)', sort_by: 'rating_average:desc', facet_by: 'ingredients', page: 2, per_page: 1 } } }
    * retry until response.data != null && response.data.searchRecipes != null && response.data.searchRecipes.found == 2 && response.data.searchRecipes.hits.length == 1 && response.data.searchRecipes.hits[0].id == saladId
    * method post
    * status 200
    * match response.errors == '#notpresent'
    * match response.data.searchRecipes contains { found: 2, page: 2, perPage: 1 }
    * match response.data.searchRecipes.hits == [{ id: '#(saladId)', name: '#(searchToken + " Kartoffelsalat")', rating: { average: 3, count: 1 }, tags: ['#(tag)'] }]
    * match response.data.searchRecipes.facets[0] contains { field_name: 'ingredients' }
    * match response.data.searchRecipes.facets[0].counts contains { value: 'Kartoffeln', count: 2, highlighted: 'Kartoffeln' }
    * def excludedFilter = 'tag_ids:!=`' + tag.id + '`'
    * request { query: '#(advancedQuery)', variables: { options: { q: '#(searchToken + " Kartoffel")', query_by: 'name', filter_by: '#(excludedFilter)' } } }
    * method post
    * status 200
    * match response.errors == '#notpresent'
    * match response.data.searchRecipes.found == 0
    * match response.data.searchRecipes.hits == []

  Scenario: pagination and facets preserve search metadata
    * request { query: '#(read("graphql/search-recipes-with-facets.graphql"))', variables: { options: { q: '#(searchToken)', query_by: 'name', sort_by: 'name_sort:asc,recipe_id_sort:asc', page: 2, per_page: 1, facet_by: 'ingredients' } } }
    * retry until response.data != null && response.data.searchRecipes.found == 3 && response.data.searchRecipes.recipes.length == 1 && response.data.searchRecipes.recipes[0].id == saladId
    * method post
    * status 200
    * match response.errors == '#notpresent'
    * match response.data.searchRecipes contains { found: 3, page: 2, perPage: 1, recipes: [{ id: '#(saladId)', name: '#(searchToken + " Kartoffelsalat")' }] }
    * match response.data.searchRecipes.facets == '#[1]'
    * match response.data.searchRecipes.facets[0] contains { field_name: 'ingredients', counts: '#array' }
    * match response.data.searchRecipes.facets[0].counts contains { value: 'Kartoffeln', count: 2, highlighted: 'Kartoffeln' }
    * match response.data.searchRecipes.facets[0].counts contains { value: 'Apfel', count: 1, highlighted: 'Apfel' }

  Scenario: discover the live search collection schema
    * request { query: '{ searchSchema }' }
    When method post
    Then status 200
    * match response.errors == '#notpresent'
    * match response.data.searchSchema contains { name: '#string', fields: '#[]' }
    * match each response.data.searchSchema.fields contains { name: '#string', type: '#string' }

  Scenario: a deleted recipe disappears from search
    * request { query: '#(read("graphql/search-recipes.graphql"))', variables: { options: { q: '#(searchToken + " Kartoffelsuppe")', drop_tokens_threshold: 0 } } }
    * retry until response.data != null && response.data.searchRecipes.found == 1 && response.data.searchRecipes.recipes.length == 1 && response.data.searchRecipes.recipes[0].id == soupId
    * method post
    * status 200

    * request { query: '#(read("graphql/delete-recipe.graphql"))', variables: { id: '#(soupId)' } }
    * method post
    * status 200
    * match response.data.deleteRecipe == true

    * call read('graphql/rebuild-search-index.feature')
    * url graphqlApi
    * request { query: '#(read("graphql/search-recipes.graphql"))', variables: { options: { q: '#(searchToken + " Kartoffelsuppe")', drop_tokens_threshold: 0 } } }
    * retry until response.data != null && response.data.searchRecipes.found == 0 && response.data.searchRecipes.recipes.length == 0
    * method post
    * status 200
    * match response.errors == '#notpresent'
    * match response.data.searchRecipes.recipes == []

  Scenario: invalid options forward the search Problem Details
    * request { query: '#(read("graphql/search-recipes.graphql"))', variables: { options: { q: ['x'] } } }
    * retry until response.errors != null && response.errors[0].extensions.code == 'invalid-search-options'
    * method post
    * status 200
    * match response.data.searchRecipes == null
    * match response.errors == '#[1]'
    * match response.errors[0].extensions contains { code: 'invalid-search-options', status: 400 }

  Scenario Outline: invalid indexed search fields return explicit errors
    * request { query: '#(read("graphql/search-recipes.graphql"))', variables: { options: <options> } }
    * method post
    * status 200
    * match response.data.searchRecipes == null
    * match response.errors == '#[1]'
    * match response.errors[0].extensions contains { code: 'invalid-search-options', status: 400 }

    Examples:
      | options                             |
      | { q: '*', filter_by: 'missing:=1' } |
      | { q: '*', sort_by: 'missing:desc' } |
