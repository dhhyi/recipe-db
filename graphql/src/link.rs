use async_graphql::{ComplexObject, Context, SimpleObject};

fn starts_with_http(url: &str) -> bool {
    url.get(..4)
        .is_some_and(|prefix| prefix.eq_ignore_ascii_case("http"))
}

/// Composed centrally because `extracted` (link-extract) is added on top of the base `url`
/// field (recipe/inspirations) - Rust only allows one `ComplexObject` impl per type.
#[derive(Clone, Debug, SimpleObject)]
#[graphql(complex)]
pub struct Link {
    pub url: String,
}

#[ComplexObject]
impl Link {
    async fn extracted(
        &self,
        ctx: &Context<'_>,
    ) -> Option<async_graphql::Result<Option<ExtractedLink>>> {
        if !starts_with_http(&self.url) {
            return None;
        }
        Some(
            async {
                ctx.data::<crate::link_extract::LinkExtractApi>()?
                    .get_extracted_link(&self.url)
                    .await
            }
            .await,
        )
    }
}

/// Composed centrally because `inlinedFavicon` (image-inline) is added on top of the base fields
/// (link-extract) - Rust only allows one `ComplexObject` impl per type.
#[derive(Clone, Debug, Default, serde::Deserialize, SimpleObject)]
#[graphql(complex)]
pub struct ExtractedLink {
    pub canonical: Option<String>,
    pub description: Option<String>,
    pub favicon: Option<String>,
    pub title: Option<String>,
}

#[ComplexObject]
impl ExtractedLink {
    async fn inlined_favicon(&self, ctx: &Context<'_>) -> Option<async_graphql::Result<String>> {
        match &self.favicon {
            Some(favicon) if favicon.starts_with("data:") => Some(Ok(favicon.clone())),
            Some(favicon) if favicon.starts_with("http") => Some(
                async {
                    ctx.data::<crate::image_inline::ImageInlineApi>()?
                        .get_inlined_image(favicon)
                        .await
                }
                .await,
            ),
            _ => None,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::{starts_with_http, Link};
    use async_graphql::{EmptyMutation, EmptySubscription, Object, Schema};
    use axum::{extract::Query, routing::get, Json, Router};
    use serde_json::json;
    use std::{
        collections::HashMap,
        sync::{Arc, Mutex},
    };

    struct LinkQuery;

    #[Object]
    impl LinkQuery {
        async fn link(&self, url: String) -> Link {
            Link { url }
        }
    }

    #[test]
    fn recognizes_http_prefix_case_insensitively() {
        for value in [
            "http://example.com",
            "HTTPS://example.com",
            "HtTp://example.com",
            "httpjunk",
            "https",
        ] {
            assert!(starts_with_http(value), "{value}");
        }
        for value in ["", "ftp://example.com", "例.com", "data:image/png"] {
            assert!(!starts_with_http(value), "{value}");
        }
    }

    #[tokio::test]
    async fn extraction_receives_original_url_with_uppercase_scheme() {
        let _lock = crate::REST_ENDPOINT_TEST_MUTEX.lock().await;
        let captured = Arc::new(Mutex::new(Vec::new()));
        let requests = captured.clone();
        let app = Router::new().route(
            "/link-extract",
            get(move |Query(query): Query<HashMap<String, String>>| {
                let requests = requests.clone();
                async move {
                    requests.lock().unwrap().push(query["url"].clone());
                    Json(json!({"title": "Extracted"}))
                }
            }),
        );
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let previous = std::env::var_os("REST_ENDPOINT");
        std::env::set_var(
            "REST_ENDPOINT",
            format!("http://{}", listener.local_addr().unwrap()),
        );
        let backend = tokio::spawn(async move { axum::serve(listener, app).await.unwrap() });
        let schema = Schema::build(LinkQuery, EmptyMutation, EmptySubscription)
            .data(crate::link_extract::LinkExtractApi::new())
            .finish();
        let response = schema
            .execute(
                r#"{ link(url: "HTTPS://Example.com/a%20b") { extracted { canonical title } } }"#,
            )
            .await;
        backend.abort();
        match previous {
            Some(value) => std::env::set_var("REST_ENDPOINT", value),
            None => std::env::remove_var("REST_ENDPOINT"),
        }
        assert!(response.errors.is_empty(), "{:?}", response.errors);
        assert_eq!(
            response.data.into_json().unwrap(),
            json!({"link": {"extracted": {
                "canonical": "HTTPS://Example.com/a%20b", "title": "Extracted"
            }}})
        );
        assert_eq!(*captured.lock().unwrap(), ["HTTPS://Example.com/a%20b"]);
    }
}
