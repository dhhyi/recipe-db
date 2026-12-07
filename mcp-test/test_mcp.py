import datetime
import json
import os
import socket
import time
import uuid
from contextlib import asynccontextmanager
from urllib.parse import urljoin

import anyio
import httpx
import httpx2
import pytest
from mcp import Client
from mcp.client.streamable_http import streamable_http_client

MCP_URL = os.environ.get("MCP_URL", "http://traefik/mcp")
FIXTURE_API = os.environ.get("FIXTURE_API", "http://fixtures/mcp-test-fixture")
REST_API = os.environ.get("REST_API", "http://traefik:3000")
MCP_API_TOKEN = os.environ.get("MCP_API_TOKEN")
AUTH_TOKENS = json.loads(os.environ.get("E2E_AUTH_TOKENS", "{}"))
MCP_REQUEST_TIMEOUT = 30
MCP_SESSION_TIMEOUT_SECONDS = 60
# Traefik keep-alive race, see #368.
TRAEFIK_HEADERS = {"Connection": "close"}


def test_real_listeners_separate_health_and_h2c():
    with httpx.Client(trust_env=False, timeout=5) as client:
        assert client.get("http://mcp:5000/health").status_code == 200
        assert client.post("http://mcp:5000/mcp").status_code == 404
        try:
            response = client.get("http://mcp:5001/health")
        except httpx.RemoteProtocolError:
            pass
        else:
            assert response.status_code in (400, 505)


def test_testing_head_availability_probe_is_empty():
    response = httpx.head(MCP_URL, headers=TRAEFIK_HEADERS, timeout=1)
    assert response.status_code == 204
    assert response.content == b""


@pytest.fixture(scope="session", autouse=True)
def fixture_server_ready():
    with httpx.Client(headers=TRAEFIK_HEADERS, timeout=1) as client:
        for method, url, kwargs in (
            ("GET", f"{FIXTURE_API}/test.jpg", {}),
            (
                "POST",
                MCP_URL,
                {
                    "headers": {"Accept": "application/json, text/event-stream"},
                    "json": {
                        "jsonrpc": "2.0",
                        "id": 1,
                        "method": "initialize",
                        "params": {
                            "protocolVersion": "2025-03-26",
                            "capabilities": {},
                            "clientInfo": {"name": "readiness", "version": "1"},
                        },
                    },
                },
            ),
        ):
            deadline = time.monotonic() + 30
            last_error = None
            while time.monotonic() < deadline:
                try:
                    response = client.request(method, url, **kwargs)
                    if response.is_success:
                        break
                    last_error = f"HTTP {response.status_code}"
                except httpx.RequestError as error:
                    last_error = str(error)
                time.sleep(0.2)
            else:
                pytest.fail(f"{url} did not become ready within 30 seconds: {last_error}")


@asynccontextmanager
async def mcp_session(authenticated=True, account="owner"):
    with anyio.fail_after(MCP_SESSION_TIMEOUT_SECONDS):
        headers = dict(TRAEFIK_HEADERS)
        if authenticated:
            token = AUTH_TOKENS.get(account)
            if not token and account == "owner":
                token = MCP_API_TOKEN
            if not token:
                pytest.fail("E2E_AUTH_TOKENS with owner/memberOne/memberTwo is required")
            headers["Authorization"] = "Bearer " + token
        async with httpx2.AsyncClient(
            headers=headers, timeout=httpx2.Timeout(10, read=MCP_REQUEST_TIMEOUT)
        ) as http_client:
            async with Client(
                streamable_http_client(MCP_URL, http_client=http_client),
                mode="2026-07-28",
                read_timeout_seconds=MCP_REQUEST_TIMEOUT,
            ) as session:
                yield session


@pytest.mark.parametrize("stall", ["response", "cleanup"])
async def test_mcp_session_deadline_bounds_response_and_cleanup(monkeypatch, stall):
    @asynccontextmanager
    async def client(*args, **kwargs):
        if stall == "response":
            await anyio.sleep_forever()
        yield object()
        if stall == "cleanup":
            await anyio.sleep_forever()

    monkeypatch.setitem(globals(), "Client", client)
    monkeypatch.setitem(globals(), "MCP_SESSION_TIMEOUT_SECONDS", 0.05)

    started = time.monotonic()
    with pytest.raises(TimeoutError):
        async with mcp_session(authenticated=False):
            pass
    assert time.monotonic() - started < 2


async def test_repeated_stateless_sessions_deliver_tool_responses():
    for _ in range(200):
        async with mcp_session(authenticated=False) as session:
            schema = await session.call_tool("get_recipe_schema", {})
            assert schema.is_error is False
            assert "addRecipe" in json.loads(schema.content[0].text)
            tools = await session.list_tools()
            assert "list_recipes" in {tool.name for tool in tools.tools}


async def create_recipe(session, name):
    result = await session.call_tool("add_recipe", {"recipeJson": json.dumps({"name": name})})
    return json.loads(result.content[0].text)["id"]


