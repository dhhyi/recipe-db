import copy
import json

import pytest

import smoke


def example_manifest():
    return {
        "version": 1,
        "recipeId": "recipe-1",
        "tagId": "tag-1",
        "imageId": "image-1",
        "complete": True,
        "expected": {
            "name": "Smoke" + "a" * 32,
            "method": "release preservation fixture",
            "tagCount": 1,
            "inspirationCount": 1,
            "ratingCount": 1,
            "ratingAverage": 5,
        },
    }


def recipe():
    return {
        "id": "recipe-1",
        "name": "Smoke" + "a" * 32,
        "method": "release preservation fixture",
        "image": {"url": "/public/image", "thumbUrl": "/public/thumb"},
        "images": [{"id": "image-1"}],
        "tags": [{"id": "other-tag", "name": "renamed", "category": {"id": "other", "name": "Different"}}],
        "inspirations": [{"url": "https://example.invalid/"}],
        "rating": {"count": 1, "average": 5},
    }


def test_manifest_contract_rejects_malformed_and_unsupported(tmp_path):
    path = tmp_path / "manifest.json"
    original = example_manifest()
    smoke.save_manifest(path, original, create=True)
    assert smoke.load_manifest(path, complete=True) == original
    with pytest.raises(FileExistsError):
        smoke.save_manifest(path, original, create=True)
    for key, value in (("version", 2), ("recipeId", ""), ("complete", "yes"), ("expected", {})):
        invalid = copy.deepcopy(original)
        invalid[key] = value
        path.write_text(json.dumps(invalid))
        with pytest.raises(smoke.Failure):
            smoke.load_manifest(path, complete=True)
    partial = copy.deepcopy(original)
    partial.update(complete=False, recipeId=None, tagId=None, imageId=None)
    path.write_text(json.dumps(partial))
    assert smoke.load_manifest(path) == partial
    with pytest.raises(smoke.Failure, match="incomplete"):
        smoke.load_manifest(path, complete=True)


def test_preservation_is_semantic_and_checks_images_and_search(monkeypatch):
    value = recipe()
    seen = []
    monkeypatch.setattr(smoke, "get_recipe", lambda *args: value)
    monkeypatch.setattr(smoke, "image_check", lambda client, image: seen.append(image))
    monkeypatch.setattr(smoke, "search_contains", lambda *args: True)
    smoke.preservation(None, example_manifest())
    assert seen == [value["image"]]
    for key, replacement in (("name", "changed"), ("method", "changed"), ("tags", []), ("inspirations", []), ("rating", {"count": 0, "average": 0})):
        changed = copy.deepcopy(value)
        changed[key] = replacement
        monkeypatch.setattr(smoke, "get_recipe", lambda *args: changed)
        with pytest.raises(smoke.Failure):
            smoke.preservation(None, example_manifest())
    monkeypatch.setattr(smoke, "get_recipe", lambda *args: value)
    monkeypatch.setattr(smoke, "search_contains", lambda *args: False)
    with pytest.raises(smoke.Failure, match="search"):
        smoke.preservation(None, example_manifest())


@pytest.mark.parametrize("rating,valid", [
    ({"count": 0, "average": 0}, True),
    ({"count": 1, "average": 4.5}, True),
    ({"count": 1, "average": 0}, False),
    ({"count": 1, "average": 4.2}, False),
    ({"count": 0, "average": 1}, False),
    ({"count": True, "average": 1}, False),
])
def test_rating_invariants(rating, valid):
    value = recipe()
    value["rating"] = rating
    if valid:
        smoke.validate_recipe(value)
    else:
        with pytest.raises(smoke.Failure):
            smoke.validate_recipe(value)


