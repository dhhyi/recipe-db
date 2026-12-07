use super::{filter_literal, similar_options};
use async_graphql::{Request, Variables};
use axum::{
    extract::{Path, State},
    http::StatusCode,
    routing::{get, post},
    Json, Router,
};
use serde_json::{json, Value};
use std::sync::{Arc, Mutex};

#[derive(Default)]
struct Fixture {
    count: usize,
    mode: String,
    requests: Vec<Value>,
    recipe_reads: usize,
    tag_reads: usize,
    inventory_reads: usize,
    schema_reads: usize,
}

async fn search_schema(State(fixture): State<Arc<Mutex<Fixture>>>) -> (StatusCode, Json<Value>) {
    let mut fixture = fixture.lock().unwrap();
    fixture.schema_reads += 1;
    if fixture.mode == "schema-offline" {
        return (
            StatusCode::SERVICE_UNAVAILABLE,
            Json(json!({"detail": "Search unavailable", "code": "search-unavailable"})),
        );
    }
    if fixture.mode == "schema-error" {
        return (
            StatusCode::BAD_REQUEST,
            Json(json!({"detail": "Schema request failed", "code": "schema-error"})),
        );
    }
    (
        StatusCode::OK,
        Json(json!({
            "name": "recipes",
            "fields": [{"name": fixture.mode, "type": "string", "facet": true}],
            "num_documents": fixture.count,
            "nested": {"optional": null, "ratio": 0.5}
        })),
    )
}

fn hit(id: &str) -> Value {
    json!({
        "id": id, "name": format!("Indexed {id}"), "ratingAverage": 4.5,
        "ratingCount": 2, "tagIds": ["tag-two", "deleted", "tag-one"],
        "thumbnailUrl": if id == "match-0001" { None } else { Some("/image.jpg") }
    })
}

async fn inventory_tags(State(fixture): State<Arc<Mutex<Fixture>>>) -> (StatusCode, Json<Value>) {
    let mut fixture = fixture.lock().unwrap();
    fixture.inventory_reads += 1;
    if fixture.mode == "inventory-offline" {
        return (StatusCode::SERVICE_UNAVAILABLE, Json(json!({})));
    }
    (
        StatusCode::OK,
        Json(json!([
            {"id": "tag-one", "category": "cuisine", "name": "First"},
            {"id": "tag-two", "category": "course", "name": "Second"},
            {"id": "*", "category": "cuisine", "name": "Bad"}
        ])),
    )
}

async fn inventory_categories(State(fixture): State<Arc<Mutex<Fixture>>>) -> Json<Value> {
    fixture.lock().unwrap().inventory_reads += 1;
    Json(json!([
        {"id": "cuisine", "name": "Küche", "color": "#93c5fd"},
        {"id": "course", "name": "Gang", "color": "#d8b4fe"}
    ]))
}

async fn recipe(
    State(fixture): State<Arc<Mutex<Fixture>>>,
    Path(id): Path<String>,
) -> (StatusCode, Json<Value>) {
    fixture.lock().unwrap().recipe_reads += 1;
    match id.as_str() {
        "missing" => (
            StatusCode::NOT_FOUND,
            Json(json!({"detail": "Missing recipe", "code": "recipe-not-found"})),
        ),
        "unrouted" => (StatusCode::NOT_FOUND, Json(json!({}))),
        "offline" => (
            StatusCode::SERVICE_UNAVAILABLE,
            Json(json!({"detail": "Unavailable", "code": "recipe-unavailable"})),
        ),
        _ => (
            StatusCode::OK,
            Json(json!({
                "id": id, "name": "Source",
                "createdAt": "2026-10-23T13:00:00Z",
                "updatedAt": "2026-10-23T13:00:00Z"
            })),
        ),
    }
}

