using System.Text.Json;
using System.Text.Json.Nodes;
using Json.Schema;
using ModelContextProtocol.Protocol;
using ModelContextProtocol.Server;

namespace Mcp;

static class ToolValidation
{
    public static void ConfigureMessages()
    {
        ErrorMessages.Enum = "Value must be one of [[values]]";
        ErrorMessages.AdditionalProperties = "Properties [[failed]] are not allowed";
    }

    public static JsonElement InputSchema(Tool tool)
    {
        if (tool.Name is not ("add_rating" or "search_recipes" or "search_recipes_advanced")) return tool.InputSchema;

        var schema = JsonNode.Parse(tool.InputSchema.GetRawText())!;
        if (tool.Name == "add_rating")
            schema["properties"]!["rating"]!["enum"] = new JsonArray(1, 2, 3, 4, 5);
        else if (tool.Name == "search_recipes")
            schema["properties"]!["page"]!["minimum"] = 1;
        else
        {
            schema["properties"]!["options"] = JsonNode.Parse(
                """{"type":"object","properties":{"q":{"type":"string"}},"required":["q"],"additionalProperties":{"type":["string","number","boolean"]}}"""
            );
            schema["properties"]!["fields"] = JsonNode.Parse(
                """{"type":"array","items":{"type":"string","enum":["rating","tags"]},"description":"Optional indexed rating and enriched tags to include."}"""
            );
        }
        return JsonSerializer.SerializeToElement(schema);
    }

    static JsonElement InvocationSchema(Tool tool)
    {
        if (tool.Name != "change_recipe_tags") return InputSchema(tool);

        var schema = JsonNode.Parse(InputSchema(tool).GetRawText())!;
        foreach (var field in new[] { "addTagIds", "removeTagIds" })
        {
            schema["properties"]![field]!["type"] = new JsonArray("array", "null");
        }
        return JsonSerializer.SerializeToElement(schema);
    }

    public static string Errors(EvaluationResults validation) =>
        string.Join("; ", (validation.Details ?? [])
            .Where(d => d.Errors is { Count: > 0 })
            .SelectMany(d => d.Errors!.Select(e =>
                $"{d.InstanceLocation}: {e.Value}")));

    public static async ValueTask<ListToolsResult> Advertise(
        McpRequestHandler<ListToolsRequestParams, ListToolsResult> next,
        RequestContext<ListToolsRequestParams> context,
        CancellationToken cancellationToken)
    {
        var result = await next(context, cancellationToken);
        foreach (var tool in result.Tools)
        {
            tool.InputSchema = InputSchema(tool);
        }
        return result;
    }

    public static async ValueTask<CallToolResult> Validate(
        McpRequestHandler<CallToolRequestParams, CallToolResult> next,
        RequestContext<CallToolRequestParams> context,
        CancellationToken cancellationToken)
    {
        if (context.MatchedPrimitive is McpServerTool tool)
        {
            var schema = JsonSchema.FromText(InvocationSchema(tool.ProtocolTool).GetRawText());
            var arguments = JsonSerializer.SerializeToElement(
                context.Params?.Arguments ?? new Dictionary<string, JsonElement>());
            var validation = schema.Evaluate(arguments, new EvaluationOptions { OutputFormat = OutputFormat.List });
            if (!validation.IsValid)
            {
                return new CallToolResult
                {
                    IsError = true,
                    Content = [new TextContentBlock { Text = $"Tool arguments failed schema validation: {Errors(validation)}" }],
                };
            }
        }
        return await next(context, cancellationToken);
    }
}
