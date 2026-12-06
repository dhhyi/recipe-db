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
    assignment_reads: usize,
    mutable_inventory: bool,
    deleted: bool,
    added: Option<Value>,
    uncertain_write: bool,
    malformed_create: bool,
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
    let mut result = json!([
        {"id": "opaque/one", "category": category, "name": "First"},
        {"id": "opaque/two", "category": category, "name": "Second"}
    ])
    .as_array()
    .unwrap()
    .clone();
    if fixture.mutable_inventory && fixture.deleted {
        result.remove(0);
    }
    if let Some(tag) = &fixture.added {
        result.push(tag.clone());
    }
    json!(result)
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
    let mut fixture = state.lock().unwrap();
    fixture.deletes += 1;
    if fixture.mutable_inventory {
        fixture.deleted = true;
    }
    if fixture.uncertain_write {
        StatusCode::SERVICE_UNAVAILABLE
    } else {
        StatusCode::NO_CONTENT
    }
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
    if fixture.mutable_inventory {
        fixture.added =
            Some(json!({"id":"created","category":body["category"],"name":body["name"]}));
        if fixture.malformed_create {
            return (StatusCode::CREATED, Json(Value::Null));
        }
        if fixture.uncertain_write {
            return (StatusCode::SERVICE_UNAVAILABLE, Json(json!({})));
        }
        return (StatusCode::OK, Json(fixture.added.clone().unwrap()));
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
    assert!(fixture.lock().unwrap().tag_reads.is_empty());
    assert_eq!(fixture.lock().unwrap().inventory_reads, 1);
    fixture.lock().unwrap().tag_mode = "unrouted".into();
    let response = execute("{ tag(id: \"opaque/one\") { id } }").await;
    assert!(response.errors.is_empty(), "{response:?}");
    fixture.lock().unwrap().tag_mode.clear();
    fixture.lock().unwrap().inventory_offline = true;
    let response = execute("{ tag(id: \"opaque/one\") { id } }").await;
    assert!(response.errors.is_empty(), "{response:?}");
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
    assert!(response.data.into_json().unwrap()["searchTags"].is_null());
    fixture.lock().unwrap().search_mode = "legacy".into();
    let response = execute("{ searchTags(query: \"fir\", excludedTagIds: []) { id } }").await;
    assert_eq!(response.errors.len(), 1);
    assert!(response.data.into_json().unwrap()["searchTags"].is_null());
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
    assert!(response.data.into_json().unwrap()["searchTags"].is_null());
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
    assert!(response.data.into_json().unwrap()["searchTags"].is_null());

    fixture.lock().unwrap().search_mode = "malformed".into();
    let response = execute("{ searchTags(query: \"fir\", excludedTagIds: []) { id } }").await;
    assert_eq!(response.errors.len(), 1);
    assert!(response.data.into_json().unwrap()["searchTags"].is_null());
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
    assert!(response.errors.is_empty(), "{response:?}");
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
    let mut fixture = state.lock().unwrap();
    fixture.assignment_reads += 1;
    Json(tags(&fixture))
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
    let response = execute("{ tags(category: \"missing\") { id } }").await;
    assert_eq!(response.errors[0].message, "The category does not exist.");
    let extensions = response.errors[0].extensions.as_ref().unwrap();
    assert_eq!(
        extensions.get("code"),
        Some(&async_graphql::value!("invalid-category"))
    );
    assert_eq!(
        extensions.get("errors"),
        Some(&async_graphql::value!([{
            "detail": "The category does not exist.",
            "argumentName": "category"
        }]))
    );
    assert_eq!(extensions.get("status"), Some(&async_graphql::value!(422)));
    {
        let state = fixture.lock().unwrap();
        assert_eq!(state.filter, None);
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
    assert_eq!(fixture.lock().unwrap().category_reads, 0);
    assert_eq!(fixture.lock().unwrap().assignment_reads, 2);
    {
        let mut state = fixture.lock().unwrap();
        state.category_name = "Changed".into();
    }
    let response = execute(query).await;
    assert!(response.errors.is_empty(), "{response:?}");
    assert_eq!(
        response.data.into_json().unwrap()["recipes"][0]["tags"][0]["category"]["name"],
        "New"
    );
    assert_eq!(fixture.lock().unwrap().category_reads, 0);
    assert_eq!(fixture.lock().unwrap().assignment_reads, 4);
    {
        let mut state = fixture.lock().unwrap();
        state.category_name.clear();
        state.tag_mode.clear();
    }
    let response = execute(query).await;
    assert!(response.errors.is_empty(), "{response:?}");
    assert_eq!(
        response.data.into_json().unwrap()["recipes"][0]["tags"]
            .as_array()
            .unwrap()
            .len(),
        2
    );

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
        let schema =
            crate::schema::build_schema(crate::mode::RuntimeMode::Testing, Some(publisher.clone()));
        let execute = |query: &'static str| {
            schema.execute(
                Request::new(query)
                    .data(crate::test_context("owner"))
                    .data(crate::mode::RuntimeMode::Testing),
            )
        };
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
    let schema =
        crate::schema::build_schema(crate::mode::RuntimeMode::Testing, Some(publisher.clone()));
    let execute = |query: &'static str| {
        schema.execute(Request::new(query).data(crate::test_context("owner")))
    };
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
    assert_eq!(fixture.lock().unwrap().category_reads, reads);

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
    let schema =
        crate::schema::build_schema(crate::mode::RuntimeMode::Testing, Some(publisher.clone()));
    let execute = |query: &'static str| {
        schema.execute(Request::new(query).data(crate::test_context("owner")))
    };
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
    assert_eq!(response.errors.len(), 1);

    {
        let mut state = fixture.lock().unwrap();
        state.tag_mode = "empty".into();
        state.categories_mode.clear();
    }
    let schema =
        crate::schema::build_schema(crate::mode::RuntimeMode::Testing, Some(publisher.clone()));
    let execute = |query: &'static str| {
        schema.execute(Request::new(query).data(crate::test_context("owner")))
    };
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

