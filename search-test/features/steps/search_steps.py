import json
import datetime
import uuid

from behave import given, then, when

from search_support import REST, gql, hit_ids, publish, request, wait_for


def recipe_ids(context, recipes):
    return [context.recipes[name.strip()] for name in recipes.split(",")]


def search(context, **options):
    context.options = options
    context.result = context.client.search(**options)


def eventually(context, predicate):
    def matches():
        context.result = context.client.search(**context.options)
        return predicate(hit_ids(context.result))

    try:
        wait_for(matches)
    except AssertionError as error:
        raise AssertionError(f"{error}; last search response: {context.result!r}") from error


@given("the search service is ready")
def service_ready(context):
    wait_for(lambda: context.client.status()["ready"])


@given("these recipes exist in an isolated test scope:")
@when("these recipes exist in an isolated test scope:")
def create_recipes(context):
    for row in context.table:
        context.recipes[row["recipe"]] = context.client.create(
            row["name"], row["ingredient"], int(row["rating"]) if row["rating"] else None)


@given("all scoped recipes have been indexed")
@when("all scoped recipes have been indexed")
def recipes_indexed(context):
    wait_for(lambda: set(hit_ids(context.client.search())) == set(context.client.ids))


@then("the search index contains only the scoped recipes")
def index_contains_only_scoped_recipes(context):
    status, raw, _ = request(REST + "/search", "POST", {"q": "*"})
    assert status == 200, (status, raw)
    result = json.loads(raw)
    assert result["found"] == len(context.client.ids), result
    assert set(hit_ids(result)) == set(context.client.ids), result


@when('I search for "{query}"')
def search_query(context, query):
    search(context, q=query)


@when("I search with options:")
def search_options(context):
    search(context, **json.loads(context.text))


@when("the same search term occurs in a recipe name, tag, method and ingredient")
def create_relevance_matches(context):
    term = context.client.scope + "tag"
    context.relevance_term = term
    context.relevance_ids = [
        context.client.create(term, "Name", None),
        context.client.create("Tag match", "Tag", None),
        context.client.create("Method match", "Method", None),
        context.client.create("Ingredient match", term, None),
    ]
    tag_id = context.client.create_tag()
    context.client.tag(context.relevance_ids[1], tag_id)
    context.add_cleanup(context.client.tag, context.relevance_ids[1], tag_id, add=False)
    context.client.update(context.relevance_ids[2], {"method": term})


@then("default search ranks the matches in that order")
def default_relevance(context):
    search(context, q=context.relevance_term, num_typos=0, prefix=False)
    eventually(context, lambda actual: actual == context.relevance_ids)


@then("the relevance preset outranks recency, while newest-first does not")
def relevance_before_recency(context):
    recipes = {recipe["id"]: recipe for recipe in source_recipes(context)}
    older, newer = context.relevance_ids[0], context.relevance_ids[-1]
    assert micros(recipes[older]["createdAt"]) < micros(recipes[newer]["createdAt"])
    options = {"q": context.relevance_term, "num_typos": 0, "prefix": False}
    search(context, **options,
           sort_by="_text_match:desc,created_at:desc,recipe_id_sort:asc")
    eventually(context, lambda actual: actual == context.relevance_ids)
    newest_first = sorted(context.relevance_ids,
                          key=lambda recipe_id: (-micros(recipes[recipe_id]["createdAt"]), recipe_id))
    assert newest_first[0] == newer, newest_first
    search(context, **options, sort_by="created_at:desc,recipe_id_sort:asc")
    eventually(context, lambda actual: actual == newest_first)


@when("I search all scoped recipes")
def search_all(context):
    search(context)


@then('the results are exactly "{recipes}"')
def results_exactly(context, recipes):
    expected = recipe_ids(context, recipes)
    assert hit_ids(context.result) == expected, (context.result, expected)


@then("the results are empty")
def results_empty(context):
    assert context.result["hits"] == [], context.result


@then('the results contain exactly "{recipes}" in any order')
def results_unordered(context, recipes):
    expected = recipe_ids(context, recipes)
    actual = hit_ids(context.result)
    assert sorted(actual) == sorted(expected), (context.result, expected)