def test_read_only_never_reads_owner_token(monkeypatch):
    class Env(dict):
        def get(self, key, default=None):
            assert key != "SMOKE_OWNER_TOKEN"
            return super().get(key, default)
    monkeypatch.setattr(
        smoke.os,
        "environ",
        Env(
            SMOKE_OWNER_TOKEN="secret",
            SMOKE_BASE_URL="http://api:3000",
            SMOKE_FRONTEND_URL="http://frontend:3001",
        ),
    )
    calls = []
    monkeypatch.setattr(
        smoke,
        "read_only",
        lambda client, isolation, manifest, frontend: calls.append(
            (client, isolation, manifest, frontend)
        ),
    )
    smoke.main(["read-only"])
    assert len(calls) == 1
    assert calls[0][0].token is None
    assert calls[0][0].base == "http://api:3000/"
    assert calls[0][3].base == "http://frontend:3001/"


def test_graphql_errors_are_reported_when_data_is_null(monkeypatch):
    client = smoke.Client("http://example.test")
    response = {"data": None, "errors": [{"message": "resolver failed"}]}
    monkeypatch.setattr(
        client,
        "request",
        lambda *args, **kwargs: ({}, json.dumps(response).encode()),
    )
    with pytest.raises(smoke.Failure, match="GraphQL request returned errors: resolver failed"):
        client.graphql("query { recipes { id } }")


def test_read_only_only_queries_and_reports_missing_data(monkeypatch, capsys):
    class Fake:
        def graphql(self, query, variables=None, write=False):
            assert not write and "mutation" not in query
            if "tagCategories" in query:
                return {"tagCategories": [], "tags": []}
            if "searchRecipes" in query:
                return {"searchRecipes": {"found": 0, "recipes": []}}
            return {"recipes": []}
        def request(self, path, **kwargs):
            assert kwargs == {"status": 404}
    client = Fake()
    monkeypatch.setattr(smoke, "frontend", lambda client: None)
    monkeypatch.setattr(smoke, "mcp", lambda client, recipe_id: None)
    smoke.read_only(client, client)
    assert "NOT EXERCISED" in capsys.readouterr().out


def test_read_only_reports_unavailable_relation_and_populated_rating_paths(monkeypatch, capsys):
    class Headers:
        def get_content_type(self):
            return "text/html"
    class Fake:
        def graphql(self, query, variables=None, write=False):
            assert not write and "mutation" not in query
            if "tagCategories" in query:
                return {"tagCategories": [], "tags": []}
            if "searchRecipes" in query:
                return {"searchRecipes": {"found": 0, "recipes": []}}
            return {"recipes": [{"id": "recipe-1", "name": "Example"}]}
        def request(self, path, **kwargs):
            if kwargs == {"status": 404}:
                return Headers(), b""
            return Headers(), b"<html>Browse detail</html>"
    value = {
        "id": "recipe-1", "name": "Example", "method": "Method",
        "image": None, "tags": [], "inspirations": [],
        "rating": {"count": 0, "average": 0},
    }
    monkeypatch.setattr(smoke, "get_recipe", lambda *args: value)
    monkeypatch.setattr(smoke, "frontend", lambda client: None)
    monkeypatch.setattr(smoke, "mcp", lambda client, recipe_id: None)
    smoke.read_only(Fake(), Fake())
    output = capsys.readouterr().out
    assert "NOT EXERCISED: recipe tags" in output
    assert "NOT EXERCISED: recipe inspirations" in output
    assert "NOT EXERCISED: populated ratings" in output


def test_seeded_read_only_requires_recipe_list():
    class Fake:
        def graphql(self, query, variables=None, write=False):
            if "recipes {" in query:
                return {"recipes": []}
            raise AssertionError("seeded verification must stop after the empty recipe list")
    with pytest.raises(smoke.Failure, match="seeded verification found no recipes"):
        smoke.read_only(Fake(), Fake(), manifest={"seeded": True})