async fn tags(
    State(fixture): State<Arc<Mutex<Fixture>>>,
    Path(id): Path<String>,
) -> (StatusCode, Json<Value>) {
    fixture.lock().unwrap().tag_reads += 1;
    match id.as_str() {
        "untagged" => (StatusCode::OK, Json(json!([]))),
        "tags-offline" => (
            StatusCode::SERVICE_UNAVAILABLE,
            Json(json!({"detail": "Tags unavailable", "code": "tags-unavailable"})),
        ),
        "unsupported" => (
            StatusCode::OK,
            Json(json!([{"id": "*", "category": "cuisine", "name": "Bad"}])),
        ),
        _ => (
            StatusCode::OK,
            Json(json!([
                {"id": "tag-one", "category": "cuisine", "name": "First"},
                {"id": "tag-two", "category": "course", "name": "Second"}
            ])),
        ),
    }
}

async fn search(
    State(fixture): State<Arc<Mutex<Fixture>>>,
    Json(options): Json<Value>,
) -> (StatusCode, Json<Value>) {
    let mut fixture = fixture.lock().unwrap();
    fixture.requests.push(options.clone());
    let page = options["page"].as_u64().unwrap() as usize;
    if fixture.mode == "failed-first"
        || (fixture.mode == "failed-page" && page == 2)
        || matches!(
            fixture.mode.as_str(),
            "failed-502" | "failed-503" | "failed-504"
        )
    {
        let status = match fixture.mode.as_str() {
            "failed-502" => StatusCode::BAD_GATEWAY,
            "failed-504" => StatusCode::GATEWAY_TIMEOUT,
            _ => StatusCode::SERVICE_UNAVAILABLE,
        };
        return (
            status,
            Json(json!({"detail": "Search unavailable", "code": "search-unavailable"})),
        );
    }
    let mut ids = if fixture.mode == "offline-recipe-in-search" {
        vec!["match-0000".to_string(), "offline".to_string()]
    } else {
        ((page - 1) * 100..fixture.count.min(page * 100))
            .map(|index| format!("match-{index:04}"))
            .collect::<Vec<_>>()
    };
    if fixture.mode == "duplicates" && page == 2 {
        ids[0] = "match-0000".into();
    }
    if fixture.mode == "no-progress" && page == 2 {
        ids = (0..100).map(|index| format!("match-{index:04}")).collect();
    }
    let mut result = json!({
        "hits": ids.iter().map(|id| hit(id)).collect::<Vec<_>>(), "found": fixture.count, "page": page,
        "perPage": 100, "facetCounts": [], "searchCutoff": false
    });
    match fixture.mode.as_str() {
        "facets" => {
            result["facetCounts"] = json!([{
                "field_name": "ingredients",
                "counts": [{"value": "Kartoffeln", "count": 2, "highlighted": "Kartoffeln"}],
                "stats": {"min": 0.5}
            }]);
        }
        "bad-page" => result["page"] = json!(0),
        "bad-per-page" => result["perPage"] = json!(10),
        "negative-found" => result["found"] = json!(-1),
        "short-page" => result["hits"] = json!([hit("only-one")]),
        "empty-page" => result["hits"] = json!([]),
        "excess-hits" => result["found"] = json!(0),
        "changed-found" if page == 2 => result["found"] = json!(fixture.count + 1),
        "cutoff" => {
            result.as_object_mut().unwrap().remove("searchCutoff");
            result["search_cutoff"] = json!(true);
        }
        "camel-cutoff" => result["searchCutoff"] = json!(true),
        "missing-cutoff" => {
            result.as_object_mut().unwrap().remove("searchCutoff");
        }
        "malformed-cutoff" => result["searchCutoff"] = json!("false"),
        "engine-error" => result["error"] = json!("Engine error"),
        "missing-metadata" => {
            result.as_object_mut().unwrap().remove("found");
        }
        "source-in-results" => result["hits"][0]["id"] = json!("source"),
        "empty-id" => result["hits"][0]["id"] = json!(""),
        _ => {}
    }
    (StatusCode::OK, Json(result))
}

struct Server {
    task: tokio::task::JoinHandle<()>,
    previous_endpoint: Option<std::ffi::OsString>,
}

impl Drop for Server {
    fn drop(&mut self) {
        self.task.abort();
        match &self.previous_endpoint {
            Some(endpoint) => std::env::set_var("REST_ENDPOINT", endpoint),
            None => std::env::remove_var("REST_ENDPOINT"),
        }
    }
}