async def test_lists_exactly_the_expected_tools():
    async with mcp_session() as session:
        tools = await session.list_tools()
        names = {tool.name for tool in tools.tools}
        assert names == {
            "get_recipe_schema",
            "add_recipe",
            "add_rating",
            "list_recipes",
            "search_recipes",
            "get_search_schema",
            "search_recipes_advanced",
            "get_recipe",
            "change_recipe",
            "add_recipe_image",
            "delete_recipe_image",
            "reorder_recipe_images",
            "list_tag_categories",
            "list_tags",
            "create_tag",
            "delete_tag",
            "change_recipe_tags",
        }


async def test_image_collection_tools_and_import_guidance_are_discoverable():
    async with mcp_session(authenticated=False) as session:
        tools = {tool.name: tool for tool in (await session.list_tools()).tools}
        tool = tools["add_recipe_image"]
        description = tool.description.lower()
        for guidance in (
            "direct http(s) image url",
            "without browser authentication",
            "file/browser access and http upload",
            "do not invent missing capabilities",
            "claim success from hosting alone",
            "user permission",
            "rights to share",
            "unlisted urls are not private",
            "never browser cookies, mcp credentials",
            "https://tmpfiles.org/api/v1/upload",
            "multipart 'file' and 'expire=3600'",
            "actual download link",
            "never guess a '/dl/'",
            "verify the added image in 'get_recipe'",
            "check state before retrying",
            "first (default) image without replacing",
        ):
            assert guidance in description
        assert set(tool.input_schema["required"]) == {"recipeId", "imageUrl"}
        parameter = tool.input_schema["properties"]["imageUrl"]["description"]
        assert "not a local path or sharing page" in parameter
        delete = tools["delete_recipe_image"]
        assert set(delete.input_schema["required"]) == {"recipeId", "imageId"}
        assert "stable ID" in delete.description and "false if already absent" in delete.description
        reorder = tools["reorder_recipe_images"]
        assert set(reorder.input_schema["required"]) == {"recipeId", "imageIds"}
        assert reorder.input_schema["properties"]["imageIds"]["type"] == "array"
        assert reorder.input_schema["properties"]["imageIds"]["items"]["type"] == "string"
        assert "complete image order" in reorder.description
        assert "first image is the default" in reorder.description
        assert "ordered images" in tools["get_recipe"].description
        for name in ("get_recipe_schema", "add_recipe", "change_recipe"):
            assert "imageUrl" not in tools[name].description


async def test_tag_tools_describe_categories_and_optional_bulk_lists():
    async with mcp_session() as session:
        tools = {tool.name: tool for tool in (await session.list_tools()).tools}
        for name in ("list_tags", "create_tag"):
            category_schema = tools[name].input_schema["properties"]["category"]
            assert "enum" not in category_schema
            assert "string" in category_schema["type"]
            assert "list_tag_categories" in tools[name].description
            assert "list_tag_categories" in category_schema["description"]
        assert "category" not in tools["list_tags"].input_schema.get("required", [])
        assert "category" in tools["create_tag"].input_schema["required"]
        change_schema = tools["change_recipe_tags"].input_schema
        assert "addTagIds" not in change_schema.get("required", [])
        assert "removeTagIds" not in change_schema.get("required", [])
        assert "collision" in tools["create_tag"].description.lower()
        assert "null" in tools["change_recipe_tags"].description.lower()
        assert "duplicates within an array are deduplicated" in tools["change_recipe_tags"].description.lower()


async def test_tag_category_discovery_and_inventory_create_collision_and_delete():
    async with mcp_session() as session:
        categories_result = await session.call_tool("list_tag_categories", {})
        assert categories_result.is_error is False
        categories = json.loads(categories_result.content[0].text)
        expected = [
            {"id": "cuisine", "name": "Küche", "color": "#93c5fd"},
            {"id": "dietary-style", "name": "Ernährungsweise", "color": "#86efac"},
            {"id": "course", "name": "Gang", "color": "#d8b4fe"},
            {"id": "other", "name": "Sonstiges", "color": "#9ca3af"},
        ]
        assert [category for category in categories if category["id"] in {c["id"] for c in expected}] == expected

        name = f"Tag {uuid.uuid4()}"
        created = await session.call_tool(
            "create_tag", {"category": "cuisine", "name": name}
        )
        tag = json.loads(created.content[0].text)
        assert tag["category"] == expected[0]
        assert tag["name"] == name

        listed = await session.call_tool("list_tags", {"category": "cuisine"})
        assert tag in json.loads(listed.content[0].text)
        listed_all = await session.call_tool("list_tags", {})
        assert tag in json.loads(listed_all.content[0].text)
        other_tags = await session.call_tool("list_tags", {"category": "other"})
        assert tag not in json.loads(other_tags.content[0].text)

        collision = await session.call_tool(
            "create_tag", {"category": "cuisine", "name": name}
        )
        assert collision.is_error is True
        assert "tag-collision" in collision.content[0].text

        deleted = await session.call_tool("delete_tag", {"tagId": tag["id"]})
        assert json.loads(deleted.content[0].text) == {"deleted": True}