@then('eventually the results are exactly "{recipes}"')
def eventually_exactly(context, recipes):
    expected = recipe_ids(context, recipes)
    eventually(context, lambda actual: actual == expected)


@then("eventually the results are empty")
def eventually_empty(context):
    eventually(context, lambda actual: actual == [])


@then('eventually the results contain none of "{recipes}"')
def eventually_excludes(context, recipes):
    excluded = set(recipe_ids(context, recipes))
    eventually(context, lambda actual: excluded.isdisjoint(actual))


@then('eventually the results include "{recipes}"')
def eventually_includes(context, recipes):
    expected = set(recipe_ids(context, recipes))
    eventually(context, lambda actual: expected.issubset(actual))


@then("the response has exactly these fields:")
def response_fields(context):
    expected = {row["field"] for row in context.table}
    assert set(context.result) == expected, (context.result, expected)


@then("the response contains:")
def response_contains(context):
    for field, expected in json.loads(context.text).items():
        assert context.result[field] == expected, (field, context.result, expected)


@then("outOf is at least {minimum:d}")
def response_out_of(context, minimum):
    assert context.result["outOf"] >= minimum, context.result


@then('the ingredient facet counts "{ingredient}" {count:d} times')
def ingredient_facet(context, ingredient, count):
    facet, = context.result["facetCounts"]
    assert facet["field_name"] == "ingredients", facet
    counts = {entry["value"]: entry["count"] for entry in facet["counts"]}
    assert counts[ingredient] == count, counts


@then("the response contains no highlights")
def no_highlights(context):
    assert "highlights" not in json.dumps(context.result), context.result


@then("the ordered hits contain the indexed card fields")
def indexed_card_fields(context):
    expected = [
        {"id": context.recipes["soup"], "name": "Kartoffelsuppe",
         "ratingAverage": 5, "ratingCount": 1, "tagIds": [], "thumbnailUrl": None},
        {"id": context.recipes["cake"], "name": "Apfelkuchen",
         "ratingAverage": 4, "ratingCount": 1, "tagIds": [], "thumbnailUrl": None},
        {"id": context.recipes["salad"], "name": "Kartoffelsalat",
         "ratingAverage": 3, "ratingCount": 1, "tagIds": [], "thumbnailUrl": None},
    ]
    assert context.result["hits"] == expected, context.result


@then('eventually the hit for "{recipe}" has that tag')
def hit_has_tag(context, recipe):
    recipe_id = context.recipes[recipe]
    wait_for(lambda: any(
        hit["id"] == recipe_id and hit["tagIds"] == [context.tag_id]
        for hit in context.client.search()["hits"]
    ))


@then('eventually the hit for "{recipe}" has no tags')
def hit_has_no_tags(context, recipe):
    recipe_id = context.recipes[recipe]
    wait_for(lambda: any(
        hit["id"] == recipe_id and hit["tagIds"] == []
        for hit in context.client.search()["hits"]
    ))


@when('I update "{recipe}" through GraphQL:')
def update_recipe(context, recipe):
    context.client.update(context.recipes[recipe], json.loads(context.text))


@when('I delete "{recipe}" through GraphQL')
def delete_recipe(context, recipe):
    assert context.client.delete(context.recipes[recipe]), recipe


@when('I publish the same change event twice for "{recipe}"')
def duplicate_event(context, recipe):
    event_id = str(uuid.uuid4())
    publish(context.recipes[recipe], event_id=event_id)
    publish(context.recipes[recipe], event_id=event_id)


@when('I publish a new change event for "{recipe}"')
def change_event(context, recipe):
    publish(context.recipes[recipe])


@when('I publish a deletion event for the existing recipe "{recipe}"')
def deletion_event(context, recipe):
    publish(context.recipes[recipe], "recipe.deleted")


@when("all search events have been acknowledged")
def events_acknowledged(context):
    def drained():
        status = context.client.status()
        return status["pendingMessages"] == 0 and status["outstandingAcks"] == 0
    wait_for(drained)


@when('I give "{recipe}" a unique inspiration URL')
def add_inspiration(context, recipe):
    context.inspiration_url = "https://example.org/" + context.client.scope
    context.client.update(context.recipes[recipe], {"inspirations": [context.inspiration_url]})


