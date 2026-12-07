using System.Net;
using System.Text.Json;
using Mcp.GraphQL;
using Mcp.Tools;
using Microsoft.AspNetCore.Http;
using Moq;
using ModelContextProtocol;
using StrawberryShake;
using Xunit;

namespace Mcp.Tests;

public sealed class RecipeToolsTests
{
    [Theory]
    [InlineData(false, false)]
    [InlineData(true, false)]
    [InlineData(false, true)]
    [InlineData(true, true)]
    public async Task Advanced_search_forwards_options_and_preserves_order_metadata_and_selected_fields(bool rating, bool tags)
    {
        using var options = JsonDocument.Parse(
            """{"q":"soup","filter_by":"tag_ids:=[tag-1,stale-id]","sort_by":"rating_average:desc","facet_by":"tag_ids","page":2,"per_page":3,"exhaustive_search":true}""");
        using var facets = JsonDocument.Parse("""[{"field_name":"tag_ids","counts":[{"value":"tag-1","count":2}]}]""");
        var category = new SearchRecipesAdvanced_SearchRecipes_Hits_Tags_Category_TagCategory("other", "Other", "#fff");
        var tag = new SearchRecipesAdvanced_SearchRecipes_Hits_Tags_Tag("tag-1", "Soup", category);
        var indexedRating = new SearchRecipesAdvanced_SearchRecipes_Hits_Rating_Rating(4.5, 2);
        var data = new SearchRecipesAdvancedResult(new SearchRecipesAdvanced_SearchRecipes_RecipeSearchResult(
            [
                new SearchRecipesAdvanced_SearchRecipes_Hits_RecipeSearchHit("b", "Beta", indexedRating, [tag]),
                new SearchRecipesAdvanced_SearchRecipes_Hits_RecipeSearchHit("a", "Alpha", indexedRating, []),
            ], 23, 2, 3, facets.RootElement.Clone()));
        var search = new Mock<ISearchRecipesAdvancedQuery>();
        search.Setup(operation => operation.ExecuteAsync(It.IsAny<JsonElement>(), rating, tags, It.IsAny<CancellationToken>()))
            .ReturnsAsync(OperationResult<ISearchRecipesAdvancedResult>(data));
        var client = new Mock<IMcpClient>(MockBehavior.Strict);
        client.SetupGet(value => value.SearchRecipesAdvanced).Returns(search.Object);
        var fields = new List<string>();
        if (rating) fields.Add("rating");
        if (tags) fields.Add("tags");

        using var result = JsonDocument.Parse(await CreateTools(client.Object).SearchRecipesAdvanced(options.RootElement, fields.ToArray()));
        search.Verify(operation => operation.ExecuteAsync(
            It.Is<JsonElement>(value => value.GetRawText() == options.RootElement.GetRawText()),
            rating, tags, It.IsAny<CancellationToken>()), Times.Once);
        Assert.Equal(23, result.RootElement.GetProperty("found").GetInt32());
        Assert.Equal(2, result.RootElement.GetProperty("page").GetInt32());
        Assert.Equal(3, result.RootElement.GetProperty("perPage").GetInt32());
        Assert.Equal(facets.RootElement.GetRawText(), result.RootElement.GetProperty("facets").GetRawText());
        var hits = result.RootElement.GetProperty("hits").EnumerateArray().ToArray();
        Assert.Equal(new[] { "b", "a" }, hits.Select(hit => hit.GetProperty("id").GetString()));
        Assert.Equal(new[] { "Beta", "Alpha" }, hits.Select(hit => hit.GetProperty("name").GetString()));
        Assert.Equal(rating, hits[0].TryGetProperty("rating", out var returnedRating));
        Assert.Equal(tags, hits[0].TryGetProperty("tags", out var returnedTags));
        if (rating) Assert.Equal(4.5, returnedRating.GetProperty("average").GetDouble());
        if (tags)
        {
            Assert.Equal("tag-1", returnedTags[0].GetProperty("id").GetString());
            Assert.Single(returnedTags.EnumerateArray());
            Assert.Equal("other", returnedTags[0].GetProperty("category").GetProperty("id").GetString());
            Assert.Empty(hits[1].GetProperty("tags").EnumerateArray());
        }
    }

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public async Task Advanced_search_reports_partial_errors_and_unavailable_tags(bool hasError)
    {
        using var facets = JsonDocument.Parse("[]");
        var data = new SearchRecipesAdvancedResult(new SearchRecipesAdvanced_SearchRecipes_RecipeSearchResult(
            [new SearchRecipesAdvanced_SearchRecipes_Hits_RecipeSearchHit("a", "Alpha", null, null)],
            1, 1, 20, facets.RootElement.Clone()));
        var errors = hasError
            ? new[] { GraphQLError(["searchRecipes", "hits", 0, "tags"], new Dictionary<string, object?> { ["code"] = "service-unavailable" }, "Tags unavailable") }
            : Array.Empty<IClientError>();
        var search = new Mock<ISearchRecipesAdvancedQuery>();
        search.Setup(operation => operation.ExecuteAsync(It.IsAny<JsonElement>(), false, true, It.IsAny<CancellationToken>()))
            .ReturnsAsync(OperationResult<ISearchRecipesAdvancedResult>(data, errors));
        var client = new Mock<IMcpClient>();
        client.SetupGet(value => value.SearchRecipesAdvanced).Returns(search.Object);
        using var options = JsonDocument.Parse("""{"q":"*"}""");
        var error = await Assert.ThrowsAsync<McpException>(() => CreateTools(client.Object).SearchRecipesAdvanced(options.RootElement, ["tags"]));
        Assert.Contains(hasError ? "service-unavailable" : "tag enrichment unavailable", error.Message);
    }