async def test_invalid_category_errors_are_forwarded():
    async with mcp_session() as session:
        for tool, arguments in (
            ("list_tags", {"category": "not-a-category"}),
            ("create_tag", {"category": "not-a-category", "name": "Invalid category"}),
        ):
            result = await session.call_tool(tool, arguments)
            assert result.is_error is True
            assert "invalid-category" in result.content[0].text


async def test_non_owner_cannot_create_tags():
    name = f"Denied Tag {uuid.uuid4()}"
    async with mcp_session(account="memberOne") as session:
        denied = await session.call_tool(
            "create_tag", {"category": "cuisine", "name": name}
        )
        assert denied.is_error is True
        assert "forbidden" in denied.content[0].text

    async with mcp_session() as session:
        listed = await session.call_tool("list_tags", {"category": "cuisine"})
        assert all(tag["name"] != name for tag in json.loads(listed.content[0].text))


@pytest.mark.parametrize("field", ["addTagIds", "removeTagIds"])
async def test_change_recipe_tags_rejects_explicit_null(field):
    async with mcp_session() as session:
        recipe_id = await create_recipe(session, "Null tag list")
        result = await session.call_tool(
            "change_recipe_tags", {"recipeId": recipe_id, field: None}
        )
        assert result.is_error is True
        assert "invalid-tag-id-list" in result.content[0].text
        assert f'"argumentName":"{field}"' in result.content[0].text
        assert "(status: 400)" in result.content[0].text
        recipe = json.loads(
            (await session.call_tool("get_recipe", {"recipeId": recipe_id})).content[0].text
        )
        assert recipe["tags"] == []


async def test_change_recipe_tags_bulk_and_get_recipe_includes_tags():
    async with mcp_session() as session:
        recipe_id = await create_recipe(session, "Tagged Recipe")
        empty = await session.call_tool("change_recipe_tags", {"recipeId": recipe_id})
        assert empty.is_error is False
        assert json.loads(empty.content[0].text) == []
        explicit_empty = await session.call_tool(
            "change_recipe_tags", {"recipeId": recipe_id, "addTagIds": [], "removeTagIds": []}
        )
        assert explicit_empty.is_error is False
        assert json.loads(explicit_empty.content[0].text) == []
        tags = []
        for category, name in [
            ("cuisine", f"Bulk A {uuid.uuid4()}"),
            ("course", f"Bulk B {uuid.uuid4()}"),
            ("other", f"Bulk C {uuid.uuid4()}"),
        ]:
            result = await session.call_tool(
                "create_tag", {"category": category, "name": name}
            )
            tags.append(json.loads(result.content[0].text))

        changed = await session.call_tool(
            "change_recipe_tags",
            {
                "recipeId": recipe_id,
                "addTagIds": [tag["id"] for tag in tags] + [tags[0]["id"]],
            },
        )
        assert {tag["id"]: tag for tag in json.loads(changed.content[0].text)} == {
            tag["id"]: tag for tag in tags
        }

        recipe = json.loads(
            (await session.call_tool("get_recipe", {"recipeId": recipe_id})).content[0].text
        )
        assert {tag["id"]: tag for tag in recipe["tags"]} == {
            tag["id"]: tag for tag in tags
        }

        removed = await session.call_tool(
            "change_recipe_tags",
            {"recipeId": recipe_id, "removeTagIds": [tags[0]["id"]]},
        )
        assert [tag["id"] for tag in json.loads(removed.content[0].text)] == [
            tags[1]["id"],
            tags[2]["id"],
        ]


async def test_get_recipe_schema_describes_name_as_required_for_add_recipe():
    async with mcp_session() as session:
        result = await session.call_tool("get_recipe_schema", {})
        schema = json.loads(result.content[0].text)
        assert schema["addRecipe"]["required"] == ["name"]
        assert "required" not in schema["changeRecipe"]
        for recipe_schema in schema.values():
            assert "imageUrl" not in recipe_schema["properties"]
            ingredient_schema = recipe_schema["properties"]["ingredients"]["items"]
            assert set(ingredient_schema["properties"]["amount"]["type"]) == {"string", "null"}
            assert "amount" not in ingredient_schema.get("required", [])

async def test_tool_argument_schemas_are_enforced_before_invocation():
    async with mcp_session() as session:
        tools = await session.list_tools()
        rating = next(tool for tool in tools.tools if tool.name == "add_rating")
        assert rating.input_schema["properties"]["rating"]["type"] == "integer"
        assert rating.input_schema["properties"]["rating"]["enum"] == [1, 2, 3, 4, 5]
        search = next(tool for tool in tools.tools if tool.name == "search_recipes")
        assert search.input_schema["required"] == ["query"]
        assert search.input_schema["properties"]["page"]["minimum"] == 1
        assert all(text in search.description.lower() for text in ("20", "page", "eventually consistent", "get_recipe"))

        for tool, arguments, expected in (
            ("add_recipe", {}, ("recipeJson", "required")),
            ("get_recipe", {"recipeId": 42}, ("recipeId", "string")),
            ("search_recipes", {}, ("query", "required")),
            ("search_recipes", {"query": "", "page": 0}, ("page",)),
            ("search_recipes", {"query": "", "page": 1.5}, ("page", "integer")),
            ("change_recipe", {"recipeId": "id"}, ("recipeJson", "required")),
            ("add_rating", {"recipeId": "id", "rating": 6}, ("rating", "1", "2", "3", "4", "5")),
            ("add_rating", {"recipeId": "id", "rating": "3"}, ("rating", "integer", "1", "2", "3", "4", "5")),
        ):
            result = await session.call_tool(tool, arguments)
            assert result.is_error is True
            message = result.content[0].text.lower()
            assert all(item.lower() in message for item in expected), message

