use async_graphql::{Request, Variables};
use axum::{
    extract::{Path, Query, State},
    http::StatusCode,
    routing::get,
    Json, Router,
};
use serde_json::{json, Value};
use std::collections::HashMap;
use std::sync::{Arc, Mutex};

#[derive(Default)]
struct Fixture {
    categories_mode: String,
    tag_mode: String,
    category_reads: usize,
    filter: Option<String>,
    created: Option<Value>,
    patches: usize,
    category_name: String,
    inventory_offline: bool,
    inventory_reads: usize,
    search_mode: String,
    search_queries: Vec<Value>,
    reindexes: usize,
    reindex_offline: bool,
    reindex_slow: bool,
    deletes: usize,
    tag_reads: Vec<String>,
}

fn tags(fixture: &Fixture) -> Value {
    if fixture.tag_mode == "empty" {
        return json!([]);
    }
    let category = if fixture.tag_mode == "missing" {
        "deleted"
    } else {
        "new-category"
    };
    if fixture.tag_mode == "one" {
        return json!([{"id": "opaque/one", "category": category, "name": "First"}]);
    }
    json!([
        {"id": "opaque/one", "category": category, "name": "First"},
        {"id": "opaque/two", "category": category, "name": "Second"}
    ])
}

async fn categories(State(state): State<Arc<Mutex<Fixture>>>) -> (StatusCode, Json<Value>) {
    let mut fixture = state.lock().unwrap();
    fixture.category_reads += 1;
    if fixture.categories_mode == "offline" {
        return (StatusCode::SERVICE_UNAVAILABLE, Json(json!({})));
    }
    (
        StatusCode::OK,
        Json(json!([
            {"id": "new-category", "name": if fixture.category_name.is_empty() { "New" } else { &fixture.category_name }, "color": "#123456"},
            {"id": "empty", "name": "Empty", "color": "#abcdef"}
        ])),
    )
}

async fn inventory(
    State(state): State<Arc<Mutex<Fixture>>>,
    Query(query): Query<HashMap<String, String>>,
) -> (StatusCode, Json<Value>) {
    let mut fixture = state.lock().unwrap();
    fixture.inventory_reads += 1;
    fixture.filter = query.get("category").cloned();
    if fixture.inventory_offline {
        return (StatusCode::SERVICE_UNAVAILABLE, Json(json!({})));
    }
    (StatusCode::OK, Json(tags(&fixture)))
}

async fn get_tag(
    State(state): State<Arc<Mutex<Fixture>>>,
    Path(id): Path<String>,
) -> (StatusCode, Json<Value>) {
    let mut fixture = state.lock().unwrap();
    fixture.tag_reads.push(id.clone());
    if fixture.inventory_offline {
        return (StatusCode::SERVICE_UNAVAILABLE, Json(json!({})));
    }
    if fixture.tag_mode == "unrouted" {
        return (
            StatusCode::NOT_FOUND,
            Json(json!({"detail": "Route not found", "code": "not-found"})),
        );
    }
    match tags(&fixture)
        .as_array()
        .unwrap()
        .iter()
        .find(|tag| tag["id"] == id)
    {
        Some(tag) => (StatusCode::OK, Json(tag.clone())),
        None => (
            StatusCode::NOT_FOUND,
            Json(json!({"detail": "Tag not found", "code": "tag-not-found"})),
        ),
    }
}

async fn search_tags(
    State(state): State<Arc<Mutex<Fixture>>>,
    Json(body): Json<Value>,
) -> (StatusCode, Json<Value>) {
    let mut fixture = state.lock().unwrap();
    fixture.search_queries.push(body.clone());
    let (status, Json(mut result)) = match fixture.search_mode.as_str() {
        "offline" => (StatusCode::SERVICE_UNAVAILABLE, Json(json!({}))),
        "malformed" => (StatusCode::OK, Json(json!({"tagIds": "invalid"}))),
        "empty" => (StatusCode::OK, Json(json!({"tagIds": []}))),
        "phase" | "infix-offline" if body["mode"] == "prefix" => {
            (StatusCode::OK, Json(json!({"tagIds": ["opaque/two"]})))
        }
        "infix-offline" if body["mode"] == "infix" => {
            (StatusCode::SERVICE_UNAVAILABLE, Json(json!({})))
        }
        "phase" if body["mode"] == "infix" => (
            StatusCode::OK,
            Json(json!({"tagIds": ["opaque/one", "opaque/two"]})),
        ),
        _ => (
            StatusCode::OK,
            Json(json!({"tagIds": ["opaque/two", "stale", "opaque/one", "opaque/two"]})),
        ),
    };
    if status == StatusCode::OK && fixture.search_mode != "legacy" {
        if let Some(mode) = body.get("mode") {
            result["mode"] = mode.clone();
        }
    }
    (status, Json(result))
}

