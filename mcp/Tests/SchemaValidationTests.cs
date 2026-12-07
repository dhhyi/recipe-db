using System.Text.Json;
using Json.Schema;
using ModelContextProtocol.Protocol;
using ModelContextProtocol.Server;
using Mcp.Tools;
using Mcp.GraphQL;
using Microsoft.AspNetCore.Http;
using Moq;
using Xunit;

namespace Mcp.Tests;

public sealed class SchemaValidationTests
{
    [Theory]
    [InlineData("{}", false)]
    [InlineData("{\"options\":{}}", false)]
    [InlineData("{\"options\":{\"q\":null}}", false)]
    [InlineData("{\"options\":{\"q\":1}}", false)]
    [InlineData("{\"options\":{\"q\":\"*\",\"filter_by\":{\"x\":1}}}", false)]
    [InlineData("{\"options\":{\"q\":\"*\",\"page\":[1]}}", false)]
    [InlineData("{\"options\":{\"q\":\"*\",\"page\":null}}", false)]
    [InlineData("{\"options\":{\"q\":\"*\"},\"fields\":[\"thumbnail\"]}", false)]
    [InlineData("{\"options\":{\"q\":\"*\"},\"fields\":null}", false)]
    [InlineData("{\"options\":{\"q\":\"soup\",\"page\":2,\"enabled\":true,\"filter_by\":\"x:=1\"},\"fields\":[\"rating\",\"tags\"]}", true)]
    public async Task Advanced_search_schema_validates_options_and_fields(string arguments, bool expectedInvocation)
    {
        var tools = new RecipeTools(new Mock<IMcpClient>().Object, new Mock<IHttpClientFactory>().Object, new HttpContextAccessor());
        var tool = McpServerTool.Create(
            (Func<JsonElement, string[]?, Task<string>>)tools.SearchRecipesAdvanced,
            new McpServerToolCreateOptions { Name = "search_recipes_advanced" });
        var schema = ToolValidation.InputSchema(tool.ProtocolTool);
        Assert.Contains("options", schema.GetProperty("required").EnumerateArray().Select(value => value.GetString()));
        Assert.DoesNotContain("fields", schema.GetProperty("required").EnumerateArray().Select(value => value.GetString()));
        Assert.Equal(new[] { "rating", "tags" }, schema.GetProperty("properties").GetProperty("fields")
            .GetProperty("items").GetProperty("enum").EnumerateArray().Select(value => value.GetString()));
        var context = new RequestContext<CallToolRequestParams>(
            new Mock<McpServer>().Object,
            new JsonRpcRequest { Method = "tools/call" },
            new CallToolRequestParams
            {
                Name = tool.ProtocolTool.Name,
                Arguments = JsonSerializer.Deserialize<Dictionary<string, JsonElement>>(arguments),
            })
        { MatchedPrimitive = tool };
        var invoked = false;
        ValueTask<CallToolResult> Next(RequestContext<CallToolRequestParams> _, CancellationToken __)
        {
            invoked = true;
            return ValueTask.FromResult(new CallToolResult());
        }

        var result = await ToolValidation.Validate(Next, context, CancellationToken.None);
        Assert.Equal(expectedInvocation, invoked);
        Assert.Equal(!expectedInvocation, result.IsError == true);
    }

    [Theory]
    [InlineData("{}", false)]
    [InlineData("{\"query\":null}", false)]
    [InlineData("{\"query\":\"soup\"}", true)]
    [InlineData("{\"query\":\"\",\"page\":1}", true)]
    [InlineData("{\"query\":\"soup\",\"page\":0}", false)]
    [InlineData("{\"query\":\"soup\",\"page\":-1}", false)]
    [InlineData("{\"query\":\"soup\",\"page\":1.5}", false)]
    [InlineData("{\"query\":\"soup\",\"page\":\"2\"}", false)]
    [InlineData("{\"query\":\"soup\",\"page\":null}", false)]
    public async Task Search_tool_schema_validates_arguments(string arguments, bool expectedInvocation)
    {
        var tools = new RecipeTools(new Mock<IMcpClient>().Object, new Mock<IHttpClientFactory>().Object, new HttpContextAccessor());
        var tool = McpServerTool.Create(
            (Func<string, int, Task<string>>)tools.SearchRecipes,
            new McpServerToolCreateOptions { Name = "search_recipes" });
        var schema = ToolValidation.InputSchema(tool.ProtocolTool);
        Assert.Equal(1, schema.GetProperty("properties").GetProperty("page").GetProperty("minimum").GetInt32());
        Assert.Contains("query", schema.GetProperty("required").EnumerateArray().Select(value => value.GetString()));
        Assert.DoesNotContain("page", schema.GetProperty("required").EnumerateArray().Select(value => value.GetString()));
        var context = new RequestContext<CallToolRequestParams>(
            new Mock<McpServer>().Object,
            new JsonRpcRequest { Method = "tools/call" },
            new CallToolRequestParams
            {
                Name = tool.ProtocolTool.Name,
                Arguments = JsonSerializer.Deserialize<Dictionary<string, JsonElement>>(arguments),
            })
        { MatchedPrimitive = tool };
        var invoked = false;
        ValueTask<CallToolResult> Next(RequestContext<CallToolRequestParams> _, CancellationToken __)
        {
            invoked = true;
            return ValueTask.FromResult(new CallToolResult());
        }

        var result = await ToolValidation.Validate(Next, context, CancellationToken.None);
        Assert.Equal(expectedInvocation, invoked);
        Assert.Equal(!expectedInvocation, result.IsError == true);
    }

