"""Release-bound, ingress-only smoke verifier."""

import argparse
import json
import os
import re
import signal
import sys
import time
import uuid
from html.parser import HTMLParser
from pathlib import Path
from urllib.error import HTTPError, URLError
from urllib.parse import quote, urljoin, urlsplit
from urllib.request import HTTPRedirectHandler, Request, build_opener


class Failure(Exception):
    pass


class UnexpectedStatus(Failure):
    def __init__(self, path, expected, actual):
        super().__init__(f"{path}: expected HTTP {expected}, got {actual}")
        self.status = actual


def require(condition, message):
    if not condition:
        raise Failure(message)


def string(value):
    return isinstance(value, str) and bool(value.strip())


def integer(value):
    return type(value) is int and value >= 0


def manifest_valid(m, complete=False):
    require(isinstance(m, dict) and type(m.get("version")) is int and m.get("version") == 1, "unsupported manifest version")
    require(set(m) == {"version", "recipeId", "tagId", "imageId", "expected", "complete"}, "malformed manifest")
    require(type(m["complete"]) is bool, "malformed manifest completion")
    for key in ("recipeId", "tagId", "imageId"):
        require(m[key] is None or string(m[key]), "malformed manifest identity")
    expected = m["expected"]
    require(isinstance(expected, dict) and set(expected) == {
        "name", "method", "tagCount", "inspirationCount", "ratingCount", "ratingAverage"
    }, "malformed manifest expectations")
    require(string(expected["name"]) and re.fullmatch(r"Smoke(?:Temporary)?[0-9a-f]{32}", expected["name"]) is not None and string(expected["method"]), "malformed expected recipe")
    require(all(integer(expected[k]) for k in ("tagCount", "inspirationCount", "ratingCount")), "malformed expected counts")
    require(type(expected["ratingAverage"]) in (int, float) and 0 <= expected["ratingAverage"] <= 5, "malformed expected rating")
    if m["complete"]:
        require(string(m["recipeId"]) and string(m["tagId"]) and string(m["imageId"]), "complete manifest lacks identities")
    require(m["recipeId"] is not None or (m["tagId"] is None and m["imageId"] is None), "manifest identities lack recipe")
    if complete:
        require(m["complete"], "manifest is incomplete; use unseed to clean up")
    return m


def load_manifest(path, complete=False):
    try:
        return manifest_valid(json.loads(Path(path).read_text()), complete)
    except (OSError, ValueError) as error:
        raise Failure(f"cannot read manifest: {error}") from error


def save_manifest(path, manifest, create=False):
    manifest_valid(manifest)
    path = Path(path)
    if create:
        # Refuse to overwrite any existing evidence, including symlinks.
        with path.open("x", encoding="utf-8") as file:
            json.dump(manifest, file, indent=2)
            file.write("\n")
            file.flush()
            os.fsync(file.fileno())
        return
    sibling = path.with_name(path.name + ".next")
    with sibling.open("x", encoding="utf-8") as file:
        json.dump(manifest, file, indent=2)
        file.write("\n")
        file.flush()
        os.fsync(file.fileno())
    os.replace(sibling, path)