async def test_extra_tool_arguments_follow_the_advertised_schema():
    async with mcp_session() as session:
        tools = await session.list_tools()
        tool = next(tool for tool in tools.tools if tool.name == "list_recipes")
        assert tool.input_schema.get("additionalProperties", True) is True
        result = await session.call_tool("list_recipes", {"extra": "ignored"})
        assert result.is_error is False, result.content


async def test_add_recipe_without_an_api_token_is_rejected():
    async with mcp_session(authenticated=False) as session:
        result = await session.call_tool(
            "add_recipe", {"recipeJson": json.dumps({"name": "Unauthenticated Recipe"})}
        )
        assert result.is_error is True
        assert "authentication-required" in result.content[0].text.lower()


async def test_add_recipe_with_valid_json_creates_a_recipe():
    async with mcp_session() as session:
        result = await session.call_tool(
            "add_recipe", {"recipeJson": json.dumps({"name": "Rice Pudding"})}
        )
        payload = json.loads(result.content[0].text)
        assert payload["id"]
        assert payload["name"] == "Rice Pudding"


async def test_add_recipe_without_a_name_fails_schema_validation():
    async with mcp_session() as session:
        result = await session.call_tool("add_recipe", {"recipeJson": json.dumps({"method": "Mix"})})
        assert result.is_error is True
        assert "validation" in result.content[0].text.lower()


async def test_add_recipe_rejects_image_url_without_creating_a_recipe():
    async with mcp_session() as session:
        name = f"Rejected recipe {uuid.uuid4()}"
        result = await session.call_tool(
            "add_recipe",
            {"recipeJson": json.dumps({"name": name, "imageUrl": f"{FIXTURE_API}/test.jpg"})},
        )
        assert result.is_error is True
        assert "schema validation" in result.content[0].text
        assert "imageUrl" in result.content[0].text
        assert "not allowed" in result.content[0].text.lower()
        recipes = await session.call_tool("list_recipes", {})
        assert not any(recipe["name"] == name for recipe in json.loads(recipes.content[0].text))


async def test_recipe_tools_report_malformed_json_as_tool_errors():
    async with mcp_session() as session:
        recipe_id = await create_recipe(session, "Malformed JSON sentinel")
        for tool, arguments in (
            ("add_recipe", {}),
            ("change_recipe", {"recipeId": recipe_id}),
        ):
            result = await session.call_tool(tool, {**arguments, "recipeJson": "{"})
            assert result.is_error is True
            assert "Invalid JSON" in result.content[0].text


async def test_recipe_tools_preserve_ingredient_amounts():
    ingredients_json = (
        '[{"name":"integer","amount":"2"},'
        '{"name":"fraction","amount":"0.5"},'
        '{"name":"precise","amount":"12345678901234567890.12300"},'
        '{"name":"exponent","amount":"1.20e-3"},'
        '{"name":"text","amount":"a pinch"},'
        '{"name":"omitted"},'
        '{"name":"null","amount":null},'
        '{"name":"omitted-clear","amount":"previous"},'
        '{"name":"cleared","amount":"previous"}]'
    )
    added_amounts = {
        "integer": "2",
        "fraction": "0.5",
        "precise": "12345678901234567890.12300",
        "exponent": "1.20e-3",
        "text": "a pinch",
        "omitted": None,
        "null": None,
        "omitted-clear": "previous",
        "cleared": "previous",
    }
    updated_ingredients_json = (
        '[{"name":"integer","amount":"3"},'
        '{"name":"fraction","amount":"0.75"},'
        '{"name":"precise","amount":"98765432109876543210.98700"},'
        '{"name":"exponent","amount":"2.30e-4"},'
        '{"name":"text","amount":"to taste"},'
        '{"name":"omitted"},'
        '{"name":"null","amount":null},'
        '{"name":"omitted-clear"},'
        '{"name":"cleared","amount":null}]'
    )
    updated_amounts = {
        "integer": "3",
        "fraction": "0.75",
        "precise": "98765432109876543210.98700",
        "exponent": "2.30e-4",
        "text": "to taste",
        "omitted": None,
        "null": None,
        "omitted-clear": None,
        "cleared": None,
    }
    async with mcp_session() as session:
        added = await session.call_tool(
            "add_recipe",
            {"recipeJson": '{"name":"Amount test","ingredients":' + ingredients_json + "}"},
        )
        assert added.is_error is False, added.content
        recipe_id = json.loads(added.content[0].text)["id"]

        for tool, arguments, expected in (
            (None, {}, added_amounts),
            (
                "change_recipe",
                {"recipeId": recipe_id, "recipeJson": '{"ingredients":' + updated_ingredients_json + "}"},
                updated_amounts,
            ),
        ):
            if tool:
                changed = await session.call_tool(tool, arguments)
                assert changed.is_error is False, changed.content
            result = await session.call_tool("get_recipe", {"recipeId": recipe_id})
            assert result.is_error is False, result.content
            ingredients = json.loads(result.content[0].text)["ingredients"]
            assert {ingredient["name"]: ingredient["amount"] for ingredient in ingredients} == expected