    [Theory]
    [InlineData("invalid-search-options", "Invalid search option")]
    [InlineData("service-unavailable", "Search unavailable")]
    public async Task Advanced_search_reports_backend_errors(string code, string message)
    {
        var search = new Mock<ISearchRecipesAdvancedQuery>();
        search.Setup(operation => operation.ExecuteAsync(It.IsAny<JsonElement>(), false, false, It.IsAny<CancellationToken>()))
            .ReturnsAsync(OperationResult<ISearchRecipesAdvancedResult>(null,
                GraphQLError(["searchRecipes"], new Dictionary<string, object?> { ["code"] = code }, message)));
        var client = new Mock<IMcpClient>();
        client.SetupGet(value => value.SearchRecipesAdvanced).Returns(search.Object);
        using var options = JsonDocument.Parse("""{"q":"*","invalid_option":"bad"}""");
        var error = await Assert.ThrowsAsync<McpException>(() => CreateTools(client.Object).SearchRecipesAdvanced(options.RootElement));
        Assert.Contains(code, error.Message);
        Assert.Contains(message, error.Message);
    }

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public async Task Search_schema_reports_graphql_errors_and_missing_results(bool hasError)
    {
        var query = new Mock<IGetSearchSchemaQuery>();
        var errors = hasError
            ? new[] { GraphQLError(["searchSchema"], new Dictionary<string, object?> { ["code"] = "service-unavailable" }, "Search unavailable") }
            : Array.Empty<IClientError>();
        query.Setup(operation => operation.ExecuteAsync(It.IsAny<CancellationToken>()))
            .ReturnsAsync(OperationResult<IGetSearchSchemaResult>(new GetSearchSchemaResult(null), errors));
        var client = new Mock<IMcpClient>();
        client.SetupGet(value => value.GetSearchSchema).Returns(query.Object);
        var error = await Assert.ThrowsAsync<McpException>(() => CreateTools(client.Object).GetSearchSchema());
        Assert.Contains(hasError ? "service-unavailable" : "no result returned", error.Message);
    }

