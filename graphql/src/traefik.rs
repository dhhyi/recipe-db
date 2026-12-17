use async_graphql::{Context, Error, Object};
use serde::Deserialize;

use crate::rest_client::{RestClient, RestError};

#[derive(Deserialize)]
struct TraefikRouter {
    name: String,
    service: String,
    provider: String,
    #[serde(rename = "entryPoints")]
    entry_points: Vec<String>,
}

#[derive(Deserialize)]
struct TraefikService {
    name: String,
    provider: String,
    #[serde(rename = "serverStatus", default)]
    server_status: std::collections::HashMap<String, String>,
    #[serde(default)]
    observability: Option<TraefikServiceObservability>,
}

#[derive(Deserialize)]
struct TraefikServiceObservability {
    metadata: Option<TraefikServiceMetadata>,
}

#[derive(Deserialize)]
struct TraefikServiceMetadata {
    kubernetes: Option<TraefikKubernetesServiceMetadata>,
}

#[derive(Deserialize)]
struct TraefikKubernetesServiceMetadata {
    namespace: String,
    name: String,
}

fn trimmed_name(name: &str, provider: &str) -> String {
    let provider_suffix = format!("@{provider}");
    name.strip_suffix(&provider_suffix)
        .unwrap_or(name)
        .to_string()
}

pub struct TraefikApi {
    client: RestClient,
    entry_points: Vec<String>,
    namespace: String,
}

impl TraefikApi {
    pub fn new() -> Self {
        Self {
            client: RestClient::new("api/http"),
            entry_points: std::env::var("TRAEFIK_ENTRYPOINTS")
                .unwrap_or_default()
                .split(',')
                .filter(|s| !s.is_empty())
                .map(str::to_string)
                .collect(),
            namespace: std::env::var("TRAEFIK_NAMESPACE").unwrap_or_default(),
        }
    }

    async fn get_routers(&self) -> Result<Vec<TraefikRouter>, Error> {
        self.client
            .get("routers")
            .await
            .map_err(RestError::into_error)
    }

    async fn get_services(&self) -> Result<Vec<TraefikService>, Error> {
        self.client
            .get("services")
            .await
            .map_err(RestError::into_error)
    }

    pub async fn get_online_services(&self) -> Result<Vec<String>, Error> {
        let services = self.get_services().await?;
        let routers = self.get_routers().await?;

        let online_service_names: Vec<String> = services
            .iter()
            .filter(|service| service.server_status.values().any(|status| status == "UP"))
            .map(|service| trimmed_name(&service.name, &service.provider))
            .collect();

        let mut online_services = Vec::new();
        for router in routers.into_iter().filter(|router| {
            router
                .entry_points
                .iter()
                .any(|ep| self.entry_points.contains(ep))
        }) {
            if router.provider == "kubernetescrd" {
                let Some(service) = services.iter().find(|service| {
                    service.provider == router.provider
                        && trimmed_name(&service.name, &service.provider)
                            == trimmed_name(&router.service, &router.provider)
                        && service.server_status.values().any(|status| status == "UP")
                }) else {
                    continue;
                };
                let Some(kubernetes) = service
                    .observability
                    .as_ref()
                    .and_then(|observability| observability.metadata.as_ref())
                    .and_then(|metadata| metadata.kubernetes.as_ref())
                else {
                    continue;
                };
                if kubernetes.namespace == self.namespace
                    && !online_services.contains(&kubernetes.name)
                {
                    online_services.push(kubernetes.name.clone());
                }
            } else if online_service_names
                .contains(&trimmed_name(&router.service, &router.provider))
            {
                online_services.push(trimmed_name(&router.name, &router.provider));
            }
        }

        Ok(online_services)
    }
}

#[derive(Default)]
pub struct TraefikQuery;

#[Object]
impl TraefikQuery {
    async fn online_services(&self, ctx: &Context<'_>) -> Result<Vec<String>, Error> {
        let request = match ctx.data::<crate::auth::RequestContext>() {
            Ok(request) => request,
            Err(error) => return Err(error),
        };
        if let Err(error) = request.require(crate::auth::Capability::ReadPublic) {
            return Err(error.into_graphql_error());
        }
        ctx.data::<TraefikApi>()?.get_online_services().await
    }