class SafeRedirect(HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        require(urlsplit(req.full_url)[:2] == urlsplit(newurl)[:2], "cross-origin redirect refused")
        return super().redirect_request(req, fp, code, msg, headers, newurl)


class Client:
    def __init__(self, base, token=None):
        parsed = urlsplit(base)
        require(parsed.scheme in ("http", "https") and bool(parsed.netloc) and parsed.path in ("", "/") and not parsed.query and not parsed.fragment, "invalid ingress base URL")
        self.base = base.rstrip("/") + "/"
        self.token = token
        self.opener = build_opener(SafeRedirect())

    def request(self, path, *, data=None, headers=None, status=200, auth=False):
        url = urljoin(self.base, path)
        require(urlsplit(url)[:2] == urlsplit(self.base)[:2], "cross-origin URL refused")
        headers = dict(headers or {})
        headers["Connection"] = "close"
        if auth:
            require(string(self.token), "SMOKE_OWNER_TOKEN is required")
            headers["Authorization"] = "Bearer " + self.token
        request = Request(url, data=data, headers=headers)
        try:
            with self.opener.open(request, timeout=30) as response:
                body = response.read()
                code, response_headers = response.status, response.headers
        except HTTPError as error:
            code, response_headers, body = error.code, error.headers, error.read()
        except (URLError, OSError) as error:
            raise Failure(f"request failed for {path}: {type(error).__name__}") from error
        if code != status:
            raise UnexpectedStatus(path, status, code)
        return response_headers, body

    def graphql(self, query, variables=None, write=False, upload=False):
        payload = {"query": query, "variables": variables or {}}
        if upload:
            boundary = "smoke-" + uuid.uuid4().hex
            image = Path(__file__).with_name("fixture.jpg").read_bytes()
            parts = []
            for name, value in (("operations", json.dumps(payload).encode()), ("map", b'{"0":["variables.file"]}')):
                parts.append(f'--{boundary}\r\nContent-Disposition: form-data; name="{name}"\r\n\r\n'.encode() + value + b"\r\n")
            parts.append(f'--{boundary}\r\nContent-Disposition: form-data; name="0"; filename="fixture.jpg"\r\nContent-Type: image/jpeg\r\n\r\n'.encode() + image + b"\r\n")
            body = b"".join(parts) + f"--{boundary}--\r\n".encode()
            content_type = "multipart/form-data; boundary=" + boundary
        else:
            body = json.dumps(payload).encode()
            content_type = "application/json"
        _, response = self.request("/graphql", data=body, headers={"Content-Type": content_type}, auth=write)
        try:
            result = json.loads(response)
        except ValueError as error:
            raise Failure("invalid GraphQL JSON") from error
        require(isinstance(result, dict), "invalid GraphQL response")
        if result.get("errors"):
            messages = [
                error.get("message")
                for error in result["errors"]
                if isinstance(error, dict) and string(error.get("message"))
            ]
            raise Failure("GraphQL request returned errors" + (": " + "; ".join(messages) if messages else ""))
        require(isinstance(result.get("data"), dict), "invalid GraphQL response")
        return result["data"]


RECIPE = """query($id: ID!) { recipe(id: $id) { id name method
    image { url thumbUrl } images { id } tags { id category { id name } name }
    inspirations { url } rating { count average } } }"""
SEARCH = """query($options: JSON!) { searchRecipes(options: $options) {
    found recipes { id name } } }"""


def get_recipe(client, recipe_id):
    return client.graphql(RECIPE, {"id": recipe_id})["recipe"]


def search(client, query):
    result = client.graphql(SEARCH, {"options": {"q": query, "query_by": "name", "per_page": 100}})["searchRecipes"]
    require(isinstance(result, dict) and integer(result.get("found")) and isinstance(result.get("recipes"), list), "invalid search result")
    for recipe in result["recipes"]:
        require(isinstance(recipe, dict) and string(recipe.get("id")) and string(recipe.get("name")), "invalid search recipe")
    return result["recipes"]


def validate_recipe(recipe):
    require(isinstance(recipe, dict) and string(recipe.get("id")) and string(recipe.get("name")), "invalid recipe")
    rating = recipe.get("rating")
    require(isinstance(rating, dict) and integer(rating.get("count")), "invalid rating count")
    average = rating.get("average")
    require(type(average) in (float, int) and ((rating["count"] == 0 and average == 0) or (rating["count"] > 0 and 1 <= average <= 5 and average * 2 == int(average * 2))), "invalid rating average")
    require(isinstance(recipe.get("tags"), list) and isinstance(recipe.get("inspirations"), list), "invalid recipe relations")
    for tag in recipe["tags"]:
        require(isinstance(tag, dict) and string(tag.get("id")) and string(tag.get("name")) and isinstance(tag.get("category"), dict) and string(tag["category"].get("id")) and string(tag["category"].get("name")), "invalid recipe tag")
    for link in recipe["inspirations"]:
        require(isinstance(link, dict) and string(link.get("url")), "invalid inspiration")


def image_check(client, image):
    require(isinstance(image, dict), "missing image")
    for key in ("url", "thumbUrl"):
        require(string(image.get(key)), "invalid image URL")
        headers, body = client.request(image[key])
        require(headers.get_content_type().startswith("image/") and bool(body), "invalid image response")


def search_contains(client, recipe_id, name):
    return any(item["id"] == recipe_id for item in search(client, name))


def wait_propagation(client, recipe_id, name):
    deadline = time.monotonic() + 120
    while True:
        found = search_contains(client, recipe_id, name)
        try:
            headers, page = client.request("/recipe/" + quote(recipe_id, safe=""))
            require(headers.get_content_type() == "text/html" and bool(page), "invalid Browse detail")
        except UnexpectedStatus as error:
            if error.status not in (404, 503):
                raise
            page = b""
        if found and name.encode() in page:
            return
        require(time.monotonic() < deadline, "search or Browse propagation timed out")
        time.sleep(2)


def preservation(client, manifest):
    recipe = get_recipe(client, manifest["recipeId"])
    validate_recipe(recipe)
    expected = manifest["expected"]
    require(recipe["id"] == manifest["recipeId"] and recipe["name"] == expected["name"] and recipe["method"] == expected["method"], "preservation recipe mismatch")
    require(len(recipe["tags"]) == expected["tagCount"] and len(recipe["inspirations"]) == expected["inspirationCount"], "preservation relation count mismatch")
    require(recipe["rating"]["count"] == expected["ratingCount"] and recipe["rating"]["average"] == expected["ratingAverage"], "preservation rating mismatch")
    image_check(client, recipe["image"])
    require(search_contains(client, recipe["id"], recipe["name"]), "preservation search mismatch")


class Scripts(HTMLParser):
    def __init__(self):
        super().__init__()
        self.sources = []

    def handle_starttag(self, tag, attrs):
        if tag == "script":
            src = dict(attrs).get("src")
            if src:
                self.sources.append(src)


def frontend(client):
    for path in ("/", "/edit/", "/images/", "/design/"):
        headers, body = client.request(path)
        require(headers.get_content_type() == "text/html" and bool(body), f"invalid HTML at {path}")
        if path == "/design/":
            parser = Scripts()
            html = body.decode("utf-8")
            parser.feed(html)
            parser.sources.extend(re.findall(r"""["']([^"']*sb-manager/runtime[^"']*\.js)["']""", html))
            runtime = [urljoin("/design/", src) for src in parser.sources if "runtime" in src and ".js" in src]
            require(bool(runtime), "Storybook runtime script not referenced")
            headers, body = client.request(runtime[0])
            require(bool(body) and headers.get_content_type() in ("application/javascript", "text/javascript"), "invalid Storybook runtime")
    for path, types in (("/design/styles.css", ("text/css",)), ("/design/components.js", ("application/javascript", "text/javascript"))):
        headers, body = client.request(path)
        require(bool(body) and headers.get_content_type() in types, f"invalid asset at {path}")
    headers, body = client.request("/pwa/manifest.webmanifest")
    try:
        manifest = json.loads(body)
    except ValueError as error:
        raise Failure("invalid PWA manifest") from error
    require(isinstance(manifest, dict) and isinstance(manifest.get("icons"), list) and bool(manifest["icons"]), "PWA icons missing")
    for icon in manifest["icons"]:
        require(isinstance(icon, dict) and string(icon.get("src")), "invalid PWA icon")
        headers, body = client.request(urljoin("/pwa/manifest.webmanifest", icon["src"]))
        require(headers.get_content_type().startswith("image/") and bool(body), "invalid PWA icon response")


def mcp(client, recipe_id):
    headers = {"Content-Type": "application/json", "Accept": "application/json, text/event-stream"}
    def call(message, status=200):
        response_headers, body = client.request("/mcp", data=json.dumps(message).encode(), headers=headers, status=status)
        if not body:
            return response_headers, None
        text = body.decode("utf-8")
        if text.startswith("event:") or text.startswith("data:"):
            text = next((line[5:].strip() for line in text.splitlines() if line.startswith("data:")), "")
        try:
            return response_headers, json.loads(text)
        except ValueError as error:
            raise Failure("invalid MCP response") from error
    response_headers, result = call({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"protocolVersion": "2025-03-26", "capabilities": {}, "clientInfo": {"name": "smoke-test", "version": "1"}}})
    require(isinstance(result, dict) and isinstance(result.get("result"), dict) and string(result["result"].get("protocolVersion")), "MCP initialization failed")
    headers["MCP-Protocol-Version"] = result["result"]["protocolVersion"]
    if response_headers.get("Mcp-Session-Id"):
        headers["Mcp-Session-Id"] = response_headers["Mcp-Session-Id"]
    call({"jsonrpc": "2.0", "method": "notifications/initialized"}, 202)
    if recipe_id:
        _, result = call({"jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": {"name": "get_recipe", "arguments": {"recipeId": recipe_id}}})
        require(isinstance(result, dict) and not result.get("error") and isinstance(result.get("result"), dict) and not result["result"].get("isError"), "MCP get_recipe failed")
        try:
            values = [json.loads(item["text"]) for item in result["result"]["content"] if "text" in item]
        except (KeyError, TypeError, ValueError) as error:
            raise Failure("invalid MCP recipe") from error
        require(any(isinstance(value, dict) and value.get("id") == recipe_id for value in values), "MCP recipe mismatch")