    [Fact]
    public async Task Search_schema_returns_live_json()
    {
        using var schema = JsonDocument.Parse("""{"name":"recipes","fields":[{"name":"dynamic","facet":true}]}""");
        var query = new Mock<IGetSearchSchemaQuery>();
        query.Setup(operation => operation.ExecuteAsync(It.IsAny<CancellationToken>()))
            .ReturnsAsync(OperationResult<IGetSearchSchemaResult>(new GetSearchSchemaResult(schema.RootElement.Clone())));
        var client = new Mock<IMcpClient>();
        client.SetupGet(value => value.GetSearchSchema).Returns(query.Object);
        using var result = JsonDocument.Parse(await CreateTools(client.Object).GetSearchSchema());
        Assert.Equal("dynamic", result.RootElement.GetProperty("fields")[0].GetProperty("name").GetString());
    }

    [Theory]
    [InlineData("{}")]
    [InlineData("{\"q\":null}")]
    [InlineData("{\"q\":\"*\",\"page\":[]}")]
    [InlineData("{\"q\":\"*\",\"page\":{}}")]
    [InlineData("[]")]
    public async Task Advanced_search_rejects_invalid_options_without_querying(string json)
    {
        using var options = JsonDocument.Parse(json);
        var client = new Mock<IMcpClient>(MockBehavior.Strict);
        await Assert.ThrowsAsync<McpException>(() => CreateTools(client.Object).SearchRecipesAdvanced(options.RootElement));
    }

    [Fact]
    public async Task Advanced_search_rejects_unknown_fields_without_querying()
    {
        using var options = JsonDocument.Parse("""{"q":"*"}""");
        var client = new Mock<IMcpClient>(MockBehavior.Strict);
        await Assert.ThrowsAsync<McpException>(() => CreateTools(client.Object).SearchRecipesAdvanced(options.RootElement, ["thumbnail"]));
    }

    [Fact]
    public void Advanced_search_operation_conditionally_selects_indexed_fields_without_hydration()
    {
        var document = SearchRecipesAdvancedQueryDocument.Instance.ToString();
        Assert.Contains("rating @include(if: $includeRating)", document);
        Assert.Contains("tags @include(if: $includeTags)", document);
        Assert.Contains("facets", document);
        Assert.DoesNotContain("thumbnailUrl", document);
        Assert.DoesNotMatch(@"\brecipes\b", document);
    }

    [Theory]
    [InlineData("  soup  ", 1, "soup")]
    [InlineData(" \t ", 2, "*")]
    [InlineData("", 3, "*")]
    public async Task SearchRecipes_returns_ordered_hits_and_backend_pagination(string input, int page, string expectedQuery)
    {
        JsonElement options = default;
        var search = new Mock<ISearchRecipesQuery>();
        search.Setup(operation => operation.ExecuteAsync(It.IsAny<JsonElement>(), It.IsAny<CancellationToken>()))
            .Callback<JsonElement, CancellationToken>((value, _) => options = value)
            .ReturnsAsync(OperationResult<ISearchRecipesResult>(
                new SearchRecipesResult(new SearchRecipes_SearchRecipes_RecipeSearchResult(
                    [
                        new SearchRecipes_SearchRecipes_Hits_RecipeSearchHit("b", "Beta"),
                        new SearchRecipes_SearchRecipes_Hits_RecipeSearchHit("a", "Alpha"),
                    ], 41, page, 19))));
        var client = new Mock<IMcpClient>(MockBehavior.Strict);
        client.SetupGet(value => value.SearchRecipes).Returns(search.Object);

        using var result = JsonDocument.Parse(await CreateTools(client.Object).SearchRecipes(input, page));

        Assert.Equal(expectedQuery, options.GetProperty("q").GetString());
        Assert.Equal(page, options.GetProperty("page").GetInt32());
        Assert.Equal(20, options.GetProperty("per_page").GetInt32());
        Assert.Equal(3, options.EnumerateObject().Count());
        Assert.Equal(41, result.RootElement.GetProperty("found").GetInt32());
        Assert.Equal(page, result.RootElement.GetProperty("page").GetInt32());
        Assert.Equal(19, result.RootElement.GetProperty("perPage").GetInt32());
        var recipes = result.RootElement.GetProperty("recipes").EnumerateArray().ToArray();
        Assert.Equal(new[] { "b", "a" }, recipes.Select(recipe => recipe.GetProperty("id").GetString()));
        Assert.Equal(new[] { "Beta", "Alpha" }, recipes.Select(recipe => recipe.GetProperty("name").GetString()));
        Assert.All(recipes, recipe => Assert.Equal(2, recipe.EnumerateObject().Count()));
        search.Verify(operation => operation.ExecuteAsync(It.IsAny<JsonElement>(), It.IsAny<CancellationToken>()), Times.Once);
    }