    async fn is_service_online(&self, ctx: &Context<'_>, name: String) -> Result<bool, Error> {
        let request = match ctx.data::<crate::auth::RequestContext>() {
            Ok(request) => request,
            Err(error) => return Err(error),
        };
        if let Err(error) = request.require(crate::auth::Capability::ReadPublic) {
            return Err(error.into_graphql_error());
        }
        let online = ctx.data::<TraefikApi>()?.get_online_services().await?;
        Ok(online.contains(&name))
    }

    async fn all_services_online(
        &self,
        ctx: &Context<'_>,
        names: Vec<String>,
    ) -> Result<bool, Error> {
        let request = match ctx.data::<crate::auth::RequestContext>() {
            Ok(request) => request,
            Err(error) => return Err(error),
        };
        if let Err(error) = request.require(crate::auth::Capability::ReadPublic) {
            return Err(error.into_graphql_error());
        }
        let online = ctx.data::<TraefikApi>()?.get_online_services().await?;
        Ok(names.iter().all(|name| online.contains(name)))
    }
}

#[cfg(test)]
mod tests {
    use axum::{extract::State, http::StatusCode, routing::get, Json, Router};
    use serde_json::{json, Value};
    use std::sync::{
        atomic::{AtomicBool, Ordering},
        Arc,
    };

    struct KubernetesServiceState {
        ratings_unavailable: AtomicBool,
        ratings_wrong_namespace: AtomicBool,
    }

    async fn services(State(unavailable): State<Arc<AtomicBool>>) -> (StatusCode, Json<Value>) {
        if unavailable.load(Ordering::SeqCst) {
            (
                StatusCode::SERVICE_UNAVAILABLE,
                Json(json!({"detail": "Traefik unavailable", "code": "unavailable"})),
            )
        } else {
            (
                StatusCode::OK,
                Json(json!([{
                    "name": "recipes@docker",
                    "provider": "docker",
                    "serverStatus": {"http://recipes/": "UP"}
                }])),
            )
        }
    }

    async fn kubernetes_services(State(state): State<Arc<KubernetesServiceState>>) -> Json<Value> {
        let services = [
            ("ratings", "8457"),
            ("images", "8457"),
            ("images-edit", "8080"),
            ("recipes-edit", "8080"),
            ("inspirations", "8080"),
        ];
        Json(json!(services
            .into_iter()
            .map(|(name, port)| {
                let status =
                    if state.ratings_unavailable.load(Ordering::SeqCst) && name == "ratings" {
                        "DOWN"
                    } else {
                        "UP"
                    };
                let namespace =
                    if state.ratings_wrong_namespace.load(Ordering::SeqCst) && name == "ratings" {
                        "other-namespace"
                    } else {
                        "recipe-db"
                    };
                json!({
                    "name": format!("recipe-db-{name}-{port}@kubernetescrd"),
                    "provider": "kubernetescrd",
                    "serverStatus": Value::Object([(
                        format!("http://{name}:{port}"),
                        json!(status)
                    )].into_iter().collect()),
                    "observability": {"metadata": {"kubernetes": {
                        "namespace": namespace,
                        "name": name,
                        "port": port
                    }}}
                })
            })
            .collect::<Vec<_>>()))
    }

    async fn kubernetes_routers() -> Json<Value> {
        Json(json!([
            {
                "name": "generated-6b32c1@kubernetescrd",
                "service": "recipe-db-ratings-8457@kubernetescrd",
                "provider": "kubernetescrd",
                "entryPoints": ["rest-internal"]
            },
            {
                "name": "generated-21e8fa@kubernetescrd",
                "service": "recipe-db-images-8457",
                "provider": "kubernetescrd",
                "entryPoints": ["websecure"]
            },
            {
                "name": "generated-7a8a43@kubernetescrd",
                "service": "recipe-db-images-edit-8080",
                "provider": "kubernetescrd",
                "entryPoints": ["websecure"]
            },
            {
                "name": "generated-2ae9ce@kubernetescrd",
                "service": "recipe-db-recipes-edit-8080",
                "provider": "kubernetescrd",
                "entryPoints": ["websecure"]
            },
            {
                "name": "generated-99e79d@kubernetescrd",
                "service": "recipe-db-inspirations-8080",
                "provider": "kubernetescrd",
                "entryPoints": ["rest-internal"]
            }
        ]))
    }

