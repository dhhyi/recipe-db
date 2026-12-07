use async_graphql::{Context, Error, ErrorExtensions, Object, SimpleObject, ID};
use reqwest::StatusCode;
use serde::{Deserialize, Serialize};
use std::collections::{HashMap, HashSet};
use std::sync::Arc;
use std::time::Duration;
use tokio::sync::Mutex;
use tokio::time::Instant;

use crate::events::{EventKind, EventPublisher};
use crate::rest_client::{argument_error, LocationMapping, RestClient, RestError};

#[derive(Clone, Debug, Deserialize, SimpleObject)]
pub struct TagCategory {
    pub id: ID,
    pub name: String,
    pub color: String,
}

#[derive(Clone, Debug, SimpleObject)]
pub struct Tag {
    pub id: ID,
    pub category: TagCategory,
    pub name: String,
}

#[derive(Deserialize)]
struct RestTag {
    id: String,
    category: String,
    name: String,
}

#[derive(Serialize)]
struct CreateTag<'a> {
    category: &'a str,
    name: &'a str,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct ChangeTags<'a> {
    #[serde(skip_serializing_if = "Option::is_none")]
    add_tag_ids: Option<&'a [String]>,
    #[serde(skip_serializing_if = "Option::is_none")]
    remove_tag_ids: Option<&'a [String]>,
}

#[derive(Clone)]
pub struct TagsApi {
    client: RestClient,
    inventory: Arc<InventoryCache>,
}

#[derive(Default)]
struct InventoryCache {
    state: Mutex<InventoryState>,
    loader: Mutex<()>,
}

#[derive(Default)]
struct InventoryState {
    generation: u64,
    value: Option<Arc<Inventory>>,
    failure: Option<(Instant, Error)>,
    failures: u32,
}

struct Inventory {
    categories: Vec<TagCategory>,
    tags: Vec<Tag>,
}

fn retry_delay(failures: u32) -> Duration {
    Duration::from_secs(1u64 << failures.saturating_sub(1).min(5))
}

impl TagsApi {
    pub fn new() -> Self {
        Self {
            client: RestClient::new("tags"),
            inventory: Arc::new(InventoryCache::default()),
        }
    }

    async fn invalidate(&self) -> Option<Arc<Inventory>> {
        let mut state = self.inventory.state.lock().await;
        state.generation = state.generation.wrapping_add(1);
        state.failure = None;
        state.failures = 0;
        state.value.take()
    }

    pub async fn reset_for_testing(&self) {
        self.invalidate().await;
    }

    async fn inventory(&self) -> Result<Arc<Inventory>, Error> {
        loop {
            {
                let state = self.inventory.state.lock().await;
                if let Some(value) = &state.value {
                    return Ok(value.clone());
                }
                if let Some((retry_at, error)) = &state.failure {
                    if Instant::now() < *retry_at {
                        return Err(error.clone());
                    }
                }
            }
            let _loader = self.inventory.loader.lock().await;
            let generation = {
                let state = self.inventory.state.lock().await;
                if let Some(value) = &state.value {
                    return Ok(value.clone());
                }
                if let Some((retry_at, error)) = &state.failure {
                    if Instant::now() < *retry_at {
                        return Err(error.clone());
                    }
                }
                state.generation
            };
            let result = self.load_inventory().await;
            let mut state = self.inventory.state.lock().await;
            if generation != state.generation {
                continue;
            }
            match result {
                Ok(value) => {
                    let value = Arc::new(value);
                    state.value = Some(value.clone());
                    state.failure = None;
                    state.failures = 0;
                    return Ok(value);
                }
                Err(error) => {
                    state.failures = state.failures.saturating_add(1);
                    state.failure =
                        Some((Instant::now() + retry_delay(state.failures), error.clone()));
                    return Err(error);
                }
            }
        }
    }

    async fn load_inventory(&self) -> Result<Inventory, Error> {
        let (categories, tags) = tokio::try_join!(
            async {
                self.client
                    .get::<Vec<TagCategory>>("categories")
                    .await
                    .map_err(RestError::into_error)
            },
            async {
                self.client
                    .get::<Vec<RestTag>>("")
                    .await
                    .map_err(RestError::into_error)
            },
        )?;
        let tags = Self::resolve_tags(tags, &categories)?;
        Ok(Inventory { categories, tags })
    }

    pub async fn list_categories(&self) -> Result<Vec<TagCategory>, Error> {
        Ok(self.inventory().await?.categories.clone())
    }