@when("I search for that inspiration URL")
def search_inspiration(context):
    search(context, q=context.inspiration_url, query_by="inspiration_urls")

@when('I add an isolated tag to "{recipe}" through GraphQL')
def add_tag(context, recipe):
    context.tag_id = context.client.create_tag()
    context.client.tag(context.recipes[recipe], context.tag_id)


@when("same-named tags in distinct categories overlap on scoped recipes")
def overlapping_tags(context):
    context.native_filter_tags = [
        context.client.create_tag(category) for category in ("course", "cuisine")
    ]
    assert len(set(context.native_filter_tags)) == 2, context.native_filter_tags
    for recipe, tags in (
        ("soup", context.native_filter_tags),
        ("salad", context.native_filter_tags[:1]),
        ("cake", context.native_filter_tags[1:]),
    ):
        for tag_id in tags:
            context.client.tag(context.recipes[recipe], tag_id)
            context.add_cleanup(context.client.tag, context.recipes[recipe], tag_id, add=False)
    for tag_id, recipes in zip(context.native_filter_tags, ("soup, salad", "soup, cake")):
        expected = set(recipe_ids(context, recipes))
        wait_for(lambda: set(hit_ids(context.client.search(
            filter_by=context.client.filter + f" && tag_ids:={json.dumps(tag_id)}"
        ))) == expected)


@when('I search scoped recipes with "{operator}" between those exact tag IDs')
def search_tag_expression(context, operator):
    assert operator in ("&&", "||"), operator
    expression = f" {operator} ".join(
        f"tag_ids:={json.dumps(tag_id)}" for tag_id in context.native_filter_tags
    )
    search(context, filter_by=context.client.filter + f" && ({expression})")


@when('I combine text "{query}" with exact recipe ID "{recipe}"')
def search_text_and_recipe_id(context, query, recipe):
    search(context, q=query, filter_by=context.client.filter + f" && id:={context.recipes[recipe]}")


@when('I remove that tag from "{recipe}" through GraphQL')
def remove_tag(context, recipe):
    context.client.tag(context.recipes[recipe], context.tag_id, add=False)


@when("I search for scoped recipes with that exact tag")
def search_tag(context):
    search(context, filter_by=context.client.filter + f" && tag_ids:=`{context.tag_id}`")

@when("I search for that tag's display name")
def search_tag_name(context):
    search(context, q=context.client.tag_name)

@when("I search for that tag's display name only in recipe names")
def search_tag_name_in_recipe_names(context):
    search(context, q=context.client.tag_name, query_by="name")

@then('GraphQL search for that tag returns "{recipe}"')
def graphql_tag_search(context, recipe):
    result = gql(
        "query($options: JSON!) { searchRecipes(options: $options) { recipes { id } } }",
        {"options": {"q": context.client.tag_name, "filter_by": context.client.filter}})
    assert [item["id"] for item in result["searchRecipes"]["recipes"]] == [context.recipes[recipe]], result

@when("I search for that tag with legacy per-field options")
def search_tag_legacy_options(context):
    search(context, q=context.client.tag_name, query_by_weights="9,5,1",
           num_typos="0,1,2", prefix="false,true,false", infix="off,off,off")


@when('I upload the fixture image to "{recipe}" through GraphQL')
def upload_image(context, recipe):
    context.client.upload_image(context.recipes[recipe])


@when('I upload two distinct images to "{recipe}" through GraphQL')
def upload_distinct_images(context, recipe):
    recipe_id = context.recipes[recipe]
    context.images = [
        context.client.upload_image(recipe_id, {"x": x, "y": 0, "width": 400, "height": 300})
        for x in (0, 400)
    ]
    assert context.images[0]["id"] != context.images[1]["id"]
    assert context.images[0]["thumbUrl"] != context.images[1]["thumbUrl"]


@when('I reorder those images on "{recipe}" with the first image as default')
def reorder_images(context, recipe):
    images = gql(
        "mutation($id: ID!, $images: [ID!]!) { reorderImages(recipeId: $id, imageIds: $images) { id } }",
        {"id": context.recipes[recipe], "images": [image["id"] for image in context.images]}
    )["reorderImages"]
    assert [image["id"] for image in images] == [image["id"] for image in context.images]