@pytest.mark.parametrize("amount", [2, 0.5, True, [], {}])
async def test_recipe_tools_reject_invalid_ingredient_amounts(amount):
    async with mcp_session() as session:
        recipe_id = await create_recipe(session, "Invalid amount sentinel")
        for tool, arguments in (
            ("add_recipe", {"name": "Invalid amount"}),
            ("change_recipe", {}),
        ):
            recipe = {**arguments, "ingredients": [{"name": "ingredient", "amount": amount}]}
            params = {"recipeJson": json.dumps(recipe)}
            if tool == "change_recipe":
                params["recipeId"] = recipe_id
            result = await session.call_tool(tool, params)
            assert result.is_error is True
            message = result.content[0].text.lower()
            assert "amount" in message
            assert "string" in message

async def test_recipe_tools_reject_unknown_ingredient_properties():
    async with mcp_session() as session:
        recipe_id = await create_recipe(session, "Unknown ingredient sentinel")
        for tool, arguments in (
            ("add_recipe", {"name": "Invalid ingredient"}),
            ("change_recipe", {}),
        ):
            recipe = {**arguments, "ingredients": [{"name": "ingredient", "unexpected": True}]}
            params = {"recipeJson": json.dumps(recipe)}
            if tool == "change_recipe":
                params["recipeId"] = recipe_id
            result = await session.call_tool(tool, params)
            assert result.is_error is True
            assert "unexpected" in result.content[0].text
            assert "not allowed" in result.content[0].text.lower()


async def test_list_recipes_includes_a_created_recipe():
    async with mcp_session() as session:
        recipe_id = await create_recipe(session, "Listed Recipe")
        result = await session.call_tool("list_recipes", {})
        recipes = json.loads(result.content[0].text)
        assert any(r["id"] == recipe_id and r["name"] == "Listed Recipe" for r in recipes)


async def test_search_recipes_returns_indexed_results_across_pages_for_anonymous_reader():
    token = "search" + uuid.uuid4().hex
    async with mcp_session() as owner:
        expected = {
            await create_recipe(owner, f"{token} recipe {number:02}")
            for number in range(21)
        }

    async with mcp_session(authenticated=False) as reader:
        deadline = time.monotonic() + 30
        while True:
            response = await reader.call_tool("search_recipes", {"query": f"  {token}  "})
            first = None if response.is_error else json.loads(response.content[0].text)
            if first is not None and first["found"] == 21:
                break
            assert time.monotonic() < deadline, f"Search index did not converge: {response}"
            await anyio.sleep(0.2)

        assert first["page"] == 1
        assert first["perPage"] == 20
        assert len(first["recipes"]) == 20
        response = await reader.call_tool("search_recipes", {"query": token, "page": 2})
        assert response.is_error is False, response.content
        second = json.loads(response.content[0].text)
        assert (second["found"], second["page"], second["perPage"]) == (21, 2, 20)
        assert len(second["recipes"]) == 1
        recipes = first["recipes"] + second["recipes"]
        assert {recipe["id"] for recipe in recipes} == expected
        assert all(set(recipe) == {"id", "name"} and token in recipe["name"] for recipe in recipes)