    #[tokio::test]
    async fn discovery_failures_are_explicit_and_never_sticky() {
        let _lock = crate::REST_ENDPOINT_TEST_MUTEX.lock().await;
        let unavailable = Arc::new(AtomicBool::new(true));
        let app = Router::new()
            .route("/api/http/services", get(services))
            .route(
                "/api/http/routers",
                get(|| async {
                    Json(json!([{
                        "name": "recipes@docker",
                        "service": "recipes@docker",
                        "provider": "docker",
                        "entryPoints": ["web"]
                    }]))
                }),
            )
            .with_state(unavailable.clone());
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let endpoint = format!("http://{}", listener.local_addr().unwrap());
        let task = tokio::spawn(async move { axum::serve(listener, app).await.unwrap() });
        let previous = std::env::var_os("REST_ENDPOINT");
        let previous_entry_points = std::env::var_os("TRAEFIK_ENTRYPOINTS");
        std::env::set_var("REST_ENDPOINT", endpoint);
        std::env::set_var("TRAEFIK_ENTRYPOINTS", "web");
        let schema = crate::schema::build_schema(crate::mode::RuntimeMode::Testing, None);

        let response = schema
            .execute(
                async_graphql::Request::new(
                    "{ myCapabilities { role } onlineServices isServiceOnline(name: \"recipes\") allServicesOnline(names: [\"recipes\"]) }",
                )
                .data(crate::test_context("anonymous")),
            )
            .await;
        assert_eq!(
            response.data.into_json().unwrap(),
            json!({"myCapabilities": {"role": "anonymous"}})
        );
        assert_eq!(response.errors.len(), 3);
        for error in &response.errors {
            let extensions = error.extensions.as_ref().unwrap();
            assert_eq!(
                extensions.get("code"),
                Some(&async_graphql::value!("service-unavailable"))
            );
            assert_eq!(extensions.get("status"), Some(&async_graphql::value!(503)));
            assert_eq!(
                extensions.get("service"),
                Some(&async_graphql::value!("traefik"))
            );
        }

        unavailable.store(false, Ordering::SeqCst);
        let response = schema
            .execute(
                async_graphql::Request::new(
                    "{ onlineServices isServiceOnline(name: \"recipes\") allServicesOnline(names: [\"recipes\"]) }",
                )
                .data(crate::test_context("anonymous")),
            )
            .await;
        assert!(response.errors.is_empty(), "{:?}", response.errors);
        assert_eq!(
            response.data.into_json().unwrap(),
            json!({
                "onlineServices": ["recipes"],
                "isServiceOnline": true,
                "allServicesOnline": true
            })
        );
        task.abort();
        if let Some(value) = previous {
            std::env::set_var("REST_ENDPOINT", value);
        } else {
            std::env::remove_var("REST_ENDPOINT");
        }
        if let Some(value) = previous_entry_points {
            std::env::set_var("TRAEFIK_ENTRYPOINTS", value);
        } else {
            std::env::remove_var("TRAEFIK_ENTRYPOINTS");
        }
    }