async fn start(fixture: Arc<Mutex<Fixture>>) -> Server {
    let app = Router::new()
        .route("/recipes/{id}", get(recipe))
        .route("/tags/recipes/{id}", get(tags))
        .route("/tags", get(inventory_tags))
        .route("/tags/categories", get(inventory_categories))
        .route("/search", post(search))
        .route("/search/schema", get(search_schema))
        .with_state(fixture);
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let endpoint = format!("http://{}", listener.local_addr().unwrap());
    let task = tokio::spawn(async move { axum::serve(listener, app).await.unwrap() });
    let previous_endpoint = std::env::var_os("REST_ENDPOINT");
    std::env::set_var("REST_ENDPOINT", endpoint);
    Server {
        task,
        previous_endpoint,
    }
}

fn request(id: &str) -> Request {
    Request::new("query($id: ID!) { similarRecipeIds(recipeId: $id) }")
        .variables(Variables::from_json(json!({"id": id})))
        .data(crate::test_context("anonymous"))
}

#[test]
fn similarity_schema_is_nullable_and_id_only() {
    let schema = crate::schema::build_schema(crate::mode::RuntimeMode::Testing, None);
    let sdl = schema.sdl();
    for field in [
        "similarRecipeIds(recipeId: ID!): [ID!]\n",
        "searchSchema: JSON\n",
        "hits: [RecipeSearchHit!]!",
        "rating: Rating",
        "thumbnailUrl: String",
        "tags: [Tag!]",
        "recipes: [Recipe]!",
    ] {
        assert!(sdl.contains(field), "schema is missing {field}");
    }
}

#[tokio::test]
async fn search_schema_is_live_public_and_reports_dependency_errors() {
    let _lock = crate::REST_ENDPOINT_TEST_MUTEX.lock().await;
    let fixture = Arc::new(Mutex::new(Fixture::default()));
    let _server = start(fixture.clone()).await;
    let schema = crate::schema::build_schema(crate::mode::RuntimeMode::Testing, None);
    for (role, field) in [
        ("anonymous", "first"),
        ("member", "second"),
        ("owner", "third"),
    ] {
        fixture.lock().unwrap().mode = field.into();
        let response = schema
            .execute(Request::new("{ searchSchema }").data(crate::test_context(role)))
            .await;
        assert!(response.errors.is_empty(), "{:?}", response.errors);
        assert_eq!(
            response.data.into_json().unwrap(),
            json!({"searchSchema": {
                "name": "recipes",
                "fields": [{"name": field, "type": "string", "facet": true}],
                "num_documents": 0,
                "nested": {"optional": null, "ratio": 0.5}
            }})
        );
    }
    assert_eq!(fixture.lock().unwrap().schema_reads, 3);
    let response = schema.execute("{ searchSchema }").await;
    assert_eq!(response.errors.len(), 1);
    assert_eq!(fixture.lock().unwrap().schema_reads, 3);

    fixture.lock().unwrap().mode = "schema-offline".into();
    let response = schema
        .execute(
            Request::new("{ myCapabilities { role } searchSchema }")
                .data(crate::test_context("anonymous")),
        )
        .await;
    assert_eq!(
        response.data.into_json().unwrap(),
        json!({"myCapabilities": {"role": "anonymous"}, "searchSchema": null})
    );
    assert_eq!(response.errors.len(), 1);
    assert_eq!(
        response.errors[0].path,
        vec![async_graphql::PathSegment::Field("searchSchema".into())]
    );
    let extensions = response.errors[0].extensions.as_ref().unwrap();
    assert_eq!(extensions.get("code"), Some(&"service-unavailable".into()));
    assert_eq!(extensions.get("status"), Some(&503.into()));
    assert_eq!(extensions.get("service"), Some(&"search".into()));
    fixture.lock().unwrap().mode = "schema-error".into();
    let response = schema
        .execute(Request::new("{ searchSchema }").data(crate::test_context("anonymous")))
        .await;
    assert_eq!(
        response.data.into_json().unwrap(),
        json!({"searchSchema": null})
    );
    assert_eq!(response.errors.len(), 1);
    let extensions = response.errors[0].extensions.as_ref().unwrap();
    assert_eq!(extensions.get("code"), Some(&"schema-error".into()));
    assert_eq!(extensions.get("status"), Some(&400.into()));
    let fixture = fixture.lock().unwrap();
    assert_eq!(fixture.schema_reads, 5);
    assert_eq!(fixture.recipe_reads, 0);
    assert_eq!(fixture.inventory_reads, 0);
    assert!(fixture.requests.is_empty());
}