    [Fact]
    public async Task SearchRecipes_defaults_to_first_page_and_returns_empty_hits()
    {
        var search = new Mock<ISearchRecipesQuery>();
        search.Setup(operation => operation.ExecuteAsync(It.IsAny<JsonElement>(), It.IsAny<CancellationToken>()))
            .ReturnsAsync(OperationResult<ISearchRecipesResult>(
                new SearchRecipesResult(new SearchRecipes_SearchRecipes_RecipeSearchResult([], 0, 1, 20))));
        var client = new Mock<IMcpClient>();
        client.SetupGet(value => value.SearchRecipes).Returns(search.Object);

        using var result = JsonDocument.Parse(await CreateTools(client.Object).SearchRecipes("missing"));
        Assert.Empty(result.RootElement.GetProperty("recipes").EnumerateArray());
        search.Verify(operation => operation.ExecuteAsync(
            It.Is<JsonElement>(options => options.GetProperty("page").GetInt32() == 1),
            It.IsAny<CancellationToken>()), Times.Once);
    }

    [Theory]
    [InlineData(0)]
    [InlineData(-1)]
    public async Task SearchRecipes_rejects_invalid_page_before_querying(int page)
    {
        var client = new Mock<IMcpClient>(MockBehavior.Strict);
        var error = await Assert.ThrowsAsync<McpException>(() => CreateTools(client.Object).SearchRecipes("soup", page));
        Assert.Contains("positive", error.Message);
        await Assert.ThrowsAsync<McpException>(() => CreateTools(client.Object).SearchRecipes(null!, 1));
    }

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public async Task SearchRecipes_reports_graphql_errors_and_missing_results(bool hasError)
    {
        var search = new Mock<ISearchRecipesQuery>();
        var errors = hasError
            ? new[] { GraphQLError([], new Dictionary<string, object?> { ["code"] = "service-unavailable" }, "Search unavailable") }
            : Array.Empty<IClientError>();
        search.Setup(operation => operation.ExecuteAsync(It.IsAny<JsonElement>(), It.IsAny<CancellationToken>()))
            .ReturnsAsync(OperationResult<ISearchRecipesResult>(new SearchRecipesResult(null), errors));
        var client = new Mock<IMcpClient>();
        client.SetupGet(value => value.SearchRecipes).Returns(search.Object);

        var error = await Assert.ThrowsAsync<McpException>(() => CreateTools(client.Object).SearchRecipes("soup"));
        Assert.Contains(hasError ? "service-unavailable" : "no result returned", error.Message);
    }

    [Fact]
    public void SearchRecipes_operation_selects_only_indexed_hits()
    {
        var document = SearchRecipesQueryDocument.Instance.ToString();
        Assert.Contains("hits { __typename id name }", document);
        Assert.DoesNotMatch(@"\brecipes\b", document);
        Assert.DoesNotContain(" tags ", document);
    }