@when('I delete image {number:d} from "{recipe}" through GraphQL')
def delete_image(context, number, recipe):
    assert gql(
        "mutation($id: ID!, $image: ID!) { deleteImage(recipeId: $id, imageId: $image) }",
        {"id": context.recipes[recipe], "image": context.images[number - 1]["id"]}
    )["deleteImage"]


@then('eventually the hit for "{recipe}" has the thumbnail for image {number:d}')
def image_thumbnail(context, recipe, number):
    wait_for_thumbnail(context, recipe, context.images[number - 1]["thumbUrl"])


@then('eventually the hit for "{recipe}" has no thumbnail')
def no_thumbnail(context, recipe):
    wait_for_thumbnail(context, recipe, None)


def wait_for_thumbnail(context, recipe, expected):
    recipe_id = context.recipes[recipe]
    wait_for(lambda: any(
        hit["id"] == recipe_id and hit["thumbnailUrl"] == expected
        for hit in context.client.search()["hits"]
    ))


@when('I update "{recipe}" directly through REST:')
def rest_update(context, recipe):
    status, raw, _ = request(REST + "/recipes/" + context.recipes[recipe], "PATCH",
                             json.loads(context.text), "application/merge-patch+json")
    assert status == 200, (status, raw)


@when('I delete "{recipe}" directly through REST')
def rest_delete(context, recipe):
    status, raw, _ = request(REST + "/recipes/" + context.recipes[recipe], "DELETE")
    assert status == 204, (status, raw)


@when('I create "{recipe}" directly through REST:')
def rest_create(context, recipe):
    value = json.loads(context.text)
    value.setdefault("ingredients", []).append({"name": context.client.scope})
    status, raw, _ = request(REST + "/recipes", "POST", value)
    assert status == 201, (status, raw)
    recipe_id = json.loads(raw)["id"]
    context.client.ids.append(recipe_id)
    context.recipes[recipe] = recipe_id


@when("I start rebuilding the search index")
def start_rebuild(context):
    context.first_job = context.client.start_rebuild()


@when("I rebuild the search index successfully")
def rebuild(context):
    context.client.finish_rebuild(context.client.start_rebuild())


@when("the first rebuild finishes successfully")
def first_rebuild_completed(context):
    context.client.finish_rebuild(context.first_job)


@when("I send a search request with invalid options:")
def invalid_search(context):
    context.status, raw, context.headers = request(
        REST + "/search", "POST", json.loads(context.text))
    context.result = json.loads(raw)


@when("I send a tag search request with invalid options:")
def invalid_tag_search(context):
    context.status, raw, context.headers = request(
        REST + "/search/tags", "POST", json.loads(context.text))
    context.result = json.loads(raw)


@then('the response identifies JSON pointer "{pointer}"')
def response_pointer(context, pointer):
    pointer = "" if pointer == "ROOT" else pointer
    assert context.result["code"] == "invalid-search-options", context.result
    assert context.result["errors"] == [
        {"detail": context.result["detail"], "pointer": pointer}
    ], context.result
    assert "field" not in context.result, context.result


@then('the response is HTTP {status:d} with content type "{content_type}"')
def response_status(context, status, content_type):
    assert context.status == status, (context.status, context.result)
    assert context.headers.get_all("Content-Type") == [content_type], context.headers


@then("the response has a nonempty detail")
def response_detail(context):
    detail = context.result.get("detail")
    assert isinstance(detail, str) and detail.strip(), context.result


def source_recipes(context):
    return [gql(
        "query($id: ID!) { recipe(id: $id) { id name createdAt updatedAt "
        "rating { average count } } }", {"id": recipe_id})["recipe"]
        for recipe_id in context.client.ids]


def micros(timestamp):
    parsed = datetime.datetime.fromisoformat(timestamp.replace("Z", "+00:00"))
    delta = parsed - datetime.datetime(1970, 1, 1, tzinfo=datetime.timezone.utc)
    return (delta.days * 86400 + delta.seconds) * 1_000_000 + delta.microseconds