    fn resolve_tags(tags: Vec<RestTag>, categories: &[TagCategory]) -> Result<Vec<Tag>, Error> {
        let categories: HashMap<_, _> = categories
            .iter()
            .cloned()
            .map(|category| (category.id.to_string(), category))
            .collect();
        tags.into_iter()
            .map(|tag| {
                let category = categories.get(&tag.category).cloned().ok_or_else(|| {
                    Error::new("Tags backend returned a tag with a missing category")
                })?;
                Ok(Tag {
                    id: ID(tag.id),
                    category,
                    name: tag.name,
                })
            })
            .collect()
    }

    pub async fn list_tags(&self, category: Option<&str>) -> Result<Vec<Tag>, Error> {
        let inventory = self.inventory().await?;
        if category.is_some_and(|id| {
            !inventory
                .categories
                .iter()
                .any(|category| category.id.as_str() == id)
        }) {
            return Err(problem_error(
                "The category does not exist.",
                "invalid-category",
                "category",
                StatusCode::UNPROCESSABLE_ENTITY,
            ));
        }
        Ok(inventory
            .tags
            .iter()
            .filter(|tag| category.is_none_or(|category| tag.category.id.as_str() == category))
            .cloned()
            .collect())
    }

    pub async fn get_tag(&self, id: &str) -> Result<Option<Tag>, Error> {
        Ok(self
            .inventory()
            .await?
            .tags
            .iter()
            .find(|tag| tag.id.as_str() == id)
            .cloned())
    }

    pub async fn ranked_tags(
        &self,
        ids: Vec<String>,
        excluded: &HashSet<&str>,
        require_complete: bool,
    ) -> Result<Option<Vec<Tag>>, Error> {
        let inventory = self.inventory().await?;
        let mut by_id: HashMap<_, _> = inventory
            .tags
            .iter()
            .cloned()
            .map(|tag| (tag.id.to_string(), tag))
            .collect();
        let ranked = ids.into_iter().filter_map(|id| by_id.remove(&id)).collect();
        if require_complete && by_id.keys().any(|id| !excluded.contains(id.as_str())) {
            return Ok(None);
        }
        Ok(Some(ranked))
    }

    pub async fn recipe_tags(&self, recipe_id: &str) -> Result<Vec<Tag>, Error> {
        let path = format!("recipes/{}", RestClient::encode_path_segment(recipe_id));
        let tags: Vec<RestTag> = self
            .client
            .get(&path)
            .await
            .map_err(RestError::into_error)?;
        if tags.is_empty() {
            return Ok(Vec::new());
        }
        let inventory = self.inventory().await?;
        Self::resolve_tags(tags, &inventory.categories)
    }

    pub async fn create_tag(
        &self,
        category: &str,
        name: &str,
        search: &crate::search::SearchApi,
    ) -> Result<Tag, Error> {
        let tag: RestTag = match self.client.post("", &CreateTag { category, name }).await {
            Ok(tag) => tag,
            Err(error) => {
                if error.outcome_unknown() {
                    self.invalidate().await;
                    search.notify_tag_reindex().await;
                }
                return Err(error.into_error_with_locations(&[
                    LocationMapping::Pointer {
                        prefix: "/category",
                        argument: "category",
                        target: "",
                    },
                    LocationMapping::Pointer {
                        prefix: "/name",
                        argument: "name",
                        target: "",
                    },
                ]));
            }
        };
        let previous = self.invalidate().await;
        search.notify_tag_reindex().await;
        let categories = match previous {
            Some(inventory) => inventory.categories.clone(),
            None => self
                .inventory()
                .await
                .map_err(committed_write_error)?
                .categories
                .clone(),
        };
        Ok(Self::resolve_tags(vec![tag], &categories)
            .map_err(committed_write_error)?
            .remove(0))
    }

    pub async fn delete_tag(
        &self,
        id: &str,
        search: &crate::search::SearchApi,
    ) -> Result<bool, Error> {
        let path = RestClient::encode_path_segment(id);
        if let Err(error) = self.client.delete(&path).await {
            if error.outcome_unknown() {
                self.invalidate().await;
                search.notify_tag_reindex().await;
            }
            return Err(error.into_error_with_locations(&[]));
        }
        self.invalidate().await;
        search.notify_tag_reindex().await;
        Ok(true)
    }

