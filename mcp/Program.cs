using System.Net.Http.Headers;
using Mcp;
using Microsoft.AspNetCore.Server.Kestrel.Core;
using ModelContextProtocol;
using ModelContextProtocol.AspNetCore;

var builder = WebApplication.CreateBuilder(args);
builder.WebHost.ConfigureKestrel(options =>
{
    options.ListenAnyIP(5000, listener => listener.Protocols = HttpProtocols.Http1);
    options.ListenAnyIP(5001, listener => listener.Protocols = HttpProtocols.Http2);
});
ToolValidation.ConfigureMessages();
var mode = Environment.GetEnvironmentVariable("MODE") ?? "production";
if (mode is not ("production" or "testing" or "backup"))
{
    throw new InvalidOperationException("MODE must be production, testing, or backup");
}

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

app.Use(async (context, next) =>
{
    if (context.Connection.LocalPort == 5000 && context.Request.Path != "/health")
    {
        context.Response.StatusCode = StatusCodes.Status404NotFound;
        return;
    }

    await next();
});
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