@then("German display names and dictionary ordering are preserved")
def german_name_order(context):
    recipes = source_recipes(context)
    names = {
        "soup": "A\u0308pfelsuppe", "salad": "Apfel", "cake": "Banane",
        "oil": "Ölsuppe", "street1": "Strasse", "street2": "Straße",
        "onion": "Zwiebel",
    }
    assert {r["id"]: r["name"] for r in recipes} == {
        context.recipes[alias]: name for alias, name in names.items()
    }
    streets = sorted(recipe_ids(context, "street1, street2"))
    expected = recipe_ids(context, "salad, soup, cake, oil") + streets + recipe_ids(context, "onion")
    search(context, sort_by="name_sort:asc,recipe_id_sort:asc")
    eventually(context, lambda actual: actual == expected)


@then("every explicit sort follows the source metadata and stable ID ties")
def check_sorts(context):
    recipes = source_recipes(context)
    name_keys = {
        context.recipes[alias]: key for alias, key in {
            "soup": "apfelsuppe", "salad": "apfel", "cake": "banane",
            "oil": "olsuppe", "street1": "strasse", "street2": "strasse",
            "onion": "zwiebel",
        }.items()
    }
    cases = [
        ("rating_average:desc,rating_count:desc,recipe_id_sort:asc",
         lambda r: (-(r["rating"]["average"] or 0), -r["rating"]["count"], r["id"])),
        ("rating_count:desc,rating_average:desc,recipe_id_sort:asc",
         lambda r: (-r["rating"]["count"], -(r["rating"]["average"] or 0), r["id"])),
        ("name_sort:asc,recipe_id_sort:asc", lambda r: (name_keys[r["id"]], r["id"])),
        ("created_at:desc,recipe_id_sort:asc", lambda r: (-micros(r["createdAt"]), r["id"])),
        ("updated_at:desc,recipe_id_sort:asc", lambda r: (-micros(r["updatedAt"]), r["id"])),
    ]
    for sort, key in cases:
        expected = [r["id"] for r in sorted(recipes, key=key)]
        search(context, sort_by=sort)
        eventually(context, lambda actual: actual == expected)
    # Stable two-pass sorting reverses names without reversing the ID tie-break.
    descending = sorted(sorted(recipes, key=lambda r: r["id"]),
                        key=lambda r: name_keys[r["id"]], reverse=True)
    search(context, sort_by="name_sort:desc,recipe_id_sort:asc")
    eventually(context, lambda actual: actual == [r["id"] for r in descending])
    search(context, q="Zwiebeln", query_by="method",
           sort_by="_text_match:desc,created_at:desc,recipe_id_sort:asc")
    expected = [r["id"] for r in sorted(recipes, key=lambda r: (-micros(r["createdAt"]), r["id"]))]
    eventually(context, lambda actual: actual == expected)


@when("I record the exact source recipe metadata")
def record_metadata(context):
    context.source_metadata = {r["id"]: r for r in source_recipes(context)}
    for recipe_id, recipe in context.source_metadata.items():
        status, raw, _ = request(REST + "/recipes/" + recipe_id)
        assert status == 200, (status, raw)
        rest = json.loads(raw)
        for field in ("createdAt", "updatedAt"):
            assert micros(rest[field]) == micros(recipe[field]), (rest, recipe)


@then("indexed timestamps retain the exact recorded source microseconds")
def preserved_metadata(context):
    current = {r["id"]: r for r in source_recipes(context)}
    for recipe_id, recipe in context.source_metadata.items():
        for field in ("createdAt", "updatedAt"):
            assert current[recipe_id][field] == recipe[field], (recipe, current[recipe_id])
        search(context, filter_by=context.client.filter
               + f" && recipe_id_sort:={recipe_id}"
               + f" && created_at:={micros(recipe['createdAt'])}"
               + f" && updated_at:={micros(recipe['updatedAt'])}")
        eventually(context, lambda actual: actual == [recipe_id])


@when('I change only the rating of "{recipe}"')
def rate_only(context, recipe):
    gql('mutation($id: ID!) { rate(id: $id, rating: 2) { count } }',
        {"id": context.recipes[recipe]})
