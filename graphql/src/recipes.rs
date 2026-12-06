use async_graphql::{Context, Error, ErrorExtensions, Object, ID};
use reqwest::StatusCode;

use crate::events::{EventKind, EventPublisher};
use crate::recipe::{Recipe, RecipeInput};
use crate::rest_client::{RestClient, RestError};

pub struct RecipesApi {
    client: RestClient,
}

impl RecipesApi {
    pub fn new() -> Self {
        Self {
            client: RestClient::new("recipes"),
        }
    }

    pub async fn get_recipes(&self) -> Result<Vec<Recipe>, Error> {
        self.client.get("").await.map_err(RestError::into_error)
    }

    pub async fn get_recipe(&self, id: &str) -> Result<Option<Recipe>, Error> {
        let path = RestClient::encode_path_segment(id);
        match self.client.get(&path).await {
            Ok(recipe) => Ok(Some(recipe)),
            Err(err) if err.confirms_absence("recipe-not-found") => Ok(None),
            Err(err) => Err(err.into_error()),
        }
    }

    pub async fn create_recipe(
        &self,
        value: &RecipeInput,
        publisher: &EventPublisher,
    ) -> Result<Recipe, Error> {
        let recipe: Recipe = self
            .client
            .post("", &value.base())
            .await
            .map_err(RestError::into_error)?;
        publisher
            .notify(recipe.id.as_str(), EventKind::RecipeChanged)
            .await;
        Ok(recipe)
    }

    pub async fn update_recipe(
        &self,
        id: &str,
        value: &RecipeInput,
        publisher: &EventPublisher,
    ) -> Result<Recipe, Error> {
        let recipe = self
            .client
            .patch(id, &value.base())
            .await
            .map_err(RestError::into_error)?;
        publisher.notify(id, EventKind::RecipeChanged).await;
        Ok(recipe)
    }

    pub async fn delete_recipe(&self, id: &str, publisher: &EventPublisher) -> Result<bool, Error> {
        match self.client.delete(id).await {
            Ok(()) => {
                publisher.notify(id, EventKind::RecipeDeleted).await;
                Ok(true)
            }
            Err(err) if err.status == StatusCode::NOT_FOUND => Ok(false),
            Err(err) => Err(err.into_error()),
        }
    }
}

#[derive(Default)]
pub struct RecipesQuery;

#[Object]
impl RecipesQuery {
    async fn recipe(&self, ctx: &Context<'_>, id: ID) -> Option<Result<Option<Recipe>, Error>> {
        let request = match ctx.data::<crate::auth::RequestContext>() {
            Ok(request) => request,
            Err(error) => return Some(Err(error)),
        };
        if let Err(error) = request.require(crate::auth::Capability::ReadPublic) {
            return Some(Err(error.into_graphql_error()));
        }
        Some(async { ctx.data::<RecipesApi>()?.get_recipe(id.as_str()).await }.await)
    }

    async fn recipes(&self, ctx: &Context<'_>) -> Option<Result<Vec<Recipe>, Error>> {
        let request = match ctx.data::<crate::auth::RequestContext>() {
            Ok(request) => request,
            Err(error) => return Some(Err(error)),
        };
        if let Err(error) = request.require(crate::auth::Capability::ReadPublic) {
            return Some(Err(error.into_graphql_error()));
        }
        Some(async { ctx.data::<RecipesApi>()?.get_recipes().await }.await)
    }
}

#[derive(Default)]
pub struct RecipesMutation;

/// `Undefined` leaves inspirations untouched, `Null` clears them, `Value` replaces them -
/// mirrors the recipes REST backend's partial-update semantics for a present-vs-absent field.
async fn apply_inspirations(
    ctx: &Context<'_>,
    id: &str,
    inspirations: &async_graphql::MaybeUndefined<Vec<String>>,
) -> Result<bool, Error> {
    let inspirations_api = ctx.data::<crate::inspirations::InspirationsApi>()?;
    let publisher = ctx.data::<EventPublisher>()?;
    let result = match inspirations {
        async_graphql::MaybeUndefined::Undefined => Ok(false),
        async_graphql::MaybeUndefined::Null => {
            inspirations_api.set_inspirations(id, &[], publisher).await
        }
        async_graphql::MaybeUndefined::Value(urls) => {
            inspirations_api.set_inspirations(id, urls, publisher).await
        }
    };
    result.map_err(map_inspiration_pointers)
}