#[tokio::test]
async fn inventory_backoff_recovery_and_nullable_errors() {
    let _lock = crate::REST_ENDPOINT_TEST_MUTEX.lock().await;
    let fixture = Arc::new(Mutex::new(Fixture {
        inventory_offline: true,
        ..Fixture::default()
    }));
    let app = Router::new()
        .route("/tags", get(inventory))
        .route("/tags/categories", get(categories))
        .route("/search/tags", axum::routing::post(search_tags))
        .with_state(fixture.clone());
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let previous = std::env::var_os("REST_ENDPOINT");
    std::env::set_var(
        "REST_ENDPOINT",
        format!("http://{}", listener.local_addr().unwrap()),
    );
    let task = tokio::spawn(async move { axum::serve(listener, app).await.unwrap() });
    let api = super::TagsApi::new();
    assert_eq!(fixture.lock().unwrap().inventory_reads, 0);
    for mode in [
        crate::mode::RuntimeMode::Production,
        crate::mode::RuntimeMode::Testing,
        crate::mode::RuntimeMode::Backup,
    ] {
        let schema = crate::schema::build_schema(mode, None);
        assert!(schema.sdl().contains("tagCategories: [TagCategory!]"));
        let response = schema
            .execute(Request::new("{ maintenance }").data(mode))
            .await;
        assert!(response.errors.is_empty(), "{response:?}");
    }
    assert_eq!(fixture.lock().unwrap().inventory_reads, 0);
    assert_eq!(fixture.lock().unwrap().category_reads, 0);
    for failures in 1..=8 {
        let before = tokio::time::Instant::now();
        assert!(api.list_tags(None).await.is_err());
        let after = tokio::time::Instant::now();
        let mut state = api.inventory.state.lock().await;
        assert_eq!(state.failures, failures);
        assert_eq!(
            super::retry_delay(failures),
            std::time::Duration::from_secs(1 << (failures - 1).min(5))
        );
        let deadline = state.failure.as_ref().unwrap().0;
        assert!(deadline >= before + super::retry_delay(failures));
        assert!(deadline <= after + super::retry_delay(failures));
        drop(state);
        let reads = fixture.lock().unwrap().inventory_reads;
        assert!(api.list_categories().await.is_err());
        assert_eq!(fixture.lock().unwrap().inventory_reads, reads);
        state = api.inventory.state.lock().await;
        state.failure.as_mut().unwrap().0 = tokio::time::Instant::now();
    }
    fixture.lock().unwrap().inventory_offline = false;
    assert_eq!(api.list_tags(None).await.unwrap().len(), 2);
    assert_eq!(api.inventory.state.lock().await.failures, 0);
    fixture.lock().unwrap().inventory_offline = true;
    assert_eq!(api.list_tags(None).await.unwrap().len(), 2);
    api.invalidate().await;
    assert!(api.list_tags(None).await.is_err());

    let schema = crate::schema::build_schema(crate::mode::RuntimeMode::Testing, None);
    let response = schema
        .execute(
            Request::new(
                "{ maintenance tags { id } searchTags(query: \"x\", excludedTagIds: []) { id } }",
            )
            .data(crate::test_context("anonymous"))
            .data(crate::mode::RuntimeMode::Testing),
        )
        .await;
    assert_eq!(response.errors.len(), 2, "{response:?}");
    let data = response.data.into_json().unwrap();
    assert_eq!(data["maintenance"], false);
    assert!(data["tags"].is_null());
    assert!(data["searchTags"].is_null());
    fixture.lock().unwrap().inventory_offline = false;
    fixture.lock().unwrap().tag_mode = "empty".into();
    api.invalidate().await;
    assert!(api.list_tags(None).await.unwrap().is_empty());
    task.abort();
    match previous {
        Some(value) => std::env::set_var("REST_ENDPOINT", value),
        None => std::env::remove_var("REST_ENDPOINT"),
    }
}