async def test_advanced_search_discovery_validation_and_indexed_results():
    token = "advanced" + uuid.uuid4().hex
    async with mcp_session() as owner:
        tools = {tool.name: tool for tool in (await owner.list_tools()).tools}
        schema = tools["search_recipes_advanced"].input_schema
        assert "options" in schema["required"]
        assert "fields" not in schema["required"]
        assert schema["properties"]["fields"]["items"]["enum"] == ["rating", "tags"]
        discovered = await owner.call_tool("get_search_schema", {})
        assert discovered.is_error is False, discovered.content
        collection = json.loads(discovered.content[0].text)
        assert "tag_ids" in {field["name"] for field in collection["fields"]}

        for arguments in (
            {"options": {}},
            {"options": {"q": None}},
            {"options": {"q": "*", "page": []}},
            {"options": {"q": "*"}, "fields": ["thumbnail"]},
        ):
            result = await owner.call_tool("search_recipes_advanced", arguments)
            assert result.is_error is True, result.content

        tag_response = await owner.call_tool("create_tag", {"category": "other", "name": token})
        assert tag_response.is_error is False, tag_response.content
        tag = json.loads(tag_response.content[0].text)
        first = await create_recipe(owner, token + " alpha")
        second = await create_recipe(owner, token + " beta")
        for recipe_id in (first, second):
            assigned = await owner.call_tool(
                "change_recipe_tags", {"recipeId": recipe_id, "addTagIds": [tag["id"]]}
            )
            assert assigned.is_error is False, assigned.content
        rated = await owner.call_tool("add_rating", {"recipeId": first, "rating": 5})
        assert rated.is_error is False, rated.content

        options = {
            "q": token,
            "filter_by": f"tag_ids:={tag['id']}",
            "sort_by": "rating_average:desc",
            "facet_by": "tag_ids",
            "per_page": 1,
            "page": 1,
        }
        deadline = time.monotonic() + 30
        while True:
            response = await owner.call_tool(
                "search_recipes_advanced", {"options": options, "fields": ["rating", "tags"]}
            )
            result = None if response.is_error else json.loads(response.content[0].text)
            if result and result["found"] == 2 and result["hits"][0]["id"] == first \
                    and result["hits"][0]["rating"]["average"] == 5:
                break
            assert time.monotonic() < deadline, f"Search index did not converge: {response}"
            await anyio.sleep(0.2)
        assert (result["page"], result["perPage"]) == (1, 1)
        assert result["hits"][0]["tags"] == [tag]
        tag_facet = next(facet for facet in result["facets"] if facet["field_name"] == "tag_ids")
        assert any(count["value"] == tag["id"] and count["count"] == 2 for count in tag_facet["counts"])
        response = await owner.call_tool(
            "search_recipes_advanced", {"options": {**options, "page": 2}}
        )
        assert response.is_error is False, response.content
        next_page = json.loads(response.content[0].text)
        assert (next_page["found"], next_page["page"], next_page["perPage"]) == (2, 2, 1)
        assert next_page["hits"] == [{"id": second, "name": token + " beta"}]


def jetstream_request(subject, payload):
    payload = json.dumps(payload).encode()
    with socket.create_connection(("nats", 4222), timeout=5) as connection:
        stream = connection.makefile("rb")
        assert stream.readline().startswith(b"INFO ")
        inbox = f"_INBOX.mcp_test.{uuid.uuid4().hex}"
        connection.sendall(
            b'CONNECT {"verbose":false,"pedantic":false}\r\n'
            + f"SUB {inbox} 1\r\nPUB {subject} {inbox} {len(payload)}\r\n".encode()
            + payload + b"\r\n"
        )
        while True:
            line = stream.readline()
            if line == b"PING\r\n":
                connection.sendall(b"PONG\r\n")
            elif line.startswith(b"MSG "):
                result = json.loads(stream.read(int(line.split()[-1])))
                assert stream.read(2) == b"\r\n"
                assert "error" not in result, result
                return result
            elif line.startswith(b"-ERR") or not line:
                raise AssertionError(f"NATS request failed: {line!r}")


async def test_advanced_search_omits_stale_indexed_tag_id():
    token = "staletag" + uuid.uuid4().hex
    async with mcp_session() as owner:
        tags = []
        for suffix in ("live", "stale"):
            response = await owner.call_tool("create_tag", {"category": "other", "name": token + suffix})
            assert response.is_error is False, response.content
            tags.append(json.loads(response.content[0].text))
        live, stale = tags
        recipe_id = await create_recipe(owner, token)
        assigned = await owner.call_tool(
            "change_recipe_tags", {"recipeId": recipe_id, "addTagIds": [live["id"], stale["id"]]}
        )
        assert assigned.is_error is False, assigned.content
        options = {"q": token, "filter_by": f"tag_ids:={stale['id']}"}
        deadline = time.monotonic() + 30
        while True:
            response = await owner.call_tool(
                "search_recipes_advanced", {"options": options, "fields": ["tags"]}
            )
            result = None if response.is_error else json.loads(response.content[0].text)
            if result and result["found"] == 1 and len(result["hits"][0]["tags"]) == 2:
                break
            assert time.monotonic() < deadline, f"Search index did not converge: {response}"
            await anyio.sleep(0.2)
        assert {tag["id"] for tag in result["hits"][0]["tags"]} == {live["id"], stale["id"]}

        # A marker acknowledged by the durable consumer proves preceding recipe events completed.
        marker = jetstream_request("recipes.events.v1", {
            "version": 1,
            "eventId": str(uuid.uuid4()),
            "occurredAt": datetime.datetime.now(datetime.timezone.utc).isoformat().replace("+00:00", "Z"),
            "recipeId": recipe_id,
            "kind": "recipe.changed",
        })["seq"]
        async with httpx.AsyncClient(headers=TRAEFIK_HEADERS, timeout=5) as rest:
            deadline = time.monotonic() + 25
            while True:
                consumer = jetstream_request("$JS.API.CONSUMER.INFO.RECIPE_EVENTS.search-index-v1", {})
                status_response = await rest.get(f"{REST_API}/search/reindex")
                assert status_response.status_code == 200, status_response.text
                status = status_response.json()
                if (
                    consumer["ack_floor"]["stream_seq"] >= marker
                    and status["ready"]
                    and status["connected"]
                    and status["eventError"] is None
                    and status["lastError"] is None
                    and not status["retentionGap"]
                    and status["active"] == 0
                    and status["requested"] == status["completed"]
                ):
                    break
                assert time.monotonic() < deadline, f"Search event queue did not drain: {status}"
                await anyio.sleep(0.5)

        response = await owner.call_tool(
            "search_recipes_advanced", {"options": options, "fields": ["tags"]}
        )
        assert response.is_error is False, response.content
        result = json.loads(response.content[0].text)
        assert result["found"] == 1
        assert {tag["id"] for tag in result["hits"][0]["tags"]} == {live["id"], stale["id"]}

        # Test fixture only: remove the assignment without publishing the GraphQL reindex event.
        async with httpx.AsyncClient(headers=TRAEFIK_HEADERS) as rest:
            removed = await rest.delete(f"{REST_API}/tags/recipes/{recipe_id}/assignments/{stale['id']}")
            assert removed.status_code == 204, removed.text
        deleted = await owner.call_tool("delete_tag", {"tagId": stale["id"]})
        assert deleted.is_error is False, deleted.content
        response = await owner.call_tool(
            "search_recipes_advanced", {"options": options, "fields": ["tags"]}
        )
        assert response.is_error is False, response.content
        result = json.loads(response.content[0].text)
        assert result["found"] == 1
        assert result["hits"] == [{"id": recipe_id, "name": token, "tags": [live]}]


