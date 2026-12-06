use async_graphql::{Error, ErrorExtensions, Name, Value};
use reqwest::{Client, Method, StatusCode};
use serde::{de::DeserializeOwned, Deserialize, Serialize};
use std::error::Error as _;
use std::time::Duration;

/// Thin wrapper around a REST backend, mirroring the old `RESTDataSource` base class.
#[derive(Clone)]
pub struct RestClient {
    client: Client,
    base_path: String,
    service: String,
}

/// RFC 9457 Problem Details body, the error shape every backend is expected to send on non-2xx
/// responses. `code` and `errors` are extensions to the RFC's core fields.
#[derive(Deserialize)]
pub struct ProblemDetails {
    pub detail: String,
    pub code: String,
    pub errors: Option<serde_json::Value>,
}

/// A backend locator and its corresponding GraphQL argument location.
pub enum LocationMapping {
    Pointer {
        prefix: &'static str,
        argument: &'static str,
        target: &'static str,
    },
    ArrayPointer {
        argument: &'static str,
        target: &'static str,
    },
    Parameter {
        kind: &'static str,
        name: &'static str,
        argument: &'static str,
        pointer: &'static str,
    },
}

pub fn map_error_locations(error: Error, mappings: &[LocationMapping]) -> Error {
    let Some(Value::List(mut entries)) = error
        .extensions
        .as_ref()
        .and_then(|extensions| extensions.get("errors").cloned())
    else {
        return error;
    };
    for entry in &mut entries {
        let Value::Object(object) = entry else {
            continue;
        };
        let mapped = mappings.iter().find_map(|mapping| match mapping {
            LocationMapping::ArrayPointer { argument, target } => {
                let Some(Value::String(pointer)) = object.get("pointer") else {
                    return None;
                };
                if !pointer.is_empty() {
                    let index = pointer.strip_prefix('/')?.split('/').next()?;
                    if index.is_empty() || !index.bytes().all(|byte| byte.is_ascii_digit()) {
                        return None;
                    }
                }
                Some(("pointer", *argument, format!("{target}{pointer}")))
            }
            LocationMapping::Pointer {
                prefix,
                argument,
                target,
            } => {
                let Some(Value::String(pointer)) = object.get("pointer") else {
                    return None;
                };
                let suffix = pointer.strip_prefix(prefix)?;
                if !suffix.is_empty() && !suffix.starts_with('/') {
                    return None;
                }
                Some(("pointer", *argument, format!("{target}{suffix}")))
            }
            LocationMapping::Parameter {
                kind,
                name,
                argument,
                pointer,
            } => (object.get(*kind) == Some(&Value::from(*name)))
                .then(|| (*kind, *argument, (*pointer).to_owned())),
        });
        if let Some((kind, argument, pointer)) = mapped {
            object.shift_remove(kind);
            object.insert(Name::new("argumentName"), Value::from(argument));
            if !pointer.is_empty() {
                object.insert(Name::new("pointer"), Value::from(pointer));
            }
        } else {
            object.insert(Name::new("argumentName"), Value::Null);
        }
    }
    error.extend_with(|_, extensions| extensions.set("errors", Value::List(entries)))
}

pub fn argument_error(detail: &str, code: &str, argument: &str, status: u16) -> Error {
    Error::new(detail).extend_with(|_, extensions| {
        extensions.set("code", code);
        extensions.set("status", status);
        extensions.set(
            "errors",
            async_graphql::value!([{
                "detail": detail, "argumentName": argument
            }]),
        );
    })
}

/// Carries the upstream status code so callers can pattern-match on it (e.g. treat 404 as `None`).
#[derive(Debug)]
pub struct RestError {
    pub status: StatusCode,
    pub body: String,
    service: String,
    unavailable: bool,
    unknown_outcome: bool,
}

impl std::fmt::Display for RestError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "{}: {}", self.status, self.body)
    }
}

impl RestError {
    fn response(status: StatusCode, body: String, service: &str, is_write: bool) -> Self {
        let unavailable = matches!(
            status,
            StatusCode::BAD_GATEWAY | StatusCode::SERVICE_UNAVAILABLE | StatusCode::GATEWAY_TIMEOUT
        );
        Self {
            status,
            body,
            service: service.to_owned(),
            unavailable,
            unknown_outcome: is_write && status.is_server_error(),
        }
    }