#[tokio::test]
async fn private_testing_reset_invalidates_shared_inventory_only_in_testing_mode() {
    let _lock = crate::REST_ENDPOINT_TEST_MUTEX.lock().await;
    let fixture = Arc::new(Mutex::new(Fixture::default()));
    let backend = Router::new()
        .route("/tags", get(inventory))
        .route("/tags/categories", get(categories))
        .with_state(fixture.clone());
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let previous = std::env::var_os("REST_ENDPOINT");
    std::env::set_var(
        "REST_ENDPOINT",
        format!("http://{}", listener.local_addr().unwrap()),
    );
    let backend = tokio::spawn(async move { axum::serve(listener, backend).await.unwrap() });

    let api = super::TagsApi::new();
    let schema =
        crate::schema::build_schema_with_tags(crate::mode::RuntimeMode::Testing, None, api.clone());
    let query =
        || schema.execute(Request::new("{ tags { id } }").data(crate::test_context("owner")));
    assert_eq!(
        query().await.data.into_json().unwrap()["tags"]
            .as_array()
            .unwrap()
            .len(),
        2
    );
    fixture.lock().unwrap().tag_mode = "empty".into();

    let client = reqwest::Client::new();
    let public = crate::graphql_router(
        axum::routing::post(crate::graphql),
        crate::mode::RuntimeMode::Testing,
        crate::GraphQLState {
            schema: schema.clone(),
            auth_policy: crate::auth::AuthPolicy::from_json(
                r#"{"anonymous":{"role":"anonymous"},"tokens":[],"googleAccounts":{}}"#,
                "https://accounts.example.test",
            )
            .unwrap(),
            mode: crate::mode::RuntimeMode::Testing,
        },
        None,
    );
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let url = format!("http://{}/graphql", listener.local_addr().unwrap());
    let public = tokio::spawn(async move { axum::serve(listener, public).await.unwrap() });
    assert_eq!(
        client.delete(url).send().await.unwrap().status(),
        StatusCode::METHOD_NOT_ALLOWED
    );
    assert_eq!(
        query().await.data.into_json().unwrap()["tags"]
            .as_array()
            .unwrap()
            .len(),
        2
    );
    public.abort();

    for mode in [
        crate::mode::RuntimeMode::Production,
        crate::mode::RuntimeMode::Backup,
        crate::mode::RuntimeMode::Maintenance,
        crate::mode::RuntimeMode::Testing,
    ] {
        let app = crate::testing_reset_router(mode, api.clone());
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let url = format!("http://{}/graphql", listener.local_addr().unwrap());
        let server = tokio::spawn(async move { axum::serve(listener, app).await.unwrap() });
        let response = client.delete(&url).send().await.unwrap();
        if mode == crate::mode::RuntimeMode::Testing {
            assert_eq!(response.status(), StatusCode::NO_CONTENT);
            assert_eq!(query().await.data.into_json().unwrap()["tags"], json!([]));
            fixture.lock().unwrap().inventory_offline = true;
            assert_eq!(
                client.delete(&url).send().await.unwrap().status(),
                StatusCode::NO_CONTENT
            );
            assert!(!query().await.errors.is_empty());
            fixture.lock().unwrap().inventory_offline = false;
            assert_eq!(
                client.delete(&url).send().await.unwrap().status(),
                StatusCode::NO_CONTENT
            );
            assert_eq!(query().await.data.into_json().unwrap()["tags"], json!([]));
        } else {
            assert_eq!(response.status(), StatusCode::NOT_FOUND);
            assert_eq!(
                query().await.data.into_json().unwrap()["tags"]
                    .as_array()
                    .unwrap()
                    .len(),
                2
            );
        }
        server.abort();
    }
    assert_eq!(fixture.lock().unwrap().inventory_reads, 4);
    backend.abort();
    match previous {
        Some(value) => std::env::set_var("REST_ENDPOINT", value),
        None => std::env::remove_var("REST_ENDPOINT"),
    }
}