    async fn ensure_recipe_exists(ctx: &Context<'_>, recipe_id: &str) -> Result<(), Error> {
        if ctx
            .data::<crate::recipes::RecipesApi>()?
            .get_recipe(recipe_id)
            .await?
            .is_none()
        {
            return Err(problem_error(
                "Recipe does not exist.",
                "recipe-not-found",
                "recipeId",
                StatusCode::NOT_FOUND,
            ));
        }
        Ok(())
    }

    pub async fn add_recipe_tag(
        &self,
        recipe_id: &str,
        tag_id: &str,
        publisher: &EventPublisher,
    ) -> Result<bool, Error> {
        let path = assignment_path(recipe_id, tag_id);
        self.client
            .put_empty(&path)
            .await
            .map_err(|error| error.into_error_with_locations(&[]))?;
        publisher.notify(recipe_id, EventKind::TagsChanged).await;
        Ok(true)
    }

    pub async fn remove_recipe_tag(
        &self,
        recipe_id: &str,
        tag_id: &str,
        publisher: &EventPublisher,
    ) -> Result<bool, Error> {
        let path = assignment_path(recipe_id, tag_id);
        self.client
            .delete(&path)
            .await
            .map_err(|error| error.into_error_with_locations(&[]))?;
        publisher.notify(recipe_id, EventKind::TagsChanged).await;
        Ok(true)
    }

    pub async fn change_recipe_tags(
        &self,
        recipe_id: &str,
        add_tag_ids: &[String],
        remove_tag_ids: &[String],
        publisher: &EventPublisher,
    ) -> Result<Vec<Tag>, Error> {
        let path = format!("recipes/{}", RestClient::encode_path_segment(recipe_id));
        let tags: Vec<RestTag> = self
            .client
            .patch_json(
                &path,
                &ChangeTags {
                    add_tag_ids: Some(add_tag_ids),
                    remove_tag_ids: Some(remove_tag_ids),
                },
            )
            .await
            .map_err(|err| {
                err.into_error_with_locations(&[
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
                ])
            })?;
        publisher.notify(recipe_id, EventKind::TagsChanged).await;
        if tags.is_empty() {
            return Ok(Vec::new());
        }
        let inventory = self.inventory().await.map_err(committed_write_error)?;
        Self::resolve_tags(tags, &inventory.categories).map_err(committed_write_error)
    }
}

fn committed_write_error(error: Error) -> Error {
    error.extend_with(|_, extensions| {
        extensions.set("outcome", "committed");
    })
}

fn assignment_path(recipe_id: &str, tag_id: &str) -> String {
    format!(
        "recipes/{}/assignments/{}",
        RestClient::encode_path_segment(recipe_id),
        RestClient::encode_path_segment(tag_id)
    )
}

fn problem_error(detail: &str, code: &str, field: &str, status: StatusCode) -> Error {
    argument_error(detail, code, field, status.as_u16())
}

fn nullable_list(
    list: &async_graphql::MaybeUndefined<Vec<ID>>,
    field: &str,
) -> Result<Vec<String>, Error> {
    match list {
        async_graphql::MaybeUndefined::Undefined => Ok(Vec::new()),
        async_graphql::MaybeUndefined::Value(ids) => {
            Ok(ids.iter().map(|id| id.as_str().to_owned()).collect())
        }
        async_graphql::MaybeUndefined::Null => Err(problem_error(
            "Tag ID lists cannot be null; omit the list or provide an array.",
            "invalid-tag-id-list",
            field,
            StatusCode::BAD_REQUEST,
        )),
    }
}

#[derive(Default)]
pub struct TagsQuery;

#[Object]
impl TagsQuery {
    async fn tag(&self, ctx: &Context<'_>, id: ID) -> Option<Result<Option<Tag>, Error>> {
        let request = match ctx.data::<crate::auth::RequestContext>() {
            Ok(request) => request,
            Err(error) => return Some(Err(error)),
        };
        if let Err(error) = request.require(crate::auth::Capability::ReadPublic) {
            return Some(Err(error.into_graphql_error()));
        }
        Some(async { ctx.data::<TagsApi>()?.get_tag(id.as_str()).await }.await)
    }

    async fn search_tags(
        &self,
        ctx: &Context<'_>,
        query: String,
        excluded_tag_ids: Vec<ID>,
    ) -> Option<Result<Vec<Tag>, Error>> {
        Some(self.search_tags_inner(ctx, query, excluded_tag_ids).await)
    }

    async fn tag_categories(&self, ctx: &Context<'_>) -> Option<Result<Vec<TagCategory>, Error>> {
        let request = match ctx.data::<crate::auth::RequestContext>() {
            Ok(request) => request,
            Err(error) => return Some(Err(error)),
        };
        if let Err(error) = request.require(crate::auth::Capability::ReadPublic) {
            return Some(Err(error.into_graphql_error()));
        }
        Some(async { ctx.data::<TagsApi>()?.list_categories().await }.await)
    }