def read_only(client, isolation, manifest=None, frontend_client=None):
    recipes = client.graphql("query { recipes { id name } }")["recipes"]
    require(isinstance(recipes, list), "invalid recipe list")
    for recipe in recipes:
        require(isinstance(recipe, dict) and string(recipe.get("id")) and string(recipe.get("name")), "invalid recipe list item")
    if manifest:
        require(bool(recipes), "seeded verification found no recipes")
    categories = client.graphql("query { tagCategories { id name } tags { id name category { id name } } }")
    require(isinstance(categories.get("tagCategories"), list) and isinstance(categories.get("tags"), list), "invalid tag inventory")
    for category in categories["tagCategories"]:
        require(isinstance(category, dict) and string(category.get("id")) and string(category.get("name")), "invalid category")
    for tag in categories["tags"]:
        require(isinstance(tag, dict) and string(tag.get("id")) and string(tag.get("name")) and isinstance(tag.get("category"), dict) and string(tag["category"].get("id")) and string(tag["category"].get("name")), "invalid tag")
    search(client, "*")
    candidates = recipes[:100]
    image_found = False
    tag_found = False
    inspiration_found = False
    populated_rating_found = False
    first_recipe_id = None
    for entry in candidates:
        recipe = get_recipe(client, entry["id"])
        validate_recipe(recipe)
        first_recipe_id = first_recipe_id or entry["id"]
        tag_found = tag_found or bool(recipe["tags"])
        inspiration_found = inspiration_found or bool(recipe["inspirations"])
        populated_rating_found = populated_rating_found or recipe["rating"]["count"] > 0
        if not image_found and recipe["image"] is not None:
            image_check(client, recipe["image"])
            image_found = True
        if image_found and tag_found and inspiration_found and populated_rating_found:
            break
    if recipes:
        detail_client = frontend_client or client
        headers, body = detail_client.request("/recipe/" + quote(first_recipe_id, safe=""))
        require(headers.get_content_type() == "text/html" and bool(body), "invalid Browse detail")
        if not tag_found:
            print("NOT EXERCISED: recipe tags (no tagged recipe)")
        if not inspiration_found:
            print("NOT EXERCISED: recipe inspirations (none available)")
        if not populated_rating_found:
            print("NOT EXERCISED: populated ratings (no rated recipe)")
    else:
        print("NOT EXERCISED: recipe detail, ratings, relations, Browse detail and MCP recipe (no recipes)")
    if not image_found:
        print("NOT EXERCISED: image and thumbnail (no image-bearing recipe)")
    if manifest:
        preservation(client, manifest)
    frontend(frontend_client or client)
    mcp(client, first_recipe_id)
    for path in ("/api/rawdata", "/api/http/routers", "/api/http/services", "/api/http/middlewares", "/dashboard/", "/oauth2/auth", "/recipes", "/ratings", "/inspirations", "/tags", "/search/reindex", "/varz", "/jsz", "/collections", "/metrics", "/healthz", "/api/v1/namespaces"):
        isolation.request(path, status=404)


