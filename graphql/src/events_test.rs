use super::*;
use async_graphql::{Request, UploadValue, Variables};
use axum::{
    extract::{Path, Request as HttpRequest, State},
    http::StatusCode,
    middleware::{self, Next},
    response::{IntoResponse, Response},
    routing::{delete, get, post, put},
    Json, Router,
};
use futures::StreamExt;
use serde_json::{json, Value};
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};

fn test_settings() -> ConnectionSettings {
    let url = std::env::var("NATS_TEST_URL")
        .expect("Run mise run test-message-bus against its isolated broker");
    ConnectionSettings { url }
}

impl ConnectionSettings {
    async fn consumer(&self, name: &str) -> consumer::PullConsumer {
        jetstream::new(self.connect().await.unwrap())
            .get_consumer_from_stream(name, STREAM)
            .await
            .unwrap()
    }
}

async fn next_message(consumer: &consumer::PullConsumer) -> jetstream::Message {
    let mut messages = consumer
        .fetch()
        .max_messages(1)
        .expires(Duration::from_secs(40))
        .messages()
        .await
        .unwrap();
    tokio::time::timeout(Duration::from_secs(45), messages.next())
        .await
        .unwrap()
        .expect("expected a durable event")
        .unwrap()
}

async fn assert_events(consumer: &consumer::PullConsumer, expected: &[(&str, EventKind)]) {
    for (id, kind) in expected {
        let message = next_message(consumer).await;
        let event: RecipeEvent = serde_json::from_slice(&message.payload).unwrap();
        assert_eq!(event.version, 1);
        assert_eq!(event.recipe_id, *id);
        assert_eq!(&event.kind, kind);
        message.double_ack().await.unwrap();
    }
}

async fn create_recipe(Json(body): Json<Value>) -> (StatusCode, Json<Value>) {
    if body["name"] == "invalid" {
        return (StatusCode::BAD_REQUEST, Json(json!({"error": "invalid"})));
    }
    let id = if body["name"] == "partial-create" {
        "partial-create"
    } else {
        "42"
    };
    (
        StatusCode::OK,
        Json(json!({
            "id": id,
            "name": body["name"],
            "createdAt": "2026-10-23T13:00:00.123456Z",
            "updatedAt": "2026-10-23T13:00:00.123456Z"
        })),
    )
}

async fn update_recipe(
    Path(id): Path<String>,
    Json(body): Json<Value>,
) -> (StatusCode, Json<Value>) {
    if body["name"] == "invalid" {
        return (
            StatusCode::UNPROCESSABLE_ENTITY,
            Json(json!({
                "detail": "Recipe validation failed.", "code": "schema-validation-failed",
                "errors": [
                    {"detail": "Name is required.", "pointer": "/name"},
                    {"detail": "Expected a string.", "pointer": "/ingredients/0/amount"}
                ]
            })),
        );
    }
    (
        StatusCode::OK,
        Json(json!({
            "id": id,
            "name": body["name"],
            "createdAt": "2026-10-23T13:00:00.123456Z",
            "updatedAt": "2026-10-23T13:00:00.123456Z"
        })),
    )
}

async fn inspirations(Path(id): Path<String>) -> StatusCode {
    if id == "partial-create" {
        StatusCode::SERVICE_UNAVAILABLE
    } else {
        StatusCode::NO_CONTENT
    }
}

async fn put_inspirations(Path(id): Path<String>, Json(urls): Json<Vec<String>>) -> Response {
    if urls == ["https://", "https://例え.テスト/食事", "not-a-url"] {
        return (
            StatusCode::UNPROCESSABLE_ENTITY,
            Json(json!({
                "detail": "Inspiration validation failed.", "code": "invalid-url",
                "errors": [
                    {"detail": "Missing host.", "pointer": "/0"},
                    {"detail": "Expected a web URL.", "pointer": "/2", "extra": true},
                    {"detail": "Unmapped.", "pointer": "/other"}
                ]
            })),
        )
            .into_response();
    }
    inspirations(Path(id)).await.into_response()
}

#[derive(Default)]
struct BackendState {
    offline: String,
    requests: Vec<(String, String)>,
}

async fn simulate_outage(
    State(state): State<Arc<Mutex<BackendState>>>,
    request: HttpRequest,
    next: Next,
) -> Response {
    let path = request.uri().path().to_owned();
    let offline = {
        let mut state = state.lock().unwrap();
        state
            .requests
            .push((request.method().to_string(), path.clone()));
        path.split('/').nth(1) == Some(state.offline.as_str())
    };
    if offline {
        StatusCode::SERVICE_UNAVAILABLE.into_response()
    } else {
        next.run(request).await
    }
}

struct Backend {
    task: tokio::task::JoinHandle<()>,
    previous_endpoint: Option<std::ffi::OsString>,
}

