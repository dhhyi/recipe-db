using System.Collections.Concurrent;
using System.Net;
using System.Text.Json;
using Mcp.GraphQL;
using Microsoft.AspNetCore.Builder;
using Microsoft.AspNetCore.Hosting;
using Microsoft.AspNetCore.Http;
using Microsoft.AspNetCore.Server.Kestrel.Core;
using Microsoft.Extensions.DependencyInjection;
using Microsoft.Extensions.Logging;
using ModelContextProtocol;
using StrawberryShake;
using Xunit;
using Xunit.Abstractions;

namespace Mcp.Tests;

public sealed class GraphQLTransportTests(ITestOutputHelper output)
{
    [Fact]
    public async Task Generated_requests_reuse_h2c_and_isolate_concurrent_credentials_and_responses()
    {
        var connections = new ConcurrentBag<string>();
        await using var server = await StartServer(HttpProtocols.Http2, async context =>
        {
            Assert.Equal("HTTP/2", context.Request.Protocol);
            Assert.Equal($"{context.Request.Scheme}://{context.Request.Host}", context.Request.Headers.Origin);
            connections.Add(context.Connection.Id);
            using var request = await JsonDocument.ParseAsync(context.Request.Body);
            var id = request.RootElement.GetProperty("variables").GetProperty("options").GetProperty("q").GetString()!;
            var expectedAuthorization = int.Parse(id) % 3 == 0 ? "" : Authorization(id);
            Assert.Equal(expectedAuthorization, context.Request.Headers.Authorization.ToString());
            await context.Response.WriteAsJsonAsync(new
            {
                data = new
                {
                    searchRecipes = new
                    {
                        __typename = "RecipeSearchResult",
                        hits = new[] { new { __typename = "RecipeSearchHit", id, name = new string('x', 8192) + id } },
                        found = 1,
                        page = 1,
                        perPage = 20,
                    },
                },
            });
        });
        await using var services = CreateServices(server);

        async Task Query(int index)
        {
            using var scope = services.CreateScope();
            var accessor = scope.ServiceProvider.GetRequiredService<IHttpContextAccessor>();
            accessor.HttpContext = new DefaultHttpContext();
            accessor.HttpContext.Request.Headers.Origin = "https://untrusted.example";
            if (index % 3 != 0)
            {
                accessor.HttpContext.Request.Headers.Authorization = Authorization(index.ToString());
            }
            try
            {
                using var options = JsonDocument.Parse($$"""{"q":"{{index}}"}""");
                var client = scope.ServiceProvider.GetRequiredService<IMcpClient>();
                var result = await client.SearchRecipes.ExecuteAsync(options.RootElement);
                Assert.Empty(result.Errors);
                var hit = Assert.Single(result.Data!.SearchRecipes!.Hits);
                Assert.Equal(index.ToString(), hit.Id);
                Assert.Equal(new string('x', 8192) + index, hit.Name);
            }
            finally
            {
                accessor.HttpContext = null;
            }
        }

        for (var index = 0; index < 8; index++)
        {
            await Query(index);
        }
        Assert.True(connections.Distinct().Count() < connections.Count, "Sequential requests must reuse a connection");
        await Task.WhenAll(Enumerable.Range(8, 64).Select(Query));
        Assert.Equal(72, connections.Count);
        output.WriteLine($"HTTP/2: {connections.Count} complete matched responses, {connections.Distinct().Count()} connections; 8 sequential + 64 concurrent requests");
    }

    [Fact]
    public async Task Http1_only_peer_fails_explicitly_without_fallback()
    {
        var requests = 0;
        await using var server = await StartServer(HttpProtocols.Http1, context =>
        {
            Interlocked.Increment(ref requests);
            return context.Response.WriteAsJsonAsync(new { data = new { onlineServices = Array.Empty<string>() } });
        });
        await using var services = CreateServices(server);
        var exception = await Assert.ThrowsAsync<HttpRequestException>(() =>
            services.GetRequiredService<IMcpClient>().OnlineServices.ExecuteAsync());
        Assert.Equal(HttpRequestError.HttpProtocolError, exception.HttpRequestError);
        output.WriteLine($"HTTP/1-only peer rejected: {exception.HttpRequestError}: {exception.Message}");
        Assert.Equal(0, requests);
    }