def mutation(client, query, variables):
    return client.graphql(query, variables, write=True)


def create_recipe(client, name, method, inspirations):
    value = {"name": name, "method": method}
    if inspirations:
        value["inspirations"] = inspirations
    data = mutation(client, "mutation($value: RecipeInput!) { createRecipe(value: $value) { id } }", {"value": value})
    recipe = data.get("createRecipe")
    require(isinstance(recipe, dict) and string(recipe.get("id")), "create recipe failed")
    print("Created verifier recipe:", recipe["id"], flush=True)
    return recipe["id"]


def create_tag(client, name):
    categories = client.graphql("query { tagCategories { id } }")["tagCategories"]
    require(isinstance(categories, list) and bool(categories) and isinstance(categories[0], dict) and string(categories[0].get("id")), "no available tag category")
    tag = mutation(client, "mutation($category: ID!, $name: String!) { createTag(category: $category, name: $name) { id } }", {"category": categories[0]["id"], "name": name}).get("createTag")
    require(isinstance(tag, dict) and string(tag.get("id")), "create tag failed")
    print("Created verifier tag:", tag["id"], flush=True)
    return tag["id"]


def attach(client, recipe_id, tag_id, add):
    field = "addRecipeTag" if add else "removeRecipeTag"
    result = mutation(client, f"mutation($recipe: ID!, $tag: ID!) {{ {field}(recipeId: $recipe, tagId: $tag) }}", {"recipe": recipe_id, "tag": tag_id})
    require(result.get(field) is True, f"{field} failed")