    async fn tags(
        &self,
        ctx: &Context<'_>,
        category: Option<ID>,
    ) -> Option<Result<Vec<Tag>, Error>> {
        let request = match ctx.data::<crate::auth::RequestContext>() {
            Ok(request) => request,
            Err(error) => return Some(Err(error)),
        };
        if let Err(error) = request.require(crate::auth::Capability::ReadPublic) {
            return Some(Err(error.into_graphql_error()));
        }
        Some(
            async {
                ctx.data::<TagsApi>()?
                    .list_tags(category.as_ref().map(|id| id.as_str()))
                    .await
            }
            .await,
        )
    }
}

impl TagsQuery {
    async fn search_tags_inner(
        &self,
        ctx: &Context<'_>,
        query: String,
        excluded_tag_ids: Vec<ID>,
    ) -> Result<Vec<Tag>, Error> {
        ctx.data::<crate::auth::RequestContext>()?
            .require(crate::auth::Capability::ReadPublic)
            .map_err(crate::auth::AuthorizationError::into_graphql_error)?;
        let tags = ctx.data::<TagsApi>()?;
        let excluded: HashSet<&str> = excluded_tag_ids.iter().map(|id| id.as_str()).collect();
        let search = ctx.data::<crate::search::SearchApi>()?;
        let empty_query = query.trim().is_empty();
        let mode = if empty_query {
            None
        } else {
            Some(crate::search::TagSearchMode::Prefix)
        };
        let mut ids: Vec<_> = search
            .tag_ids(&query, mode)
            .await?
            .into_iter()
            .filter(|id| !excluded.contains(id.as_str()))
            .collect();
        if !empty_query && ids.is_empty() {
            ids = search
                .tag_ids(&query, Some(crate::search::TagSearchMode::Infix))
                .await?
                .into_iter()
                .filter(|id| !excluded.contains(id.as_str()))
                .collect();
        }
        match tags.ranked_tags(ids, &excluded, empty_query).await? {
            Some(tags) => Ok(tags),
            None => {
                search.notify_tag_reindex().await;
                Err(
                    Error::new("Tag search index is incomplete; retry shortly").extend_with(
                        |_, extensions| {
                            extensions.set("code", "service-unavailable");
                            extensions.set("status", 503);
                            extensions.set("service", "search");
                        },
                    ),
                )
            }
        }
    }
}

#[derive(Default)]
pub struct TagsMutation;

#[Object]
impl TagsMutation {
    async fn create_tag(
        &self,
        ctx: &Context<'_>,
        category: ID,
        name: String,
    ) -> Option<Result<Tag, Error>> {
        let request = match ctx.data::<crate::auth::RequestContext>() {
            Ok(request) => request,
            Err(error) => return Some(Err(error)),
        };
        if let Err(error) = request.require(crate::auth::Capability::ManageRecipes) {
            return Some(Err(error.into_graphql_error()));
        }
        Some(
            async {
                ctx.data::<TagsApi>()?
                    .create_tag(
                        category.as_str(),
                        &name,
                        ctx.data::<crate::search::SearchApi>()?,
                    )
                    .await
            }
            .await,
        )
    }

    async fn delete_tag(&self, ctx: &Context<'_>, id: ID) -> Option<Result<bool, Error>> {
        let request = match ctx.data::<crate::auth::RequestContext>() {
            Ok(request) => request,
            Err(error) => return Some(Err(error)),
        };
        if let Err(error) = request.require(crate::auth::Capability::ManageRecipes) {
            return Some(Err(error.into_graphql_error()));
        }
        Some(
            async {
                ctx.data::<TagsApi>()?
                    .delete_tag(id.as_str(), ctx.data::<crate::search::SearchApi>()?)
                    .await
            }
            .await,
        )
    }

    async fn add_recipe_tag(
        &self,
        ctx: &Context<'_>,
        recipe_id: ID,
        tag_id: ID,
    ) -> Option<Result<bool, Error>> {
        let request = match ctx.data::<crate::auth::RequestContext>() {
            Ok(request) => request,
            Err(error) => return Some(Err(error)),
        };
        if let Err(error) = request.require(crate::auth::Capability::ManageRecipes) {
            return Some(Err(error.into_graphql_error()));
        }
        Some(
            async {
                Self::ensure_recipe_exists(ctx, recipe_id.as_str()).await?;
                ctx.data::<TagsApi>()?
                    .add_recipe_tag(
                        recipe_id.as_str(),
                        tag_id.as_str(),
                        ctx.data::<EventPublisher>()?,
                    )
                    .await
            }
            .await,
        )
    }