async def test_get_recipe_returns_full_details():
    async with mcp_session() as session:
        recipe_id = await create_recipe(session, "Detailed Recipe")
        await session.call_tool(
            "change_recipe",
            {"recipeId": recipe_id, "recipeJson": json.dumps({"method": "Simmer gently"})},
        )
        result = await session.call_tool("get_recipe", {"recipeId": recipe_id})
        payload = json.loads(result.content[0].text)
        assert payload["id"] == recipe_id
        assert payload["name"] == "Detailed Recipe"
        assert payload["method"] == "Simmer gently"
        assert payload["images"] == []
        assert "image" not in payload


async def test_get_recipe_with_unknown_id_reports_not_found():
    async with mcp_session() as session:
        result = await session.call_tool("get_recipe", {"recipeId": "does-not-exist"})
        assert "not found" in result.content[0].text.lower()


async def test_change_recipe_updates_only_the_given_fields():
    async with mcp_session() as session:
        recipe_id = await create_recipe(session, "Original Name")
        result = await session.call_tool(
            "change_recipe",
            {"recipeId": recipe_id, "recipeJson": json.dumps({"method": "Simmer gently"})},
        )
        payload = json.loads(result.content[0].text)
        assert payload["name"] == "Original Name"


async def test_change_recipe_rejects_image_url_without_changing_fields():
    async with mcp_session() as session:
        name = "Unchanged recipe"
        recipe_id = await create_recipe(session, name)
        result = await session.call_tool(
            "change_recipe",
            {
                "recipeId": recipe_id,
                "recipeJson": json.dumps({"name": "Changed recipe", "imageUrl": f"{FIXTURE_API}/test.jpg"}),
            },
        )
        assert result.is_error is True
        assert "schema validation" in result.content[0].text
        recipe = await call_image_tool(session, "get_recipe", recipe_id)
        assert recipe["name"] == name
        assert recipe["images"] == []


async def call_image_tool(session, tool, recipe_id, **arguments):
    result = await session.call_tool(tool, {"recipeId": recipe_id, **arguments})
    assert result.is_error is False, result.content
    return json.loads(result.content[0].text)


async def test_recipe_image_collection_prepend_and_delete_promote_default():
    async with mcp_session() as session:
        recipe_id = await create_recipe(session, "Ordered image collection")
        first = await call_image_tool(
            session, "add_recipe_image", recipe_id, imageUrl=f"{FIXTURE_API}/test.jpg"
        )
        second = await call_image_tool(
            session, "add_recipe_image", recipe_id, imageUrl=f"{FIXTURE_API}/landscape.jpg"
        )
        for image in (first, second):
            assert set(image) == {"id", "url", "thumbUrl", "width", "height", "size"}
            assert image["id"] and image["url"] and image["thumbUrl"]
            assert all(image[field] > 0 for field in ("width", "height", "size"))
        assert first["id"] != second["id"]

        recipe = await call_image_tool(session, "get_recipe", recipe_id)
        assert "image" not in recipe
        assert recipe["images"] == [second, first]
        assert await call_image_tool(session, "delete_recipe_image", recipe_id, imageId=second["id"]) is True
        assert await call_image_tool(session, "delete_recipe_image", recipe_id, imageId=second["id"]) is False
        assert (await call_image_tool(session, "get_recipe", recipe_id))["images"] == [first]
        assert await call_image_tool(session, "delete_recipe_image", recipe_id, imageId=first["id"]) is True
        assert (await call_image_tool(session, "get_recipe", recipe_id))["images"] == []