def rate(client, recipe_id, rating):
    result = mutation(client, "mutation($id: ID!, $rating: Int!) { rate(id: $id, rating: $rating) { count average } }", {"id": recipe_id, "rating": rating})["rate"]
    require(isinstance(result, dict) and result.get("count") == 1 and result.get("average") == rating, "rating write mismatch")


def recipe_image_ids(recipe):
    require(isinstance(recipe, dict) and isinstance(recipe.get("images"), list), "cannot inspect recipe images")
    require(all(isinstance(image, dict) and string(image.get("id")) for image in recipe["images"]), "cannot inspect recipe image identities")
    return {image["id"] for image in recipe["images"]}


def upload(client, recipe_id, on_created=None):
    before = recipe_image_ids(get_recipe(client, recipe_id))
    try:
        result = client.graphql("mutation($id: ID!, $file: Upload!) { addImage(recipeId: $id, file: $file) { id url thumbUrl } }", {"id": recipe_id, "file": None}, write=True, upload=True)
        image = result.get("addImage")
        require(isinstance(image, dict) and string(image.get("id")), "upload image failed")
    except Failure as error:
        try:
            after = recipe_image_ids(get_recipe(client, recipe_id))
        except Failure as reconcile_error:
            raise Failure(f"image upload response was lost and could not be reconciled: {reconcile_error}") from error
        added = after - before
        if len(added) == 1:
            image_id = next(iter(added))
            if on_created:
                on_created(image_id)
            raise Failure(f"image upload response was lost; recorded {image_id} for unseed") from error
        if added:
            raise Failure("image upload response was lost and multiple new images prevent safe reconciliation") from error
        raise
    if on_created:
        on_created(image["id"])
    return image


def seed(client, path):
    name = "Smoke" + uuid.uuid4().hex
    method = "release preservation fixture"
    manifest = {"version": 1, "recipeId": None, "tagId": None, "imageId": None, "complete": False, "expected": {"name": name, "method": method, "tagCount": 1, "inspirationCount": 1, "ratingCount": 1, "ratingAverage": 5}}
    save_manifest(path, manifest, create=True)
    manifest["recipeId"] = create_recipe(client, name, method, [])
    save_manifest(path, manifest)
    mutation(client, "mutation($id: ID!, $value: RecipeInput!) { updateRecipe(id: $id, value: $value) { id } }", {"id": manifest["recipeId"], "value": {"inspirations": ["https://smoke.invalid/" + name]}})
    manifest["tagId"] = create_tag(client, name)
    save_manifest(path, manifest)
    attach(client, manifest["recipeId"], manifest["tagId"], True)
    rate(client, manifest["recipeId"], 5)
    def record_image(image_id):
        manifest["imageId"] = image_id
        save_manifest(path, manifest)
    image = upload(client, manifest["recipeId"], record_image)
    image_check(client, image)
    wait_propagation(client, manifest["recipeId"], name)
    preservation(client, manifest)
    manifest["complete"] = True
    save_manifest(path, manifest)