    #[tokio::test]
    async fn kubernetes_discovery_uses_service_metadata_and_readiness_status() {
        let _lock = crate::REST_ENDPOINT_TEST_MUTEX.lock().await;
        let state = Arc::new(KubernetesServiceState {
            ratings_unavailable: AtomicBool::new(false),
            ratings_wrong_namespace: AtomicBool::new(false),
        });
        let app = Router::new()
            .route("/api/http/services", get(kubernetes_services))
            .route("/api/http/routers", get(kubernetes_routers))
            .with_state(state.clone());
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let endpoint = format!("http://{}", listener.local_addr().unwrap());
        let task = tokio::spawn(async move { axum::serve(listener, app).await.unwrap() });
        let previous = std::env::var_os("REST_ENDPOINT");
        let previous_entry_points = std::env::var_os("TRAEFIK_ENTRYPOINTS");
        let previous_namespace = std::env::var_os("TRAEFIK_NAMESPACE");
        std::env::set_var("REST_ENDPOINT", endpoint);
        std::env::set_var("TRAEFIK_ENTRYPOINTS", "websecure,rest-internal");
        std::env::set_var("TRAEFIK_NAMESPACE", "recipe-db");
        let schema = crate::schema::build_schema(crate::mode::RuntimeMode::Testing, None);

        let response = schema
                .execute(
                    async_graphql::Request::new(
                        "{ onlineServices ratings: isServiceOnline(name: \"ratings\") images: isServiceOnline(name: \"images\") editors: allServicesOnline(names: [\"images-edit\", \"recipes-edit\"]) all: allServicesOnline(names: [\"ratings\", \"images\", \"images-edit\", \"recipes-edit\", \"inspirations\"]) }",
                    )
                    .data(crate::test_context("anonymous")),
                )
                .await;
        assert!(response.errors.is_empty(), "{:?}", response.errors);
        assert_eq!(
            response.data.into_json().unwrap(),
            json!({
                "onlineServices": ["ratings", "images", "images-edit", "recipes-edit", "inspirations"],
                "ratings": true,
                "images": true,
                "editors": true,
                "all": true
            })
        );

        state.ratings_unavailable.store(true, Ordering::SeqCst);
        let response = schema
                .execute(
                    async_graphql::Request::new(
                        "{ onlineServices ratings: isServiceOnline(name: \"ratings\") all: allServicesOnline(names: [\"ratings\", \"images\", \"images-edit\", \"recipes-edit\", \"inspirations\"]) }",
                    )
                    .data(crate::test_context("anonymous")),
                )
                .await;
        assert!(response.errors.is_empty(), "{:?}", response.errors);
        assert_eq!(
            response.data.into_json().unwrap(),
            json!({
                "onlineServices": ["images", "images-edit", "recipes-edit", "inspirations"],
                "ratings": false,
                "all": false
            })
        );

        state.ratings_unavailable.store(false, Ordering::SeqCst);
        let response = schema
            .execute(
                async_graphql::Request::new(
                    "{ onlineServices ratings: isServiceOnline(name: \"ratings\") all: allServicesOnline(names: [\"ratings\", \"images\", \"images-edit\", \"recipes-edit\", \"inspirations\"]) }",
                )
                .data(crate::test_context("anonymous")),
            )
            .await;
        assert!(response.errors.is_empty(), "{:?}", response.errors);
        assert_eq!(
            response.data.into_json().unwrap(),
            json!({
                "onlineServices": ["ratings", "images", "images-edit", "recipes-edit", "inspirations"],
                "ratings": true,
                "all": true
            })
        );

        state.ratings_wrong_namespace.store(true, Ordering::SeqCst);
        let response = schema
            .execute(
                async_graphql::Request::new(
                    "{ onlineServices ratings: isServiceOnline(name: \"ratings\") all: allServicesOnline(names: [\"ratings\", \"images\", \"images-edit\", \"recipes-edit\", \"inspirations\"]) }",
                )
                .data(crate::test_context("anonymous")),
            )
            .await;
        assert!(response.errors.is_empty(), "{:?}", response.errors);
        assert_eq!(
            response.data.into_json().unwrap(),
            json!({
                "onlineServices": ["images", "images-edit", "recipes-edit", "inspirations"],
                "ratings": false,
                "all": false
            })
        );

        task.abort();
        if let Some(value) = previous {
            std::env::set_var("REST_ENDPOINT", value);
        } else {
            std::env::remove_var("REST_ENDPOINT");
        }
        if let Some(value) = previous_entry_points {
            std::env::set_var("TRAEFIK_ENTRYPOINTS", value);
        } else {
            std::env::remove_var("TRAEFIK_ENTRYPOINTS");
        }
        if let Some(value) = previous_namespace {
            std::env::set_var("TRAEFIK_NAMESPACE", value);
        } else {
            std::env::remove_var("TRAEFIK_NAMESPACE");
        }
    }
}