async fn reindex(State(state): State<Arc<Mutex<Fixture>>>) -> StatusCode {
    let (offline, slow) = {
        let mut fixture = state.lock().unwrap();
        fixture.reindexes += 1;
        (fixture.reindex_offline, fixture.reindex_slow)
    };
    if slow {
        tokio::time::sleep(std::time::Duration::from_secs(3)).await;
    }
    if offline {
        StatusCode::SERVICE_UNAVAILABLE
    } else {
        StatusCode::ACCEPTED
    }
}

async fn delete_tag(State(state): State<Arc<Mutex<Fixture>>>) -> StatusCode {
    state.lock().unwrap().deletes += 1;
    StatusCode::NO_CONTENT
}

async fn create(
    State(state): State<Arc<Mutex<Fixture>>>,
    Json(body): Json<Value>,
) -> (StatusCode, Json<Value>) {
    let mut fixture = state.lock().unwrap();
    fixture.created = Some(body.clone());
    if body["category"] == "invalid" {
        return (
            StatusCode::BAD_REQUEST,
            Json(
                json!({"detail": "Invalid category", "code": "invalid-category", "errors": [{"detail": "Invalid category", "pointer": "/category"}]}),
            ),
        );
    }
    (
        StatusCode::OK,
        Json(json!({"id": "opaque/one", "category": body["category"], "name": body["name"]})),
    )
}

