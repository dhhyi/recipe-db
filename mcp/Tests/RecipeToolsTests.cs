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