impl Drop for Backend {
    fn drop(&mut self) {
        self.task.abort();
        match &self.previous_endpoint {
            Some(endpoint) => std::env::set_var("REST_ENDPOINT", endpoint),
            None => std::env::remove_var("REST_ENDPOINT"),
        }
    }
}

async fn mock_backend(state: Arc<Mutex<BackendState>>) -> Backend {
    let app = Router::new()
        .route(
            "/recipes",
            post(create_recipe)
                .get(|| async { Json(json!([])) })
                .delete(|| async { StatusCode::NO_CONTENT }),
        )
        .route(
            "/recipes/{id}",
            get(|| async {
                Json(json!({
                    "id": "42",
                    "name": "Recipe",
                    "createdAt": "2026-10-23T13:00:00.123456Z",
                    "updatedAt": "2026-10-23T13:00:00.123456Z"
                }))
            })
            .patch(update_recipe)
            .delete(|Path(id): Path<String>| async move {
                if id == "missing" {
                    StatusCode::NOT_FOUND
                } else {
                    StatusCode::NO_CONTENT
                }
            }),
        )
        .route("/ratings", delete(|| async { StatusCode::NO_CONTENT }))
        .route(
            "/ratings/{id}",
            put(|body: String| async move {
                if body.contains("rating=-1") {
                    (StatusCode::BAD_REQUEST, Json(json!({"error": "invalid"})))
                } else {
                    (StatusCode::OK, Json(json!({"rating": 4.0, "count": 1})))
                }
            }),
        )
        .route("/images", delete(|| async { StatusCode::NO_CONTENT }))
        .route(
            "/images/{id}/order",
            put(|Path(id): Path<String>, Json(image_ids): Json<Vec<String>>| async move {
                if id == "42" && image_ids == ["b", "a"] {
                    (
                        StatusCode::OK,
                        Json(json!([
                            {
                                "recipeId": "42", "id": "b",
                                "modified": "2026-10-23T11:00:00Z",
                                "url": "/opaque/second.png", "thumbUrl": "/opaque/second-thumb.png",
                                "width": 640, "height": 480, "size": 12345
                            },
                            {
                                "recipeId": "42", "id": "a",
                                "modified": "2026-10-23T10:00:00Z",
                                "url": "/opaque/full.png", "thumbUrl": "/opaque/thumb.png",
                                "width": 640, "height": 480, "size": 12345
                            }
                        ])),
                    )
                } else {
                    (
                        StatusCode::BAD_REQUEST,
                        Json(json!({
                            "type": "about:blank", "title": "Bad Request", "status": 400,
                            "detail": "Invalid image order", "code": "invalid-image-order",
                            "errors": [{"detail": "Invalid image order", "pointer": ""}]
                        })),
                    )
                }
            }),
        )
        .route(
            "/images/{recipe_id}/{image_id}",
            delete(
                |Path((_recipe_id, image_id)): Path<(String, String)>| async move {
                    if image_id == "missing" {
                        (
                            StatusCode::NOT_FOUND,
                            Json(json!({
                                "detail": "Image not found",
                                "code": "image-not-found"
                            })),
                        )
                    } else {
                        (StatusCode::NO_CONTENT, Json(json!({})))
                    }
                },
            ),
        )
        .route(
            "/images/{id}",
            post(|Path(id): Path<String>| async move {
                match id.as_str() {
                    "invalid" => (
                        StatusCode::BAD_REQUEST,
                        Json(json!({
                            "detail": "Invalid image", "code": "invalid-image"
                        })),
                    ),
                    "malformed" => (StatusCode::CREATED, Json(json!({}))),
                    _ => (
                        StatusCode::CREATED,
                        Json(json!({
                            "recipeId": id, "id": "a".repeat(64),
                            "modified": "2026-10-23T10:00:00Z",
                            "url": "/opaque/full.png", "thumbUrl": "/opaque/thumb.png",
                            "width": 640, "height": 480, "size": 12345
                        })),
                    ),
                }
            }),
        )
        .route(
            "/inspirations/",
            delete(|| async { StatusCode::NO_CONTENT }),
        )
        .route(
            "/inspirations/{id}",
            put(put_inspirations)
                .get(|| async { Json(json!(["https://example.com"])) })
                .delete(inspirations),
        )
        .route("/tags", post(|| async { StatusCode::NO_CONTENT }))
        .route("/tags/{id}", delete(|| async { StatusCode::NO_CONTENT }))
        .route(
            "/tags/recipes/{id}/assignments/{tag}",
            put(|| async { StatusCode::NO_CONTENT })
                .delete(|| async { StatusCode::NO_CONTENT }),
        )
        .layer(middleware::from_fn_with_state(state, simulate_outage));
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let previous_endpoint = std::env::var_os("REST_ENDPOINT");
    std::env::set_var(
        "REST_ENDPOINT",
        format!("http://{}", listener.local_addr().unwrap()),
    );
    let task = tokio::spawn(async move { axum::serve(listener, app).await.unwrap() });
    Backend {
        task,
        previous_endpoint,
    }
}