def test_read_only_stops_detail_queries_after_coverage(monkeypatch):
    class Fake:
        def __init__(self):
            self.details = []
        def graphql(self, query, variables=None, write=False):
            if "searchRecipes" in query:
                return {"searchRecipes": {"found": 0, "recipes": []}}
            if "query { recipes" in query:
                return {"recipes": [{"id": f"recipe-{i}", "name": f"Recipe {i}"} for i in range(150)]}
            if "tagCategories" in query:
                return {"tagCategories": [], "tags": []}
            raise AssertionError(query)
        def request(self, path, **kwargs):
            if path.startswith("/recipe/"):
                return Headers("text/html"), b"<html>Browse detail</html>"
            return Headers("image/jpeg"), b"image"

    class Headers:
        def __init__(self, content_type):
            self.content_type = content_type
        def get_content_type(self):
            return self.content_type

    client = Fake()
    recipe = {
        "id": "recipe-0", "name": "Recipe 0", "method": "Method",
        "image": {"url": "/image.jpg", "thumbUrl": "/thumb.jpg"},
        "tags": [{"id": "tag-1", "name": "Tag", "category": {"id": "category-1", "name": "Category"}}],
        "inspirations": [{"url": "https://example.test"}],
        "rating": {"count": 1, "average": 5},
    }

    def get_recipe(_, recipe_id):
        client.details.append(recipe_id)
        return recipe

    monkeypatch.setattr(smoke, "get_recipe", get_recipe)
    monkeypatch.setattr(smoke, "frontend", lambda _: None)
    monkeypatch.setattr(smoke, "mcp", lambda *_: None)
    smoke.read_only(client, client)
    assert client.details == ["recipe-0"]


def test_read_only_caps_discovery_when_paths_remain_unexercised(monkeypatch, capsys):
    class Fake:
        def __init__(self):
            self.details = []
        def graphql(self, query, variables=None, write=False):
            if "searchRecipes" in query:
                return {"searchRecipes": {"found": 0, "recipes": []}}
            if "query { recipes" in query:
                return {"recipes": [{"id": f"recipe-{i}", "name": f"Recipe {i}"} for i in range(150)]}
            if "tagCategories" in query:
                return {"tagCategories": [], "tags": []}
            raise AssertionError(query)
        def request(self, path, **kwargs):
            return Headers("text/html"), b"<html>Browse detail</html>"

    class Headers:
        def __init__(self, content_type):
            self.content_type = content_type
        def get_content_type(self):
            return self.content_type

    client = Fake()

    def get_recipe(_, recipe_id):
        client.details.append(recipe_id)
        return {
            "id": recipe_id, "name": "Example", "method": "Method",
            "image": None, "tags": [], "inspirations": [],
            "rating": {"count": 0, "average": 0},
        }

    monkeypatch.setattr(smoke, "get_recipe", get_recipe)
    monkeypatch.setattr(smoke, "frontend", lambda _: None)
    monkeypatch.setattr(smoke, "mcp", lambda *_: None)
    smoke.read_only(client, client)
    assert len(client.details) == 100
    assert "NOT EXERCISED: image and thumbnail" in capsys.readouterr().out


def test_wait_propagation_retries_transient_browse_statuses(monkeypatch):
    class Headers:
        def get_content_type(self):
            return "text/html"
    class Fake:
        def __init__(self):
            self.statuses = iter([404, 503, 200])
        def request(self, path):
            status = next(self.statuses)
            if status != 200:
                raise smoke.UnexpectedStatus(path, 200, status)
            return Headers(), b"SmokeName"
    monkeypatch.setattr(smoke, "search_contains", lambda *args: True)
    monkeypatch.setattr(smoke.time, "sleep", lambda _: None)
    smoke.wait_propagation(Fake(), "recipe-id", "SmokeName")


def test_wait_propagation_rejects_nontransient_status(monkeypatch):
    class Fake:
        def request(self, path):
            raise smoke.UnexpectedStatus(path, 200, 403)
    monkeypatch.setattr(smoke, "search_contains", lambda *args: True)
    with pytest.raises(smoke.UnexpectedStatus):
        smoke.wait_propagation(Fake(), "recipe-id", "SmokeName")


