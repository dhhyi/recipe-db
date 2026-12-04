using System.Net.Http.Headers;
using Mcp;
using ModelContextProtocol;
using ModelContextProtocol.AspNetCore;

var builder = WebApplication.CreateBuilder(args);
ToolValidation.ConfigureMessages();
var mode = Environment.GetEnvironmentVariable("MODE") ?? "production";
if (mode is not ("production" or "testing" or "backup"))
{
    throw new InvalidOperationException("MODE must be production, testing, or backup");
}
var protocolDiagnostics = mode == "testing"
    && builder.Configuration.GetValue<bool>("MCP_PROTOCOL_DIAGNOSTICS");

builder.Services.AddHttpContextAccessor();
builder.Services.AddTransient<ForwardAuthorizationHandler>();

builder.Services.AddHttpClient(ImageSource.ClientName)
    .ConfigurePrimaryHttpMessageHandler(() => ImageSource.CreateHandler(mode == "testing"));

builder.Services.AddMcpClient()
    .ConfigureHttpClient(
        client => client.BaseAddress = new Uri("http://traefik/graphql"),
        client => client
            .AddHttpMessageHandler<ForwardAuthorizationHandler>()
            .ConfigurePrimaryHttpMessageHandler(
                () => new HttpClientHandler { UseCookies = false, AllowAutoRedirect = false }
            )
    );

builder.Services.AddMcpServer()
    .WithHttpTransport(options => options.SessionMode = HttpServerSessionMode.Stateless)
    .WithRequestFilters(filters =>
    {
        filters.AddListToolsFilter(next => (context, cancellationToken) =>
            ToolValidation.Advertise(next, context, cancellationToken));
        filters.AddCallToolFilter(next => (context, cancellationToken) =>
            ToolValidation.Validate(next, context, cancellationToken));
    })
    .WithToolsFromAssembly();

var app = builder.Build();

if (protocolDiagnostics)
{
    app.Use(async (context, next) =>
    {
        if (context.Request.Path.StartsWithSegments("/mcp"))
        {
            context.Response.OnStarting(() =>
            {
                context.Response.Headers["X-MCP-Backend-Protocol"] = context.Request.Protocol;
                context.Response.Headers["X-MCP-Backend-Connection-ID"] = context.Connection.Id;
                var requestId = context.Request.Headers["X-MCP-PoC-Request-ID"].ToString();
                if (!string.IsNullOrEmpty(requestId))
                {
                    context.Response.Headers["X-MCP-Backend-Request-ID"] = requestId;
                }
                return Task.CompletedTask;
            });
        }

        await next();
    });
}

app.MapGet("/health", () => Results.Ok());
if (mode == "testing")
{
    app.MapMethods("/mcp", ["HEAD"], () => Results.NoContent());
}
app.MapMcp("/mcp");

app.Run();

sealed class ForwardAuthorizationHandler(IHttpContextAccessor contextAccessor) : DelegatingHandler
{
    protected override Task<HttpResponseMessage> SendAsync(
        HttpRequestMessage request,
        CancellationToken cancellationToken
    )
    {
        // This server-to-server request uses the trusted GraphQL destination, not a browser origin.
        request.Headers.Remove("Origin");
        request.Headers.TryAddWithoutValidation("Origin", request.RequestUri!.GetLeftPart(UriPartial.Authority));
        request.Headers.Authorization = null;
        if (contextAccessor.HttpContext is { } httpContext
            && httpContext.Request.Headers.TryGetValue("Authorization", out var authorization))
        {
            if (authorization.Count != 1
                || !AuthenticationHeaderValue.TryParse(authorization[0], out var bearer)
                || !bearer.Scheme.Equals("Bearer", StringComparison.OrdinalIgnoreCase)
                || string.IsNullOrEmpty(bearer.Parameter)
                || bearer.Parameter.Contains(','))
            {
                throw new McpException("invalid-credentials: Invalid bearer credentials");
            }

            request.Headers.Authorization = bearer;
        }

        return base.SendAsync(request, cancellationToken);
    }
}