#[tokio::test]
async fn successful_mutations_refresh_inventory_for_subsequent_graphql_reads() {
    let _lock = crate::REST_ENDPOINT_TEST_MUTEX.lock().await;
    let fixture = Arc::new(Mutex::new(Fixture {
        mutable_inventory: true,
        ..Fixture::default()
    }));
    let app = Router::new()
        .route("/tags", get(inventory).post(create))
        .route("/tags/{id}", get(get_tag).delete(delete_tag))
        .route("/tags/categories", get(categories))
        .route("/search/tags/reindex", axum::routing::post(reindex))
        .with_state(fixture.clone());
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let previous = std::env::var_os("REST_ENDPOINT");
    std::env::set_var(
        "REST_ENDPOINT",
        format!("http://{}", listener.local_addr().unwrap()),
    );
    let server = tokio::spawn(async move { axum::serve(listener, app).await.unwrap() });
    let schema = crate::schema::build_schema(crate::mode::RuntimeMode::Testing, None);
    let execute = |query: &'static str| {
        schema.execute(
            Request::new(query)
                .data(crate::test_context("owner"))
                .data(crate::mode::RuntimeMode::Testing),
        )
    };
    let response = execute("{ maintenance tag(id: \"x\") @include(if: false) { id } }").await;
    assert!(response.errors.is_empty(), "{response:?}");
    assert_eq!(fixture.lock().unwrap().inventory_reads, 0);
    let response = execute("{ tags { id } }").await;
    assert_eq!(
        response.data.into_json().unwrap()["tags"],
        json!([{"id":"opaque/one"},{"id":"opaque/two"}])
    );
    let response =
        execute("mutation { createTag(category: \"new-category\", name: \"Added\") { id } }").await;
    assert!(response.errors.is_empty(), "{response:?}");
    assert_eq!(
        response.data.into_json().unwrap()["createTag"]["id"],
        "created"
    );
    let response = execute("{ tags { id } }").await;
    assert_eq!(
        response.data.into_json().unwrap()["tags"],
        json!([{"id":"opaque/one"},{"id":"opaque/two"},{"id":"created"}])
    );
    let response = execute("mutation { deleteTag(id: \"opaque/one\") }").await;
    assert!(response.errors.is_empty(), "{response:?}");
    let response = execute("{ tags { id } tag(id: \"opaque/one\") { id } }").await;
    assert!(response.errors.is_empty(), "{response:?}");
    let data = response.data.into_json().unwrap();
    assert_eq!(data["tags"], json!([{"id":"opaque/two"},{"id":"created"}]));
    assert!(data["tag"].is_null());
    server.abort();
    match previous {
        Some(value) => std::env::set_var("REST_ENDPOINT", value),
        None => std::env::remove_var("REST_ENDPOINT"),
    }
}