def cleanup(client, manifest):
    recipe_id, tag_id, image_id = manifest["recipeId"], manifest["tagId"], manifest["imageId"]
    name = manifest["expected"]["name"]
    if not recipe_id:
        recipes = client.graphql("query { recipes { id name } }")["recipes"]
        require(isinstance(recipes, list), "cannot inspect recipes for cleanup")
        require(not any(isinstance(item, dict) and item.get("name") == name for item in recipes), "unidentified recipe retained for investigation")
    recipe = get_recipe(client, recipe_id) if recipe_id else None
    valid_names = {name}
    if name.startswith("SmokeTemporary"):
        valid_names.add(name + "Updated")
    require(recipe is None or (isinstance(recipe, dict) and recipe.get("id") == recipe_id and recipe.get("name") in valid_names), "refusing to delete recipe not owned by this manifest")
    tags = client.graphql("query { tags { id name } }")["tags"]
    require(isinstance(tags, list) and all(isinstance(tag, dict) and string(tag.get("id")) and string(tag.get("name")) for tag in tags), "cannot inspect tags for cleanup")
    owned_tag = next((tag for tag in tags if tag["id"] == tag_id), None)
    require(owned_tag is None or owned_tag["name"] == name, "refusing to delete tag not owned by this manifest")
    require(tag_id is not None or not any(tag["name"] == name for tag in tags), "unidentified tag retained for investigation")
    if recipe is not None:
        require(isinstance(recipe.get("images"), list) and all(isinstance(image, dict) and string(image.get("id")) for image in recipe["images"]), "cannot inspect recipe images")
        if image_id and any(image["id"] == image_id for image in recipe["images"]):
            result = mutation(client, "mutation($recipe: ID!, $image: ID!) { deleteImage(recipeId: $recipe, imageId: $image) }", {"recipe": recipe_id, "image": image_id})
            require(result.get("deleteImage") is True, "image cleanup failed")
            recipe = get_recipe(client, recipe_id)
            require(isinstance(recipe, dict) and isinstance(recipe.get("images"), list) and not any(image.get("id") == image_id for image in recipe["images"]), "image cleanup incomplete")
        require(not recipe["images"], "unidentified recipe images retained for investigation")
        if recipe.get("inspirations"):
            mutation(client, "mutation($id: ID!, $value: RecipeInput!) { updateRecipe(id: $id, value: $value) { id } }", {"id": recipe_id, "value": {"inspirations": []}})
            recipe = get_recipe(client, recipe_id)
            require(isinstance(recipe, dict) and recipe.get("inspirations") == [], "inspiration cleanup incomplete")
        rating = mutation(client, "mutation($id: ID!) { deleteMyRating(id: $id) { average count myRating } }", {"id": recipe_id}).get("deleteMyRating")
        require(isinstance(rating, dict) and rating.get("count") == 0 and rating.get("average") == 0 and rating.get("myRating") is None, "rating cleanup failed; recipe retained")
        recipe = get_recipe(client, recipe_id)
        require(isinstance(recipe, dict) and isinstance(recipe.get("rating"), dict) and recipe["rating"].get("count") == 0, "rating cleanup incomplete")
        if tag_id:
            detached = mutation(client, "mutation($recipe: ID!, $tag: ID!) { removeRecipeTag(recipeId: $recipe, tagId: $tag) }", {"recipe": recipe_id, "tag": tag_id})
            require(detached.get("removeRecipeTag") is True, "tag detach before recipe cleanup failed")
        result = mutation(client, "mutation($id: ID!) { deleteRecipe(id: $id) }", {"id": recipe_id})
        require(result.get("deleteRecipe") is True and get_recipe(client, recipe_id) is None, "recipe cleanup incomplete")
    if owned_tag:
        result = mutation(client, "mutation($id: ID!) { deleteTag(id: $id) }", {"id": tag_id})
        require(result.get("deleteTag") is True, "tag cleanup failed")
        tags = client.graphql("query { tags { id } }")["tags"]
        require(isinstance(tags, list) and not any(tag.get("id") == tag_id for tag in tags), "tag cleanup incomplete")