    fn transport(error: reqwest::Error, service: &str, is_write: bool) -> Self {
        let in_flight_connection_failure = is_in_flight_connection_failure(&error);
        let unavailable = error.is_connect()
            || error.is_timeout()
            || error.is_body()
            || in_flight_connection_failure;
        let unknown_outcome = is_write
            && !error.is_connect()
            && (error.is_timeout()
                || error.is_body()
                || error.is_decode()
                || in_flight_connection_failure);
        eprintln!("downstream request to {service} failed: {error:?}");
        Self {
            status: if unavailable {
                StatusCode::SERVICE_UNAVAILABLE
            } else {
                StatusCode::INTERNAL_SERVER_ERROR
            },
            body: error.to_string(),
            service: service.to_owned(),
            unavailable,
            unknown_outcome,
        }
    }

    pub fn confirms_absence(&self, code: &str) -> bool {
        self.status == StatusCode::NOT_FOUND
            && serde_json::from_str::<ProblemDetails>(&self.body)
                .is_ok_and(|problem| problem.code == code)
    }

    /// Converts to a GraphQL error, forwarding a backend's Problem Details as structured
    /// `extensions` instead of just a flat message.
    pub fn into_error(self) -> Error {
        self.into_error_with_locations(&[])
    }

    pub fn into_error_with_locations(self, mappings: &[LocationMapping]) -> Error {
        eprintln!(
            "downstream request to {} returned {}: {}",
            self.service, self.status, self.body
        );
        let is_backend_problem = self.unavailable && is_complete_problem(&self.body, self.status);
        if self.unavailable && !is_backend_problem {
            return Error::new(format!("{} service is unavailable", self.service)).extend_with(
                |_, extensions| {
                    extensions.set("code", "service-unavailable");
                    extensions.set("status", 503);
                    extensions.set("service", self.service);
                    if self.unknown_outcome {
                        extensions.set("outcome", "unknown");
                    }
                },
            );
        }
        let status = self.status.as_u16();
        if let Ok(problem) = serde_json::from_str::<ProblemDetails>(&self.body) {
            let detail = if self.status.is_server_error() {
                "Downstream service request failed".to_string()
            } else {
                problem.detail
            };
            let error = Error::new(detail).extend_with(|_, e| {
                e.set("code", problem.code);
                e.set("status", status);
                if self.unavailable {
                    e.set("service", self.service);
                }
                if let Some(errors @ serde_json::Value::Array(_)) = problem.errors {
                    if let Ok(errors) = async_graphql::Value::from_json(errors) {
                        e.set("errors", errors);
                    }
                }
                if self.unknown_outcome {
                    e.set("outcome", "unknown");
                }
            });
            return map_error_locations(error, mappings);
        }
        Error::new(if self.status.is_success() {
            "Downstream service returned an invalid response"
        } else {
            "Downstream service request failed"
        })
        .extend_with(|_, extensions| {
            extensions.set("code", "downstream-request-failed");
            extensions.set("status", status);
            extensions.set("service", self.service);
            if self.unknown_outcome {
                extensions.set("outcome", "unknown");
            }
        })
    }
}

fn is_complete_problem(body: &str, status: StatusCode) -> bool {
    let Ok(serde_json::Value::Object(problem)) = serde_json::from_str(body) else {
        return false;
    };
    problem.get("type").and_then(|v| v.as_str()) == Some("about:blank")
        && problem.get("status").and_then(|v| v.as_u64()) == Some(u64::from(status.as_u16()))
        && ["title", "detail", "code"].iter().all(|key| {
            problem
                .get(*key)
                .and_then(|v| v.as_str())
                .is_some_and(|value| !value.is_empty())
        })
}

fn is_in_flight_connection_failure(error: &reqwest::Error) -> bool {
    if !error.is_request() || error.is_connect() {
        return false;
    }

    let mut cause = error.source();
    while let Some(source) = cause {
        if source
            .downcast_ref::<hyper::Error>()
            .is_some_and(hyper::Error::is_incomplete_message)
        {
            return true;
        }
        if source
            .downcast_ref::<std::io::Error>()
            .is_some_and(|error| {
                matches!(
                    error.kind(),
                    std::io::ErrorKind::ConnectionAborted
                        | std::io::ErrorKind::ConnectionReset
                        | std::io::ErrorKind::BrokenPipe
                        | std::io::ErrorKind::UnexpectedEof
                )
            })
        {
            return true;
        }
        cause = source.source();
    }
    false
}

impl RestClient {
    pub fn new(base_path: &str) -> Self {
        Self {
            client: Client::builder()
                .connect_timeout(Duration::from_secs(5))
                .timeout(Duration::from_secs(30))
                .build()
                .expect("valid REST client configuration"),
            base_path: base_path.to_string(),
            service: if base_path == "api/http" {
                "traefik".to_string()
            } else {
                base_path.to_string()
            },
        }
    }
}