#[tokio::test]
async fn mutation_invalidates_before_reindex_and_discards_in_flight_load() {
    use tokio::sync::Semaphore;
    let _lock = crate::REST_ENDPOINT_TEST_MUTEX.lock().await;
    let started = Arc::new(Semaphore::new(0));
    let release = Arc::new(Semaphore::new(0));
    let reindex_started = Arc::new(Semaphore::new(0));
    let reindex_release = Arc::new(Semaphore::new(0));
    let reads = Arc::new(std::sync::atomic::AtomicUsize::new(0));
    let app = Router::new()
        .route(
            "/tags",
            get({
                let (started, release, reads) = (started.clone(), release.clone(), reads.clone());
                move || {
                    let (started, release, reads) =
                        (started.clone(), release.clone(), reads.clone());
                    async move {
                        if reads.fetch_add(1, std::sync::atomic::Ordering::SeqCst) == 0 {
                            started.add_permits(1);
                            release.acquire().await.unwrap().forget();
                            Json(json!([{"id":"old","category":"c","name":"Old"}]))
                        } else {
                            Json(json!([]))
                        }
                    }
                }
            }),
        )
        .route(
            "/tags/categories",
            get(|| async { Json(json!([{"id":"c","name":"C","color":"#000000"}])) }),
        )
        .route(
            "/tags/{id}",
            axum::routing::delete(|| async { StatusCode::NO_CONTENT }),
        )
        .route(
            "/search/tags/reindex",
            axum::routing::post({
                let (started, release) = (reindex_started.clone(), reindex_release.clone());
                move || {
                    let (started, release) = (started.clone(), release.clone());
                    async move {
                        started.add_permits(1);
                        release.acquire().await.unwrap().forget();
                        StatusCode::ACCEPTED
                    }
                }
            }),
        );
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let previous = std::env::var_os("REST_ENDPOINT");
    std::env::set_var(
        "REST_ENDPOINT",
        format!("http://{}", listener.local_addr().unwrap()),
    );
    let server = tokio::spawn(async move { axum::serve(listener, app).await.unwrap() });
    let api = super::TagsApi::new();
    let reader = {
        let api = api.clone();
        tokio::spawn(async move { api.list_tags(None).await.unwrap() })
    };
    started.acquire().await.unwrap().forget();
    let mutation = {
        let api = api.clone();
        tokio::spawn(async move {
            api.delete_tag("old", &crate::search::SearchApi::new())
                .await
                .unwrap()
        })
    };
    reindex_started.acquire().await.unwrap().forget();
    release.add_permits(1);
    assert!(reader.await.unwrap().is_empty());
    assert_eq!(reads.load(std::sync::atomic::Ordering::SeqCst), 2);
    assert!(api.list_tags(None).await.unwrap().is_empty());
    reindex_release.add_permits(1);
    assert!(mutation.await.unwrap());
    server.abort();
    match previous {
        Some(value) => std::env::set_var("REST_ENDPOINT", value),
        None => std::env::remove_var("REST_ENDPOINT"),
    }
}

#[tokio::test]
async fn uncertain_writes_invalidate_warm_inventory_and_keep_unknown_errors() {
    let _lock = crate::REST_ENDPOINT_TEST_MUTEX.lock().await;
    let fixture = Arc::new(Mutex::new(Fixture {
        mutable_inventory: true,
        uncertain_write: true,
        ..Fixture::default()
    }));
    let app = Router::new()
        .route("/tags", get(inventory).post(create))
        .route("/tags/{id}", get(get_tag).delete(delete_tag))
        .route("/tags/categories", get(categories))
        .route("/search/tags/reindex", axum::routing::post(reindex))
        .with_state(fixture.clone());
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let previous = std::env::var_os("REST_ENDPOINT");
    std::env::set_var(
        "REST_ENDPOINT",
        format!("http://{}", listener.local_addr().unwrap()),
    );
    let server = tokio::spawn(async move { axum::serve(listener, app).await.unwrap() });
    let schema = crate::schema::build_schema(crate::mode::RuntimeMode::Testing, None);
    let execute = |query: &'static str| {
        schema.execute(Request::new(query).data(crate::test_context("owner")))
    };
    assert!(execute("{ tags { id } }").await.errors.is_empty());
    let reads = fixture.lock().unwrap().inventory_reads;
    let response =
        execute("mutation { createTag(category: \"invalid\", name: \"X\") { id } }").await;
    assert_eq!(response.errors.len(), 1);
    assert_eq!(
        response.errors[0]
            .extensions
            .as_ref()
            .unwrap()
            .get("outcome"),
        None
    );
    assert!(execute("{ tags { id } }").await.errors.is_empty());
    assert_eq!(fixture.lock().unwrap().inventory_reads, reads);
    assert_eq!(fixture.lock().unwrap().reindexes, 0);
    for (mutation, expected) in [
        (
            "mutation { createTag(category: \"new-category\", name: \"Added\") { id } }",
            json!([{"id":"opaque/one"},{"id":"opaque/two"},{"id":"created"}]),
        ),
        (
            "mutation { deleteTag(id: \"opaque/one\") }",
            json!([{"id":"opaque/two"},{"id":"created"}]),
        ),
    ] {
        let response = execute(mutation).await;
        assert_eq!(response.errors.len(), 1);
        let extensions = response.errors[0].extensions.as_ref().unwrap();
        assert_eq!(
            extensions.get("outcome"),
            Some(&async_graphql::value!("unknown"))
        );
        assert_eq!(
            extensions.get("code"),
            Some(&async_graphql::value!("service-unavailable"))
        );
        let response = execute("{ tags { id } }").await;
        assert!(response.errors.is_empty(), "{response:?}");
        assert_eq!(response.data.into_json().unwrap()["tags"], expected);
    }
    assert_eq!(fixture.lock().unwrap().reindexes, 2);
    let reads = fixture.lock().unwrap().inventory_reads;
    fixture.lock().unwrap().inventory_offline = true;
    let response = execute("{ tags { id } }").await;
    assert!(response.errors.is_empty(), "{response:?}");
    assert_eq!(
        response.data.into_json().unwrap()["tags"],
        json!([{"id":"opaque/two"},{"id":"created"}])
    );
    assert_eq!(fixture.lock().unwrap().inventory_reads, reads);
    fixture.lock().unwrap().inventory_offline = false;
    fixture.lock().unwrap().uncertain_write = false;
    fixture.lock().unwrap().malformed_create = true;
    let response =
        execute("mutation { createTag(category: \"new-category\", name: \"Malformed\") { id } }")
            .await;
    assert_eq!(response.errors.len(), 1);
    assert_eq!(
        response.errors[0]
            .extensions
            .as_ref()
            .unwrap()
            .get("outcome"),
        Some(&async_graphql::value!("unknown"))
    );
    let response = execute("{ tags { id name } }").await;
    assert!(response.errors.is_empty(), "{response:?}");
    assert_eq!(
        response.data.into_json().unwrap()["tags"],
        json!([{"id":"opaque/two","name":"Second"},{"id":"created","name":"Malformed"}])
    );
    server.abort();
    match previous {
        Some(value) => std::env::set_var("REST_ENDPOINT", value),
        None => std::env::remove_var("REST_ENDPOINT"),
    }
}