    async fn remove_recipe_tag(
        &self,
        ctx: &Context<'_>,
        recipe_id: ID,
        tag_id: ID,
    ) -> Option<Result<bool, Error>> {
        let request = match ctx.data::<crate::auth::RequestContext>() {
            Ok(request) => request,
            Err(error) => return Some(Err(error)),
        };
        if let Err(error) = request.require(crate::auth::Capability::ManageRecipes) {
            return Some(Err(error.into_graphql_error()));
        }
        Some(
            async {
                Self::ensure_recipe_exists(ctx, recipe_id.as_str()).await?;
                ctx.data::<TagsApi>()?
                    .remove_recipe_tag(
                        recipe_id.as_str(),
                        tag_id.as_str(),
                        ctx.data::<EventPublisher>()?,
                    )
                    .await
            }
            .await,
        )
    }

    async fn change_recipe_tags(
        &self,
        ctx: &Context<'_>,
        recipe_id: ID,
        add_tag_ids: async_graphql::MaybeUndefined<Vec<ID>>,
        remove_tag_ids: async_graphql::MaybeUndefined<Vec<ID>>,
    ) -> Option<Result<Vec<Tag>, Error>> {
        let request = match ctx.data::<crate::auth::RequestContext>() {
            Ok(request) => request,
            Err(error) => return Some(Err(error)),
        };
        if let Err(error) = request.require(crate::auth::Capability::ManageRecipes) {
            return Some(Err(error.into_graphql_error()));
        }
        let add_tag_ids = match nullable_list(&add_tag_ids, "addTagIds") {
            Ok(ids) => ids,
            Err(error) => return Some(Err(error)),
        };
        let remove_tag_ids = match nullable_list(&remove_tag_ids, "removeTagIds") {
            Ok(ids) => ids,
            Err(error) => return Some(Err(error)),
        };
        Some(
            async {
                Self::ensure_recipe_exists(ctx, recipe_id.as_str()).await?;
                ctx.data::<TagsApi>()?
                    .change_recipe_tags(
                        recipe_id.as_str(),
                        &add_tag_ids,
                        &remove_tag_ids,
                        ctx.data::<EventPublisher>()?,
                    )
                    .await
            }
            .await,
        )
    }
}

impl TagsMutation {
    async fn ensure_recipe_exists(ctx: &Context<'_>, recipe_id: &str) -> Result<(), Error> {
        TagsApi::ensure_recipe_exists(ctx, recipe_id).await
    }
}

#[cfg(test)]
#[path = "tags_test.rs"]
mod contract_tests;

#[cfg(test)]
mod tests {
    use super::{assignment_path, nullable_list};
    use async_graphql::{MaybeUndefined, ID};

    #[test]
    fn assignment_path_encodes_each_opaque_segment() {
        assert_eq!(
            assignment_path("recipe/one", "cuisine/a+b"),
            "recipes/recipe%2Fone/assignments/cuisine%2Fa%2Bb"
        );
    }

    #[test]
    fn omitted_and_empty_lists_are_no_ops_but_null_is_invalid() {
        assert_eq!(
            nullable_list(&MaybeUndefined::Undefined, "addTagIds").unwrap(),
            Vec::<String>::new()
        );
        assert_eq!(
            nullable_list(&MaybeUndefined::Value(vec![]), "addTagIds").unwrap(),
            Vec::<String>::new()
        );
        let error = nullable_list(&MaybeUndefined::Null, "addTagIds").unwrap_err();
        assert_eq!(
            error.extensions.as_ref().unwrap().get("code"),
            Some(&async_graphql::Value::from("invalid-tag-id-list"))
        );
        assert_eq!(
            error.extensions.as_ref().unwrap().get("errors"),
            Some(&async_graphql::value!([{
                "detail": "Tag ID lists cannot be null; omit the list or provide an array.",
                "argumentName": "addTagIds"
            }]))
        );
        assert_eq!(
            error.extensions.as_ref().unwrap().get("status"),
            Some(&async_graphql::Value::from(400))
        );
        assert_eq!(
            nullable_list(&MaybeUndefined::Value(vec![ID("x".into())]), "addTagIds").unwrap(),
            vec!["x"]
        );
    }
}