#[tokio::test]
async fn tag_lookup_ranked_search_and_best_effort_reindex() {
    let _lock = crate::REST_ENDPOINT_TEST_MUTEX.lock().await;
    let fixture = Arc::new(Mutex::new(Fixture::default()));
    let app = Router::new()
        .route("/tags", get(inventory).post(create))
        .route("/tags/{id}", get(get_tag).delete(delete_tag))
        .route("/tags/categories", get(categories))
        .route("/search/tags", axum::routing::post(search_tags))
        .route("/search/tags/reindex", axum::routing::post(reindex))
        .with_state(fixture.clone());
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let previous_endpoint = std::env::var_os("REST_ENDPOINT");
    std::env::set_var(
        "REST_ENDPOINT",
        format!("http://{}", listener.local_addr().unwrap()),
    );
    let task = tokio::spawn(async move { axum::serve(listener, app).await.unwrap() });
    let schema = crate::schema::build_schema(crate::mode::RuntimeMode::Testing, None);
    let execute = |query: &'static str| {
        schema.execute(Request::new(query).data(crate::test_context("owner")))
    };

    let response =
        execute("{ tag(id: \"opaque/one\") { id name category { id name color } } }").await;
    assert!(response.errors.is_empty(), "{response:?}");
    assert_eq!(
        response.data.into_json().unwrap()["tag"],
        json!({"id": "opaque/one", "name": "First", "category": {"id": "new-category", "name": "New", "color": "#123456"}})
    );
    let response = execute("{ tag(id: \"absent\") { id } }").await;
    assert!(response.errors.is_empty(), "{response:?}");
    assert_eq!(response.data.into_json().unwrap()["tag"], Value::Null);
    let response = execute("{ tag(id: \"skipped\") @include(if: false) { id } }").await;
    assert!(response.errors.is_empty(), "{response:?}");
    assert_eq!(fixture.lock().unwrap().tag_reads, ["opaque/one", "absent"]);
    assert_eq!(fixture.lock().unwrap().inventory_reads, 0);
    fixture.lock().unwrap().tag_mode = "unrouted".into();
    let response = execute("{ tag(id: \"opaque/one\") { id } }").await;
    assert_eq!(response.errors.len(), 1);
    fixture.lock().unwrap().tag_mode.clear();
    fixture.lock().unwrap().inventory_offline = true;
    let response = execute("{ tag(id: \"opaque/one\") { id } }").await;
    assert_eq!(response.errors.len(), 1);
    assert_eq!(
        response.errors[0]
            .extensions
            .as_ref()
            .unwrap()
            .get("service"),
        Some(&async_graphql::value!("tags"))
    );
    fixture.lock().unwrap().inventory_offline = false;

    let response = execute("{ searchTags(query: \"fir\", excludedTagIds: [\"assigned/one\"]) { id name category { id name color } } }").await;
    assert!(response.errors.is_empty(), "{response:?}");
    assert_eq!(
        response.data.into_json().unwrap()["searchTags"],
        json!([
            {"id": "opaque/two", "name": "Second", "category": {"id": "new-category", "name": "New", "color": "#123456"}},
            {"id": "opaque/one", "name": "First", "category": {"id": "new-category", "name": "New", "color": "#123456"}}
        ])
    );
    assert_eq!(
        fixture.lock().unwrap().search_queries,
        vec![json!({"query": "fir", "excludedTagIds": [], "mode": "prefix"})]
    );

    let response =
        execute("{ searchTags(query: \"fir\", excludedTagIds: [\"opaque/two\"]) { id } }").await;
    assert!(response.errors.is_empty(), "{response:?}");
    assert_eq!(
        response.data.into_json().unwrap()["searchTags"],
        json!([{"id": "opaque/one"}])
    );
    assert_eq!(
        fixture.lock().unwrap().search_queries[1],
        json!({"query": "fir", "excludedTagIds": [], "mode": "prefix"})
    );

    let response =
        execute("{ searchTags(query: \" \", excludedTagIds: [\"opaque/two\"]) { id } }").await;
    assert!(response.errors.is_empty(), "{response:?}");
    assert_eq!(
        response.data.into_json().unwrap()["searchTags"],
        json!([{"id": "opaque/one"}])
    );
    assert_eq!(
        fixture.lock().unwrap().search_queries[2],
        json!({"query": " ", "excludedTagIds": []})
    );
    let mut excluded = (0..1000)
        .map(|index| format!("assigned-{index:04}-long-tag-id"))
        .collect::<Vec<_>>();
    excluded.push("opaque/two".into());
    assert!(
        serde_json::to_vec(&json!({"query": "", "excludedTagIds": excluded}))
            .unwrap()
            .len()
            > 16384
    );
    let response = schema
        .execute(
            Request::new("query($excluded: [ID!]!) { searchTags(query: \"\", excludedTagIds: $excluded) { id } }")
                .variables(Variables::from_json(json!({"excluded": excluded})))
                .data(crate::test_context("owner")),
        )
        .await;
    assert!(response.errors.is_empty(), "{response:?}");
    assert_eq!(
        response.data.into_json().unwrap()["searchTags"],
        json!([{"id": "opaque/one"}])
    );
    assert_eq!(
        fixture.lock().unwrap().search_queries[3],
        json!({"query": "", "excludedTagIds": []})
    );
    fixture.lock().unwrap().search_mode = "phase".into();
    let response = execute("{ searchTags(query: \"fir\", excludedTagIds: []) { id } }").await;
    assert!(response.errors.is_empty(), "{response:?}");
    assert_eq!(
        response.data.into_json().unwrap()["searchTags"],
        json!([{"id": "opaque/two"}])
    );
    assert_eq!(fixture.lock().unwrap().search_queries.len(), 5);
    let request = || {
        Request::new("query($excluded: [ID!]!) { searchTags(query: \"fir\", excludedTagIds: $excluded) { id } }")
            .variables(Variables::from_json(json!({"excluded": excluded})))
            .data(crate::test_context("owner"))
    };
    let response = schema.execute(request()).await;
    assert!(response.errors.is_empty(), "{response:?}");
    assert_eq!(
        response.data.into_json().unwrap()["searchTags"],
        json!([{"id": "opaque/one"}])
    );
    assert_eq!(
        &fixture.lock().unwrap().search_queries[5..7],
        &[
            json!({"query": "fir", "excludedTagIds": [], "mode": "prefix"}),
            json!({"query": "fir", "excludedTagIds": [], "mode": "infix"}),
        ]
    );
    fixture.lock().unwrap().search_mode = "infix-offline".into();
    let response = schema.execute(request()).await;
    assert_eq!(response.errors.len(), 1);
    assert_eq!(response.data, async_graphql::Value::Null);
    fixture.lock().unwrap().search_mode = "legacy".into();
    let response = execute("{ searchTags(query: \"fir\", excludedTagIds: []) { id } }").await;
    assert_eq!(response.errors.len(), 1);
    assert_eq!(response.data, async_graphql::Value::Null);
    fixture.lock().unwrap().search_mode = "empty".into();
    let response = execute(
        "{ searchTags(query: \"\", excludedTagIds: [\"opaque/one\", \"opaque/two\"]) { id } }",
    )
    .await;
    assert!(response.errors.is_empty(), "{response:?}");
    assert_eq!(response.data.into_json().unwrap()["searchTags"], json!([]));
    let response = execute("{ searchTags(query: \"\", excludedTagIds: []) { id } }").await;
    assert_eq!(response.errors.len(), 1);
    assert_eq!(
        response.errors[0]
            .extensions
            .as_ref()
            .unwrap()
            .get("service"),
        Some(&async_graphql::value!("search"))
    );
    assert_eq!(fixture.lock().unwrap().reindexes, 1);
    fixture.lock().unwrap().search_mode.clear();
    let response = execute("{ searchTags(query: \"\", excludedTagIds: []) { id } }").await;
    assert!(response.errors.is_empty(), "{response:?}");
    assert_eq!(
        response.data.into_json().unwrap()["searchTags"],
        json!([{"id": "opaque/two"}, {"id": "opaque/one"}])
    );
    {
        let mut state = fixture.lock().unwrap();
        state.reindexes = 0;
    }
    fixture.lock().unwrap().search_mode = "offline".into();
    let response = execute("{ searchTags(query: \"\", excludedTagIds: []) { id } }").await;
    assert_eq!(response.errors.len(), 1);
    assert_eq!(response.data, async_graphql::Value::Null);
    let response = execute("{ searchTags(query: \"fir\", excludedTagIds: []) { id } }").await;
    assert_eq!(response.errors.len(), 1);
    assert_eq!(
        response.errors[0]
            .extensions
            .as_ref()
            .unwrap()
            .get("service"),
        Some(&async_graphql::value!("search"))
    );
    assert_eq!(response.data, async_graphql::Value::Null);

    fixture.lock().unwrap().search_mode = "malformed".into();
    let response = execute("{ searchTags(query: \"fir\", excludedTagIds: []) { id } }").await;
    assert_eq!(response.errors.len(), 1);
    assert_eq!(response.data, async_graphql::Value::Null);
    fixture.lock().unwrap().search_mode = "empty".into();
    let response = execute("{ searchTags(query: \"none\", excludedTagIds: []) { id } }").await;
    assert!(response.errors.is_empty(), "{response:?}");
    assert_eq!(response.data.into_json().unwrap()["searchTags"], json!([]));

    {
        let mut state = fixture.lock().unwrap();
        state.search_mode.clear();
        state.inventory_offline = true;
    }
    let response = execute("{ searchTags(query: \"fir\", excludedTagIds: []) { id } }").await;
    assert_eq!(response.errors.len(), 1);
    assert_eq!(
        response.errors[0]
            .extensions
            .as_ref()
            .unwrap()
            .get("service"),
        Some(&async_graphql::value!("tags"))
    );
    {
        let mut state = fixture.lock().unwrap();
        state.inventory_offline = false;
        state.reindex_offline = true;
    }
    let response =
        execute("mutation { createTag(category: \"new-category\", name: \"Written\") { id } }")
            .await;
    assert!(response.errors.is_empty(), "{response:?}");
    assert_eq!(
        response.data.into_json().unwrap()["createTag"]["id"],
        "opaque/one"
    );
    let response = execute("mutation { deleteTag(id: \"opaque/one\") }").await;
    assert!(response.errors.is_empty(), "{response:?}");
    assert_eq!(response.data.into_json().unwrap()["deleteTag"], true);
    assert_eq!(fixture.lock().unwrap().reindexes, 2);
    assert_eq!(fixture.lock().unwrap().deletes, 1);

    fixture.lock().unwrap().categories_mode = "offline".into();
    let response =
        execute("mutation { createTag(category: \"new-category\", name: \"Written\") { id } }")
            .await;
    assert_eq!(response.errors.len(), 1);
    assert_eq!(
        response.errors[0]
            .extensions
            .as_ref()
            .unwrap()
            .get("outcome"),
        Some(&async_graphql::value!("committed"))
    );
    assert_eq!(fixture.lock().unwrap().reindexes, 3);
    let response =
        execute("mutation { createTag(category: \"invalid\", name: \"X\") { id } }").await;
    assert_eq!(response.errors.len(), 1);
    assert_eq!(fixture.lock().unwrap().reindexes, 3);

    {
        let mut state = fixture.lock().unwrap();
        state.categories_mode.clear();
        state.reindex_offline = false;
        state.reindex_slow = true;
    }
    let response =
        execute("mutation { createTag(category: \"new-category\", name: \"Slow\") { id } }").await;
    assert!(response.errors.is_empty(), "{response:?}");
    assert_eq!(
        response.data.into_json().unwrap()["createTag"]["id"],
        "opaque/one"
    );
    assert_eq!(fixture.lock().unwrap().reindexes, 4);

    task.abort();
    match previous_endpoint {
        Some(value) => std::env::set_var("REST_ENDPOINT", value),
        None => std::env::remove_var("REST_ENDPOINT"),
    }
}