    [Theory]
    [InlineData(502, "storage-error")]
    [InlineData(503, "service-unavailable")]
    [InlineData(504, "backend-timeout")]
    public async Task GetRecipe_returns_partial_recipe_when_images_are_unavailable(int status, string code)
    {
        using var validation = JsonDocument.Parse(
            """[{"argumentName":"imageIds","pointer":"/0","detail":"Bad image."},{"argumentName":null,"formParameter":"file","detail":"Bad file."}]"""
        );
        var recipe = new GetRecipe_Recipe_Recipe(
            "recipe-id",
            "Preserved recipe",
            null,
            null,
            null,
            null,
            null,
            null
        );
        var query = new Mock<IGetRecipeQuery>();
        query
            .Setup(operation => operation.ExecuteAsync("recipe-id", It.IsAny<CancellationToken>()))
            .ReturnsAsync(
                OperationResult<IGetRecipeResult>(
                    new GetRecipeResult(recipe),
                    GraphQLError(
                        ["recipe", "images"],
                        new Dictionary<string, object?>
                        {
                            ["code"] = code,
                            ["status"] = status,
                            ["service"] = "images",
                            ["errors"] = validation.RootElement.Clone(),
                        }
                    )
                )
            );
        var client = new Mock<IMcpClient>();
        client.SetupGet(value => value.GetRecipe).Returns(query.Object);

        using var result = JsonDocument.Parse(await CreateTools(client.Object).GetRecipe("recipe-id"));

        Assert.Equal("Preserved recipe", result.RootElement.GetProperty("recipe").GetProperty("name").GetString());
        Assert.Equal(JsonValueKind.Null, result.RootElement.GetProperty("recipe").GetProperty("images").ValueKind);
        var error = Assert.Single(result.RootElement.GetProperty("errors").EnumerateArray());
        Assert.Equal(code, error.GetProperty("code").GetString());
        Assert.Equal(status, error.GetProperty("status").GetInt32());
        Assert.Equal("images", error.GetProperty("service").GetString());
        Assert.Equal(validation.RootElement.GetRawText(), error.GetProperty("errors").GetRawText());
        Assert.Equal(
            new[] { "recipe", "images" },
            error.GetProperty("path").EnumerateArray().Select(value => value.GetString())
        );
    }

    [Theory]
    [InlineData(500, "images", "images")]
    [InlineData(503, "ratings", "images")]
    [InlineData(503, "images", "name")]
    public async Task GetRecipe_does_not_hide_unrelated_errors(int status, string service, string field)
    {
        var recipe = new GetRecipe_Recipe_Recipe("recipe-id", "Recipe", null, null, null, null, null, null);
        var query = new Mock<IGetRecipeQuery>();
        query.Setup(operation => operation.ExecuteAsync("recipe-id", It.IsAny<CancellationToken>()))
            .ReturnsAsync(OperationResult<IGetRecipeResult>(
                new GetRecipeResult(recipe),
                GraphQLError(["recipe", field], new Dictionary<string, object?>
                {
                    ["code"] = "storage-error",
                    ["status"] = status,
                    ["service"] = service,
                })
            ));
        var client = new Mock<IMcpClient>();
        client.SetupGet(value => value.GetRecipe).Returns(query.Object);

        var error = await Assert.ThrowsAsync<McpException>(() => CreateTools(client.Object).GetRecipe("recipe-id"));
        Assert.Contains("storage-error", error.Message);
    }

    [Fact]
    public async Task AddRecipeImage_propagates_graphql_write_errors()
    {
        var capability = ImageManagementCapabilityQuery();
        var addImage = new Mock<IAddImageMutation>();
        addImage
            .Setup(operation =>
                operation.ExecuteAsync(
                    "recipe-id",
                    It.IsAny<Upload>(),
                    It.IsAny<CancellationToken>()
                )
            )
            .ReturnsAsync(
                OperationResult<IAddImageResult>(
                    null,
                    ImageServiceUnavailableError()
                )
            );
        var client = new Mock<IMcpClient>();
        client.SetupGet(value => value.ImageManagementCapability).Returns(capability.Object);
        client.SetupGet(value => value.AddImage).Returns(addImage.Object);
        var tools = new RecipeTools(
            client.Object,
            new TestHttpClientFactory(),
            new HttpContextAccessor()
        );

        var error = await Assert.ThrowsAsync<McpException>(() =>
            tools.AddRecipeImage("recipe-id", "https://images.example.test/photo.jpg", default)
        );

        AssertImageServiceUnavailable(error);
        addImage.Verify(
            operation =>
                operation.ExecuteAsync(
                    "recipe-id",
                    It.IsAny<Upload>(),
                    It.IsAny<CancellationToken>()
                ),
            Times.Once
        );
    }