def test_seed_retains_incremental_ids_on_failure_and_interrupt(monkeypatch, tmp_path):
    monkeypatch.setattr(smoke, "create_recipe", lambda *args: "recipe-1")
    monkeypatch.setattr(smoke, "create_tag", lambda *args: "tag-1")
    monkeypatch.setattr(smoke, "mutation", lambda *args: {})
    path = tmp_path / "fixture.json"
    monkeypatch.setattr(smoke, "attach", lambda *args: (_ for _ in ()).throw(KeyboardInterrupt()))
    with pytest.raises(KeyboardInterrupt):
        smoke.seed(None, path)
    saved = smoke.load_manifest(path)
    assert (saved["recipeId"], saved["tagId"], saved["complete"]) == ("recipe-1", "tag-1", False)
    with pytest.raises(FileExistsError):
        smoke.seed(None, path)


def test_seed_records_recipe_before_tag_failure(monkeypatch, tmp_path):
    monkeypatch.setattr(smoke, "create_recipe", lambda *args: "recipe-1")
    monkeypatch.setattr(smoke, "mutation", lambda *args: {})
    monkeypatch.setattr(smoke, "create_tag", lambda *args: (_ for _ in ()).throw(smoke.Failure("failure")))
    path = tmp_path / "fixture.json"
    with pytest.raises(smoke.Failure):
        smoke.seed(None, path)
    saved = smoke.load_manifest(path)
    assert saved["recipeId"] == "recipe-1" and saved["tagId"] is None


def test_seed_records_image_when_upload_response_is_lost(monkeypatch, tmp_path):
    state = {"images": []}
    monkeypatch.setattr(smoke, "create_recipe", lambda *args: "recipe-1")
    monkeypatch.setattr(smoke, "mutation", lambda *args: {})
    monkeypatch.setattr(smoke, "create_tag", lambda *args: "tag-1")
    monkeypatch.setattr(smoke, "attach", lambda *args: None)
    monkeypatch.setattr(smoke, "rate", lambda *args: None)
    monkeypatch.setattr(smoke, "get_recipe", lambda *args: {"images": list(state["images"])})
    class Fake:
        def graphql(self, *args, **kwargs):
            state["images"].append({"id": "image-1"})
            raise smoke.Failure("upload response lost")
    path = tmp_path / "fixture.json"
    with pytest.raises(smoke.Failure, match="recorded image-1 for unseed"):
        smoke.seed(Fake(), path)
    saved = smoke.load_manifest(path)
    assert (saved["recipeId"], saved["tagId"], saved["imageId"], saved["complete"]) == ("recipe-1", "tag-1", "image-1", False)


def test_cleanup_only_manifest_ids_and_repeatable(monkeypatch):
    objects = {"recipes": {"recipe-1", "other"}, "tags": {"tag-1", "other"}}
    monkeypatch.setattr(smoke, "get_recipe", lambda client, id: {"id": id, "name": "Smoke" + "a" * 32, "images": [], "inspirations": [], "rating": {"count": 0}} if id in objects["recipes"] else None)
    class Fake:
        def graphql(self, query, variables=None, write=False):
            if "tags" in query:
                return {"tags": [{"id": id, "name": "Smoke" + "a" * 32 if id == "tag-1" else "other"} for id in objects["tags"]]}
            if "deleteMyRating" in query:
                return {"deleteMyRating": {"average": 0, "count": 0, "myRating": None}}
            if "removeRecipeTag" in query:
                return {"removeRecipeTag": True}
            if "deleteRecipe" in query:
                objects["recipes"].remove(variables["id"])
                return {"deleteRecipe": True}
            if "deleteTag" in query:
                objects["tags"].remove(variables["id"])
                return {"deleteTag": True}
            raise AssertionError(query)
    client = Fake()
    smoke.cleanup(client, example_manifest())
    smoke.cleanup(client, example_manifest())
    assert objects == {"recipes": {"other"}, "tags": {"other"}}


def test_cleanup_failure_is_not_success(monkeypatch):
    monkeypatch.setattr(smoke, "get_recipe", lambda *args: {"id": "recipe-1", "name": "Smoke" + "a" * 32, "images": [], "inspirations": [], "rating": {"count": 0}})
    class Fake:
        def graphql(self, *args):
            return {"tags": []}
    monkeypatch.setattr(smoke, "mutation", lambda *args: {"deleteRecipe": False})
    with pytest.raises(smoke.Failure, match="cleanup"):
        smoke.cleanup(Fake(), example_manifest())