async fn recipe_tags(State(state): State<Arc<Mutex<Fixture>>>) -> Json<Value> {
    Json(tags(&state.lock().unwrap()))
}

async fn change_tags(State(state): State<Arc<Mutex<Fixture>>>) -> Json<Value> {
    let mut fixture = state.lock().unwrap();
    fixture.patches += 1;
    Json(tags(&fixture))
}

#[tokio::test]
async fn category_contract_and_failures() {
    let _lock = crate::REST_ENDPOINT_TEST_MUTEX.lock().await;
    let fixture = Arc::new(Mutex::new(Fixture::default()));
    let app = Router::new()
        .route("/tags", get(inventory).post(create))
        .route("/tags/categories", get(categories))
        .route("/tags/recipes/{id}", get(recipe_tags).patch(change_tags))
        .route("/recipes", get(|| async { Json(json!([
            {"id":"r1", "name":"First", "createdAt":"2026-10-23T13:00:00Z", "updatedAt":"2026-10-23T13:00:00Z"},
            {"id":"r2", "name":"Second", "createdAt":"2026-10-23T13:00:00Z", "updatedAt":"2026-10-23T13:00:00Z"}
        ])) }))
        .route(
            "/recipes/{id}",
            get(|| async {
                Json(json!({
                    "id": "r", "name": "Recipe",
                    "createdAt": "2026-10-23T13:00:00Z", "updatedAt": "2026-10-23T13:00:00Z"
                }))
            }),
        )
        .with_state(fixture.clone());
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let previous_endpoint = std::env::var_os("REST_ENDPOINT");
    let previous_nats = std::env::var_os("NATS_URL");
    std::env::set_var(
        "REST_ENDPOINT",
        format!("http://{}", listener.local_addr().unwrap()),
    );
    std::env::set_var("NATS_URL", "nats://127.0.0.1:1");
    let task = tokio::spawn(async move { axum::serve(listener, app).await.unwrap() });
    let publisher = crate::events::EventPublisher::from_env().unwrap();
    let schema =
        crate::schema::build_schema(crate::mode::RuntimeMode::Testing, Some(publisher.clone()));
    let execute = |query: &'static str| {
        schema.execute(Request::new(query).data(crate::test_context("owner")))
    };

    let response = execute("{ tagCategories { id name color } tags(category: \"new-category\") { id name category { id name color } } }").await;
    assert!(response.errors.is_empty(), "{response:?}");
    let data = response.data.into_json().unwrap();
    assert_eq!(data["tagCategories"].as_array().unwrap().len(), 2);
    assert_eq!(
        data["tags"][0]["category"],
        json!({"id": "new-category", "name": "New", "color": "#123456"})
    );
    assert_eq!(data["tags"][1]["id"], "opaque/two");
    {
        let state = fixture.lock().unwrap();
        assert_eq!(state.filter.as_deref(), Some("new-category"));
        assert_eq!(state.category_reads, 1);
    }

    {
        let mut state = fixture.lock().unwrap();
        state.tag_mode = "one".into();
        state.category_reads = 0;
    }
    let query = "{ tagCategories { id name } recipes { id tags { id category { id name } } } }";
    let response = execute(query).await;
    assert!(response.errors.is_empty(), "{response:?}");
    let data = response.data.into_json().unwrap();
    assert_eq!(data["recipes"].as_array().unwrap().len(), 2);
    assert_eq!(data["recipes"][0]["tags"][0]["category"]["name"], "New");
    assert_eq!(data["recipes"][1]["tags"][0]["category"]["name"], "New");
    assert_eq!(fixture.lock().unwrap().category_reads, 1);
    {
        let mut state = fixture.lock().unwrap();
        state.category_name = "Changed".into();
    }
    let response = execute(query).await;
    assert!(response.errors.is_empty(), "{response:?}");
    assert_eq!(
        response.data.into_json().unwrap()["recipes"][0]["tags"][0]["category"]["name"],
        "Changed"
    );
    assert_eq!(fixture.lock().unwrap().category_reads, 2);
    {
        let mut state = fixture.lock().unwrap();
        state.category_name.clear();
        state.tag_mode.clear();
    }

    let response = execute("mutation { createTag(category: \"new-category\", name: \"Custom\") { id category { id name color } } }").await;
    assert!(response.errors.is_empty(), "{response:?}");
    assert_eq!(
        response.data.into_json().unwrap()["createTag"]["category"]["id"],
        "new-category"
    );
    assert_eq!(
        fixture.lock().unwrap().created,
        Some(json!({"category":"new-category","name":"Custom"}))
    );
    let response =
        execute("mutation { createTag(category: \"invalid\", name: \"X\") { id } }").await;
    assert_eq!(
        response.errors[0].extensions.as_ref().unwrap().get("code"),
        Some(&async_graphql::value!("invalid-category"))
    );
    assert_eq!(
        response.errors[0]
            .extensions
            .as_ref()
            .unwrap()
            .get("errors"),
        Some(&async_graphql::value!([{"detail": "Invalid category", "argumentName": "category"}]))
    );

    let response =
        execute("{ recipe(id: \"r\") { tags { id category { id name color } } } }").await;
    assert!(response.errors.is_empty(), "{response:?}");
    assert_eq!(
        response.data.into_json().unwrap()["recipe"]["tags"][0]["category"]["id"],
        "new-category"
    );
    let response = execute("mutation { changeRecipeTags(recipeId: \"r\", addTagIds: [\"opaque/one\"]) { id category { id name color } } }").await;
    assert!(response.errors.is_empty(), "{response:?}");
    assert_eq!(
        response.data.into_json().unwrap()["changeRecipeTags"][0]["category"]["name"],
        "New"
    );
    let response =
        execute("mutation { changeRecipeTags(recipeId: \"r\", addTagIds: null) { id } }").await;
    assert_eq!(
        response.errors[0].extensions.as_ref().unwrap().get("code"),
        Some(&async_graphql::value!("invalid-tag-id-list"))
    );
    assert_eq!(
        response.errors[0]
            .extensions
            .as_ref()
            .unwrap()
            .get("errors"),
        Some(&async_graphql::value!([{
            "detail": "Tag ID lists cannot be null; omit the list or provide an array.",
            "argumentName": "addTagIds"
        }]))
    );

    for mode in ["missing", "offline"] {
        {
            let mut state = fixture.lock().unwrap();
            state.tag_mode = if mode == "missing" {
                "missing".into()
            } else {
                String::new()
            };
            state.categories_mode = if mode == "offline" {
                "offline".into()
            } else {
                String::new()
            };
        }
        for (query, path) in [
            ("{ tags { id category { id } } }", "tags"),
            ("{ recipe(id: \"r\") { id tags { id category { id } } } }", "recipe"),
            ("mutation { changeRecipeTags(recipeId: \"r\", addTagIds: [\"opaque/one\"]) { id category { id } } }", "changeRecipeTags"),
        ] {
            let response = execute(query).await;
            assert_eq!(response.errors.len(), 1, "{mode}: {response:?}");
            if mode == "offline" {
                assert_eq!(response.errors[0].extensions.as_ref().unwrap().get("code"), Some(&async_graphql::value!("service-unavailable")));
            } else {
                assert!(response.errors[0].message.contains("missing category"));
            }
            let data = response.data.into_json().unwrap();
            if path == "recipe" {
                assert_eq!(data["recipe"]["id"], "r");
                assert!(data["recipe"]["tags"].is_null());
            } else {
                assert!(data[path].is_null());
            }
        }
    }
    let response = execute("{ tagCategories { id } }").await;
    assert_eq!(response.errors.len(), 1);
    assert!(response.data.into_json().unwrap()["tagCategories"].is_null());

    let reads = fixture.lock().unwrap().category_reads;
    let response =
        execute("{ tagCategories { id } recipes { id tags { id category { id } } } }").await;
    assert_eq!(response.errors.len(), 3, "{response:?}");
    for error in &response.errors {
        assert_eq!(
            error.extensions.as_ref().unwrap().get("code"),
            Some(&async_graphql::value!("service-unavailable"))
        );
    }
    assert_eq!(fixture.lock().unwrap().category_reads, reads + 1);

    let before = serde_json::to_value(publisher.status()).unwrap()["failed"]
        .as_u64()
        .unwrap();
    let patches = fixture.lock().unwrap().patches;
    let response =
        execute("mutation { createTag(category: \"new-category\", name: \"Written\") { id } }")
            .await;
    assert_eq!(
        fixture.lock().unwrap().created.as_ref().unwrap()["name"],
        "Written"
    );
    assert_eq!(
        response.errors[0]
            .extensions
            .as_ref()
            .unwrap()
            .get("outcome"),
        Some(&async_graphql::value!("committed"))
    );
    assert_eq!(
        response.errors[0].extensions.as_ref().unwrap().get("code"),
        Some(&async_graphql::value!("service-unavailable"))
    );
    let response = execute(
        "mutation { changeRecipeTags(recipeId: \"r\", addTagIds: [\"opaque/one\"]) { id } }",
    )
    .await;
    assert_eq!(fixture.lock().unwrap().patches, patches + 1);
    assert_eq!(
        response.errors[0]
            .extensions
            .as_ref()
            .unwrap()
            .get("outcome"),
        Some(&async_graphql::value!("committed"))
    );
    assert_eq!(
        response.errors[0].extensions.as_ref().unwrap().get("code"),
        Some(&async_graphql::value!("service-unavailable"))
    );
    assert_eq!(
        serde_json::to_value(publisher.status()).unwrap()["failed"]
            .as_u64()
            .unwrap(),
        before + 1
    );
    {
        let mut state = fixture.lock().unwrap();
        state.categories_mode.clear();
        state.tag_mode = "missing".into();
    }
    let response = execute("mutation { changeRecipeTags(recipeId: \"r\") { id } }").await;
    assert!(response.errors[0].message.contains("missing category"));
    assert_eq!(
        response.errors[0]
            .extensions
            .as_ref()
            .unwrap()
            .get("outcome"),
        Some(&async_graphql::value!("committed"))
    );
    let response =
        execute("mutation { createTag(category: \"deleted\", name: \"Written\") { id } }").await;
    assert!(response.errors[0].message.contains("missing category"));
    assert_eq!(
        response.errors[0]
            .extensions
            .as_ref()
            .unwrap()
            .get("outcome"),
        Some(&async_graphql::value!("committed"))
    );
    let response = execute("{ tagCategories { id } }").await;
    assert!(response.errors.is_empty(), "{response:?}");

    {
        let mut state = fixture.lock().unwrap();
        state.tag_mode = "empty".into();
        state.categories_mode.clear();
    }
    for query in ["{ tags { id } }", "{ recipe(id: \"r\") { tags { id } } }"] {
        let response = execute(query).await;
        assert!(response.errors.is_empty(), "{response:?}");
        let data = response.data.into_json().unwrap();
        assert!(data["tags"] == json!([]) || data["recipe"]["tags"] == json!([]));
    }

    task.abort();
    match previous_endpoint {
        Some(value) => std::env::set_var("REST_ENDPOINT", value),
        None => std::env::remove_var("REST_ENDPOINT"),
    }
    match previous_nats {
        Some(value) => std::env::set_var("NATS_URL", value),
        None => std::env::remove_var("NATS_URL"),
    }
}