async fn execute(schema: &crate::schema::ApiSchema, query: &str, succeeds: bool) {
    let response = schema
        .execute(Request::new(query).data(crate::test_context("owner")))
        .await;
    assert_eq!(response.errors.is_empty(), succeeds, "{response:?}");
}

#[tokio::test]
async fn denied_mutations_have_no_backend_side_effects() {
    let _environment_lock = crate::REST_ENDPOINT_TEST_MUTEX.lock().await;
    let calls = Arc::new(AtomicUsize::new(0));
    let backend_calls = calls.clone();
    let app = Router::new().fallback(move || {
        backend_calls.fetch_add(1, Ordering::SeqCst);
        async { StatusCode::NO_CONTENT }
    });
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let previous_endpoint = std::env::var_os("REST_ENDPOINT");
    std::env::set_var(
        "REST_ENDPOINT",
        format!("http://{}", listener.local_addr().unwrap()),
    );
    let backend = tokio::spawn(async move { axum::serve(listener, app).await.unwrap() });
    let schema = crate::schema::build_schema(crate::mode::RuntimeMode::Testing, None);
    for (role, query, expected_status) in [
        (
            "member",
            r#"mutation { createRecipe(value: {name: "Denied"}) { id } }"#,
            403,
        ),
        (
            "member",
            r#"mutation { updateRecipe(id: "42", value: {name: "Denied", inspirations: ["https://example.com"]}) { id } }"#,
            403,
        ),
        (
            "anonymous",
            r#"mutation { updateRecipe(id: "42", value: {name: "Denied", inspirations: ["https://example.com"]}) { id } }"#,
            401,
        ),
        ("member", r#"mutation { deleteRecipe(id: "42") }"#, 403),
        (
            "member",
            r#"mutation { deleteImage(recipeId: "42", imageId: "a") }"#,
            403,
        ),
        (
            "member",
            r#"mutation { reorderImages(recipeId: "42", imageIds: ["a", "b"]) { id } }"#,
            403,
        ),
        (
            "anonymous",
            r#"mutation { rate(id: "42", rating: 5) { count } }"#,
            401,
        ),
        (
            "member",
            r#"mutation { createTag(category: "course", name: "Denied") { id } }"#,
            403,
        ),
        (
            "anonymous",
            r#"mutation { createTag(category: "course", name: "Denied") { id } }"#,
            401,
        ),
        ("member", r#"mutation { deleteTag(id: "42") }"#, 403),
        ("anonymous", r#"mutation { deleteTag(id: "42") }"#, 401),
        (
            "member",
            r#"mutation { addRecipeTag(recipeId: "42", tagId: "42") }"#,
            403,
        ),
        (
            "anonymous",
            r#"mutation { removeRecipeTag(recipeId: "42", tagId: "42") }"#,
            401,
        ),
    ] {
        let response = schema
            .execute(Request::new(query).data(crate::test_context(role)))
            .await;
        assert_eq!(response.errors.len(), 1, "{response:?}");
        let extensions = response.errors[0].extensions.as_ref().unwrap();
        assert_eq!(
            extensions.get("status"),
            Some(&async_graphql::value!(expected_status))
        );
        assert_eq!(
            extensions.get("code"),
            Some(&async_graphql::value!(if expected_status == 401 {
                "authentication-required"
            } else {
                "forbidden"
            }))
        );
    }

    let mut upload = Request::new(
        "mutation($file: Upload!) { addImage(recipeId: \"42\", file: $file) { url } }",
    )
    .variables(Variables::from_json(json!({"file": null})))
    .data(crate::test_context("member"));
    upload.set_upload(
        "variables.file",
        UploadValue {
            filename: "image.svg".into(),
            content_type: Some("image/svg+xml".into()),
            content: std::fs::File::open("testdata/image.svg").unwrap(),
        },
    );
    let response = schema.execute(upload).await;
    assert_eq!(
        response.errors[0].extensions.as_ref().unwrap().get("code"),
        Some(&async_graphql::value!("forbidden"))
    );
    assert_eq!(calls.load(Ordering::SeqCst), 0);
    backend.abort();
    if let Some(value) = previous_endpoint {
        std::env::set_var("REST_ENDPOINT", value);
    } else {
        std::env::remove_var("REST_ENDPOINT");
    }
}

#[tokio::test]
async fn inspiration_validation_preserves_entries_order_and_partial_effects() {
    let _lock = crate::REST_ENDPOINT_TEST_MUTEX.lock().await;
    let state = Arc::new(Mutex::new(BackendState::default()));
    let _backend = mock_backend(state.clone()).await;
    let publisher = EventPublisher::new(ConnectionSettings {
        url: "nats://127.0.0.1:1".into(),
    });
    let schema = crate::schema::build_schema(
        crate::mode::RuntimeMode::Production,
        Some(publisher.clone()),
    );
    for (query, expected_requests, partial) in [
        (
            r#"mutation { createRecipe(value: {name: "Recipe", inspirations: ["https://", "https://例え.テスト/食事", "not-a-url"]}) { id } }"#,
            vec![("POST", "/recipes"), ("PUT", "/inspirations/42")],
            true,
        ),
        (
            r#"mutation { updateRecipe(id: "42", value: {name: "Recipe", inspirations: ["https://", "https://例え.テスト/食事", "not-a-url"]}) { id } }"#,
            vec![("PUT", "/inspirations/42")],
            false,
        ),
    ] {
        state.lock().unwrap().requests.clear();
        let response = schema
            .execute(Request::new(query).data(crate::test_context("owner")))
            .await;
        assert_eq!(response.errors.len(), 1, "{response:?}");
        let error = &response.errors[0];
        assert_eq!(error.message, "Inspiration validation failed.");
        let extensions = error.extensions.as_ref().unwrap();
        assert_eq!(extensions.get("code"), Some(&"invalid-url".into()));
        assert_eq!(extensions.get("status"), Some(&422.into()));
        assert_eq!(extensions.get("field"), None);
        assert_eq!(
            extensions.get("errors"),
            Some(&async_graphql::value!([
                {"detail": "Missing host.", "argumentName": "value", "pointer": "/inspirations/0"},
                {"detail": "Expected a web URL.", "argumentName": "value", "pointer": "/inspirations/2", "extra": true},
                {"detail": "Unmapped.", "argumentName": null, "pointer": "/other"}
            ]))
        );
        assert_eq!(
            extensions.get("recipeId"),
            partial.then_some(&async_graphql::value!("42"))
        );
        assert_eq!(
            extensions.get("completedSteps"),
            partial.then_some(&async_graphql::value!(["recipe-created"]))
        );
        assert_eq!(
            extensions.get("outcome"),
            partial.then_some(&async_graphql::value!("partial"))
        );
        assert_eq!(
            state.lock().unwrap().requests,
            expected_requests
                .into_iter()
                .map(|(method, path)| (method.to_owned(), path.to_owned()))
                .collect::<Vec<_>>(),
        );
    }
    assert_eq!(publisher.status().published, 0);
    assert_eq!(publisher.status().failed, 1);
}

#[tokio::test]
async fn unavailable_writes_have_unknown_outcomes_and_publish_no_events() {
    let _lock = crate::REST_ENDPOINT_TEST_MUTEX.lock().await;
    let state = Arc::new(Mutex::new(BackendState::default()));
    let _backend = mock_backend(state.clone()).await;
    let publisher = EventPublisher::new(ConnectionSettings {
        url: "nats://127.0.0.1:1".into(),
    });
    let schema = crate::schema::build_schema(
        crate::mode::RuntimeMode::Production,
        Some(publisher.clone()),
    );
    for (service, query, expected_requests) in [
        (
            "recipes",
            r#"mutation { createRecipe(value: {name: "Recipe"}) { id } }"#,
            vec![("POST", "/recipes")],
        ),
        (
            "recipes",
            r#"mutation { updateRecipe(id: "42", value: {name: "Recipe"}) { id } }"#,
            vec![("PATCH", "/recipes/42")],
        ),
        (
            "recipes",
            r#"mutation { deleteRecipe(id: "42") }"#,
            vec![("DELETE", "/recipes/42")],
        ),
        (
            "images",
            r#"mutation { deleteImage(recipeId: "42", imageId: "a") }"#,
            vec![("DELETE", "/images/42/a")],
        ),
        (
            "images",
            r#"mutation { reorderImages(recipeId: "42", imageIds: ["a", "b"]) { id } }"#,
            vec![("PUT", "/images/42/order")],
        ),
        (
            "ratings",
            r#"mutation { rate(id: "42", rating: 5) { count } }"#,
            vec![("PUT", "/ratings/42")],
        ),
        (
            "inspirations",
            r#"mutation { updateRecipe(id: "42", value: {inspirations: ["https://example.com"]}) { id } }"#,
            vec![("PUT", "/inspirations/42")],
        ),
        (
            "inspirations",
            r#"mutation { updateRecipe(id: "42", value: {name: "Recipe", inspirations: ["https://example.com"]}) { id } }"#,
            vec![("PUT", "/inspirations/42")],
        ),
        (
            "tags",
            r#"mutation { createTag(category: "cuisine", name: "Tag") { id } }"#,
            vec![("POST", "/tags"), ("POST", "/search/tags/reindex")],
        ),
        (
            "tags",
            r#"mutation { deleteTag(id: "42") }"#,
            vec![("DELETE", "/tags/42"), ("POST", "/search/tags/reindex")],
        ),
        (
            "tags",
            r#"mutation { addRecipeTag(recipeId: "42", tagId: "42") }"#,
            vec![
                ("GET", "/recipes/42"),
                ("PUT", "/tags/recipes/42/assignments/42"),
            ],
        ),
        (
            "tags",
            r#"mutation { removeRecipeTag(recipeId: "42", tagId: "42") }"#,
            vec![
                ("GET", "/recipes/42"),
                ("DELETE", "/tags/recipes/42/assignments/42"),
            ],
        ),
    ] {
        {
            let mut state = state.lock().unwrap();
            state.offline = service.into();
            state.requests.clear();
        }
        let response = schema
            .execute(Request::new(query).data(crate::test_context("owner")))
            .await;
        assert_eq!(response.errors.len(), 1, "{response:?}");
        let extensions = response.errors[0].extensions.as_ref().unwrap();
        assert_eq!(
            extensions.get("code"),
            Some(&async_graphql::value!("service-unavailable"))
        );
        assert_eq!(
            extensions.get("outcome"),
            Some(&async_graphql::value!("unknown"))
        );
        assert_eq!(extensions.get("service"), Some(&service.into()));
        assert_eq!(extensions.get("dispatched"), None);
        assert_eq!(
            state.lock().unwrap().requests,
            expected_requests
                .into_iter()
                .map(|(method, path)| (method.to_owned(), path.to_owned()))
                .collect::<Vec<_>>(),
            "{query}"
        );
    }
    assert_eq!(publisher.status().published, 0);
    assert_eq!(publisher.status().failed, 0);
    assert!(!publisher.status().connected);

    // A failed prerequisite read is different: the tag write is never dispatched.
    for query in [
        r#"mutation { addRecipeTag(recipeId: "42", tagId: "42") }"#,
        r#"mutation { removeRecipeTag(recipeId: "42", tagId: "42") }"#,
    ] {
        {
            let mut state = state.lock().unwrap();
            state.offline = "recipes".into();
            state.requests.clear();
        }
        let response = schema
            .execute(Request::new(query).data(crate::test_context("owner")))
            .await;
        assert_eq!(response.errors.len(), 1, "{response:?}");
        let extensions = response.errors[0].extensions.as_ref().unwrap();
        assert_eq!(
            extensions.get("code"),
            Some(&async_graphql::value!("service-unavailable"))
        );
        assert_eq!(
            extensions.get("service"),
            Some(&async_graphql::value!("recipes"))
        );
        assert_eq!(extensions.get("outcome"), None);
        assert_eq!(extensions.get("dispatched"), None);
        assert_eq!(
            state.lock().unwrap().requests,
            [("GET".into(), "/recipes/42".into())]
        );
    }
    assert_eq!(publisher.status().published, 0);
    assert_eq!(publisher.status().failed, 0);
}

#[tokio::test]
async fn partial_writes_report_confirmed_steps_and_publish_only_confirmed_events() {
    let _lock = crate::REST_ENDPOINT_TEST_MUTEX.lock().await;
    let state = Arc::new(Mutex::new(BackendState::default()));
    let _backend = mock_backend(state.clone()).await;
    let publisher = EventPublisher::new(ConnectionSettings {
        url: "nats://127.0.0.1:1".into(),
    });
    let schema = crate::schema::build_schema(
        crate::mode::RuntimeMode::Production,
        Some(publisher.clone()),
    );

    for (index, (offline, query, service, outcome, step, requests)) in [
        (
            "inspirations",
            r#"mutation { createRecipe(value: {name: "Partial", inspirations: ["https://example.com"]}) { id } }"#,
            "inspirations",
            "unknown",
            "recipe-created",
            vec![("POST", "/recipes"), ("PUT", "/inspirations/42")],
        ),
        (
            "recipes",
            r#"mutation { updateRecipe(id: "42", value: {name: "Partial", inspirations: ["https://example.com"]}) { id } }"#,
            "recipes",
            "unknown",
            "inspirations-updated",
            vec![("PUT", "/inspirations/42"), ("PATCH", "/recipes/42")],
        ),
        (
            "",
            r#"mutation { updateRecipe(id: "42", value: {name: "invalid", inspirations: ["https://example.com"]}) { id } }"#,
            "recipes",
            "partial",
            "inspirations-updated",
            vec![("PUT", "/inspirations/42"), ("PATCH", "/recipes/42")],
        ),
    ].into_iter().enumerate() {
        {
            let mut state = state.lock().unwrap();
            state.offline = offline.into();
            state.requests.clear();
        }
        let response = schema
            .execute(Request::new(query).data(crate::test_context("owner")))
            .await;
        assert_eq!(response.errors.len(), 1, "{response:?}");
        let extensions = response.errors[0].extensions.as_ref().unwrap();
        if outcome == "unknown" {
            assert_eq!(extensions.get("code"), Some(&"service-unavailable".into()));
            assert_eq!(extensions.get("service"), Some(&service.into()));
        } else {
            assert_eq!(extensions.get("code"), Some(&"schema-validation-failed".into()));
            assert_eq!(extensions.get("status"), Some(&422.into()));
            assert_eq!(extensions.get("field"), None);
            assert_eq!(
                extensions.get("errors"),
                Some(&async_graphql::value!([
                    {"detail": "Name is required.", "argumentName": "value", "pointer": "/name"},
                    {"detail": "Expected a string.", "argumentName": "value", "pointer": "/ingredients/0/amount"}
                ]))
            );
        }
        assert_eq!(extensions.get("outcome"), Some(&outcome.into()));
        assert_eq!(extensions.get("dispatched"), None);
        assert_eq!(extensions.get("recipeId"), Some(&"42".into()));
        assert_eq!(extensions.get("completedSteps"), Some(&async_graphql::value!([step])));
        assert_eq!(
            state.lock().unwrap().requests,
            requests.into_iter().map(|(method, path)| (method.to_owned(), path.to_owned())).collect::<Vec<_>>(),
            "{query}"
        );
        assert_eq!(publisher.status().published, 0);
        assert_eq!(publisher.status().failed, (index + 1) as u64);
    }
}

#[tokio::test]
#[ignore = "Requires an isolated JetStream broker; run mise run test-message-bus"]
async fn bus_contract() {
    let _lock = crate::REST_ENDPOINT_TEST_MUTEX.lock().await;
    let settings = test_settings();
    provision_with_settings(test_settings()).await.unwrap();
    provision_with_settings(test_settings()).await.unwrap();
    let context = jetstream::new(settings.connect().await.unwrap());
    let mut stream = context.get_stream(STREAM).await.unwrap();
    assert_eq!(
        stream.info().await.unwrap().state.messages,
        0,
        "Test broker must be empty"
    );

    let publisher = EventPublisher::new(test_settings());
    publisher.connect().await.unwrap();
    assert!(publisher.status().connected);
    let state = Arc::new(Mutex::new(BackendState::default()));
    let _backend = mock_backend(state.clone()).await;
    let schema =
        crate::schema::build_schema(crate::mode::RuntimeMode::Testing, Some(publisher.clone()));
    let started = tokio::time::Instant::now();
    execute(
        &schema,
        r#"mutation { createRecipe(value: {name: "Recipe"}) { id } }"#,
        true,
    )
    .await;
    execute(&schema, r#"mutation { updateRecipe(id: "42", value: {name: "Updated", inspirations: ["https://example.com"]}) { id } }"#, true).await;
    let response = schema
        .execute(
            Request::new(
                r#"mutation { createRecipe(value: {name: "partial-create", inspirations: ["https://example.com"]}) { id } }"#,
            )
            .data(crate::test_context("owner")),
        )
        .await;
    assert_eq!(response.errors.len(), 1);
    let extensions = response.errors[0].extensions.as_ref().unwrap();
    assert_eq!(
        extensions.get("code"),
        Some(&async_graphql::value!("service-unavailable"))
    );
    assert_eq!(
        extensions.get("service"),
        Some(&async_graphql::value!("inspirations"))
    );
    assert_eq!(
        extensions.get("outcome"),
        Some(&async_graphql::value!("unknown"))
    );
    assert_eq!(
        extensions.get("recipeId"),
        Some(&async_graphql::value!("partial-create"))
    );
    assert_eq!(
        extensions.get("completedSteps"),
        Some(&async_graphql::value!(["recipe-created"]))
    );

    let response = schema
        .execute(
            Request::new(
                r#"mutation { updateRecipe(id: "42", value: {name: "invalid", inspirations: ["https://example.com"]}) { id } }"#,
            )
            .data(crate::test_context("owner")),
        )
        .await;
    assert_eq!(response.errors.len(), 1);
    let extensions = response.errors[0].extensions.as_ref().unwrap();
    assert_eq!(
        extensions.get("outcome"),
        Some(&async_graphql::value!("partial"))
    );
    assert_eq!(
        extensions.get("recipeId"),
        Some(&async_graphql::value!("42"))
    );
    assert_eq!(
        extensions.get("completedSteps"),
        Some(&async_graphql::value!(["inspirations-updated"]))
    );
    execute(
        &schema,
        r#"mutation { updateRecipe(id: "42", value: {name: "invalid"}) { id } }"#,
        false,
    )
    .await;
    execute(
        &schema,
        r#"mutation { createRecipe(value: {name: "invalid"}) { id } }"#,
        false,
    )
    .await;
    execute(&schema, r#"mutation { updateRecipe(id: "42", value: {name: "Updated", inspirations: null}) { id } }"#, true).await;
    execute(
        &schema,
        r#"mutation { rate(id: "42", rating: 4) { count } }"#,
        true,
    )
    .await;
    execute(
        &schema,
        r#"mutation { rate(id: "42", rating: -1) { count } }"#,
        false,
    )
    .await;

    for id in ["invalid", "malformed", "42"] {
        let mut request = Request::new(
            "mutation($id: ID!, $file: Upload!, $crop: ImageCropInput) { addImage(recipeId: $id, file: $file, crop: $crop) { id url thumbUrl width height size } }"
        ).variables(Variables::from_json(json!({
            "id": id, "file": null,
            "crop": {"x": 17, "y": 29, "width": 101, "height": 83}
        }))).data(crate::test_context("owner"));
        request.set_upload(
            "variables.file",
            UploadValue {
                filename: "image.svg".into(),
                content_type: Some("image/svg+xml".into()),
                content: std::fs::File::open("testdata/image.svg").unwrap(),
            },
        );
        let response = schema.execute(request).await;
        assert_eq!(response.errors.is_empty(), id == "42", "{response:?}");
        if id == "42" {
            assert_eq!(
                response.data.into_json().unwrap(),
                json!({"addImage": {
                    "id": "a".repeat(64),
                    "url": "/opaque/full.png", "thumbUrl": "/opaque/thumb.png",
                    "width": 640, "height": 480, "size": 12345
                }})
            );
        }
    }

    execute(
        &schema,
        r#"mutation { deleteImage(recipeId: "42", imageId: "a") }"#,
        true,
    )
    .await;
    let response = schema
        .execute(
            Request::new(r#"mutation { deleteImage(recipeId: "42", imageId: "missing") }"#)
                .data(crate::test_context("owner")),
        )
        .await;
    assert!(response.errors.is_empty(), "{response:?}");
    assert_eq!(
        response.data.into_json().unwrap(),
        json!({"deleteImage": false})
    );
    let response = schema
        .execute(
            Request::new(
                r#"mutation { reorderImages(recipeId: "42", imageIds: ["b", "a"]) { id url } }"#,
            )
            .data(crate::test_context("owner")),
        )
        .await;
    assert!(response.errors.is_empty(), "{response:?}");
    assert_eq!(
        response.data.into_json().unwrap(),
        json!({"reorderImages": [
            {"id": "b", "url": "/opaque/second.png"},
            {"id": "a", "url": "/opaque/full.png"}
        ]})
    );
    let response = schema
        .execute(
            Request::new(
                r#"mutation { reorderImages(recipeId: "42", imageIds: ["a", "a"]) { id } }"#,
            )
            .data(crate::test_context("owner")),
        )
        .await;
    assert_eq!(response.errors.len(), 1, "{response:?}");
    assert_eq!(
        response.errors[0].extensions.as_ref().unwrap().get("code"),
        Some(&async_graphql::value!("invalid-image-order"))
    );

    execute(&schema, r#"mutation { deleteRecipe(id: "42") }"#, true).await;
    execute(&schema, r#"mutation { deleteRecipe(id: "missing") }"#, true).await;
    execute(&schema, "{ recipes { id } }", true).await;
    publisher.notify("42", EventKind::TagsChanged).await;
    for (service, query, completed_step) in [
        (
            "inspirations",
            r#"mutation { createRecipe(value: {name: "Partial", inspirations: ["https://example.com"]}) { id } }"#,
            "recipe-created",
        ),
        (
            "recipes",
            r#"mutation { updateRecipe(id: "42", value: {name: "Partial", inspirations: ["https://example.com"]}) { id } }"#,
            "inspirations-updated",
        ),
    ] {
        state.lock().unwrap().offline = service.into();
        let response = schema
            .execute(Request::new(query).data(crate::test_context("owner")))
            .await;
        assert_eq!(response.errors.len(), 1, "{response:?}");
        let extensions = response.errors[0].extensions.as_ref().unwrap();
        assert_eq!(
            extensions.get("code"),
            Some(&async_graphql::value!("service-unavailable"))
        );
        assert_eq!(
            extensions.get("service"),
            Some(&async_graphql::value!(service))
        );
        assert_eq!(extensions.get("dispatched"), None);
        assert_eq!(
            extensions.get("outcome"),
            Some(&async_graphql::value!("unknown"))
        );
        assert_eq!(
            extensions.get("recipeId"),
            Some(&async_graphql::value!("42"))
        );
        assert_eq!(
            extensions.get("completedSteps"),
            Some(&async_graphql::value!([completed_step]))
        );
    }
    state.lock().unwrap().offline.clear();

    let expected = [
        ("42", EventKind::RecipeChanged),
        ("42", EventKind::InspirationsChanged),
        ("42", EventKind::RecipeChanged),
        ("partial-create", EventKind::RecipeChanged),
        ("42", EventKind::InspirationsChanged),
        ("42", EventKind::InspirationsChanged),
        ("42", EventKind::RecipeChanged),
        ("42", EventKind::RatingChanged),
        ("42", EventKind::ImageChanged),
        ("42", EventKind::ImageChanged),
        ("42", EventKind::ImageChanged),
        ("42", EventKind::RecipeDeleted),
        ("42", EventKind::TagsChanged),
        ("42", EventKind::RecipeChanged),
        ("42", EventKind::InspirationsChanged),
    ];
    let search = settings.consumer(CONSUMERS[0]).await;
    assert_events(&search, &expected).await;
    assert!(
        started.elapsed() < Duration::from_secs(5),
        "Healthy publication/delivery exceeded five seconds"
    );
    let browse = settings.consumer(CONSUMERS[1]).await;
    assert_events(&browse, &expected).await;
    assert_eq!(publisher.status().published, expected.len() as u64);
    assert_eq!(publisher.status().failed, 0);
    assert_eq!(
        stream.info().await.unwrap().state.messages,
        expected.len() as u64
    );

    let event = RecipeEvent::new("duplicate", EventKind::RecipeChanged);
    publisher.publish(&event).await.unwrap();
    publisher.publish(&event).await.unwrap();
    assert_eq!(
        stream.info().await.unwrap().state.messages,
        expected.len() as u64 + 1
    );
    assert_events(&search, &[("duplicate", EventKind::RecipeChanged)]).await;
    assert_events(&browse, &[("duplicate", EventKind::RecipeChanged)]).await;

    let mut wrong_config = stream_config();
    wrong_config.max_bytes /= 2;
    context.update_stream(wrong_config).await.unwrap();
    assert!(provision_with_settings(test_settings()).await.is_err());
    context.update_stream(stream_config()).await.unwrap();
    let mut wrong_consumer = consumer_config(CONSUMERS[0]);
    wrong_consumer.max_ack_pending = 8;
    stream.update_consumer(wrong_consumer).await.unwrap();
    assert!(provision_with_settings(test_settings()).await.is_err());
    stream
        .update_consumer(consumer_config(CONSUMERS[0]))
        .await
        .unwrap();

    let retained = stream.info().await.unwrap().state.clone();
    let mut full_config = stream_config();
    full_config.max_bytes = retained.bytes as i64;
    context.update_stream(full_config).await.unwrap();
    execute(
        &schema,
        r#"mutation { createRecipe(value: {name: "Capacity"}) { id } }"#,
        true,
    )
    .await;
    assert_eq!(publisher.status().failed, 1);
    assert_eq!(
        stream.info().await.unwrap().state.messages,
        retained.messages
    );
    assert_eq!(stream.info().await.unwrap().state.bytes, retained.bytes);
    context.update_stream(stream_config()).await.unwrap();

    let mut expiring_config = stream_config();
    expiring_config.max_age = Duration::from_millis(200);
    expiring_config.duplicate_window = Duration::from_millis(100);
    context.update_stream(expiring_config).await.unwrap();
    tokio::time::sleep(Duration::from_millis(500)).await;
    let state = &stream.info().await.unwrap().state;
    assert_eq!(state.messages, 0);
    assert!(
        state.first_sequence > 1,
        "Retention gaps must be observable"
    );
    context.update_stream(stream_config()).await.unwrap();

    publisher
        .notify("restart-marker", EventKind::RecipeChanged)
        .await;
    let unacknowledged = next_message(&search).await;
    let event: RecipeEvent = serde_json::from_slice(&unacknowledged.payload).unwrap();
    assert_eq!(event.recipe_id, "restart-marker");
}

#[tokio::test]
#[ignore = "Run after broker restart using mise run test-message-bus"]
async fn bus_restart_recovery() {
    let settings = test_settings();
    provision_with_settings(test_settings()).await.unwrap();
    let mut search = settings.consumer(CONSUMERS[0]).await;
    let message = next_message(&search).await;
    assert!(
        message.info().unwrap().delivered > 1,
        "Unacknowledged event must be redelivered"
    );
    let event: RecipeEvent = serde_json::from_slice(&message.payload).unwrap();
    assert_eq!(event.recipe_id, "restart-marker");
    message.double_ack().await.unwrap();
    let mut browse = settings.consumer(CONSUMERS[1]).await;
    assert_events(&browse, &[("restart-marker", EventKind::RecipeChanged)]).await;
    assert_eq!(search.info().await.unwrap().num_ack_pending, 0);
    assert_eq!(browse.info().await.unwrap().num_ack_pending, 0);
}

#[tokio::test]
#[ignore = "Run while broker is stopped using mise run test-message-bus"]
async fn bus_outage_preserves_mutation_results() {
    let _lock = crate::REST_ENDPOINT_TEST_MUTEX.lock().await;
    let publisher = EventPublisher::new(test_settings());
    assert!(publisher.connect().await.is_err());
    let _backend = mock_backend(Arc::new(Mutex::new(BackendState::default()))).await;
    let schema =
        crate::schema::build_schema(crate::mode::RuntimeMode::Testing, Some(publisher.clone()));
    let started = tokio::time::Instant::now();
    execute(
        &schema,
        r#"mutation { createRecipe(value: {name: "Recipe"}) { id } }"#,
        true,
    )
    .await;
    assert!(
        started.elapsed() < Duration::from_secs(5),
        "Outage must not hang mutations"
    );
    assert_eq!(publisher.status().published, 0);
    assert_eq!(publisher.status().failed, 1);
    assert!(!publisher.status().connected);
}
