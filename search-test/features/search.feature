Feature: Search recipes on the deployed stack
  Each scenario owns a unique ingredient scope and removes only its own data.
  Search assertions wait for indexing where eventual consistency is expected.

  Background:
    Given the search service is ready
    And these recipes exist in an isolated test scope:
      | recipe | name           | ingredient | rating |
      | soup   | Kartoffelsuppe | Kartoffeln | 5      |
      | salad  | Kartoffelsalat | Kartoffeln | 3      |
      | cake   | Apfelkuchen    | Äpfel      | 4      |
    And all scoped recipes have been indexed

  Scenario: German text, typo tolerance and relevance ordering
    Then the search index contains only the scoped recipes
    When I search for "Kartofelsuppe"
    Then the results are exactly "soup"
    When I search for "Äpfel"
    Then the results are exactly "cake"
    When I search with options:
      """
      {"q": "Kartofelsuppe", "num_typos": 0}
      """
    Then the results are empty
    When I search with options:
      """
      {"q": "Kartoffel", "sort_by": "_text_match:desc,rating_average:desc"}
      """
    Then eventually the results are exactly "soup, salad"

  Scenario: Default search fields rank name, tag, method and ingredient matches
    When the same search term occurs in a recipe name, tag, method and ingredient
    Then default search ranks the matches in that order
    And the relevance preset outranks recency, while newest-first does not

  Scenario: Composed options preserve facets, pagination and grouping
    When I search with options:
      """
      {"sort_by": "rating_average:desc"}
      """
    Then eventually the results are exactly "soup, cake, salad"
    And the ordered hits contain the indexed card fields
    When I search with options:
      """
      {
        "query_by": "method", "q": "Zwiebeln",
        "sort_by": "rating_average:desc", "facet_by": "ingredients",
        "page": 2, "per_page": 1, "include_fields": "*", "highlight_fields": "*"
      }
      """
    Then the results are exactly "cake"
    And the response has exactly these fields:
      | field       |
      | hits        |
      | facetCounts |
      | found       |
      | outOf       |
      | page        |
      | perPage     |
      | searchCutoff |
    And the response contains:
      """
      {"found": 3, "page": 2, "perPage": 1, "searchCutoff": false}
      """
    And outOf is at least 3
    And the ingredient facet counts "Kartoffeln" 2 times
    And the response contains no highlights
    When I search with options:
      """
      {"group_by": "rating_average", "group_limit": 1, "sort_by": "rating_average:desc"}
      """
    Then the results are exactly "soup, cake, salad"

  Scenario: GraphQL writes and repeated events converge to current recipe data
    When I update "soup" through GraphQL:
      """
      {"name": "Linsensuppe"}
      """
    And I search for "Linsensuppe"
    Then eventually the results are exactly "soup"
    When I publish the same change event twice for "soup"
    And I publish a new change event for "soup"
    And all search events have been acknowledged
    And I search for "Linsensuppe"
    Then the results are exactly "soup"
    When I delete "salad" through GraphQL
    And I search all scoped recipes
    Then eventually the results contain none of "salad"
    When I publish a deletion event for the existing recipe "soup"
    And all search events have been acknowledged
    And I search for "Linsensuppe"
    Then the results are exactly "soup"

  Scenario: Clearing optional values removes their indexed content
    When I give "soup" a unique inspiration URL
    And I search for that inspiration URL
    Then eventually the results are exactly "soup"
    When I update "soup" through GraphQL:
      """
      {"inspirations": [], "method": null}
      """
    And I search for that inspiration URL
    Then eventually the results are empty
    When I search with options:
      """
      {"q": "Zwiebeln", "query_by": "method"}
      """
    Then eventually the results contain none of "soup"

  Scenario: Tag assignment, rebuild and confirmed empty tags update exact eligibility
    When I add an isolated tag to "soup" through GraphQL
    And I search for that tag's display name
    Then eventually the results are exactly "soup"
    And GraphQL search for that tag returns "soup"
    And eventually the hit for "soup" has that tag
    When I search for that tag with legacy per-field options
    Then the results are exactly "soup"
    When I search for that tag's display name only in recipe names
    Then the results are empty
    When I search for scoped recipes with that exact tag
    Then eventually the results are exactly "soup"
    When I rebuild the search index successfully
    And I search for that tag's display name
    Then the results are exactly "soup"
    When I search for scoped recipes with that exact tag
    Then the results are exactly "soup"
    When I remove that tag from "soup" through GraphQL
    And I search for that tag's display name
    Then eventually the results are empty
    And eventually the hit for "soup" has no tags
    When I search for scoped recipes with that exact tag
    Then eventually the results are empty

  Scenario: Native filters compose exact tag IDs, text and non-tag fields
    When same-named tags in distinct categories overlap on scoped recipes
    And I search scoped recipes with "&&" between those exact tag IDs
    Then eventually the results are exactly "soup"
    And the response contains:
      """
      {"found": 1}
      """
    When I search scoped recipes with "||" between those exact tag IDs
    Then the results contain exactly "soup, salad, cake" in any order
    And the response contains:
      """
      {"found": 3}
      """
    When I combine text "Kartoffel" with exact recipe ID "soup"
    Then the results are exactly "soup"
    And the response contains:
      """
      {"found": 1}
      """
    When I combine text "Apfelkuchen" with exact recipe ID "soup"
    Then the results are empty
    And the response contains:
      """
      {"found": 0}
      """

  Scenario: Image presence survives a rebuild
    When I search for scoped recipes with images
    Then the results are empty
    When I upload the fixture image to "soup" through GraphQL
    And I search for scoped recipes with images
    Then eventually the results are exactly "soup"
    When I search for scoped recipes without images
    Then the results contain exactly "salad, cake" in any order
    When I rebuild the search index successfully
    And I search for scoped recipes with images
    Then the results are exactly "soup"

  Scenario: Indexed thumbnail follows image addition, reorder and deletion
    Then eventually the hit for "soup" has no thumbnail
    When I upload two distinct images to "soup" through GraphQL
    Then eventually the hit for "soup" has the thumbnail for image 2
    When I reorder those images on "soup" with the first image as default
    Then eventually the hit for "soup" has the thumbnail for image 1
    When I rebuild the search index successfully
    Then eventually the hit for "soup" has the thumbnail for image 1
    When I delete image 1 from "soup" through GraphQL
    Then eventually the hit for "soup" has the thumbnail for image 2
    When I delete image 2 from "soup" through GraphQL
    Then eventually the hit for "soup" has no thumbnail
    When I search for scoped recipes without images
    Then eventually the results include "soup"

  Scenario: A rebuild recovers direct REST writes without events
    When I update "soup" directly through REST:
      """
      {"name": "Unveröffentlichte Möhrensuppe"}
      """
    And I delete "salad" directly through REST
    And I create "added" directly through REST:
      """
      {"name": "Unveröffentlichter Kuchen"}
      """
    And I rebuild the search index successfully
    And I search for "Möhrensuppe"
    Then the results are exactly "soup"
    When I search all scoped recipes
    Then the results contain exactly "soup, cake, added" in any order

  Scenario: Overlapping rebuild requests converge with queued writes
    When I start rebuilding the search index
    And I update "soup" through GraphQL:
      """
      {"name": "Birnensuppe"}
      """
    And these recipes exist in an isolated test scope:
      | recipe | name       | ingredient | rating |
      | added  | Käsekuchen | Käse       | 2      |
    And I rebuild the search index successfully
    And the first rebuild finishes successfully
    And I search for "Birnensuppe"
    Then eventually the results are exactly "soup"
    When I search all scoped recipes
    Then eventually the results include "added"

  Scenario Outline: Invalid search options return Problem Details
    When I send a search request with invalid options:
      """
      <options>
      """
    Then the response is HTTP 400 with content type "application/problem+json"
    And the response contains:
      """
      {"type": "about:blank", "title": "Bad Request", "code": "invalid-search-options", "status": 400}
      """
    And the response has a nonempty detail

    Examples:
      | options                              |
      | {"q": []}                            |
      | {"q": "*", "filter_by": "missing:=1"} |
      | {"q": "*", "sort_by": "missing:desc"} |

  Scenario: German name keys, unrated recipes and every fixed sort
    When I update "soup" through GraphQL:
      """
      {"name": "Äpfelsuppe"}
      """
    And I update "salad" through GraphQL:
      """
      {"name": "Apfel"}
      """
    And I update "cake" through GraphQL:
      """
      {"name": "Banane"}
      """
    And these recipes exist in an isolated test scope:
      | recipe  | name    | ingredient | rating |
      | oil     | Ölsuppe | Öl         |        |
      | street1 | Strasse | Salz       | 4      |
      | street2 | Straße  | Salz       | 4      |
      | onion   | Zwiebel | Zwiebeln   |        |
    And all scoped recipes have been indexed
    Then German display names and dictionary ordering are preserved
    Then every explicit sort follows the source metadata and stable ID ties
    When I rebuild the search index successfully
    Then every explicit sort follows the source metadata and stable ID ties

  Scenario: Source timestamp microseconds survive optional events and rebuilds
    When I record the exact source recipe metadata
    And I change only the rating of "soup"
    And I give "soup" a unique inspiration URL
    And I upload the fixture image to "soup" through GraphQL
    And all search events have been acknowledged
    Then indexed timestamps retain the exact recorded source microseconds
    When I rebuild the search index successfully
    Then indexed timestamps retain the exact recorded source microseconds