#[tokio::test]
async fn assignment_snapshot_survives_concurrent_tag_deletion() {
    use tokio::sync::Semaphore;
    let _lock = crate::REST_ENDPOINT_TEST_MUTEX.lock().await;
    let fixture = Arc::new(Mutex::new(Fixture {
        mutable_inventory: true,
        ..Fixture::default()
    }));
    let started = Arc::new(Semaphore::new(0));
    let release = Arc::new(Semaphore::new(0));
    let app = Router::new()
        .route("/tags", get(inventory))
        .route("/tags/{id}", axum::routing::delete(delete_tag))
        .route("/tags/categories", get(categories))
        .route(
            "/tags/recipes/{id}",
            get({
                let (started, release, fixture) =
                    (started.clone(), release.clone(), fixture.clone());
                move || {
                    let (started, release, fixture) =
                        (started.clone(), release.clone(), fixture.clone());
                    async move {
                        let snapshot = tags(&fixture.lock().unwrap());
                        started.add_permits(1);
                        release.acquire().await.unwrap().forget();
                        Json(snapshot)
                    }
                }
            }),
        )
        .route("/search/tags/reindex", axum::routing::post(reindex))
        .with_state(fixture.clone());
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let previous = std::env::var_os("REST_ENDPOINT");
    std::env::set_var(
        "REST_ENDPOINT",
        format!("http://{}", listener.local_addr().unwrap()),
    );
    let server = tokio::spawn(async move { axum::serve(listener, app).await.unwrap() });
    let api = super::TagsApi::new();
    api.list_tags(None).await.unwrap();
    let reader = {
        let api = api.clone();
        tokio::spawn(async move { api.recipe_tags("r").await.unwrap() })
    };
    started.acquire().await.unwrap().forget();
    assert!(api
        .delete_tag("opaque/one", &crate::search::SearchApi::new())
        .await
        .unwrap());
    fixture.lock().unwrap().added =
        Some(json!({"id":"opaque/one","category":"empty","name":"Replacement"}));
    release.add_permits(1);
    let tags = reader.await.unwrap();
    assert_eq!(
        tags.iter().map(|tag| tag.id.as_str()).collect::<Vec<_>>(),
        ["opaque/one", "opaque/two"]
    );
    assert_eq!(tags[0].name, "First");
    assert_eq!(tags[0].category.id.as_str(), "new-category");
    release.add_permits(1);
    let updated = api.recipe_tags("r").await.unwrap();
    assert_eq!(updated.len(), 2);
    assert_eq!(updated[1].name, "Replacement");
    assert_eq!(updated[1].category.id.as_str(), "empty");
    server.abort();
    match previous {
        Some(value) => std::env::set_var("REST_ENDPOINT", value),
        None => std::env::remove_var("REST_ENDPOINT"),
    }
}