    [Fact]
    public async Task Generated_multipart_upload_preserves_file_and_variables_over_h2c()
    {
        var bytes = Enumerable.Range(0, 65536).Select(index => (byte)index).ToArray();
        await using var server = await StartServer(HttpProtocols.Http2, async context =>
        {
            Assert.Equal("HTTP/2", context.Request.Protocol);
            Assert.Equal($"{context.Request.Scheme}://{context.Request.Host}", context.Request.Headers.Origin);
            var form = await context.Request.ReadFormAsync();
            using var operations = JsonDocument.Parse(form["operations"].ToString());
            Assert.Equal("AddImage", operations.RootElement.GetProperty("operationName").GetString());
            var variables = operations.RootElement.GetProperty("variables");
            Assert.Equal("recipe-id", variables.GetProperty("recipeId").GetString());
            Assert.Equal(JsonValueKind.Null, variables.GetProperty("file").ValueKind);
            var file = Assert.Single(form.Files);
            using var map = JsonDocument.Parse(form["map"].ToString());
            Assert.Equal("variables.file", map.RootElement.GetProperty(file.Name)[0].GetString());
            Assert.Equal("image.png", file.FileName);
            Assert.Equal("image/png", file.ContentType);
            using var received = new MemoryStream();
            await file.CopyToAsync(received);
            Assert.Equal(bytes, received.ToArray());
            await context.Response.WriteAsJsonAsync(new
            {
                data = new
                {
                    addImage = new
                    {
                        __typename = "ImageMetadata",
                        id = "image-id",
                        url = "/public/image-id",
                        thumbUrl = "/public/image-id/thumb",
                        width = 32,
                        height = 32,
                        size = bytes.Length,
                    },
                },
            });
        });
        await using var services = CreateServices(server);
        using var stream = new MemoryStream(bytes);
        var result = await services.GetRequiredService<IMcpClient>().AddImage.ExecuteAsync(
            "recipe-id", new Upload(stream, "image.png", "image/png"));
        Assert.Empty(result.Errors);
        Assert.Equal("image-id", result.Data!.AddImage!.Id);
        Assert.Equal(bytes.Length, result.Data.AddImage.Size);
    }

    [Fact]
    public async Task Generated_requests_preserve_graphql_errors()
    {
        await using var server = await StartServer(HttpProtocols.Http2, context =>
            context.Response.WriteAsJsonAsync(new
            {
                data = new { searchSchema = (object?)null },
                errors = new[]
                {
                    new
                    {
                        message = "Search unavailable",
                        path = new[] { "searchSchema" },
                        extensions = new { code = "service-unavailable", status = 503 },
                    },
                },
            }));
        await using var services = CreateServices(server);
        var result = await services.GetRequiredService<IMcpClient>().GetSearchSchema.ExecuteAsync();
        var error = Assert.Single(result.Errors);
        Assert.Equal("Search unavailable", error.Message);
        Assert.Equal("service-unavailable", error.Extensions!["code"]);
        Assert.Null(result.Data?.SearchSchema);
    }

    [Fact]
    public async Task Generated_request_cancellation_aborts_the_http2_stream()
    {
        var started = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var aborted = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        await using var server = await StartServer(HttpProtocols.Http2, async context =>
        {
            using var registration = context.RequestAborted.Register(() => aborted.TrySetResult());
            started.TrySetResult();
            await aborted.Task;
        });
        await using var services = CreateServices(server);
        using var cancellation = new CancellationTokenSource();
        var request = services.GetRequiredService<IMcpClient>().OnlineServices.ExecuteAsync(cancellation.Token);
        await started.Task.WaitAsync(TimeSpan.FromSeconds(10));
        cancellation.Cancel();
        await Assert.ThrowsAnyAsync<OperationCanceledException>(() => request);
        await aborted.Task.WaitAsync(TimeSpan.FromSeconds(10));
    }

    [Theory]
    [InlineData("Basic dGVzdA==")]
    [InlineData("Bearer")]
    [InlineData("first,second")]
    public async Task Invalid_credentials_are_rejected_before_sending(string authorization)
    {
        await using var services = CreateServices(new Uri("http://127.0.0.1:1/graphql"));
        var accessor = services.GetRequiredService<IHttpContextAccessor>();
        accessor.HttpContext = new DefaultHttpContext();
        accessor.HttpContext.Request.Headers.Authorization = authorization.Contains(',')
            ? string.Concat("Bearer ", authorization)
            : authorization;
        using var client = services.GetRequiredService<IHttpClientFactory>().CreateClient(McpClient.ClientName);
        var error = await Assert.ThrowsAsync<McpException>(() => client.GetAsync("graphql"));
        Assert.Contains("invalid-credentials", error.Message);
        accessor.HttpContext = null;
    }

    private static ServiceProvider CreateServices(WebApplication server) =>
        CreateServices(new Uri(server.Urls.Single() + "/graphql"));

    private static string Authorization(string id) => string.Concat("Bearer ", "test-", id);

    private static ServiceProvider CreateServices(Uri address)
    {
        var services = new ServiceCollection();
        services.AddLogging();
        services.AddHttpContextAccessor();
        services.AddRecipeGraphQL();
        services.AddMcpClient().ConfigureHttpClient(client => client.BaseAddress = address);
        return services.BuildServiceProvider();
    }

    private static async Task<WebApplication> StartServer(HttpProtocols protocols, RequestDelegate handler)
    {
        var builder = WebApplication.CreateSlimBuilder();
        builder.Logging.ClearProviders();
        builder.WebHost.ConfigureKestrel(options => options.Listen(IPAddress.Loopback, 0,
            listener => listener.Protocols = protocols));
        var app = builder.Build();
        app.Run(handler);
        await app.StartAsync();
        return app;
    }
}
