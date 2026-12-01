use async_graphql::Request;
use axum::{
    extract::{Query, State},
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
) -> Json<Value> {
    let mut fixture = state.lock().unwrap();
    fixture.filter = query.get("category").cloned();
    Json(tags(&fixture))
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
                json!({"detail": "Invalid category", "code": "invalid-category", "field": "category"}),
            ),
        );
    }
    (
        StatusCode::OK,
        Json(json!({"id": "opaque/one", "category": body["category"], "name": body["name"]})),
    )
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
            {"id":"r1", "name":"First", "nameSortKey":"first", "createdAt":"2026-10-23T13:00:00Z", "updatedAt":"2026-10-23T13:00:00Z"},
            {"id":"r2", "name":"Second", "nameSortKey":"second", "createdAt":"2026-10-23T13:00:00Z", "updatedAt":"2026-10-23T13:00:00Z"}
        ])) }))
        .route(
            "/recipes/{id}",
            get(|| async {
                Json(json!({
                    "id": "r", "name": "Recipe", "nameSortKey": "recipe",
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