#[test]
fn similarity_options_quote_exact_membership_and_reject_unsupported_literals() {
    assert_eq!(filter_literal("source").unwrap(), "`source`");
    for unsupported in ["", "a\\b", "a`b", "a\nb"] {
        assert!(filter_literal(unsupported).is_err());
        assert!(similar_options(unsupported, &["tag-one"]).is_err());
        assert!(similar_options("source", &[unsupported]).is_err());
    }
    assert_eq!(
        similar_options("source", &["tag-one", "tag-two"]).unwrap(),
        json!({
            "q": "tag-one tag-two",
            "query_by": "tag_ids",
            "filter_by": "tag_ids:=[`tag-one`,`tag-two`] && id:!=`source`",
            "sort_by": "_text_match:desc,recipe_id_sort:asc",
            "prefix": false, "num_typos": 0, "split_join_tokens": "off",
            "per_page": 100, "page": 1
        })
    );
    for unsupported in ["", "*", "-excluded", "two words", "a\nb", "\"phrase\""] {
        assert!(
            similar_options("source", &[unsupported]).is_err(),
            "{unsupported:?}"
        );
    }
}

#[tokio::test]
async fn similarity_captures_all_pages_in_order_without_a_result_cap() {
    let _lock = crate::REST_ENDPOINT_TEST_MUTEX.lock().await;
    let fixture = Arc::new(Mutex::new(Fixture::default()));
    let _server = start(fixture.clone()).await;
    let schema = crate::schema::build_schema(crate::mode::RuntimeMode::Testing, None);
    for count in [0, 1, 3, 4, 9, 10, 11, 100, 101, 237] {
        *fixture.lock().unwrap() = Fixture {
            count,
            ..Default::default()
        };
        let response = schema.execute(request("source")).await;
        assert!(response.errors.is_empty(), "{count}: {:?}", response.errors);
        assert_eq!(
            response.data.into_json().unwrap(),
            json!({"similarRecipeIds": (0..count).map(|i| format!("match-{i:04}")).collect::<Vec<_>>()})
        );
        let fixture = fixture.lock().unwrap();
        assert_eq!(fixture.recipe_reads, 1, "must not hydrate result recipes");
        assert_eq!(fixture.tag_reads, 1, "capture authoritative tags only once");
        assert_eq!(fixture.requests.len(), count.max(1).div_ceil(100));
        for (index, options) in fixture.requests.iter().enumerate() {
            let mut expected = similar_options("source", &["tag-one", "tag-two"]).unwrap();
            expected["page"] = json!(index + 1);
            assert_eq!(options, &expected);
        }
    }
    *fixture.lock().unwrap() = Fixture {
        count: 103,
        mode: "duplicates".into(),
        ..Default::default()
    };
    let response = schema.execute(request("source")).await;
    assert!(response.errors.is_empty(), "{:?}", response.errors);
    let ids = response.data.into_json().unwrap()["similarRecipeIds"]
        .as_array()
        .unwrap()
        .clone();
    assert_eq!(ids.len(), 102);
    assert_eq!(ids[99], "match-0099");
    assert_eq!(ids[100], "match-0101");
    assert_eq!(ids[101], "match-0102");
}