    [Fact]
    public async Task DeleteRecipeImage_propagates_graphql_write_errors()
    {
        var deleteImage = new Mock<IDeleteImageMutation>();
        deleteImage
            .Setup(operation =>
                operation.ExecuteAsync(
                    "recipe-id",
                    "image-id",
                    It.IsAny<CancellationToken>()
                )
            )
            .ReturnsAsync(
                OperationResult<IDeleteImageResult>(null, ImageServiceUnavailableError())
            );
        var client = new Mock<IMcpClient>();
        client.SetupGet(value => value.DeleteImage).Returns(deleteImage.Object);

        var error = await Assert.ThrowsAsync<McpException>(() =>
            CreateTools(client.Object).DeleteRecipeImage("recipe-id", "image-id")
        );

        AssertImageServiceUnavailable(error);
        deleteImage.Verify(
            operation =>
                operation.ExecuteAsync(
                    "recipe-id",
                    "image-id",
                    It.IsAny<CancellationToken>()
                ),
            Times.Once
        );
    }

    [Fact]
    public async Task ChangeRecipe_preserves_all_validation_errors_and_partial_effects()
    {
        using var validation = JsonDocument.Parse(
            """[{"argumentName":"value","detail":"Expected a string.","pointer":"/ingredients/0/amount"},{"argumentName":null,"detail":"Unknown property.","pointer":"/a~1b~0c"},{"argumentName":null,"formParameter":"rating","detail":"Bad rating."},{"argumentName":"crop","pointer":"/width","detail":"Bad width."}]"""
        );
        var onlineServices = new Mock<IOnlineServicesQuery>();
        onlineServices
            .Setup(operation => operation.ExecuteAsync(It.IsAny<CancellationToken>()))
            .ReturnsAsync(
                OperationResult<IOnlineServicesResult>(new OnlineServicesResult(["inspirations"]))
            );
        var updateRecipe = new Mock<IUpdateRecipeMutation>();
        updateRecipe
            .Setup(operation =>
                operation.ExecuteAsync("recipe-id", It.IsAny<RecipeInput>(), It.IsAny<CancellationToken>())
            )
            .ReturnsAsync(
                OperationResult<IUpdateRecipeResult>(
                    null,
                    GraphQLError(
                        ["updateRecipe"],
                        new Dictionary<string, object?>
                        {
                            ["code"] = "schema-validation-failed",
                            ["status"] = 422,
                            ["errors"] = validation.RootElement.Clone(),
                            ["recipeId"] = "recipe-id",
                            ["completedSteps"] = new[] { "inspirations-updated" },
                            ["outcome"] = "partial",
                        },
                        "Recipe validation failed."
                    )
                )
            );
        var client = new Mock<IMcpClient>();
        client.SetupGet(value => value.OnlineServices).Returns(onlineServices.Object);
        client.SetupGet(value => value.UpdateRecipe).Returns(updateRecipe.Object);

        var error = await Assert.ThrowsAsync<McpException>(() =>
            CreateTools(client.Object).ChangeRecipe(
                "recipe-id",
                """{"name":"Soup","inspirations":["https://example.com"]}"""
            )
        );

        Assert.Contains("schema-validation-failed: Recipe validation failed. (status: 422)", error.Message);
        Assert.Contains($"errors: {validation.RootElement.GetRawText()}", error.Message);
        Assert.Contains("recipeId: \"recipe-id\"", error.Message);
        Assert.Contains("completedSteps: [\"inspirations-updated\"]", error.Message);
        Assert.Contains("outcome: \"partial\"", error.Message);
    }

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public async Task Inspiration_errors_and_unicode_reach_graphql_and_are_reported(bool create)
    {
        using var validation = JsonDocument.Parse(
            """[{"argumentName":"value","pointer":"/inspirations/0","detail":"Missing host."},{"argumentName":"value","pointer":"/inspirations/2","detail":"Expected a web URL."}]"""
        );
        var extensions = new Dictionary<string, object?>
        {
            ["code"] = "invalid-url",
            ["status"] = 422,
            ["errors"] = validation.RootElement.Clone(),
        };
        if (create)
        {
            extensions["recipeId"] = "recipe-id";
            extensions["completedSteps"] = new[] { "recipe-created" };
            extensions["outcome"] = "partial";
        }
        var onlineServices = new Mock<IOnlineServicesQuery>();
        onlineServices.Setup(operation => operation.ExecuteAsync(It.IsAny<CancellationToken>()))
            .ReturnsAsync(OperationResult<IOnlineServicesResult>(new OnlineServicesResult(["inspirations"])));
        var createRecipe = new Mock<ICreateRecipeMutation>();
        createRecipe.Setup(operation => operation.ExecuteAsync(It.IsAny<RecipeInput>(), It.IsAny<CancellationToken>()))
            .ReturnsAsync(OperationResult<ICreateRecipeResult>(null, GraphQLError(["createRecipe"], extensions, "Inspiration validation failed.")));
        var updateRecipe = new Mock<IUpdateRecipeMutation>();
        updateRecipe.Setup(operation => operation.ExecuteAsync("recipe-id", It.IsAny<RecipeInput>(), It.IsAny<CancellationToken>()))
            .ReturnsAsync(OperationResult<IUpdateRecipeResult>(null, GraphQLError(["updateRecipe"], extensions, "Inspiration validation failed.")));
        var client = new Mock<IMcpClient>();
        client.SetupGet(value => value.OnlineServices).Returns(onlineServices.Object);
        client.SetupGet(value => value.CreateRecipe).Returns(createRecipe.Object);
        client.SetupGet(value => value.UpdateRecipe).Returns(updateRecipe.Object);
        var tools = CreateTools(client.Object);
        const string recipe = """{"name":"Soup","inspirations":["https://","https://例え.テスト/食事","not-a-url"]}""";

        var error = await Assert.ThrowsAsync<McpException>(() =>
            create ? tools.AddRecipe(recipe) : tools.ChangeRecipe("recipe-id", recipe));

        Assert.Contains("invalid-url: Inspiration validation failed. (status: 422)", error.Message);
        Assert.Contains($"errors: {validation.RootElement.GetRawText()}", error.Message);
        if (create)
        {
            Assert.Contains("recipeId: \"recipe-id\"", error.Message);
            Assert.Contains("completedSteps: [\"recipe-created\"]", error.Message);
            Assert.Contains("outcome: \"partial\"", error.Message);
            createRecipe.Verify(operation => operation.ExecuteAsync(
                It.Is<RecipeInput>(value => value.Inspirations != null &&
                    value.Inspirations.SequenceEqual(new[] { "https://", "https://例え.テスト/食事", "not-a-url" })),
                It.IsAny<CancellationToken>()), Times.Once);
        }
        else
        {
            updateRecipe.Verify(operation => operation.ExecuteAsync("recipe-id",
                It.Is<RecipeInput>(value => value.Inspirations != null &&
                    value.Inspirations.SequenceEqual(new[] { "https://", "https://例え.テスト/食事", "not-a-url" })),
                It.IsAny<CancellationToken>()), Times.Once);
        }
    }

