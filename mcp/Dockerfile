FROM mcr.microsoft.com/dotnet/sdk:9.0-bookworm-slim@sha256:7e3a4bd66701a451823db2028154ae16ff191bc452596ba618ef4d0c58f9cd01 AS builder

WORKDIR /ws

COPY mcp.csproj /ws/
RUN --mount=type=cache,id=mcp-nuget-http,target=/root/.local/share/NuGet/http-cache,sharing=locked \
  dotnet restore

COPY .graphqlrc.json operations.graphql recipe-db.graphqls *.cs /ws/
COPY Tools /ws/Tools
RUN --mount=type=cache,id=mcp-nuget-http,target=/root/.local/share/NuGet/http-cache,sharing=locked \
  dotnet publish -c Release -o /app

FROM mcr.microsoft.com/dotnet/aspnet:9.0-bookworm-slim@sha256:8bbd3f6fcc157792d96f0932107d9d435df814a2c058ce2891a267fe341dea1a

RUN apt-get update \
  && apt-get install -y --no-install-recommends busybox \
  && rm -rf /var/lib/apt/lists/*

WORKDIR /app
COPY --from=builder /app /app

EXPOSE 5000
ENV ASPNETCORE_URLS=http://+:5000

HEALTHCHECK --start-period=60s --start-interval=10s --interval=60s --timeout=20s --retries=3 \
  CMD ["busybox", "wget", "-q", "-Y", "off", "-O", "/dev/null", "http://127.0.0.1:5000/health"]

CMD ["dotnet", "mcp.dll"]