#[tokio::test]
async fn similarity_errors_never_return_successful_partial_ids() {
    let _lock = crate::REST_ENDPOINT_TEST_MUTEX.lock().await;
    let fixture = Arc::new(Mutex::new(Fixture::default()));
    let _server = start(fixture.clone()).await;
    let schema = crate::schema::build_schema(crate::mode::RuntimeMode::Testing, None);
    for mode in [
        "failed-first",
        "failed-page",
        "bad-page",
        "bad-per-page",
        "negative-found",
        "short-page",
        "empty-page",
        "excess-hits",
        "changed-found",
        "cutoff",
        "camel-cutoff",
        "missing-cutoff",
        "malformed-cutoff",
        "engine-error",
        "missing-metadata",
        "source-in-results",
        "empty-id",
        "no-progress",
    ] {
        *fixture.lock().unwrap() = Fixture {
            count: 237,
            mode: mode.into(),
            ..Default::default()
        };
        let response = schema.execute(request("source")).await;
        assert_eq!(response.errors.len(), 1, "{mode}");
        assert_eq!(
            response.data.into_json().unwrap(),
            json!({"similarRecipeIds": null}),
            "{mode}"
        );
        if mode == "failed-page" {
            assert_eq!(fixture.lock().unwrap().requests.len(), 2);
            let extensions = response.errors[0].extensions.as_ref().unwrap();
            assert_eq!(extensions.get("code"), Some(&"service-unavailable".into()));
            assert_eq!(extensions.get("status"), Some(&503.into()));
            assert_eq!(extensions.get("service"), Some(&"search".into()));
        }
        if matches!(mode, "cutoff" | "camel-cutoff") {
            let extensions = response.errors[0].extensions.as_ref().unwrap();
            assert_eq!(extensions.get("code"), Some(&"search-cutoff".into()));
            assert_eq!(extensions.get("status"), Some(&503.into()));
        }
    }
}

#[tokio::test]
async fn search_outage_preserves_unrelated_root_fields() {
    let _lock = crate::REST_ENDPOINT_TEST_MUTEX.lock().await;
    let fixture = Arc::new(Mutex::new(Fixture {
        count: 1,
        mode: "failed-first".into(),
        ..Default::default()
    }));
    let _server = start(fixture).await;
    let schema = crate::schema::build_schema(crate::mode::RuntimeMode::Testing, None);
    let response = schema
        .execute(
            Request::new(
                "query($options: JSON!) { myCapabilities { role } searchRecipes(options: $options) { found } }",
            )
            .variables(Variables::from_json(json!({"options": {"page": 1}})))
            .data(crate::test_context("anonymous")),
        )
        .await;

    assert_eq!(
        response.data.into_json().unwrap(),
        json!({"myCapabilities": {"role": "anonymous"}, "searchRecipes": null})
    );
    assert_eq!(response.errors.len(), 1);
    assert_eq!(
        response.errors[0].path,
        vec![async_graphql::PathSegment::Field("searchRecipes".into())]
    );
    let extensions = response.errors[0].extensions.as_ref().unwrap();
    assert_eq!(extensions.get("code"), Some(&"service-unavailable".into()));
    assert_eq!(extensions.get("status"), Some(&503.into()));
    assert_eq!(extensions.get("service"), Some(&"search".into()));
}

#[tokio::test]
async fn gateway_outage_statuses_use_the_canonical_service_error() {
    let _lock = crate::REST_ENDPOINT_TEST_MUTEX.lock().await;
    let fixture = Arc::new(Mutex::new(Fixture::default()));
    let _server = start(fixture.clone()).await;
    let schema = crate::schema::build_schema(crate::mode::RuntimeMode::Testing, None);

    for mode in ["failed-502", "failed-503", "failed-504"] {
        *fixture.lock().unwrap() = Fixture {
            mode: mode.into(),
            ..Default::default()
        };
        let response = schema
            .execute(
                Request::new(
                    "query($options: JSON!) { searchRecipes(options: $options) { found } }",
                )
                .variables(Variables::from_json(json!({"options": {"page": 1}})))
                .data(crate::test_context("anonymous")),
            )
            .await;
        assert_eq!(
            response.data.into_json().unwrap(),
            json!({"searchRecipes": null}),
            "{mode}"
        );
        let extensions = response.errors[0].extensions.as_ref().unwrap();
        assert_eq!(extensions.get("code"), Some(&"service-unavailable".into()));
        assert_eq!(extensions.get("status"), Some(&503.into()));
        assert_eq!(extensions.get("service"), Some(&"search".into()));
        assert!(!response.errors[0].message.contains("Search unavailable"));
    }
}