    [Fact]
    public async Task ReorderRecipeImages_propagates_graphql_write_errors()
    {
        var reorderImages = new Mock<IReorderImagesMutation>();
        reorderImages
            .Setup(operation =>
                operation.ExecuteAsync(
                    "recipe-id",
                    It.Is<IReadOnlyList<string>>(ids => ids.SequenceEqual(new[] { "image-id" })),
                    It.IsAny<CancellationToken>()
                )
            )
            .ReturnsAsync(
                OperationResult<IReorderImagesResult>(null, ImageServiceUnavailableError())
            );
        var client = new Mock<IMcpClient>();
        client.SetupGet(value => value.ImageManagementCapability)
            .Returns(ImageManagementCapabilityQuery().Object);
        client.SetupGet(value => value.ReorderImages).Returns(reorderImages.Object);

        var error = await Assert.ThrowsAsync<McpException>(() =>
            CreateTools(client.Object).ReorderRecipeImages(
                "recipe-id",
                ["image-id"],
                default
            )
        );

        AssertImageServiceUnavailable(error);
        reorderImages.Verify(
            operation =>
                operation.ExecuteAsync(
                    "recipe-id",
                    It.Is<IReadOnlyList<string>>(ids => ids.SequenceEqual(new[] { "image-id" })),
                    It.IsAny<CancellationToken>()
                ),
            Times.Once
        );
    }

