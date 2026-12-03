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
    monkeypatch.setattr(smoke.os, "environ", Env(SMOKE_OWNER_TOKEN="secret"))
    calls = []
    monkeypatch.setattr(smoke, "read_only", lambda client, isolation, manifest: calls.append((client, isolation, manifest)))
    smoke.main(["read-only"])
    assert len(calls) == 1
    assert calls[0][0].token is None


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


def test_cleanup_only_manifest_ids_and_repeatable(monkeypatch):
    objects = {"recipes": {"recipe-1", "other"}, "tags": {"tag-1", "other"}}
    monkeypatch.setattr(smoke, "get_recipe", lambda client, id: {"id": id, "name": "Smoke" + "a" * 32, "images": [], "inspirations": [], "rating": {"count": 0}} if id in objects["recipes"] else None)
    class Fake:
        def graphql(self, query, variables=None, write=False):
            if "tags" in query:
                return {"tags": [{"id": id, "name": "Smoke" + "a" * 32 if id == "tag-1" else "other"} for id in objects["tags"]]}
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


def test_cleanup_removes_image_and_inspiration_but_retains_rated_recipe(monkeypatch):
    value = recipe()
    monkeypatch.setattr(smoke, "get_recipe", lambda *args: value)
    class Fake:
        def graphql(self, query, variables=None, write=False):
            if "tags" in query:
                return {"tags": [{"id": "tag-1", "name": value["name"]}]}
            if "deleteImage" in query:
                assert variables == {"recipe": "recipe-1", "image": "image-1"}
                value["images"] = []
                return {"deleteImage": True}
            if "updateRecipe" in query:
                value["inspirations"] = []
                return {"updateRecipe": {"id": "recipe-1"}}
            raise AssertionError("recipe and tag must be retained")
    with pytest.raises(smoke.Failure, match="rating cleanup unavailable"):
        smoke.cleanup(Fake(), example_manifest())
    assert value["images"] == [] and value["inspirations"] == []


def test_read_write_failure_retains_separate_manifest(monkeypatch, tmp_path):
    monkeypatch.setattr(smoke, "create_recipe", lambda *args: "temporary-id")
    monkeypatch.setattr(smoke, "wait_propagation", lambda *args: (_ for _ in ()).throw(smoke.Failure("timeout")))
    path = tmp_path / "temporary.json"
    with pytest.raises(smoke.Failure):
        smoke.read_write(None, path)
    assert smoke.load_manifest(path)["recipeId"] == "temporary-id"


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
    monkeypatch.setattr(smoke, "upload", lambda *args: {"id": "temporary-image"})
    monkeypatch.setattr(smoke, "image_check", lambda *args: None)
    def update(client, query, variables):
        state.update(variables["value"])
        if state["inspirations"]:
            state["inspirations"] = [{"url": state["inspirations"][0]}]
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