#[tokio::test]
async fn one_unavailable_search_result_preserves_sibling_recipes() {
    let _lock = crate::REST_ENDPOINT_TEST_MUTEX.lock().await;
    let fixture = Arc::new(Mutex::new(Fixture {
        count: 2,
        mode: "offline-recipe-in-search".into(),
        ..Default::default()
    }));
    let _server = start(fixture).await;
    let schema = crate::schema::build_schema(crate::mode::RuntimeMode::Testing, None);
    let response = schema
        .execute(
            Request::new(
                "query($options: JSON!) { searchRecipes(options: $options) { recipes { id name } found } }",
            )
            .variables(Variables::from_json(json!({"options": {"page": 1}})))
            .data(crate::test_context("anonymous")),
        )
        .await;

    assert_eq!(
        response.data.into_json().unwrap(),
        json!({
            "searchRecipes": {
                "recipes": [{"id": "match-0000", "name": "Source"}, null],
                "found": 2
            }
        })
    );
    assert_eq!(response.errors.len(), 1);
    assert_eq!(
        response.errors[0].path,
        vec![
            async_graphql::PathSegment::Field("searchRecipes".into()),
            async_graphql::PathSegment::Field("recipes".into()),
            async_graphql::PathSegment::Index(1),
        ]
    );
    let extensions = response.errors[0].extensions.as_ref().unwrap();
    assert_eq!(extensions.get("code"), Some(&"service-unavailable".into()));
    assert_eq!(extensions.get("status"), Some(&503.into()));
    assert_eq!(extensions.get("service"), Some(&"recipes".into()));
}

#[tokio::test]
async fn similarity_source_and_tags_failures_are_distinct_from_empty_success() {
    let _lock = crate::REST_ENDPOINT_TEST_MUTEX.lock().await;
    let fixture = Arc::new(Mutex::new(Fixture::default()));
    let _server = start(fixture.clone()).await;
    let schema = crate::schema::build_schema(crate::mode::RuntimeMode::Testing, None);
    for id in [
        "missing",
        "unrouted",
        "offline",
        "tags-offline",
        "unsupported",
        "untagged",
        "source`quoted",
        "source\\slash",
    ] {
        *fixture.lock().unwrap() = Fixture::default();
        let response = schema.execute(request(id)).await;
        assert_eq!(response.errors.is_empty(), id == "untagged", "{id}");
        assert_eq!(
            response.data.into_json().unwrap(),
            json!({"similarRecipeIds": if id == "untagged" { json!([]) } else { Value::Null }}),
            "{id}"
        );
        let fixture = fixture.lock().unwrap();
        assert!(fixture.requests.is_empty(), "{id}");
        assert_eq!(fixture.recipe_reads, 1);
        assert_eq!(
            fixture.tag_reads,
            usize::from(matches!(
                id,
                "tags-offline" | "unsupported" | "untagged" | "source`quoted" | "source\\slash"
            ))
        );
        if id == "missing" {
            let extensions = response.errors[0].extensions.as_ref().unwrap();
            assert_eq!(extensions.get("code"), Some(&"recipe-not-found".into()));
            assert_eq!(
                extensions.get("errors"),
                Some(&async_graphql::value!([
                    {"detail": "Recipe does not exist.", "argumentName": "recipeId"}
                ]))
            );
            assert_eq!(extensions.get("status"), Some(&404.into()));
        }
        if id == "tags-offline" {
            let extensions = response.errors[0].extensions.as_ref().unwrap();
            assert_eq!(extensions.get("code"), Some(&"service-unavailable".into()));
            assert_eq!(extensions.get("status"), Some(&503.into()));
            assert_eq!(extensions.get("service"), Some(&"tags".into()));
        }
    }
    *fixture.lock().unwrap() = Fixture::default();
    let response = schema
        .execute("{ similarRecipeIds(recipeId: \"source\") }")
        .await;
    assert_eq!(response.errors.len(), 1);
    assert_eq!(
        response.data.into_json().unwrap(),
        json!({"similarRecipeIds": null})
    );
    assert_eq!(fixture.lock().unwrap().recipe_reads, 0);
}