fn map_inspiration_pointers(error: Error) -> Error {
    let errors = error
        .extensions
        .as_ref()
        .and_then(|extensions| extensions.get("errors").cloned());
    let Some(async_graphql::Value::List(mut errors)) = errors else {
        return error;
    };
    for entry in &mut errors {
        if let async_graphql::Value::Object(entry) = entry {
            if let Some(async_graphql::Value::String(pointer)) = entry.get_mut("pointer") {
                let index = pointer.strip_prefix('/').and_then(|p| p.split('/').next());
                if index.is_some_and(|index| {
                    !index.is_empty() && index.bytes().all(|byte| byte.is_ascii_digit())
                }) {
                    *pointer = format!("/inspirations{pointer}");
                }
            }
        }
    }
    error.extend_with(|_, extensions| extensions.set("errors", async_graphql::Value::List(errors)))
}

fn with_partial_effects(error: Error, recipe_id: &str, completed_steps: &[&str]) -> Error {
    let outcome_unknown = error.extensions.as_ref().is_some_and(|extensions| {
        extensions.get("outcome") == Some(&async_graphql::Value::from("unknown"))
    });
    error.extend_with(|_, extensions| {
        extensions.set("recipeId", recipe_id);
        extensions.set("completedSteps", completed_steps);
        if !outcome_unknown {
            extensions.set("outcome", "partial");
        }
    })
}

#[Object]
impl RecipesMutation {
    // `Option<Result<T>>` (not `Result<Option<T>>`) is what makes async-graphql resolve this
    // nullable field to `null` on error without nulling out the whole response's `data`.
    async fn create_recipe(
        &self,
        ctx: &Context<'_>,
        value: RecipeInput,
    ) -> Option<Result<Recipe, Error>> {
        let request = match ctx.data::<crate::auth::RequestContext>() {
            Ok(request) => request,
            Err(error) => return Some(Err(error)),
        };
        if let Err(error) = request.require(crate::auth::Capability::ManageRecipes) {
            return Some(Err(error.into_graphql_error()));
        }
        if !matches!(
            &value.inspirations,
            async_graphql::MaybeUndefined::Undefined
        ) {
            if let Err(error) = request.require(crate::auth::Capability::ManageInspirations) {
                return Some(Err(error.into_graphql_error()));
            }
        }
        Some(
            async {
                let publisher = ctx.data::<EventPublisher>()?;
                let recipe = ctx
                    .data::<RecipesApi>()?
                    .create_recipe(&value, publisher)
                    .await?;
                if let Err(error) =
                    apply_inspirations(ctx, recipe.id.as_str(), &value.inspirations).await
                {
                    return Err(with_partial_effects(
                        error,
                        recipe.id.as_str(),
                        &["recipe-created"],
                    ));
                }
                Ok(recipe)
            }
            .await,
        )
    }

    async fn update_recipe(
        &self,
        ctx: &Context<'_>,
        id: ID,
        value: RecipeInput,
    ) -> Option<Result<Recipe, Error>> {
        let request = match ctx.data::<crate::auth::RequestContext>() {
            Ok(request) => request,
            Err(error) => return Some(Err(error)),
        };
        if let Err(error) = request.require(crate::auth::Capability::ManageRecipes) {
            return Some(Err(error.into_graphql_error()));
        }
        if !matches!(
            &value.inspirations,
            async_graphql::MaybeUndefined::Undefined
        ) {
            if let Err(error) = request.require(crate::auth::Capability::ManageInspirations) {
                return Some(Err(error.into_graphql_error()));
            }
        }
        Some(
            async {
                let inspirations_changed =
                    apply_inspirations(ctx, id.as_str(), &value.inspirations).await?;
                match ctx
                    .data::<RecipesApi>()?
                    .update_recipe(id.as_str(), &value, ctx.data::<EventPublisher>()?)
                    .await
                {
                    Ok(recipe) => Ok(recipe),
                    Err(error) if inspirations_changed => Err(with_partial_effects(
                        error,
                        id.as_str(),
                        &["inspirations-updated"],
                    )),
                    Err(error) => Err(error),
                }
            }
            .await,
        )
    }

    async fn delete_recipe(&self, ctx: &Context<'_>, id: ID) -> Result<bool, Error> {
        ctx.data::<crate::auth::RequestContext>()?
            .require(crate::auth::Capability::ManageRecipes)
            .map_err(crate::auth::AuthorizationError::into_graphql_error)?;
        ctx.data::<RecipesApi>()?
            .delete_recipe(id.as_str(), ctx.data::<EventPublisher>()?)
            .await
    }
}
