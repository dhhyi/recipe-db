use super::*;
use async_graphql::{EmptyMutation, EmptySubscription, Object, Request, Schema};
use axum::{
    extract::{OriginalUri, State},
    http::StatusCode,
    response::IntoResponse,
    routing::get,
    Json, Router,
};
use serde_json::json;
use std::sync::{Arc, Mutex};

struct Query;

#[Object]
impl Query {
    async fn recipe(&self) -> Recipe {
        serde_json::from_str(
            r#"{
                "id": "42",
                "name": " Äpfel Straße ",
                "createdAt": "2026-10-23T13:00:00.123456Z",
                "updatedAt": "2026-10-23T13:00:00.123456Z",
                "ingredients": [
                    {"name": "legacy integer", "amount": 2},
                    {"name": "legacy decimal", "amount": 0.5},
                    {"name": "legacy high precision", "amount": 0.12345678901234567890123456789},
                    {"name": "invalid", "amount": true},
                    {"name": "omitted"}
                ]
            }"#,
        )
        .unwrap()
    }
}

struct Mutation;

#[Object]
impl Mutation {
    async fn amount(&self, value: IngredientInput) -> Option<String> {
        value.amount
    }
}

#[tokio::test]
async fn exposes_name_and_timestamps_without_a_sort_key() {
    let schema = Schema::build(Query, EmptyMutation, EmptySubscription).finish();
    let response = schema
        .execute("{ recipe { name createdAt updatedAt } }")
        .await;
    assert!(response.errors.is_empty(), "{:?}", response.errors);
    assert_eq!(
        response.data.into_json().unwrap(),
        json!({"recipe": {
            "name": " Äpfel Straße ",
            "createdAt": "2026-10-23T13:00:00.123456Z",
            "updatedAt": "2026-10-23T13:00:00.123456Z"
        }})
    );
    let response = schema.execute("{ recipe { nameSortKey } }").await;
    assert_eq!(response.errors.len(), 1);
    assert!(response.errors[0].message.contains("nameSortKey"));
}

#[tokio::test]
async fn serializes_legacy_numeric_and_invalid_backend_amounts() {
    let schema = Schema::build(Query, EmptyMutation, EmptySubscription).finish();
    let response = schema
        .execute("{ recipe { ingredients { name amount } } }")
        .await;
    assert!(response.errors.is_empty(), "{:?}", response.errors);
    assert_eq!(
        response.data.into_json().unwrap(),
        json!({"recipe": {"ingredients": [
            {"name": "legacy integer", "amount": "2"},
            {"name": "legacy decimal", "amount": "0.5"},
            {"name": "legacy high precision", "amount": "0.12345678901234567890123456789"},
            {"name": "invalid", "amount": null},
            {"name": "omitted", "amount": null}
        ]}})
    );
}