#[tokio::test]
async fn ordinary_search_preserves_caller_options_and_hydrates_recipes() {
    let _lock = crate::REST_ENDPOINT_TEST_MUTEX.lock().await;
    let fixture = Arc::new(Mutex::new(Fixture {
        count: 1,
        mode: "facets".into(),
        ..Default::default()
    }));
    let _server = start(fixture.clone()).await;
    let schema = crate::schema::build_schema(crate::mode::RuntimeMode::Testing, None);
    let options = json!({
        "q": "pasta", "query_by": "name,ingredients",
        "filter_by": "(tag_ids:=\"course\" || tag_ids:=\"cuisine\") && id:=match-0000",
        "sort_by": "updated_at:desc,recipe_id_sort:asc", "page": 1,
        "per_page": 17, "prefix": true
    });
    let response = schema
        .execute(
            Request::new("query($options: JSON!) { searchRecipes(options: $options) { recipes { id name } found page perPage facets } }")
                .variables(Variables::from_json(json!({"options": options})))
                .data(crate::test_context("anonymous")),
        )
        .await;
    assert!(response.errors.is_empty(), "{:?}", response.errors);
    assert_eq!(
        response.data.into_json().unwrap(),
        json!({
            "searchRecipes": {
                "recipes": [{"id": "match-0000", "name": "Source"}],
                "found": 1, "page": 1, "perPage": 100, "facets": [{
                    "field_name": "ingredients",
                    "counts": [{"value": "Kartoffeln", "count": 2, "highlighted": "Kartoffeln"}],
                    "stats": {"min": 0.5}
                }]
            }
        })
    );
    let fixture = fixture.lock().unwrap();
    assert_eq!(fixture.requests, vec![options]);
    assert_eq!(fixture.recipe_reads, 1);
    assert_eq!(fixture.tag_reads, 0);
}

#[tokio::test]
async fn indexed_hits_are_ordered_lazy_and_enriched_from_inventory() {
    let _lock = crate::REST_ENDPOINT_TEST_MUTEX.lock().await;
    let fixture = Arc::new(Mutex::new(Fixture {
        count: 2,
        ..Default::default()
    }));
    let _server = start(fixture.clone()).await;
    let schema = crate::schema::build_schema(crate::mode::RuntimeMode::Testing, None);
    let query = |fields: &str| {
        let fragment = if fields.contains("...RatingFields") {
            "fragment RatingFields on Rating { recipeId average count }"
        } else {
            ""
        };
        Request::new(format!(
                        "query($options: JSON!) {{ searchRecipes(options: $options) {{ hits {{ {fields} }} }} }} {fragment}"
                    ))
                    .variables(Variables::from_json(json!({"options": {"page": 1}})))
                    .data(crate::test_context("anonymous"))
    };

    let response = schema.execute(query("id name")).await;
    assert!(response.errors.is_empty(), "{:?}", response.errors);
    assert_eq!(
        response.data.into_json().unwrap(),
        json!({"searchRecipes": {"hits": [
            {"id": "match-0000", "name": "Indexed match-0000"},
            {"id": "match-0001", "name": "Indexed match-0001"}
        ]}})
    );
    {
        let fixture = fixture.lock().unwrap();
        assert_eq!(
            (
                fixture.recipe_reads,
                fixture.tag_reads,
                fixture.inventory_reads
            ),
            (0, 0, 0)
        );
    }

    let response = schema.execute(query("id name rating { ...RatingFields } thumbnailUrl tags { id name category { id name color } }")).await;
    assert!(response.errors.is_empty(), "{:?}", response.errors);
    let hits = response.data.into_json().unwrap()["searchRecipes"]["hits"]
        .as_array()
        .unwrap()
        .clone();
    assert_eq!(
        hits[0],
        json!({
            "id": "match-0000", "name": "Indexed match-0000",
            "rating": {"recipeId": "match-0000", "average": 4.5, "count": 2}, "thumbnailUrl": "/image.jpg",
            "tags": [
                {"id": "tag-two", "name": "Second", "category": {"id": "course", "name": "Gang", "color": "#d8b4fe"}},
                {"id": "tag-one", "name": "First", "category": {"id": "cuisine", "name": "Küche", "color": "#93c5fd"}}
            ]
        })
    );
    assert_eq!(hits[1]["thumbnailUrl"], Value::Null);
    let fixture = fixture.lock().unwrap();
    assert_eq!(
        (
            fixture.recipe_reads,
            fixture.tag_reads,
            fixture.inventory_reads
        ),
        (0, 0, 2)
    );
}