def test_cleanup_refuses_unowned_records_before_deleting(monkeypatch):
    calls = []
    monkeypatch.setattr(smoke, "mutation", lambda *args: calls.append(args))
    monkeypatch.setattr(smoke, "get_recipe", lambda *args: {"id": "recipe-1", "name": "unrelated"})
    with pytest.raises(smoke.Failure, match="not owned"):
        smoke.cleanup(None, example_manifest())
    monkeypatch.setattr(smoke, "get_recipe", lambda *args: {"id": "recipe-1", "name": "Smoke" + "a" * 32})
    class Fake:
        def graphql(self, *args):
            return {"tags": [{"id": "tag-1", "name": "unrelated"}]}
    with pytest.raises(smoke.Failure, match="not owned"):
        smoke.cleanup(Fake(), example_manifest())
    assert calls == []


def test_cleanup_removes_image_inspiration_and_own_rating_before_recipe(monkeypatch):
    value = recipe()
    removed = {"recipe": False}
    removed["tag"] = False
    monkeypatch.setattr(smoke, "get_recipe", lambda *args: None if removed["recipe"] else value)
    class Fake:
        def graphql(self, query, variables=None, write=False):
            if "tags" in query:
                return {"tags": [] if removed["tag"] else [{"id": "tag-1", "name": value["name"]}]}
            if "deleteImage" in query:
                assert variables == {"recipe": "recipe-1", "image": "image-1"}
                value["images"] = []
                return {"deleteImage": True}
            if "updateRecipe" in query:
                value["inspirations"] = []
                return {"updateRecipe": {"id": "recipe-1"}}
            if "deleteMyRating" in query:
                value["rating"] = {"average": 0, "count": 0}
                return {"deleteMyRating": {"average": 0, "count": 0, "myRating": None}}
            if "removeRecipeTag" in query:
                return {"removeRecipeTag": True}
            if "deleteRecipe" in query:
                removed["recipe"] = True
                return {"deleteRecipe": True}
            if "deleteTag" in query:
                removed["tag"] = True
                return {"deleteTag": True}
            raise AssertionError(query)
    smoke.cleanup(Fake(), example_manifest())
    assert value["images"] == [] and value["inspirations"] == [] and value["rating"]["count"] == 0
    assert removed["recipe"]


def test_cleanup_retains_recipe_when_other_users_still_have_ratings(monkeypatch):
    value = recipe()
    value["image"] = None
    value["images"] = []
    value["inspirations"] = []
    value["rating"] = {"average": 2, "count": 1}
    monkeypatch.setattr(smoke, "get_recipe", lambda *args: value)
    manifest = example_manifest()
    manifest["tagId"] = None
    manifest["imageId"] = None
    calls = []
    class Fake:
        def graphql(self, query, variables=None, write=False):
            if "tags" in query:
                return {"tags": []}
            if "deleteMyRating" in query:
                calls.append(query)
                return {"deleteMyRating": {"average": 2, "count": 1, "myRating": None}}
            raise AssertionError("recipe must be retained")
    with pytest.raises(smoke.Failure, match="rating cleanup failed"):
        smoke.cleanup(Fake(), manifest)
    assert len(calls) == 1


def test_read_write_failure_retains_separate_manifest(monkeypatch, tmp_path):
    monkeypatch.setattr(smoke, "create_recipe", lambda *args: "temporary-id")
    monkeypatch.setattr(smoke, "wait_propagation", lambda *args: (_ for _ in ()).throw(smoke.Failure("timeout")))
    path = tmp_path / "temporary.json"
    with pytest.raises(smoke.Failure):
        smoke.read_write(None, path)
    assert smoke.load_manifest(path)["recipeId"] == "temporary-id"