    private static RecipeTools CreateTools(IMcpClient client) =>
        new(client, new TestHttpClientFactory(), new HttpContextAccessor());

    private static Mock<IImageManagementCapabilityQuery> ImageManagementCapabilityQuery()
    {
        var query = new Mock<IImageManagementCapabilityQuery>();
        query
            .Setup(operation => operation.ExecuteAsync(It.IsAny<CancellationToken>()))
            .ReturnsAsync(
                OperationResult<IImageManagementCapabilityResult>(
                    new ImageManagementCapabilityResult(
                        new ImageManagementCapability_MyCapabilities_MyCapabilities("owner", true)
                    )
                )
            );
        return query;
    }

    private static IClientError ImageServiceUnavailableError() =>
        GraphQLError(
            [],
            new Dictionary<string, object?>
            {
                ["code"] = "service-unavailable",
                ["status"] = 503,
                ["service"] = "images",
            },
            "Image service is unavailable"
        );

    private static void AssertImageServiceUnavailable(McpException error)
    {
        Assert.Contains("service-unavailable", error.Message);
        Assert.Contains("Image service is unavailable", error.Message);
        Assert.Contains("(status: 503)", error.Message);
    }

    private static IOperationResult<T> OperationResult<T>(
        T? data,
        params IClientError[] errors
    )
        where T : class
    {
        var result = new Mock<IOperationResult<T>>();
        result.SetupGet(value => value.Data).Returns(data);
        result.SetupGet(value => value.Errors).Returns(errors);
        return result.Object;
    }

    private static IClientError GraphQLError(
        IReadOnlyList<object> path,
        IReadOnlyDictionary<string, object?> extensions,
        string message = "Images service is unavailable"
    )
    {
        var error = new Mock<IClientError>();
        error.SetupGet(value => value.Message).Returns(message);
        error.SetupGet(value => value.Path).Returns(path);
        error.SetupGet(value => value.Extensions).Returns(extensions);
        return error.Object;
    }

    private sealed class TestHttpClientFactory : IHttpClientFactory
    {
        public HttpClient CreateClient(string name) =>
            new(new ImageResponseHandler()) { Timeout = TimeSpan.FromSeconds(1) };
    }

    private sealed class ImageResponseHandler : HttpMessageHandler
    {
        protected override Task<HttpResponseMessage> SendAsync(
            HttpRequestMessage request,
            CancellationToken cancellationToken
        ) =>
            Task.FromResult(
                new HttpResponseMessage(HttpStatusCode.OK)
                {
                    Content = new ByteArrayContent([0xFF]),
                }
            );
    }
}