#[tokio::test]
async fn indexed_tag_inventory_failure_is_nullable_and_explicit() {
    let _lock = crate::REST_ENDPOINT_TEST_MUTEX.lock().await;
    let fixture = Arc::new(Mutex::new(Fixture {
        count: 1,
        mode: "inventory-offline".into(),
        ..Default::default()
    }));
    let _server = start(fixture.clone()).await;
    let schema = crate::schema::build_schema(crate::mode::RuntimeMode::Testing, None);
    let response = schema.execute(
                    Request::new("query($options: JSON!) { searchRecipes(options: $options) { hits { id tags { id } } } }")
                        .variables(Variables::from_json(json!({"options": {"page": 1}})))
                        .data(crate::test_context("anonymous")),
                ).await;
    assert_eq!(
        response.data.into_json().unwrap(),
        json!({"searchRecipes": {"hits": [{"id": "match-0000", "tags": null}]}})
    );
    assert_eq!(response.errors.len(), 1);
    assert_eq!(
        response.errors[0].path,
        vec![
            async_graphql::PathSegment::Field("searchRecipes".into()),
            async_graphql::PathSegment::Field("hits".into()),
            async_graphql::PathSegment::Index(0),
            async_graphql::PathSegment::Field("tags".into()),
        ]
    );
    let extensions = response.errors[0].extensions.as_ref().unwrap();
    assert_eq!(extensions.get("code"), Some(&"service-unavailable".into()));
    assert_eq!(extensions.get("service"), Some(&"tags".into()));
    assert_eq!(fixture.lock().unwrap().recipe_reads, 0);
}

#[tokio::test]
async fn indexed_search_requires_request_context() {
    let _lock = crate::REST_ENDPOINT_TEST_MUTEX.lock().await;
    let fixture = Arc::new(Mutex::new(Fixture::default()));
    let _server = start(fixture.clone()).await;
    let schema = crate::schema::build_schema(crate::mode::RuntimeMode::Testing, None);
    let response = schema.execute(
                    Request::new("query($options: JSON!) { searchRecipes(options: $options) { hits { id rating { average count } tags { id } } } }")
                        .variables(Variables::from_json(json!({"options": {"page": 1}}))),
                ).await;
    assert_eq!(
        response.data.into_json().unwrap(),
        json!({"searchRecipes": null})
    );
    assert_eq!(response.errors.len(), 1);
    assert!(fixture.lock().unwrap().requests.is_empty());
}

#[tokio::test]
async fn indexed_rating_fields_enforce_request_context() {
    struct HitQuery;
    #[async_graphql::Object]
    impl HitQuery {
        async fn hit(&self) -> super::RecipeSearchHit {
            serde_json::from_value(hit("match-0000")).unwrap()
        }
    }

    let schema = async_graphql::Schema::build(
        HitQuery,
        async_graphql::EmptyMutation,
        async_graphql::EmptySubscription,
    )
    .finish();
    let query = "{ hit { id rating { recipeId average count } } }";
    let response = schema.execute(query).await;
    assert_eq!(
        response.data.into_json().unwrap(),
        json!({"hit": {"id": "match-0000", "rating": null}})
    );
    assert_eq!(response.errors.len(), 1);

    for role in ["anonymous", "member", "owner"] {
        let response = schema
            .execute(Request::new(query).data(crate::test_context(role)))
            .await;
        assert!(response.errors.is_empty(), "{role}: {:?}", response.errors);
        assert_eq!(
            response.data.into_json().unwrap(),
            json!({"hit": {"id": "match-0000", "rating": {"recipeId": "match-0000", "average": 4.5, "count": 2}}})
        );
    }
}
