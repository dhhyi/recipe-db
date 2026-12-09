using System.Net;

namespace Mcp;

internal static class GraphQLTransport
{
    internal static IServiceCollection AddRecipeGraphQL(this IServiceCollection services)
    {
        services.AddTransient<ForwardAuthorizationHandler>();
        services.AddMcpClient()
            .ConfigureHttpClient(
                client =>
                {
                    client.BaseAddress = new Uri("http://traefik/graphql");
                    client.DefaultRequestVersion = HttpVersion.Version20;
                    client.DefaultVersionPolicy = HttpVersionPolicy.RequestVersionExact;
                },
                client => client
                    .AddHttpMessageHandler<ForwardAuthorizationHandler>()
                    .ConfigurePrimaryHttpMessageHandler(
                        () => new HttpClientHandler { UseCookies = false, AllowAutoRedirect = false }
                    )
            );
        return services;
    }
}