impl RestClient {
    /// Resolved lazily (not at construction) so building the schema for `print-schema` doesn't
    /// require `REST_ENDPOINT` to be set.
    fn url(&self, path: &str) -> String {
        let rest_endpoint =
            std::env::var("REST_ENDPOINT").expect("REST_ENDPOINT environment variable not set");
        if path.is_empty() {
            format!("{rest_endpoint}/{}", self.base_path)
        } else if path == "/" {
            format!("{rest_endpoint}/{}/", self.base_path)
        } else {
            format!("{rest_endpoint}/{}/{path}", self.base_path)
        }
    }

    async fn parse_response<T: DeserializeOwned>(
        response: reqwest::Response,
        service: &str,
        is_write: bool,
    ) -> Result<T, RestError> {
        let status = response.status();
        let body = response
            .text()
            .await
            .map_err(|err| RestError::transport(err, service, is_write))?;
        if !status.is_success() {
            return Err(RestError::response(status, body, service, is_write));
        }
        if body.is_empty() {
            // callers that expect an empty/204 response should use `send_no_body` instead
            return serde_json::from_str("null").map_err(|err| RestError {
                status,
                body: err.to_string(),
                service: service.to_owned(),
                unavailable: false,
                unknown_outcome: is_write,
            });
        }
        serde_json::from_str(&body).map_err(|err| RestError {
            status,
            body: err.to_string(),
            service: service.to_owned(),
            unavailable: false,
            unknown_outcome: is_write,
        })
    }

    pub async fn get<T: DeserializeOwned>(&self, path: &str) -> Result<T, RestError> {
        self.request::<(), T>(Method::GET, path, None, None, false)
            .await
    }

    pub async fn get_with_query<T: DeserializeOwned>(
        &self,
        path: &str,
        query: &[(&str, &str)],
    ) -> Result<T, RestError> {
        let url = self.url(path);
        let response = self
            .client
            .get(url)
            .query(query)
            .send()
            .await
            .map_err(|err| RestError::transport(err, &self.service, false))?;
        Self::parse_response(response, &self.service, false).await
    }

    pub async fn get_text_with_query(
        &self,
        path: &str,
        query: &[(&str, &str)],
    ) -> Result<String, RestError> {
        let url = self.url(path);
        let response = self
            .client
            .get(url)
            .query(query)
            .send()
            .await
            .map_err(|err| RestError::transport(err, &self.service, false))?;
        let status = response.status();
        let body = response
            .text()
            .await
            .map_err(|err| RestError::transport(err, &self.service, false))?;
        if !status.is_success() {
            return Err(RestError::response(status, body, &self.service, false));
        }
        Ok(body)
    }

    pub async fn post<B: Serialize, T: DeserializeOwned>(
        &self,
        path: &str,
        body: &B,
    ) -> Result<T, RestError> {
        self.request(Method::POST, path, Some(body), None, true)
            .await
    }

    pub async fn post_read_only<B: Serialize, T: DeserializeOwned>(
        &self,
        path: &str,
        body: &B,
    ) -> Result<T, RestError> {
        self.request(Method::POST, path, Some(body), None, false)
            .await
    }

    pub async fn post_bytes<T: DeserializeOwned>(
        &self,
        path: &str,
        content_type: &str,
        body: Vec<u8>,
        query: Option<&impl Serialize>,
    ) -> Result<T, RestError> {
        let url = self.url(path);
        let mut request = self
            .client
            .post(url)
            .header("Content-Type", content_type)
            .body(body);
        if let Some(query) = query {
            request = request.query(query);
        }
        let response = request
            .send()
            .await
            .map_err(|err| RestError::transport(err, &self.service, true))?;
        Self::parse_response(response, &self.service, true).await
    }

    pub async fn patch<B: Serialize, T: DeserializeOwned>(
        &self,
        path: &str,
        body: &B,
    ) -> Result<T, RestError> {
        let url = self.url(path);
        let response = self
            .client
            .patch(url)
            .header("Content-Type", "application/merge-patch+json")
            .json(body)
            .send()
            .await
            .map_err(|err| RestError::transport(err, &self.service, true))?;
        Self::parse_response(response, &self.service, true).await
    }

    pub async fn put<B: Serialize, T: DeserializeOwned>(
        &self,
        path: &str,
        body: &B,
    ) -> Result<T, RestError> {
        self.request(Method::PUT, path, Some(body), None, true)
            .await
    }

    pub async fn put_empty(&self, path: &str) -> Result<(), RestError> {
        self.send_no_body(Method::PUT, path).await
    }

    pub async fn post_empty(&self, path: &str) -> Result<(), RestError> {
        self.send_no_body_with_timeout(Method::POST, path, Some(Duration::from_secs(2)))
            .await
    }

