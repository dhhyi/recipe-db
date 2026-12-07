Feature: Canonical tag search in the deployed Typesense collection
  Scenario Outline: Invalid tag search arguments identify their location
    When I send a tag search request with invalid options:
      """
      <options>
      """
    Then the response is HTTP 400 with content type "application/problem+json"
    And the response identifies JSON pointer "<pointer>"

    Examples:
      | options                                      | pointer           |
      | []                                           | ROOT              |
      | {}                                           | /query            |
      | {"query": 1}                                 | /query            |
      | {"query": "", "excludedTagIds": null}        | /excludedTagIds   |
      | {"query": "", "excludedTagIds": ["ok", 1]}   | /excludedTagIds/1 |
      | {"query": "", "mode": 1}                     | /mode             |
      | {"query": "", "mode": "unknown"}             | /mode             |

  Scenario: Unassigned tags, normalization, typo prefix, infix and rebuild recovery
    When isolated tags are created directly without a search notification
    And the tag search collection is rebuilt
    Then tag search uses normalized ranked prefix and infix matches
    And an empty tag search uses Typesense ordering and excludes assigned tags
    And short tag queries do not introduce typo matches
    And an excluded prefix match does not hide unassigned infix matches
    When an isolated tag is deleted directly and the tag search collection is rebuilt
    Then the deleted tag is absent from tag search

  Scenario: GraphQL tag changes request asynchronous refresh
    When an isolated tag is created through GraphQL
    Then the created tag eventually appears in tag search
    When the isolated tag is deleted through GraphQL
    Then the created tag eventually disappears from tag search
