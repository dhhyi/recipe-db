use async_graphql::{
    ComplexObject, Context, Error, ErrorExtensions, InputValueError, InputValueResult, Json,
    Object, Scalar, ScalarType, SimpleObject, ID,
};
use futures::future::join_all;
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::collections::HashSet;

use crate::recipe::Recipe;
use crate::recipes::RecipesApi;
use crate::rest_client::{LocationMapping, RestClient, RestError};
use crate::tags::TagsApi;

pub struct SearchApi {
    client: RestClient,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct SearchResponse {
    hits: Vec<RecipeSearchHit>,
    found: i32,
    page: i32,
    per_page: i32,
    facet_counts: Value,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct TagSearchResponse {
    tag_ids: Vec<String>,
    mode: Option<TagSearchMode>,
}

#[derive(Clone, Copy, Deserialize, PartialEq, Serialize)]
#[serde(rename_all = "lowercase")]
pub enum TagSearchMode {
    Prefix,
    Infix,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct SimilarSearchResponse {
    hits: Vec<RecipeSearchHit>,
    found: u64,
    page: u64,
    per_page: u64,
    #[serde(alias = "search_cutoff")]
    search_cutoff: bool,
    #[serde(default)]
    error: Option<Value>,
}

struct FacetJson(Value);

#[Scalar(name = "JSON")]
impl ScalarType for FacetJson {
    fn parse(value: async_graphql::Value) -> InputValueResult<Self> {
        value.into_json().map(Self).map_err(InputValueError::custom)
    }

    fn to_value(&self) -> async_graphql::Value {
        // The generic JSON scalar serializes arbitrary-precision numbers as private serde objects.
        fn convert(value: &Value) -> async_graphql::Value {
            match value {
                Value::Null => async_graphql::Value::Null,
                Value::Bool(value) => async_graphql::Value::Boolean(*value),
                Value::Number(value) => async_graphql::Value::Number(value.clone()),
                Value::String(value) => async_graphql::Value::String(value.clone()),
                Value::Array(values) => {
                    async_graphql::Value::List(values.iter().map(convert).collect())
                }
                Value::Object(values) => async_graphql::Value::Object(
                    values
                        .iter()
                        .map(|(key, value)| (async_graphql::Name::new(key), convert(value)))
                        .collect(),
                ),
            }
        }
        convert(&self.0)
    }
}

fn filter_literal(id: &str) -> Result<String, Error> {
    // Typesense 29 does not reliably escape these in ID exclusion filters.
    if id.is_empty()
        || id
            .chars()
            .any(|c| c.is_control() || matches!(c, '\\' | '`'))
    {
        return Err(Error::new(
            "Identifier cannot be represented safely as a Typesense filter literal",
        ));
    }
    Ok(format!("`{id}`"))
}

fn similar_options(recipe_id: &str, tag_ids: &[&str]) -> Result<Value, Error> {
    // Typesense's query syntax treats these as operators, not opaque ID text.
    if tag_ids.iter().any(|id| {
        id.is_empty()
            || id.starts_with('-')
            || id
                .chars()
                .any(|c| c.is_whitespace() || c.is_control() || matches!(c, '*' | '"'))
    }) {
        return Err(Error::new(
            "Tag ID cannot be represented as a Typesense identifier query",
        ));
    }
    let tags = tag_ids
        .iter()
        .map(|id| filter_literal(id))
        .collect::<Result<Vec<_>, _>>()?
        .join(",");
    let source = filter_literal(recipe_id)?;
    Ok(serde_json::json!({
        "q": tag_ids.join(" "),
        "query_by": "tag_ids",
        "filter_by": format!("tag_ids:=[{tags}] && id:!={source}"),
        "sort_by": "_text_match:desc,recipe_id_sort:asc",
        "prefix": false,
        "num_typos": 0,
        "split_join_tokens": "off",
        "per_page": 100,
        "page": 1
    }))
}

impl SearchApi {
    pub fn new() -> Self {
        Self {
            client: RestClient::new("search"),
        }
    }

    async fn search(&self, options: &Value) -> Result<SearchResponse, Error> {
        self.client
            .post_read_only("", options)
            .await
            .map_err(|err| {
                err.into_error_with_locations(&[LocationMapping::Pointer {
                    prefix: "",
                    argument: "options",
                    target: "",
                }])
            })
    }

    async fn schema(&self) -> Result<Value, Error> {
        self.client
            .get("schema")
            .await
            .map_err(RestError::into_error)
    }

    pub async fn tag_ids(
        &self,
        query: &str,
        mode: Option<TagSearchMode>,
    ) -> Result<Vec<String>, Error> {
        let mut options = serde_json::json!({ "query": query, "excludedTagIds": [] });
        if let Some(mode) = mode {
            options["mode"] = serde_json::json!(mode);
        }
        let response: TagSearchResponse = self
            .client
            .post_read_only("tags", &options)
            .await
            .map_err(|err| {
                err.into_error_with_locations(&[LocationMapping::Pointer {
                    prefix: "/query",
                    argument: "query",
                    target: "",
                }])
            })?;
        if mode.is_some() && response.mode != mode {
            return Err(
                Error::new("Tag search did not confirm the requested mode").extend_with(
                    |_, extensions| {
                        extensions.set("code", "service-unavailable");
                        extensions.set("status", 503);
                        extensions.set("service", "search");
                    },
                ),
            );
        }
        Ok(response.tag_ids)
    }

    pub async fn notify_tag_reindex(&self) {
        if let Err(error) = self.client.post_empty("tags/reindex").await {
            eprintln!("Could not trigger tag reindex after committed write: {error}");
        }
    }

    async fn similar_ids(&self, mut options: Value, source: &str) -> Result<Vec<ID>, Error> {
        let mut ids = Vec::new();
        let mut seen = HashSet::new();
        let mut page = 1u64;
        let mut received = 0u64;
        let mut found = None;
        loop {
            options["page"] = page.into();
            let result: SimilarSearchResponse = self
                .client
                .post_read_only("", &options)
                .await
                .map_err(RestError::into_error)?;
            let count = result.hits.len() as u64;
            if result.search_cutoff {
                return Err(
                    Error::new("Similarity search was cut off before completion").extend_with(
                        |_, extensions| {
                            extensions.set("code", "search-cutoff");
                            extensions.set("status", 503);
                        },
                    ),
                );
            }
            // Pagination is not a snapshot. A changing total requires retrying the whole capture.
            if result.error.is_some()
                || result.page != page
                || result.per_page != 100
                || found.is_some_and(|found| found != result.found)
                || count > 100
                || received.checked_add(count).is_none()
                || received + count > result.found
                || (count < 100 && received + count < result.found)
            {
                return Err(Error::new(
                    "Similarity search returned incomplete or invalid results",
                ));
            }
            found = Some(result.found);
            received += count;
            let previous_len = ids.len();
            for hit in result.hits {
                let id = hit.id.to_string();
                if id.is_empty() || id == source {
                    return Err(Error::new(
                        "Similarity search returned an invalid recipe ID",
                    ));
                }
                if seen.insert(id.clone()) {
                    ids.push(ID(id));
                }
            }
            if received == result.found {
                return Ok(ids);
            }
            if ids.len() == previous_len {
                return Err(Error::new("Similarity search made no progress"));
            }
            page = page
                .checked_add(1)
                .ok_or_else(|| Error::new("Similarity search page overflow"))?;
        }
    }
}

/// An eventually consistent search-index projection, not an authoritative recipe.
#[derive(Deserialize, SimpleObject)]
#[serde(rename_all = "camelCase")]
#[graphql(complex)]
pub struct RecipeSearchHit {
    id: ID,
    name: String,
    thumbnail_url: Option<String>,
    #[graphql(skip)]
    rating_average: f64,
    #[graphql(skip)]
    rating_count: i32,
    #[graphql(skip)]
    tag_ids: Vec<String>,
}

#[ComplexObject]
impl RecipeSearchHit {
    async fn rating(&self, ctx: &Context<'_>) -> Option<Result<crate::ratings::Rating, Error>> {
        Some((|| {
            ctx.data::<crate::auth::RequestContext>()?
                .require(crate::auth::Capability::ReadAggregateRatings)
                .map_err(crate::auth::AuthorizationError::into_graphql_error)?;
            Ok(crate::ratings::Rating {
                recipe_id: self.id.clone(),
                average: Some(self.rating_average),
                count: Some(self.rating_count),
            })
        })())
    }

    /// Missing inventory IDs are omitted; null indicates an inventory error.
    async fn tags(&self, ctx: &Context<'_>) -> Option<Result<Vec<crate::tags::Tag>, Error>> {
        Some(
            async {
                ctx.data::<crate::auth::RequestContext>()?
                    .require(crate::auth::Capability::ReadPublic)
                    .map_err(crate::auth::AuthorizationError::into_graphql_error)?;
                Ok(ctx
                    .data::<TagsApi>()?
                    .ranked_tags(self.tag_ids.clone(), &HashSet::new(), false)
                    .await?
                    .unwrap_or_default())
            }
            .await,
        )
    }
}

#[derive(SimpleObject)]
#[graphql(complex)]
pub struct RecipeSearchResult {
    hits: Vec<RecipeSearchHit>,
    found: i32,
    page: i32,
    per_page: i32,
    facets: FacetJson,
}

#[ComplexObject]
impl RecipeSearchResult {
    async fn recipes(&self, ctx: &Context<'_>) -> Vec<Option<Recipe>> {
        let api = match ctx.data::<RecipesApi>() {
            Ok(api) => api,
            Err(error) => {
                let mut error = error.into_server_error(ctx.item.pos);
                error = ctx.set_error_path(error);
                ctx.add_error(error);
                return vec![None; self.hits.len()];
            }
        };
        let results = join_all(self.hits.iter().map(|hit| api.get_recipe(hit.id.as_str()))).await;
        results
            .into_iter()
            .enumerate()
            .map(|(index, result)| match result {
                Ok(recipe) => recipe,
                Err(error) => {
                    let mut error = error.into_server_error(ctx.item.pos);
                    error = ctx.set_error_path(error);
                    error.path.push(async_graphql::PathSegment::Index(index));
                    ctx.add_error(error);
                    None
                }
            })
            .collect()
    }
}

#[derive(Default)]
pub struct SearchQuery;

#[Object]
impl SearchQuery {
    /// The live Typesense recipe collection schema.
    async fn search_schema(&self, ctx: &Context<'_>) -> Option<Result<FacetJson, Error>> {
        Some(
            async {
                ctx.data::<crate::auth::RequestContext>()?
                    .require(crate::auth::Capability::ReadPublic)
                    .map_err(crate::auth::AuthorizationError::into_graphql_error)?;
                Ok(FacetJson(ctx.data::<SearchApi>()?.schema().await?))
            }
            .await,
        )
    }

    async fn similar_recipe_ids(
        &self,
        ctx: &Context<'_>,
        recipe_id: ID,
    ) -> Option<Result<Vec<ID>, Error>> {
        Some(
            async {
                ctx.data::<crate::auth::RequestContext>()?
                    .require(crate::auth::Capability::ReadPublic)
                    .map_err(crate::auth::AuthorizationError::into_graphql_error)?;
                if ctx
                    .data::<RecipesApi>()?
                    .get_recipe(recipe_id.as_str())
                    .await?
                    .is_none()
                {
                    return Err(crate::rest_client::argument_error(
                        "Recipe does not exist.",
                        "recipe-not-found",
                        "recipeId",
                        404,
                    ));
                }
                let tags = ctx
                    .data::<TagsApi>()?
                    .recipe_tags(recipe_id.as_str())
                    .await?;
                if tags.is_empty() {
                    return Ok(Vec::new());
                }
                let tag_ids = tags.iter().map(|tag| tag.id.as_str()).collect::<Vec<_>>();
                let options = similar_options(recipe_id.as_str(), &tag_ids)?;
                ctx.data::<SearchApi>()?
                    .similar_ids(options, recipe_id.as_str())
                    .await
            }
            .await,
        )
    }

    async fn search_recipes(
        &self,
        ctx: &Context<'_>,
        options: Json<Value>,
    ) -> Option<Result<RecipeSearchResult, Error>> {
        let request = match ctx.data::<crate::auth::RequestContext>() {
            Ok(request) => request,
            Err(error) => return Some(Err(error)),
        };
        if let Err(error) = request.require(crate::auth::Capability::ReadPublic) {
            return Some(Err(error.into_graphql_error()));
        }
        Some(
            async {
                let result = ctx.data::<SearchApi>()?.search(&options.0).await?;
                Ok(RecipeSearchResult {
                    hits: result.hits,
                    found: result.found,
                    page: result.page,
                    per_page: result.per_page,
                    facets: FacetJson(result.facet_counts),
                })
            }
            .await,
        )
    }
}

#[cfg(test)]
#[path = "search_test.rs"]
mod tests;