    pub async fn patch_json<B: Serialize, T: DeserializeOwned>(
        &self,
        path: &str,
        body: &B,
    ) -> Result<T, RestError> {
        let url = self.url(path);
        let response = self
            .client
            .patch(url)
            .json(body)
            .send()
            .await
            .map_err(|err| RestError::transport(err, &self.service, true))?;
        Self::parse_response(response, &self.service, true).await
    }

    pub async fn put_form<T: DeserializeOwned>(
        &self,
        path: &str,
        fields: &[(&str, &str)],
    ) -> Result<T, RestError> {
        let url = self.url(path);
        let response = self
            .client
            .put(url)
            .form(fields)
            .send()
            .await
            .map_err(|err| RestError::transport(err, &self.service, true))?;
        Self::parse_response(response, &self.service, true).await
    }

    pub async fn delete(&self, path: &str) -> Result<(), RestError> {
        self.send_no_body(Method::DELETE, path).await
    }

    pub async fn delete_with_query<T: DeserializeOwned>(
        &self,
        path: &str,
        query: &[(&str, &str)],
    ) -> Result<T, RestError> {
        let url = self.url(path);
        let response = self
            .client
            .delete(url)
            .query(query)
            .send()
            .await
            .map_err(|err| RestError::transport(err, &self.service, true))?;
        Self::parse_response(response, &self.service, true).await
    }

    async fn send_no_body(&self, method: Method, path: &str) -> Result<(), RestError> {
        self.send_no_body_with_timeout(method, path, None).await
    }

    async fn send_no_body_with_timeout(
        &self,
        method: Method,
        path: &str,
        timeout: Option<Duration>,
    ) -> Result<(), RestError> {
        let is_write = method != Method::GET;
        let url = self.url(path);
        let mut request = self.client.request(method, url);
        if let Some(timeout) = timeout {
            request = request.timeout(timeout);
        }
        let response = request
            .send()
            .await
            .map_err(|err| RestError::transport(err, &self.service, is_write))?;
        let status = response.status();
        if !status.is_success() {
            let body = response
                .text()
                .await
                .map_err(|err| RestError::transport(err, &self.service, is_write))?;
            return Err(RestError::response(status, body, &self.service, is_write));
        }
        Ok(())
    }

    pub fn encode_path_segment(value: &str) -> String {
        if value == "." || value == ".." {
            // Prevent URL parsing from normalizing these dot-only segments before dispatch.
            return value.replace('.', "%252E");
        }
        let mut encoded = String::with_capacity(value.len());
        for byte in value.bytes() {
            if byte.is_ascii_alphanumeric() || matches!(byte, b'-' | b'.' | b'_' | b'~') {
                encoded.push(byte as char);
            } else {
                use std::fmt::Write;
                write!(encoded, "%{byte:02X}").expect("writing to a String cannot fail");
            }
        }
        encoded
    }

    async fn request<B: Serialize, T: DeserializeOwned>(
        &self,
        method: Method,
        path: &str,
        body: Option<&B>,
        query: Option<&[(&str, &str)]>,
        is_write: bool,
    ) -> Result<T, RestError> {
        let url = self.url(path);
        let mut request = self.client.request(method, url);
        if let Some(body) = body {
            request = request.json(body);
        }
        if let Some(query) = query {
            request = request.query(query);
        }
        let response = request
            .send()
            .await
            .map_err(|err| RestError::transport(err, &self.service, is_write))?;
        Self::parse_response(response, &self.service, is_write).await
    }
}

#[cfg(test)]
mod tests {
    use super::{LocationMapping, RestClient, RestError};
    use async_graphql::Value;
    use axum::{
        routing::{get, post},
        Json, Router,
    };
    use reqwest::{Client, StatusCode};
    use serde_json::json;
    use std::io::{Read, Write};
    use std::time::Duration;