#[tokio::test]
async fn ingredient_input_accepts_string_null_and_omitted_amounts_only() {
    let schema = Schema::build(Query, Mutation, EmptySubscription).finish();
    for (input, expected) in [
        (r#"{name: "Salt", amount: "2"}"#, json!("2")),
        (r#"{name: "Salt", amount: null}"#, json!(null)),
        (r#"{name: "Salt"}"#, json!(null)),
    ] {
        let response = schema
            .execute(format!("mutation {{ amount(value: {input}) }}"))
            .await;
        assert!(response.errors.is_empty(), "{:?}", response.errors);
        assert_eq!(
            response.data.into_json().unwrap(),
            json!({"amount": expected})
        );
    }

    for amount in ["2", "0.5"] {
        let response = schema
            .execute(format!(
                "mutation {{ amount(value: {{name: \"Salt\", amount: {amount}}}) }}"
            ))
            .await;
        assert_eq!(response.errors.len(), 1);
    }
}

#[tokio::test]
async fn rejects_name_sort_key_in_recipe_input() {
    let schema = crate::schema::build_schema(crate::mode::RuntimeMode::Testing, None);
    let response = schema
        .execute(
            r#"mutation { createRecipe(value: {name: "Test", nameSortKey: "override"}) { id } }"#,
        )
        .await;
    assert_eq!(response.errors.len(), 1);
    assert!(
        response.errors[0].message.contains("nameSortKey"),
        "{:?}",
        response.errors
    );
    assert!(response.errors[0].message.contains("RecipeInput"));
    assert_eq!(RecipeInput::default().base(), json!({}));
}

#[tokio::test]
async fn outage_preserves_unaffected_recipe_fields() {
    struct BackendGuard {
        task: tokio::task::JoinHandle<()>,
        previous_endpoint: Option<std::ffi::OsString>,
    }

    impl Drop for BackendGuard {
        fn drop(&mut self) {
            self.task.abort();
            match &self.previous_endpoint {
                Some(value) => std::env::set_var("REST_ENDPOINT", value),
                None => std::env::remove_var("REST_ENDPOINT"),
            }
        }
    }

    let _lock = crate::REST_ENDPOINT_TEST_MUTEX.lock().await;
    let offline = Arc::new(Mutex::new(""));
    let app = Router::new()
        .fallback(get(
            |State(offline): State<Arc<Mutex<&'static str>>>, OriginalUri(uri): OriginalUri| async move {
                let path = uri.path();
                let service = path.split('/').nth(1).unwrap();
                if *offline.lock().unwrap() == service {
                    return (StatusCode::SERVICE_UNAVAILABLE, "unavailable").into_response();
                }
                let image = json!({
                    "id": "image-1", "url": "/image.png", "thumbUrl": "/thumb.png",
                    "width": 10, "height": 10, "size": 100
                });
                let body = match path {
                    "/recipes/42" => json!({
                        "id": "42", "name": "Recipe",
                        "createdAt": "2026-10-23T13:00:00Z",
                        "updatedAt": "2026-10-23T13:00:00Z"
                    }),
                    "/ratings/42" => json!({"rating": 4.0, "count": 1}),
                    "/images/42/meta/0" => image,
                    "/images/42/meta" => json!([image]),
                    "/tags/recipes/42" => {
                        json!([{"id": "tag-1", "name": "Tag", "category": "other"}])
                    }
                    "/tags/categories" => {
                        json!([{"id": "other", "name": "Sonstiges", "color": "#9ca3af"}])
                    }
                    "/inspirations/42" => json!(["https://example.test/recipe"]),
                    "/link-extract" => json!({
                        "title": "Link", "favicon": "https://example.test/favicon.png"
                    }),
                    "/image-inline/" => return "data:image/png;base64,abc".into_response(),
                    _ => return StatusCode::NOT_FOUND.into_response(),
                };
                Json(body).into_response()
            },
        ))
        .with_state(offline.clone());
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let previous_endpoint = std::env::var_os("REST_ENDPOINT");
    std::env::set_var(
        "REST_ENDPOINT",
        format!("http://{}", listener.local_addr().unwrap()),
    );
    let _backend = BackendGuard {
        task: tokio::spawn(async move { axum::serve(listener, app).await.unwrap() }),
        previous_endpoint,
    };
    let schema = crate::schema::build_schema(crate::mode::RuntimeMode::Production, None);
    let query = r#"{
        myCapabilities { role }
        recipe(id: "42") {
            id name rating { average } image { url } images { id } tags { id }
            inspirations { url extracted { title inlinedFavicon } }
        }
    }"#;
    let healthy = json!({
        "myCapabilities": {"role": "anonymous"},
        "recipe": {
            "id": "42", "name": "Recipe", "rating": {"average": 4.0},
            "image": {"url": "/image.png"}, "images": [{"id": "image-1"}],
            "tags": [{"id": "tag-1"}],
            "inspirations": [{
                "url": "https://example.test/recipe",
                "extracted": {"title": "Link", "inlinedFavicon": "data:image/png;base64,abc"}
            }]
        }
    });

    for service in [
        "recipes",
        "ratings",
        "images",
        "inspirations",
        "tags",
        "link-extract",
        "image-inline",
    ] {
        *offline.lock().unwrap() = service;
        let response = schema
            .execute(Request::new(query).data(crate::test_context("anonymous")))
            .await;
        let mut expected = healthy.clone();
        let paths = match service {
            "recipes" => {
                expected["recipe"] = json!(null);
                vec![json!(["recipe"])]
            }
            "ratings" => {
                expected["recipe"]["rating"] = json!(null);
                vec![json!(["recipe", "rating"])]
            }
            "images" => {
                expected["recipe"]["image"] = json!(null);
                expected["recipe"]["images"] = json!(null);
                vec![json!(["recipe", "image"]), json!(["recipe", "images"])]
            }
            "inspirations" => {
                expected["recipe"]["inspirations"] = json!(null);
                vec![json!(["recipe", "inspirations"])]
            }
            "tags" => {
                expected["recipe"]["tags"] = json!(null);
                vec![json!(["recipe", "tags"])]
            }
            "link-extract" => {
                expected["recipe"]["inspirations"][0]["extracted"] = json!(null);
                vec![json!(["recipe", "inspirations", 0, "extracted"])]
            }
            "image-inline" => {
                expected["recipe"]["inspirations"][0]["extracted"]["inlinedFavicon"] = json!(null);
                vec![json!([
                    "recipe",
                    "inspirations",
                    0,
                    "extracted",
                    "inlinedFavicon"
                ])]
            }
            _ => unreachable!(),
        };
        assert_eq!(response.data.into_json().unwrap(), expected, "{service}");
        assert_eq!(response.errors.len(), paths.len(), "{service}");
        for error in &response.errors {
            assert!(
                paths.contains(&serde_json::to_value(&error.path).unwrap()),
                "{service}: {error:?}"
            );
            let extensions = error.extensions.as_ref().unwrap();
            assert_eq!(extensions.get("code"), Some(&"service-unavailable".into()));
            assert_eq!(extensions.get("status"), Some(&503.into()));
            assert_eq!(extensions.get("service"), Some(&service.into()));
        }
    }
}
