using System.Text.Json;
using Json.Schema;
using Xunit;

namespace Mcp.Tests;

public sealed class SchemaValidationTests
{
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