async def test_recipe_images_reorder_and_reject_invalid_or_stale_membership():
    async with mcp_session() as session:
        recipe_id = await create_recipe(session, "Reorder image collection")
        first = await call_image_tool(
            session, "add_recipe_image", recipe_id, imageUrl=f"{FIXTURE_API}/test.jpg"
        )
        second = await call_image_tool(
            session, "add_recipe_image", recipe_id, imageUrl=f"{FIXTURE_API}/landscape.jpg"
        )
        assert (await call_image_tool(session, "get_recipe", recipe_id))["images"] == [second, first]

        reordered = await call_image_tool(
            session, "reorder_recipe_images", recipe_id, imageIds=[first["id"], second["id"]]
        )
        assert reordered == [first, second]
        recipe = await call_image_tool(session, "get_recipe", recipe_id)
        assert recipe["images"] == reordered
        assert recipe["images"][0] == first

        other_recipe_id = await create_recipe(session, "Other recipe image IDs")
        other_image = await call_image_tool(
            session, "add_recipe_image", other_recipe_id, imageUrl=f"{FIXTURE_API}/landscape.jpg"
        )
        assert other_image["id"] == second["id"]

        invalid_orders = (
            ([first["id"]], "invalid-image-order", None),
            ([first["id"], first["id"]], "invalid-image-order", "/1"),
            (["unknown-image-id", first["id"]], "invalid-image-order", "/0"),
        )
        for image_ids, code, pointer in invalid_orders:
            result = await session.call_tool(
                "reorder_recipe_images", {"recipeId": recipe_id, "imageIds": image_ids}
            )
            assert result.is_error is True
            assert code in result.content[0].text
            assert '"argumentName":"imageIds"' in result.content[0].text
            if pointer is not None:
                assert f'"pointer":"{pointer}"' in result.content[0].text
            assert (await call_image_tool(session, "get_recipe", recipe_id))["images"] == reordered

        removed = await call_image_tool(
            session, "delete_recipe_image", recipe_id, imageId=second["id"]
        )
        assert removed is True
        result = await session.call_tool(
            "reorder_recipe_images",
            {"recipeId": recipe_id, "imageIds": [other_image["id"]]},
        )
        assert result.is_error is True
        assert "invalid-image-order" in result.content[0].text
        assert (await call_image_tool(session, "get_recipe", recipe_id))["images"] == [first]

        await call_image_tool(
            session, "add_recipe_image", recipe_id, imageUrl=f"{FIXTURE_API}/landscape.jpg"
        )
        result = await session.call_tool(
            "reorder_recipe_images", {"recipeId": recipe_id, "imageIds": [first["id"]]}
        )
        assert result.is_error is True
        assert any(
            code in result.content[0].text
            for code in ("image-order-conflict", "invalid-image-order")
        )
        assert (await call_image_tool(session, "get_recipe", recipe_id))["images"] == [
            second,
            first,
        ]


async def test_recipe_image_failures_do_not_return_success():
    async with mcp_session() as session:
        recipe_id = await create_recipe(session, "Image error handling")
        for tool, arguments, message in (
            ("add_recipe_image", {"imageUrl": "file:///photo.jpg"}, "Invalid imageUrl"),
            ("add_recipe_image", {"imageUrl": "http://127.0.0.1:5000/health"}, "could not download"),
            ("add_recipe_image", {"imageUrl": "http://traefik:3000/images"}, "could not download"),
            ("add_recipe_image", {"imageUrl": f"{FIXTURE_API}/private-redirect.jpg"}, "could not download"),
            ("add_recipe_image", {"imageUrl": f"{FIXTURE_API}/missing.jpg"}, "Failed to fetch image: HTTP 404"),
            ("add_recipe_image", {"imageUrl": f"{FIXTURE_API}/oversized.jpg"}, "10 MiB download limit"),
            (
                "add_recipe_image",
                {"imageUrl": urljoin(f"{FIXTURE_API}/", "../image-inline-test-fixture/tiny.png")},
                "invalid-image",
            ),
            ("delete_recipe_image", {"imageId": "not-an-image-id"}, "invalid-image-id"),
        ):
            result = await session.call_tool(tool, {"recipeId": recipe_id, **arguments})
            assert result.is_error is True
            assert message in result.content[0].text
            if message.startswith("invalid-image"):
                assert "(status: 400)" in result.content[0].text
        assert (await call_image_tool(session, "get_recipe", recipe_id))["images"] == []


async def test_recipe_image_stream_is_bounded_without_content_length():
    source = f"{FIXTURE_API}/oversized-stream.jpg"
    async with httpx.AsyncClient() as http:
        async with http.stream("GET", source) as response:
            assert response.status_code == 200
            assert "content-length" not in response.headers
    async with mcp_session() as session:
        recipe_id = await create_recipe(session, "Oversized streamed image")
        result = await session.call_tool(
            "add_recipe_image", {"recipeId": recipe_id, "imageUrl": source}
        )
        assert result.is_error is True
        assert "10 MiB download limit" in result.content[0].text


async def test_add_rating_updates_the_recipe_rating():
    async with mcp_session() as session:
        recipe_id = await create_recipe(session, "Rating Test Recipe")
        result = await session.call_tool(
            "add_rating", {"recipeId": recipe_id, "rating": 5}
        )
        payload = json.loads(result.content[0].text)
        assert payload["average"] > 0
        assert payload["count"] >= 1
