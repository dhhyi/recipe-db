use async_graphql::{EmptySubscription, MergedObject, Schema};

use crate::events::EventPublisher;
use crate::image_inline::ImageInlineApi;
use crate::images::{ImagesApi, ImagesMutation};
use crate::inspirations::InspirationsApi;
use crate::link_extract::LinkExtractApi;
use crate::mode::RuntimeMode;
use crate::ratings::{RatingsApi, RatingsMutation, RatingsQuery};
use crate::recipes::{RecipesApi, RecipesMutation, RecipesQuery};
use crate::search::{SearchApi, SearchQuery};
use crate::tags::{TagsApi, TagsMutation, TagsQuery};
use crate::traefik::{TraefikApi, TraefikQuery};

#[derive(MergedObject, Default)]
pub struct QueryRoot(
    crate::auth::AuthQuery,
    RecipesQuery,
    RatingsQuery,
    TraefikQuery,
    SearchQuery,
    TagsQuery,
);

#[derive(MergedObject, Default)]
pub struct MutationRoot(
    RecipesMutation,
    RatingsMutation,
    ImagesMutation,
    TagsMutation,
);

pub type ApiSchema = Schema<QueryRoot, MutationRoot, EmptySubscription>;

pub fn build_schema(mode: RuntimeMode, publisher: Option<EventPublisher>) -> ApiSchema {
    build_schema_with_tags(mode, publisher, TagsApi::new())
}

pub fn build_schema_with_tags(
    mode: RuntimeMode,
    publisher: Option<EventPublisher>,
    tags: TagsApi,
) -> ApiSchema {
    let mut builder = Schema::build(
        QueryRoot::default(),
        MutationRoot::default(),
        EmptySubscription,
    )
    .data(RecipesApi::new())
    .data(SearchApi::new())
    .data(RatingsApi::new())
    .data(ImagesApi::new())
    .data(InspirationsApi::new())
    .data(LinkExtractApi::new())
    .data(ImageInlineApi::new())
    .data(TraefikApi::new())
    .data(tags);

    if let Some(publisher) = publisher {
        builder = builder.data(publisher);
    }

    if mode != RuntimeMode::Testing {
        builder = builder.disable_introspection();
    }

    builder.finish()
}

#[cfg(test)]
mod tests {
    use super::{build_schema, RuntimeMode};

    #[tokio::test]
    async fn introspection_is_disabled_outside_testing() {
        let query = "{ __schema { queryType { name } } }";
        let production = build_schema(RuntimeMode::Production, None)
            .execute(query)
            .await;
        assert_eq!(
            production.data.into_json().unwrap()["__schema"],
            serde_json::Value::Null
        );

        let testing = build_schema(RuntimeMode::Testing, None)
            .execute(query)
            .await;
        assert_ne!(
            testing.data.into_json().unwrap()["__schema"],
            serde_json::Value::Null
        );

        let backup = build_schema(RuntimeMode::Backup, None).execute(query).await;
        assert_eq!(
            backup.data.into_json().unwrap()["__schema"],
            serde_json::Value::Null
        );
    }

    #[test]
    fn testing_reset_operations_are_not_exposed_in_graphql() {
        let schema = build_schema(RuntimeMode::Testing, None);
        for operation in [
            "deleteRecipesForTesting",
            "deleteRatingsForTesting",
            "deleteImagesForTesting",
            "deleteInspirationsForTesting",
            "deleteTagsForTesting",
        ] {
            assert!(!schema.sdl().contains(operation));
        }
    }

    #[test]
    fn own_rating_deletion_accepts_no_user_identity_argument() {
        let sdl = build_schema(RuntimeMode::Testing, None).sdl();
        assert!(sdl.contains("deleteMyRating(id: ID!): Rating!"));
        assert!(!sdl.contains("deleteMyRating(id: ID!, userId:"));
    }

    #[tokio::test]
    async fn service_override_is_not_exposed_in_any_mode() {
        for mode in [
            RuntimeMode::Production,
            RuntimeMode::Testing,
            RuntimeMode::Backup,
            RuntimeMode::Maintenance,
        ] {
            let schema = build_schema(mode, None);
            assert!(!schema.sdl().contains("setIgnoredServices"));
            let response = schema
                .execute("mutation { setIgnoredServices(names: []) }")
                .await;
            assert!(!response.errors.is_empty());
        }
    }

    #[test]
    fn availability_fields_are_non_null() {
        let sdl = build_schema(RuntimeMode::Testing, None).sdl();
        for field in [
            "maintenance: Boolean!",
            "onlineServices: [String!]!",
            "isServiceOnline(name: String!): Boolean!",
            "allServicesOnline(names: [String!]!): Boolean!",
        ] {
            assert!(sdl.contains(field), "schema is missing {field}");
        }
    }

    #[tokio::test]
    async fn maintenance_query_is_public_and_uses_each_requests_mode() {
        let schema = build_schema(RuntimeMode::Production, None);
        for (mode, expected) in [
            (RuntimeMode::Production, false),
            (RuntimeMode::Testing, false),
            (RuntimeMode::Backup, false),
            (RuntimeMode::Maintenance, true),
        ] {
            let response = schema
                .execute(async_graphql::Request::new("{ maintenance }").data(mode))
                .await;
            assert!(response.errors.is_empty(), "{response:?}");
            assert_eq!(response.data.into_json().unwrap()["maintenance"], expected);
        }
    }

    #[test]
    fn categorized_tags_are_exposed_without_changing_recipe_inputs() {
        let sdl = build_schema(RuntimeMode::Testing, None).sdl();
        for field in [
            "tagCategories: [TagCategory!]",
            "tags(category: ID): [Tag!]",
            "searchTags(query: String!, excludedTagIds: [ID!]!): [Tag!]",
            "createTag(category: ID!, name: String!): Tag",
            "deleteTag(id: ID!): Boolean",
            "addRecipeTag(recipeId: ID!, tagId: ID!): Boolean",
            "removeRecipeTag(recipeId: ID!, tagId: ID!): Boolean",
            "changeRecipeTags(recipeId: ID!, addTagIds: [ID!], removeTagIds: [ID!]): [Tag!]",
            "tags: [Tag!]",
        ] {
            assert!(sdl.contains(field), "schema is missing {field}");
        }
        assert!(sdl.contains("type TagCategory {\n\tid: ID!\n\tname: String!\n\tcolor: String!"));
        let recipe_input = sdl
            .split("input RecipeInput {")
            .nth(1)
            .unwrap()
            .split('}')
            .next()
            .unwrap();
        assert!(!recipe_input.contains("tags:"));
    }
}
