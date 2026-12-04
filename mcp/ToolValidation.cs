using System.Text.Json;
using System.Text.Json.Nodes;
using Json.Schema;
using ModelContextProtocol.Protocol;
using ModelContextProtocol.Server;

namespace Mcp;

static class ToolValidation
{
    public static JsonElement InputSchema(Tool tool)
    {
        if (tool.Name != "add_rating") return tool.InputSchema;

        var schema = JsonNode.Parse(tool.InputSchema.GetRawText())!;
        schema["properties"]!["rating"]!["enum"] = new JsonArray(1, 2, 3, 4, 5);
        return JsonSerializer.SerializeToElement(schema);
    }

    public static string Errors(EvaluationResults validation) =>
        string.Join("; ", (validation.Details ?? [])
            .Where(d => d.Errors is { Count: > 0 })
            .SelectMany(d => d.Errors!.Select(e =>
                $"{d.InstanceLocation}: {e.Value}")));

    public static ValueTask<ListToolsResult> Advertise(
        McpRequestHandler<ListToolsRequestParams, ListToolsResult> next,
        RequestContext<ListToolsRequestParams> context,
        CancellationToken cancellationToken) => AdvertiseAsync(next, context, cancellationToken);

    private static async ValueTask<ListToolsResult> AdvertiseAsync(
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
            var schema = JsonSchema.FromText(InputSchema(tool.ProtocolTool).GetRawText());
            var arguments = JsonSerializer.SerializeToElement(context.Params?.Arguments ?? []);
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
