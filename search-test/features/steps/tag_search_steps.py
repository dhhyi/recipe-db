import json

from behave import then, when

from search_support import REST, gql, request, wait_for


def tag_query(query, excluded=()):
    status, raw, _ = request(REST + "/search/tags", "POST",
                             {"query": query, "excludedTagIds": list(excluded)})
    if status == 503:
        return None
    assert status == 200, (status, raw)
    return json.loads(raw)["tagIds"]


def rebuild():
    status, raw, _ = request(REST + "/search/tags/reindex", "POST", {})
    assert status == 202, (status, raw)


def invalidate_graphql_inventory(context):
    tag_id = context.client.create_tag()
    assert gql("mutation($id: ID!) { deleteTag(id: $id) }", {"id": tag_id})["deleteTag"]
    context.client.tag_ids.remove(tag_id)


@when("isolated tags are created directly without a search notification")
def create_tags(context):
    suffix = context.client.scope
    context.tag_suffix = suffix
    context.tag_search_ids = []
    for name in ("Äpfel" + suffix, "Äpfel" + suffix + "z",
                 "Straße" + suffix, "xz" + suffix, "el" + suffix):
        status, raw, _ = request(REST + "/tags", "POST",
                                 {"category": "course", "name": name})
        assert status in (200, 201), (status, raw)
        tag_id = json.loads(raw)["id"]
        context.tag_search_ids.append(tag_id)
        context.client.tag_ids.append(tag_id)


@when("the tag search collection is rebuilt")
def rebuild_tags(context):
    rebuild()
    expected = context.tag_search_ids[0]
    wait_for(lambda: expected in (tag_query("apfel" + context.tag_suffix) or []))
    invalidate_graphql_inventory(context)
    assert set(context.tag_search_ids).issubset(
        {tag["id"] for tag in gql("{ tags { id } }")["tags"]}
    )
    wait_for(lambda: expected in (tag_query("apfel" + context.tag_suffix) or []))


@then("tag search uses normalized ranked prefix and infix matches")
def normalized_matches(context):
    exact, longer, street, _, _ = context.tag_search_ids
    suffix = context.tag_suffix
    result = tag_query(" A\u0308PFEL" + suffix + " ")
    assert result.index(exact) < result.index(longer), result
    assert exact in tag_query("apfl" + suffix)
    assert street in tag_query("asse" + suffix)
    assert street in tag_query("STRASSE" + suffix)


@then("an empty tag search uses Typesense ordering and excludes assigned tags")
def empty_query(context):
    ids = context.tag_search_ids
    result = tag_query("")
    assert result is not None and all(tag_id in result for tag_id in ids), result
    excluded = tag_query("  ", [ids[1]])
    assert excluded == [tag_id for tag_id in result if tag_id != ids[1]], excluded
    response = gql(
        "query($excluded: [ID!]!) { searchTags(query: \"\", excludedTagIds: $excluded) { id name category { id } } }",
        {"excluded": [ids[1]]},
    )["searchTags"]
    actual = [tag["id"] for tag in response if tag["id"] in ids]
    assert actual == [tag_id for tag_id in excluded if tag_id in ids], response
    assert all(tag["name"] and tag["category"]["id"] for tag in response)


@then("short tag queries do not introduce typo matches")
def short_query(context):
    assert context.tag_search_ids[3] in tag_query("xz")
    assert context.tag_search_ids[3] not in tag_query("xy")


@then("an excluded prefix match does not hide unassigned infix matches")
def excluded_prefix(context):
    exact, longer, _, _, prefix = context.tag_search_ids
    query = "el" + context.tag_suffix
    assert prefix in tag_query(query)
    result = tag_query(query, [prefix])
    assert prefix not in result and exact in result and longer in result, result
    excluded = [prefix] + [f"excluded-{index:04}-long-tag-id" for index in range(1000)]
    assert len(json.dumps({"query": query, "excludedTagIds": excluded}).encode()) > 16384
    tags = gql(
        "query($query: String!, $excluded: [ID!]!) { searchTags(query: $query, excludedTagIds: $excluded) { id } }",
        {"query": query, "excluded": excluded},
    )["searchTags"]
    assert [tag["id"] for tag in tags] == result, tags
    status, raw, _ = request(REST + "/search/tags", "POST",
                             {"query": query, "mode": "unknown"})
    assert status == 400 and json.loads(raw)["code"] == "invalid-search-options", raw


@when("an isolated tag is deleted directly and the tag search collection is rebuilt")
def delete_tag(context):
    tag_id = context.tag_search_ids[0]
    status, raw, _ = request(REST + "/tags/" + tag_id, "DELETE")
    assert status == 204, (status, raw)
    context.client.tag_ids.remove(tag_id)
    rebuild()
    invalidate_graphql_inventory(context)


@then("the deleted tag is absent from tag search")
def deleted_absent(context):
    tag_id = context.tag_search_ids[0]
    longer = context.tag_search_ids[1]
    wait_for(lambda: (result := tag_query("apfel" + context.tag_suffix)) is not None
             and longer in result and tag_id not in result)


@when("an isolated tag is created through GraphQL")
def graphql_create(context):
    context.graphql_tag = context.client.create_tag()


@then("the created tag eventually appears in tag search")
def graphql_created(context):
    wait_for(lambda: context.graphql_tag in (tag_query(context.client.tag_name) or []))


@when("the isolated tag is deleted through GraphQL")
def graphql_delete(context):
    assert gql("mutation($id: ID!) { deleteTag(id: $id) }",
               {"id": context.graphql_tag})["deleteTag"]
    context.client.tag_ids.remove(context.graphql_tag)


@then("the created tag eventually disappears from tag search")
def graphql_deleted(context):
    wait_for(lambda: (result := tag_query(context.client.tag_name)) is not None
             and context.graphql_tag not in result)