    [Theory]
    [InlineData("{}", false)]
    [InlineData("{\"recipeId\":1}", false)]
    [InlineData("{\"recipeId\":\"id\",\"extra\":true}", true)]
    public async Task Tool_arguments_are_checked_before_next_handler(string arguments, bool expectedInvocation)
    {
        var tool = McpServerTool.Create((string recipeId) => recipeId);
        var context = new RequestContext<CallToolRequestParams>(
            new Mock<McpServer>().Object,
            new JsonRpcRequest { Method = "tools/call" },
            new CallToolRequestParams
            {
                Name = tool.ProtocolTool.Name,
                Arguments = JsonSerializer.Deserialize<Dictionary<string, JsonElement>>(arguments),
            })
        {
            MatchedPrimitive = tool,
        };
        var invoked = false;
        ValueTask<CallToolResult> Next(RequestContext<CallToolRequestParams> _, CancellationToken __)
        {
            invoked = true;
            return ValueTask.FromResult(new CallToolResult());
        }

        var result = await ToolValidation.Validate(Next, context, CancellationToken.None);
        Assert.Equal(expectedInvocation, invoked);
        Assert.Equal(!expectedInvocation, result.IsError == true);
    }

    [Theory]
    [InlineData("{\"recipeId\":\"id\",\"addTagIds\":null}", true)]
    [InlineData("{\"recipeId\":\"id\",\"removeTagIds\":null}", true)]
    [InlineData("{\"recipeId\":\"id\",\"addTagIds\":\"tag\"}", false)]
    public async Task Null_tag_lists_reach_backend_validation(string arguments, bool expectedInvocation)
    {
        var tool = McpServerTool.Create(
            (string recipeId, string[] addTagIds = null!, string[] removeTagIds = null!) => recipeId,
            new McpServerToolCreateOptions { Name = "change_recipe_tags" });
        var context = new RequestContext<CallToolRequestParams>(
            new Mock<McpServer>().Object,
            new JsonRpcRequest { Method = "tools/call" },
            new CallToolRequestParams
            {
                Name = tool.ProtocolTool.Name,
                Arguments = JsonSerializer.Deserialize<Dictionary<string, JsonElement>>(arguments),
            })
        {
            MatchedPrimitive = tool,
        };
        var invoked = false;
        ValueTask<CallToolResult> Next(RequestContext<CallToolRequestParams> _, CancellationToken __)
        {
            invoked = true;
            return ValueTask.FromResult(new CallToolResult());
        }

        await ToolValidation.Validate(Next, context, CancellationToken.None);
        Assert.Equal(expectedInvocation, invoked);
    }

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public void Recipe_schema_accepts_string_omitted_and_null_amounts(bool create)
    {
        var schema = create ? RecipeSchema.BuildForCreate(false) : RecipeSchema.BuildForUpdate(false);
        foreach (var amount in new[] { "\"a pinch\"", "null", null })
        {
            var ingredient = amount is null ? "{\"name\":\"salt\"}" : $"{{\"name\":\"salt\",\"amount\":{amount}}}";
            using var document = JsonDocument.Parse($"{{\"name\":\"soup\",\"ingredients\":[{ingredient}]}}");
            Assert.True(schema.Evaluate(document.RootElement).IsValid);
        }
    }

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public void Inspiration_prevalidation_checks_shape_not_url_syntax(bool create)
    {
        var online = create ? RecipeSchema.BuildForCreate(true) : RecipeSchema.BuildForUpdate(true);
        var offline = create ? RecipeSchema.BuildForCreate(false) : RecipeSchema.BuildForUpdate(false);
        using var strings = JsonDocument.Parse("""{"name":"soup","inspirations":["https://例え.テスト/食事?味=甘い#料理","https://","not-a-url"]}""");
        using var wrongType = JsonDocument.Parse("""{"name":"soup","inspirations":["https://example.com",42]}""");
        Assert.True(online.Evaluate(strings.RootElement).IsValid);
        Assert.False(online.Evaluate(wrongType.RootElement).IsValid);
        Assert.False(offline.Evaluate(strings.RootElement).IsValid);
    }

    [Theory]
    [InlineData("{\"name\":\"soup\",\"ingredients\":[{\"name\":\"salt\",\"amount\":2}]}", "amount", "string")]
    [InlineData("{\"name\":\"soup\",\"unexpected\":true}", "unexpected", "not allowed")]
    [InlineData("{\"name\":\"soup\",\"ingredients\":[{\"name\":\"salt\",\"unexpected\":true}]}", "unexpected", "not allowed")]
    public void Recipe_schema_reports_invalid_properties(string recipe, string property, string guidance)
    {
        ToolValidation.ConfigureMessages();
        using var document = JsonDocument.Parse(recipe);
        foreach (var schema in new[] { RecipeSchema.BuildForCreate(false), RecipeSchema.BuildForUpdate(false) })
        {
            var result = schema.Evaluate(document.RootElement, new EvaluationOptions { OutputFormat = OutputFormat.List });
            Assert.False(result.IsValid);
            var errors = ToolValidation.Errors(result);
            Assert.Contains(property, errors);
            Assert.Contains(guidance, errors);
        }
    }
}