def read_write(client, path=None):
    name = "SmokeTemporary" + uuid.uuid4().hex
    path = path or f"smoke-write-{uuid.uuid4().hex}.json"
    manifest = {"version": 1, "recipeId": None, "tagId": None, "imageId": None, "complete": False, "expected": {"name": name, "method": "temporary", "tagCount": 0, "inspirationCount": 0, "ratingCount": 0, "ratingAverage": 0}}
    save_manifest(path, manifest, create=True)
    print("Temporary fixture manifest:", path, flush=True)
    recipe_id = create_recipe(client, name, "temporary", [])
    manifest["recipeId"] = recipe_id
    save_manifest(path, manifest)
    wait_propagation(client, recipe_id, name)
    recipe = get_recipe(client, recipe_id)
    require(recipe is not None and recipe["name"] == name and recipe["method"] == "temporary", "temporary recipe create mismatch")
    changed = name + "Updated"
    url = "https://smoke.invalid/" + name
    mutation(client, "mutation($id: ID!, $value: RecipeInput!) { updateRecipe(id: $id, value: $value) { id } }", {"id": recipe_id, "value": {"name": changed, "method": "updated", "inspirations": [url]}})
    recipe = get_recipe(client, recipe_id)
    require(recipe["name"] == changed and recipe["method"] == "updated" and [item["url"] for item in recipe["inspirations"]] == [url], "temporary recipe update mismatch")
    wait_propagation(client, recipe_id, changed)
    tag_id = create_tag(client, name)
    manifest["tagId"] = tag_id
    save_manifest(path, manifest)
    attach(client, recipe_id, tag_id, True)
    require(any(tag["id"] == tag_id for tag in get_recipe(client, recipe_id)["tags"]), "tag attach mismatch")
    attach(client, recipe_id, tag_id, False)
    require(not any(tag["id"] == tag_id for tag in get_recipe(client, recipe_id)["tags"]), "tag detach mismatch")
    rate(client, recipe_id, 2)
    rate(client, recipe_id, 5)
    require(get_recipe(client, recipe_id)["rating"]["average"] == 5 and get_recipe(client, recipe_id)["rating"]["count"] == 1, "rating read mismatch")
    rating = mutation(client, "mutation($id: ID!) { deleteMyRating(id: $id) { average count myRating } }", {"id": recipe_id}).get("deleteMyRating")
    require(isinstance(rating, dict) and rating.get("average") == 0 and rating.get("count") == 0 and rating.get("myRating") is None, "rating delete mismatch")
    require(get_recipe(client, recipe_id)["rating"] == {"count": 0, "average": 0}, "rating delete read mismatch")
    def record_image(image_id):
        manifest["imageId"] = image_id
        save_manifest(path, manifest)
    image = upload(client, recipe_id, record_image)
    image_check(client, image)
    image_check(client, get_recipe(client, recipe_id)["image"])
    mutation(client, "mutation($id: ID!, $value: RecipeInput!) { updateRecipe(id: $id, value: $value) { id } }", {"id": recipe_id, "value": {"inspirations": []}})
    require(get_recipe(client, recipe_id)["inspirations"] == [], "inspiration removal mismatch")
    cleanup(client, manifest)
    Path(path).unlink()


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("command", choices=("read-only", "seed", "read-write", "unseed"))
    parser.add_argument("--manifest")
    args = parser.parse_args(argv)
    if args.command in ("seed", "unseed") and not args.manifest:
        parser.error("--manifest is required for seed and unseed")
    # Read-only must not even inspect the token environment variable.
    token = None if args.command == "read-only" else os.environ.get("SMOKE_OWNER_TOKEN")
    if args.command != "read-only":
        require(string(token) and bool(re.fullmatch(r"[A-Za-z0-9._~+/-]+=*", token)), "SMOKE_OWNER_TOKEN is required and must be a bearer token")
    client = Client(os.environ.get("SMOKE_BASE_URL", "http://traefik"), token)
    if args.command == "read-only":
        manifest = load_manifest(args.manifest, complete=True) if args.manifest else None
        read_only(
            client,
            Client(os.environ.get("SMOKE_ISOLATION_URL", "http://traefik")),
            manifest,
            Client(os.environ.get("SMOKE_FRONTEND_URL", os.environ.get("SMOKE_BASE_URL", "http://traefik"))),
        )
    elif args.command == "seed":
        seed(client, args.manifest)
    elif args.command == "unseed":
        cleanup(client, load_manifest(args.manifest))
    else:
        read_write(client, args.manifest)
    print(f"{args.command}: passed")


if __name__ == "__main__":
    signal.signal(signal.SIGTERM, lambda _signum, _frame: sys.exit(143))
    try:
        main()
    except (Failure, OSError, KeyError, TypeError, ValueError) as error:
        print(f"smoke-test failed: {error}", file=sys.stderr)
        sys.exit(1)