def test_read_write_records_reconciled_image_after_lost_upload_response(monkeypatch, tmp_path):
    state = {
        "id": "temporary-id", "name": "", "method": "temporary", "inspirations": [],
        "tags": [], "images": [], "image": None, "rating": {"count": 0, "average": 0},
    }
    monkeypatch.setattr(smoke, "create_recipe", lambda client, name, method, inspirations: state.update(name=name) or state["id"])
    monkeypatch.setattr(smoke, "create_tag", lambda *args: "temporary-tag")
    monkeypatch.setattr(smoke, "wait_propagation", lambda *args: None)
    monkeypatch.setattr(smoke, "get_recipe", lambda *args: state)
    monkeypatch.setattr(smoke, "attach", lambda client, id, tag, add: state.update(tags=[{"id": tag}] if add else []))
    monkeypatch.setattr(smoke, "rate", lambda *args: state.update(rating={"count": 1, "average": 5}))
    def update(client, query, variables):
        if "deleteMyRating" in query:
            state["rating"] = {"average": 0, "count": 0}
            return {"deleteMyRating": {"average": 0, "count": 0, "myRating": None}}
        state.update(variables["value"])
        if state["inspirations"]:
            state["inspirations"] = [{"url": state["inspirations"][0]}]
        return {"updateRecipe": {"id": state["id"]}}
    monkeypatch.setattr(smoke, "mutation", update)
    class Fake:
        def graphql(self, *args, **kwargs):
            state["images"].append({"id": "temporary-image"})
            raise smoke.Failure("upload response lost")
    path = tmp_path / "temporary.json"
    with pytest.raises(smoke.Failure, match="recorded temporary-image for unseed"):
        smoke.read_write(Fake(), path)
    assert smoke.load_manifest(path)["imageId"] == "temporary-image"


def test_successful_read_write_is_separate_and_cleans_up(monkeypatch, tmp_path):
    preserved = example_manifest()
    expected = copy.deepcopy(preserved)
    state = {"id": "temporary", "name": "", "method": "temporary", "inspirations": [], "tags": [], "image": {"url": "/i", "thumbUrl": "/t"}, "rating": {"count": 1, "average": 5}}
    monkeypatch.setattr(smoke, "create_recipe", lambda client, name, method, inspirations: state.update(name=name) or state["id"])
    monkeypatch.setattr(smoke, "create_tag", lambda *args: "temporary-tag")
    monkeypatch.setattr(smoke, "wait_propagation", lambda *args: None)
    monkeypatch.setattr(smoke, "get_recipe", lambda *args: state)
    monkeypatch.setattr(smoke, "attach", lambda client, id, tag, add: state.update(tags=[{"id": tag}] if add else []))
    monkeypatch.setattr(smoke, "rate", lambda *args: None)
    monkeypatch.setattr(smoke, "upload", lambda client, id, on_created: on_created("temporary-image") or {"id": "temporary-image"})
    monkeypatch.setattr(smoke, "image_check", lambda *args: None)
    def update(client, query, variables):
        if "deleteMyRating" in query:
            state["rating"] = {"average": 0, "count": 0}
            return {"deleteMyRating": {"average": 0, "count": 0, "myRating": None}}
        state.update(variables["value"])
        if state["inspirations"]:
            state["inspirations"] = [{"url": state["inspirations"][0]}]
        return {"updateRecipe": {"id": state["id"]}}
    monkeypatch.setattr(smoke, "mutation", update)
    removed = []
    monkeypatch.setattr(smoke, "cleanup", lambda client, manifest: removed.append((manifest["recipeId"], manifest["tagId"])))
    path = tmp_path / "temporary.json"
    smoke.read_write(None, path)
    assert removed == [("temporary", "temporary-tag")]
    assert not path.exists()
    assert preserved == expected


def test_refuse_cross_origin_requests_and_redirects():
    client = smoke.Client("http://traefik")
    with pytest.raises(smoke.Failure, match="cross-origin"):
        client.request("https://example.invalid/image")
    handler = smoke.SafeRedirect()
    from urllib.request import Request
    with pytest.raises(smoke.Failure, match="cross-origin"):
        handler.redirect_request(Request("http://traefik/design/styles.css"), None, 302, "", {}, "http://example.invalid/style.css")