    fn extension<'a>(error: &'a async_graphql::Error, key: &str) -> Option<&'a Value> {
        error.extensions.as_ref()?.get(key)
    }

    #[test]
    fn location_mapper_preserves_entries_metadata_and_unmapped_locators() {
        let error = RestError::response(
            StatusCode::UNPROCESSABLE_ENTITY,
            r#"{"detail":"Invalid input","code":"invalid-field","errors":[
                {"detail":"Nested","pointer":"/addTagIds/0/a~1b~0c","extra":true},
                {"detail":"Unknown tag","pointer":"/removeTagIds/1"},
                {"detail":"Root","pointer":"/removeTagIds"},
                {"detail":"Other","pointer":"/addTagIdsOther"},
                {"detail":"Form","formParameter":"rating"},
                {"detail":"Crop","queryParameter":"cropWidth"},
                {"detail":"Private","formParameter":"userId"},
                {"detail":"No location"}
            ]}"#
            .into(),
            "tags",
            true,
        )
        .into_error_with_locations(&[
            LocationMapping::Pointer {
                prefix: "/addTagIds",
                argument: "addTagIds",
                target: "",
            },
            LocationMapping::Pointer {
                prefix: "/removeTagIds",
                argument: "removeTagIds",
                target: "",
            },
            LocationMapping::Parameter {
                kind: "formParameter",
                name: "rating",
                argument: "rating",
                pointer: "",
            },
            LocationMapping::Parameter {
                kind: "queryParameter",
                name: "cropWidth",
                argument: "crop",
                pointer: "/width",
            },
        ]);
        assert_eq!(
            extension(&error, "code"),
            Some(&Value::from("invalid-field"))
        );
        assert_eq!(extension(&error, "status"), Some(&Value::from(422)));
        assert_eq!(
            extension(&error, "errors"),
            Some(&async_graphql::value!([
                {"detail":"Nested", "argumentName":"addTagIds", "pointer":"/0/a~1b~0c", "extra":true},
                {"detail":"Unknown tag", "argumentName":"removeTagIds", "pointer":"/1"},
                {"detail":"Root", "argumentName":"removeTagIds"},
                {"detail":"Other", "argumentName":null, "pointer":"/addTagIdsOther"},
                {"detail":"Form", "argumentName":"rating"},
                {"detail":"Crop", "argumentName":"crop", "pointer":"/width"},
                {"detail":"Private", "argumentName":null, "formParameter":"userId"},
                {"detail":"No location", "argumentName":null}
            ]))
        );
    }

    #[test]
    fn root_and_array_pointer_mappings_preserve_nested_and_unmapped_entries() {
        let body = r#"{"detail":"Invalid","code":"invalid-url","errors":[
            {"detail":"root","pointer":""},{"detail":"entry","pointer":"/0"},
            {"detail":"nested","pointer":"/2/a~1b"},{"detail":"unknown","pointer":"/other"}
        ]}"#;
        let error = RestError::response(
            StatusCode::UNPROCESSABLE_ENTITY,
            body.into(),
            "inspirations",
            true,
        )
        .into_error_with_locations(&[LocationMapping::ArrayPointer {
            argument: "value",
            target: "/inspirations",
        }]);
        assert_eq!(
            extension(&error, "errors"),
            Some(&async_graphql::value!([
                {"detail":"root", "argumentName":"value", "pointer":"/inspirations"},
                {"detail":"entry", "argumentName":"value", "pointer":"/inspirations/0"},
                {"detail":"nested", "argumentName":"value", "pointer":"/inspirations/2/a~1b"},
                {"detail":"unknown", "argumentName":null, "pointer":"/other"}
            ]))
        );
        let error = RestError::response(StatusCode::BAD_REQUEST, body.into(), "images", true)
            .into_error_with_locations(&[LocationMapping::Pointer {
                prefix: "",
                argument: "imageIds",
                target: "",
            }]);
        assert_eq!(
            extension(&error, "errors"),
            Some(&async_graphql::value!([
                {"detail":"root", "argumentName":"imageIds"},
                {"detail":"entry", "argumentName":"imageIds", "pointer":"/0"},
                {"detail":"nested", "argumentName":"imageIds", "pointer":"/2/a~1b"},
                {"detail":"unknown", "argumentName":"imageIds", "pointer":"/other"}
            ]))
        );
    }

    fn receive_request(stream: &mut std::net::TcpStream) -> String {
        let mut request = Vec::new();
        let mut chunk = [0; 1024];
        loop {
            let count = stream.read(&mut chunk).unwrap();
            if count == 0 {
                break;
            }
            request.extend_from_slice(&chunk[..count]);
            if let Some(header_end) = request.windows(4).position(|w| w == b"\r\n\r\n") {
                let headers = std::str::from_utf8(&request[..header_end]).unwrap();
                let content_length = headers
                    .lines()
                    .find_map(|line| {
                        let (name, value) = line.split_once(':')?;
                        name.eq_ignore_ascii_case("content-length")
                            .then(|| value.trim().parse::<usize>().unwrap())
                    })
                    .unwrap_or(0);
                if request.len() >= header_end + 4 + content_length {
                    break;
                }
            }
        }
        String::from_utf8(request).unwrap()
    }

    #[test]
    fn gateway_statuses_use_the_canonical_service_unavailable_error() {
        for status in [
            StatusCode::BAD_GATEWAY,
            StatusCode::SERVICE_UNAVAILABLE,
            StatusCode::GATEWAY_TIMEOUT,
        ] {
            let error = RestError::response(
                status,
                r#"{"detail":"upstream diagnostic","code":"upstream-error"}"#.into(),
                "search",
                false,
            )
            .into_error();
            assert_eq!(error.message, "search service is unavailable");
            assert_eq!(
                extension(&error, "code"),
                Some(&Value::from("service-unavailable"))
            );
            assert_eq!(extension(&error, "status"), Some(&Value::from(503)));
            assert_eq!(extension(&error, "service"), Some(&Value::from("search")));
            assert!(!error.message.contains("upstream diagnostic"));
        }
    }

    #[test]
    fn gateway_write_errors_disclose_unknown_outcomes() {
        let error = RestError::response(StatusCode::GATEWAY_TIMEOUT, String::new(), "images", true)
            .into_error();
        assert_eq!(extension(&error, "outcome"), Some(&Value::from("unknown")));
    }

    #[test]
    fn complete_backend_problems_preserve_gateway_status_codes_and_locations() {
        for status in [
            StatusCode::BAD_GATEWAY,
            StatusCode::SERVICE_UNAVAILABLE,
            StatusCode::GATEWAY_TIMEOUT,
        ] {
            for is_write in [false, true] {
                let body = json!({
                    "type": "about:blank", "title": "Unavailable", "status": status.as_u16(),
                    "detail": "Backend diagnostic", "code": "backend-maintenance",
                    "errors": [
                        {"detail": "Invalid width", "queryParameter": "cropWidth"},
                        {"detail": "Unmapped", "queryParameter": "internal"}
                    ]
                });
                let error = RestError::response(status, body.to_string(), "images", is_write)
                    .into_error_with_locations(&[LocationMapping::Parameter {
                        kind: "queryParameter",
                        name: "cropWidth",
                        argument: "crop",
                        pointer: "/width",
                    }]);
                assert_eq!(error.message, "Downstream service request failed");
                assert_eq!(
                    extension(&error, "code"),
                    Some(&Value::from("backend-maintenance"))
                );
                assert_eq!(
                    extension(&error, "status"),
                    Some(&Value::from(status.as_u16()))
                );
                assert_eq!(
                    extension(&error, "outcome"),
                    is_write.then_some(&Value::from("unknown"))
                );
                assert_eq!(extension(&error, "service"), Some(&Value::from("images")));
                assert_eq!(
                    extension(&error, "errors"),
                    Some(&async_graphql::value!([
                        {"detail": "Invalid width", "argumentName": "crop", "pointer": "/width"},
                        {"detail": "Unmapped", "argumentName": null, "queryParameter": "internal"}
                    ]))
                );
            }
        }
    }

    #[test]
    fn malformed_gateway_problems_keep_unavailable_semantics() {
        for body in [
            r#"{"type":"about:blank","title":"Bad Gateway","status":503,"detail":"failure","code":"backend"}"#,
            r#"{"type":"about:blank","title":"Bad Gateway","status":502,"detail":"failure"}"#,
            r#"{"type":"other","title":"Bad Gateway","status":502,"detail":"failure","code":"backend"}"#,
        ] {
            let error = RestError::response(StatusCode::BAD_GATEWAY, body.into(), "images", true)
                .into_error();
            assert_eq!(
                extension(&error, "code"),
                Some(&Value::from("service-unavailable"))
            );
            assert_eq!(extension(&error, "status"), Some(&Value::from(503)));
            assert_eq!(extension(&error, "service"), Some(&Value::from("images")));
            assert_eq!(extension(&error, "outcome"), Some(&Value::from("unknown")));
        }
    }

    #[test]
    fn non_outage_problem_details_preserve_code_and_status() {
        let error = RestError::response(
            StatusCode::BAD_REQUEST,
            r#"{"detail":"Invalid crop rectangle","code":"invalid-crop"}"#.into(),
            "images",
            true,
        )
        .into_error();
        assert_eq!(error.message, "Invalid crop rectangle");
        assert_eq!(
            extension(&error, "code"),
            Some(&Value::from("invalid-crop"))
        );
        assert_eq!(extension(&error, "status"), Some(&Value::from(400)));
        assert_eq!(extension(&error, "outcome"), None);
        assert_eq!(extension(&error, "errors"), None);
    }

    #[test]
    fn problem_details_preserve_all_structured_errors() {
        let error = RestError::response(
            StatusCode::UNPROCESSABLE_ENTITY,
            r#"{"detail":"Recipe validation failed.","code":"schema-validation-failed","errors":[{"detail":"Required.","pointer":"/name"},{"detail":"Expected a string or null.","pointer":"/ingredients/0/amount","extra":{"value":true}},{"detail":"Unknown property.","pointer":"/a~1b~0c"}]}"#.into(),
            "recipes",
            true,
        )
        .into_error();
        assert_eq!(error.message, "Recipe validation failed.");
        assert_eq!(
            extension(&error, "code"),
            Some(&Value::from("schema-validation-failed"))
        );
        assert_eq!(extension(&error, "status"), Some(&Value::from(422)));
        assert_eq!(extension(&error, "field"), None);
        assert_eq!(
            extension(&error, "errors"),
            Some(&async_graphql::value!([
                {"detail": "Required.", "pointer": "/name", "argumentName": null},
                {"detail": "Expected a string or null.", "pointer": "/ingredients/0/amount", "argumentName": null, "extra": {"value": true}},
                {"detail": "Unknown property.", "pointer": "/a~1b~0c", "argumentName": null}
            ]))
        );
    }

    #[test]
    fn malformed_errors_extension_does_not_discard_problem_details() {
        let error = RestError::response(
            StatusCode::BAD_REQUEST,
            r#"{"detail":"Invalid crop","code":"invalid-crop","errors":"not an array"}"#.into(),
            "images",
            true,
        )
        .into_error();
        assert_eq!(error.message, "Invalid crop");
        assert_eq!(
            extension(&error, "code"),
            Some(&Value::from("invalid-crop"))
        );
        assert_eq!(extension(&error, "errors"), None);
    }

    #[test]
    fn server_error_write_problem_details_disclose_unknown_outcome() {
        let error = RestError::response(
            StatusCode::INTERNAL_SERVER_ERROR,
            r#"{"detail":"internal diagnostic","code":"write-failed"}"#.into(),
            "recipes",
            true,
        )
        .into_error();
        assert_eq!(error.message, "Downstream service request failed");
        assert_eq!(
            extension(&error, "code"),
            Some(&Value::from("write-failed"))
        );
        assert_eq!(extension(&error, "status"), Some(&Value::from(500)));
        assert_eq!(extension(&error, "outcome"), Some(&Value::from("unknown")));
        assert!(!error.message.contains("internal diagnostic"));
    }

    #[test]
    fn malformed_success_responses_remain_explicit_and_safe() {
        let error = RestError {
            status: StatusCode::OK,
            body: "raw parser diagnostic".into(),
            service: "tags".into(),
            unavailable: false,
            unknown_outcome: true,
        }
        .into_error();
        assert_eq!(
            error.message,
            "Downstream service returned an invalid response"
        );
        assert_eq!(
            extension(&error, "code"),
            Some(&Value::from("downstream-request-failed"))
        );
        assert_eq!(extension(&error, "status"), Some(&Value::from(200)));
        assert_eq!(extension(&error, "service"), Some(&Value::from("tags")));
        assert_eq!(extension(&error, "outcome"), Some(&Value::from("unknown")));
        assert!(!error.message.contains("raw parser diagnostic"));
    }

    #[tokio::test]
    async fn a_timed_out_write_is_an_unavailable_unknown_outcome() {
        let _lock = crate::REST_ENDPOINT_TEST_MUTEX.lock().await;
        let slow_response = || async {
            tokio::time::sleep(Duration::from_millis(100)).await;
            Json(json!({"ok": true}))
        };
        let app = Router::new().route("/search", get(slow_response).post(slow_response));
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let endpoint = format!("http://{}", listener.local_addr().unwrap());
        let task = tokio::spawn(async move { axum::serve(listener, app).await.unwrap() });
        let previous = std::env::var_os("REST_ENDPOINT");
        std::env::set_var("REST_ENDPOINT", endpoint);
        let client = RestClient {
            client: Client::builder()
                .timeout(Duration::from_millis(20))
                .build()
                .unwrap(),
            base_path: "search".to_string(),
            service: "search".to_string(),
        };
        let result = client
            .post::<_, serde_json::Value>("", &json!({"query": "pasta"}))
            .await;
        task.abort();
        if let Some(value) = previous {
            std::env::set_var("REST_ENDPOINT", value);
        } else {
            std::env::remove_var("REST_ENDPOINT");
        }
        let error = result.unwrap_err().into_error();
        assert_eq!(
            extension(&error, "code"),
            Some(&Value::from("service-unavailable"))
        );
        assert_eq!(extension(&error, "status"), Some(&Value::from(503)));
        assert_eq!(extension(&error, "service"), Some(&Value::from("search")));
        assert_eq!(extension(&error, "outcome"), Some(&Value::from("unknown")));
    }

    #[tokio::test]
    async fn a_read_only_post_gateway_error_has_no_unknown_outcome() {
        let _lock = crate::REST_ENDPOINT_TEST_MUTEX.lock().await;
        let app = Router::new().route(
            "/search",
            post(|| async { (StatusCode::GATEWAY_TIMEOUT, "upstream timeout") }),
        );
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let endpoint = format!("http://{}", listener.local_addr().unwrap());
        let task = tokio::spawn(async move { axum::serve(listener, app).await.unwrap() });
        let previous = std::env::var_os("REST_ENDPOINT");
        std::env::set_var("REST_ENDPOINT", endpoint);
        let client = RestClient {
            client: Client::new(),
            base_path: "search".to_string(),
            service: "search".to_string(),
        };
        let result = client
            .post_read_only::<_, serde_json::Value>("", &json!({"query": "pasta"}))
            .await;
        task.abort();
        if let Some(value) = previous {
            std::env::set_var("REST_ENDPOINT", value);
        } else {
            std::env::remove_var("REST_ENDPOINT");
        }
        let error = result.unwrap_err().into_error();
        assert_eq!(
            extension(&error, "code"),
            Some(&Value::from("service-unavailable"))
        );
        assert_eq!(extension(&error, "status"), Some(&Value::from(503)));
        assert_eq!(extension(&error, "service"), Some(&Value::from("search")));
        assert_eq!(extension(&error, "outcome"), None);
    }

    #[tokio::test]
    async fn a_write_disconnected_after_receipt_has_an_unknown_outcome() {
        let _lock = crate::REST_ENDPOINT_TEST_MUTEX.lock().await;
        let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let endpoint = format!("http://{}", listener.local_addr().unwrap());
        let backend = tokio::task::spawn_blocking(move || {
            let (mut stream, _) = listener.accept().unwrap();
            let request = receive_request(&mut stream);
            assert!(request.starts_with("POST /recipes "));
        });
        let previous = std::env::var_os("REST_ENDPOINT");
        std::env::set_var("REST_ENDPOINT", endpoint);
        let result = RestClient::new("recipes")
            .post::<_, serde_json::Value>("", &json!({"name": "pasta"}))
            .await;
        let backend_result = backend.await;
        if let Some(value) = previous {
            std::env::set_var("REST_ENDPOINT", value);
        } else {
            std::env::remove_var("REST_ENDPOINT");
        }

        assert!(backend_result.is_ok());
        let error = result.unwrap_err().into_error();
        assert_eq!(
            extension(&error, "code"),
            Some(&Value::from("service-unavailable"))
        );
        assert_eq!(extension(&error, "status"), Some(&Value::from(503)));
        assert_eq!(extension(&error, "service"), Some(&Value::from("recipes")));
        assert_eq!(extension(&error, "outcome"), Some(&Value::from("unknown")));
    }

    #[tokio::test]
    async fn a_pre_dispatch_connect_failure_is_not_an_unknown_outcome() {
        let _lock = crate::REST_ENDPOINT_TEST_MUTEX.lock().await;
        let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let endpoint = format!("http://{}", listener.local_addr().unwrap());
        drop(listener);
        let previous = std::env::var_os("REST_ENDPOINT");
        std::env::set_var("REST_ENDPOINT", endpoint);
        let result = RestClient::new("recipes")
            .post::<_, serde_json::Value>("", &json!({"name": "pasta"}))
            .await;
        if let Some(value) = previous {
            std::env::set_var("REST_ENDPOINT", value);
        } else {
            std::env::remove_var("REST_ENDPOINT");
        }

        let error = result.unwrap_err().into_error();
        assert_eq!(
            extension(&error, "code"),
            Some(&Value::from("service-unavailable"))
        );
        assert_eq!(extension(&error, "outcome"), None);
    }

    #[tokio::test]
    async fn a_protocol_error_is_not_an_unknown_outcome() {
        let _lock = crate::REST_ENDPOINT_TEST_MUTEX.lock().await;
        let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let endpoint = format!("http://{}", listener.local_addr().unwrap());
        let backend = tokio::task::spawn_blocking(move || {
            let (mut stream, _) = listener.accept().unwrap();
            let request = receive_request(&mut stream);
            assert!(request.starts_with("POST /recipes "));
            stream.write_all(b"not an HTTP response\r\n\r\n").unwrap();
        });
        let previous = std::env::var_os("REST_ENDPOINT");
        std::env::set_var("REST_ENDPOINT", endpoint);
        let result = RestClient::new("recipes")
            .post::<_, serde_json::Value>("", &json!({"name": "pasta"}))
            .await;
        let backend_result = backend.await;
        if let Some(value) = previous {
            std::env::set_var("REST_ENDPOINT", value);
        } else {
            std::env::remove_var("REST_ENDPOINT");
        }

        assert!(backend_result.is_ok());
        let error = result.unwrap_err().into_error();
        assert_eq!(
            extension(&error, "code"),
            Some(&Value::from("downstream-request-failed"))
        );
        assert_eq!(extension(&error, "outcome"), None);
    }
}
