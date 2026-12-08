#!/usr/bin/env bats

load test_helper

setup() {
  setup_fixture generate-docker-compose.sh
  mkdir -p .scripts/lib
  cp "$BATS_TEST_DIRNAME/../lib/project-metadata.sh" .scripts/lib/
  cp "$BATS_TEST_DIRNAME/../refresh-render-inputs.sh" .scripts/
  cp -R "$BATS_TEST_DIRNAME/../templates" .scripts/
  use_mise_tools
  mkdir -p .mise/tasks
  cp "$BATS_TEST_DIRNAME/../../.mise/tasks/compose.toml" .mise/tasks/
  cp "$BATS_TEST_DIRNAME/../../.mise/tasks/repository-sync.toml" .mise/tasks/
  cp "$BATS_TEST_DIRNAME/../../.mise/config.toml" .mise/
  unset CI BUILD_CACHE_MODE PR_NUMBER REGISTRY_CACHE_SUFFIX GOOGLE_OAUTH_CLIENT_ID \
    GOOGLE_OAUTH_CLIENT_SECRET_FILE OAUTH2_COOKIE_SECRET_FILE GRAPHQL_INGRESS_SECRET_FILE
  setup_mock_bin
  cat > bin/docker << 'EOF'
#!/bin/sh
printf '%s\n' "$*" >> "$MOCK_LOG"
case "$*" in
  "network inspect intranet") exit "${NETWORK_INSPECT_STATUS:-0}" ;;
  "network create intranet") exit "${NETWORK_CREATE_STATUS:-0}" ;;
  *) exit 1 ;;
esac
EOF
  chmod +x bin/docker
  printf '%s\n' '{"repository":"github:example/fixture"}' > package.json

  mkdir fixtures
  cat > fixtures/.project.yaml << 'EOF'
devcontainer:
  ports: [80]
traefik: {}
---
category: static
EOF

  for category in backend job test; do
    mkdir -p "$category"
    cat > "$category/.project.yaml" << EOF
category: $category
devcontainer:
  ports: [8000]
traefik:
  labels:
    http:
      routers:
        $category:
          rule: "PathPrefix(\`/$category\`)"
          entrypoints: rest-internal
      services:
        $category:
          loadBalancer:
            server:
              port: 8000
---
test: echo local
integration: echo integrated
EOF
  done
  yq -i 'select(documentIndex == 0).traefik.labels.http.services.backend.loadBalancer.server.port = 8001 |
    select(documentIndex == 0).traefik.labels.http.services.backend.loadBalancer.server.scheme = "h2c" |
    select(documentIndex == 0).traefik.labels.http.services.backend.loadBalancer.healthCheck.port = 8000 |
    select(documentIndex == 0).traefik.labels.http.services.backend.loadBalancer.healthCheck.scheme = "http"' backend/.project.yaml
  mkdir tooling
  cat > tooling/.project.yaml << 'EOF'
devcontainer:
  name: fixture-tooling
  build:
    args:
      VERSION: 7
  environment:
    TOOL_ENV: local
---
category: tooling
integration: echo integrated
EOF
  mkdir pwa
  cat > pwa/.project.yaml << 'EOF'
devcontainer:
  ports: [80]
traefik:
  labels:
    http:
      routers:
        pwa:
          rule: "PathPrefix(`/pwa`)"
          entrypoints: web
      services:
        recipe-db-pwa:
          loadBalancer:
            healthCheck:
              interval: 10s
              timeout: 1s
              path: /health
---
category: frontend
EOF
  setup_browse
  setup_graphql
  setup_search
  setup_tags
  mkdir images
  cat > images/.project.yaml << 'EOF'
devcontainer:
  ports: [8000]
traefik:
  labels:
    http:
      routers:
        images:
          rule: "PathPrefix(`/images`)"
          entrypoints: rest-internal
      services:
        recipe-db-images:
          loadBalancer:
            server:
              scheme: h2c
            healthCheck:
              path: /health
---
category: backend
EOF
}

setup_browse() {
  mkdir browse
  cat > browse/.project.yaml << 'EOF'
devcontainer:
  ports: [3000]
  environment:
    NATS_URL: nats://nats:4222
traefik:
  labels:
    http:
      services:
        recipe-db-browse:
          loadBalancer:
            healthCheck:
              interval: 10s
              timeout: 1s
              path: /health
      routers:
        browse:
          rule: "PathPrefix(`/`)"
          entrypoints: web
          priority: 2
          middlewares: frontend-compress,browse-unavailable
      middlewares:
        frontend-compress:
          compress: true
---
category: frontend
EOF
}

setup_graphql() {
  mkdir graphql
  cat > graphql/.project.yaml << 'EOF'
devcontainer:
  ports: [4000]
  environment:
    MODE: testing
traefik:
  labels:
    http:
      services:
        recipe-db-graphql:
          loadBalancer:
            healthCheck:
              path: /health
      routers:
        graphql:
          rule: "PathPrefix(`/graphql`)"
          entrypoints: web
          priority: 100
          service: recipe-db-graphql
        graphql-cookie:
          rule: "PathPrefix(`/graphql`) && HeaderRegexp(`Cookie`, `(^|;\\s*)_oauth2_proxy(_[^=;\\s]*)?(=|;|\\s|$)`)"
          entrypoints: web
          priority: 200
          service: recipe-db-graphql
          middlewares: oauth2-forward-auth
        graphql-bearer:
          rule: "PathPrefix(`/graphql`) && HeaderRegexp(`Authorization`, `.*`)"
          entrypoints: web
          priority: 300
          service: recipe-db-graphql
      middlewares:
        oauth2-forward-auth:
          forwardAuth:
            address: http://oauth2-proxy:4180/oauth2/auth
            trustForwardHeader: false
            authRequestHeaders: [Cookie, Authorization]
            authResponseHeaders:
              - X-Auth-Request-User
              - X-Auth-Request-Issuer
              - X-Auth-Request-Email
              - X-Auth-Request-Email-Verified
            addAuthCookiesToResponse: [_oauth2_proxy]
---
category: api
EOF
}

setup_search() {
  mkdir search
  cat > search/.project.yaml << 'EOF'
devcontainer:
  ports: [8100]
  environment:
    GRAPHQL_URL: http://traefik/graphql
traefik:
  labels:
    http:
      routers:
        search:
          rule: "PathPrefix(`/search`)"
          entrypoints: rest-internal
      services:
        search:
          loadBalancer:
            server:
              port: 8100
---
category: backend
EOF
}

setup_tags() {
  mkdir tags tags-test recipes
  cat > recipes/.project.yaml << 'EOF'
devcontainer:
  ports: [5000]
  environment:
    MODE: testing
traefik:
  labels:
    http:
      services:
        recipe-db-recipes:
          loadBalancer:
            healthCheck:
              path: /health
      routers:
        recipes:
          rule: "PathPrefix(`/recipes`)"
          entrypoints: rest-internal
---
category: backend
EOF
  cat > tags/.project.yaml << 'EOF'
devcontainer:
  ports: [8900]
  environment:
    MODE: testing
    DATA_LOCATION: /data
traefik:
  labels:
    http:
      services:
        recipe-db-tags:
          loadBalancer:
            healthCheck:
              path: /health
      routers:
        tags:
          rule: "PathPrefix(`/tags`)"
          entrypoints: rest-internal
---
category: backend
EOF
  cat > tags-test/.project.yaml << 'EOF'
devcontainer:
  ports: [8901]
  environment:
    TAGS_API: http://tags:8900
traefik: {}
---
category: test
integration: echo integrated
EOF
}

assert_compose() {
  run yq -o=json '.' docker-compose.yml
  [ "$status" -eq 0 ]
  jq -e --arg expected_uid "${2:-}" "$1" <<< "$output"
}

@test "no-argument generation renders the development stack and leaves production routing untouched" {
  printf '%s\n' existing-routes > traefik.yml

  run sh .scripts/generate-docker-compose.sh

  [ "$status" -eq 0 ]
  [ -d .generated/graphql-mock-routing ]
  [ "$(cat traefik.yml)" = existing-routes ]
  # jq variables in the expression must remain literal for jq.
  # shellcheck disable=SC2016
  assert_compose '
    . as $root |
    all(["backend","browse","browse-maintenance","fixtures","graphql","job","nats","nats-init","pwa","search","tags","tags-test","test","traefik","typesense"][];
      . as $service | $root.services | has($service))
    and all(["tags-test-api","tags-production-test-api","tags-recipes-test-api"][]; . as $service | $root.services | has($service) | not)
    and (.services | has("tooling") | not)
    and all(.services | keys[]; startswith("integration-") | not)
    and (.services.browse.environment | has("GOOGLE_OAUTH_CLIENT_ID") | not)
    and .services.browse.environment.PUBLIC_ORIGIN == "${PUBLIC_ORIGIN:-http://localhost:8080}"
    and (.services.graphql.labels | all(.[]; startswith("traefik.http.routers.graphql-cookie.") | not))
    and (.services.graphql.labels | index("traefik.http.routers.graphql.service=recipe-db-graphql") != null)
    and (.services.graphql.labels | index("traefik.http.services.recipe-db-graphql.loadbalancer.server.port=4000") != null)
    and (.services | has("oauth2-proxy") | not)
    and (.services | has("redis") | not)
    and .services.traefik.ports == ["8080:80", "3000:3000"]
    and (.services.traefik.command | index("--providers.file.directory=/etc/traefik/dynamic") != null)
    and (.services.traefik.command | index("--providers.file.watch=true") != null)
    and (.services.traefik.volumes | index("./.generated/graphql-mock-routing:/etc/traefik/dynamic:ro") != null)
    and ([
      "traefik.http.routers.rest-internal-unrouted.entrypoints=rest-internal",
      "traefik.http.routers.rest-internal-unrouted.rule=PathPrefix(`/`)",
      "traefik.http.routers.rest-internal-unrouted.priority=1",
      "traefik.http.routers.rest-internal-unrouted.service=rest-internal-unrouted",
      "traefik.http.services.rest-internal-unrouted.loadbalancer.server.port=9",
      "traefik.http.services.rest-internal-unrouted.loadbalancer.healthcheck.path=/"
    ] - .services.traefik.labels == [])
    and .services.job.profiles == ["development"]
    and .services.test.profiles == ["test"]
    and (.services.test | has("command") | not)
    and (.services.backend | has("command") | not)
    and (.services.backend.labels | index("traefik.http.services.backend.loadBalancer.server.port=8001") != null)
    and (.services.backend.labels | index("traefik.http.services.backend.loadBalancer.server.scheme=h2c") != null)
    and (.services.test | has("integration") | not)
    and .services.test.volumes == ["./test/target:/app/target"]
    and all(.services | to_entries[] | select(.value | has("build"));
      .key as $project
      | .value.build.cache_from == ["type=registry,ref=ghcr.io/dhhyi/recipe-db-" + $project + "-cache"]
      and (.value.build | has("cache_to") | not))
    and .volumes["nats-data"].name == "recipe-db-nats-data"
    and (.volumes | has("oauth2-sessions-data") | not)
    and .volumes["images-data"].name == "recipe-db-images-data"
    and .services.images.volumes == ["images-data:/data"]
    and .volumes["tags-data"].name == "recipe-db-tags-data"
    and .services.tags.environment.MODE == "testing"
    and (.services.tags.environment | has("PRODUCTION") | not)
    and .services.tags.volumes == ["tags-data:/data"]
    and any(.services.tags.labels[]; . == "traefik.http.routers.tags.entrypoints=rest-internal")
    and .services["tags-test"].profiles == ["test"]
    and .services["tags-test"].environment.TAGS_API == "http://tags:8900"
    and (.volumes | has("data") | not)
  '
  [ -s oauth2-proxy-alpha.yml ]
  [ ! -e .secrets ]
  [ ! -s "$MOCK_LOG" ]
}

@test "explicit GraphQL routing port replaces the Compose default" {
  yq -i 'select(documentIndex == 0).traefik.labels.http.services.recipe-db-graphql.loadBalancer.server.port = 4001' graphql/.project.yaml
  run sh .scripts/generate-docker-compose.sh
  [ "$status" -eq 0 ]
  assert_compose '
    (.services.graphql.labels | index("traefik.http.routers.graphql.service=recipe-db-graphql") != null)
    and (.services.graphql.labels | index("traefik.http.services.recipe-db-graphql.loadBalancer.server.port=4001") != null)
    and (.services.graphql.labels | index("traefik.http.services.recipe-db-graphql.loadbalancer.server.port=4000") == null)
  '
}

@test "removed modes fail before generated outputs or input state change" {
  run sh .scripts/generate-docker-compose.sh
  [ "$status" -eq 0 ]
  cp docker-compose.yml original-compose
  cp oauth2-proxy-alpha.yml original-oauth
  cp .generated/compose-inputs.json original-inputs

  for mode in prepare backend prod production "production backend"; do
    read -r -a arguments <<< "$mode"
    run --separate-stderr sh .scripts/generate-docker-compose.sh "${arguments[@]}"
    [ "$status" -eq 2 ]
    [ "$stderr" = "usage: generate-docker-compose.sh" ]
    cmp original-compose docker-compose.yml
    cmp original-oauth oauth2-proxy-alpha.yml
    cmp original-inputs .generated/compose-inputs.json
  done
}

@test "registry caches are read-only even under CI and ARM64 suffix remains supported" {
  run env CI=true REGISTRY_CACHE_SUFFIX=-arm64 sh .scripts/generate-docker-compose.sh

  [ "$status" -eq 0 ]
  # shellcheck disable=SC2016
  assert_compose '
    all(.services | to_entries[] | select(.value | has("build"));
      .key as $project
      | .value.build.cache_from == ["type=registry,ref=ghcr.io/dhhyi/recipe-db-" + $project + "-cache-arm64"]
      and (.value.build | has("cache_to") | not))
  '
}

@test "main exports only test and fixture caches to GHCR" {
  run env BUILD_CACHE_MODE=main REGISTRY_CACHE_SUFFIX=-arm64 \
    sh .scripts/generate-docker-compose.sh

  [ "$status" -eq 0 ]
  # shellcheck disable=SC2016
  assert_compose '
    all(.services | to_entries[] | select(.value | has("build"));
      .key as $service
      | .value.build.cache_from == ["type=registry,ref=ghcr.io/dhhyi/recipe-db-" + $service + "-cache-arm64"]
      and (
        if .value.profiles == ["test"]
        then .value.build.cache_to == ["type=registry,mode=max,ignore-error=true,ref=ghcr.io/dhhyi/recipe-db-" + $service + "-cache-arm64"]
        else (.value.build | has("cache_to") | not)
        end
      )
    )
  '
}

@test "pull requests import main and per-PR caches but export only test and fixture caches to Actions" {
  for architecture in amd64 arm64; do
    suffix=""
    [ "$architecture" != arm64 ] || suffix="-arm64"
    run env BUILD_CACHE_MODE=pr PR_NUMBER=42 REGISTRY_CACHE_SUFFIX="$suffix" \
      sh .scripts/generate-docker-compose.sh

    [ "$status" -eq 0 ]
    run yq -o=json '.' docker-compose.yml
    [ "$status" -eq 0 ]
    # shellcheck disable=SC2016
    jq -e --arg architecture "$architecture" --arg suffix "$suffix" '
    all(.services | to_entries[] | select(.value | has("build"));
      .key as $service
      | .value.build.cache_from == [
          "type=registry,ref=ghcr.io/dhhyi/recipe-db-" + $service + "-cache" + $suffix,
          "type=gha,scope=pr-42-" + $service + "-" + $architecture
        ]
      and (
        if .value.profiles == ["test"]
        then .value.build.cache_to == ["type=gha,mode=max,ignore-error=true,scope=pr-42-" + $service + "-" + $architecture]
        else (.value.build | has("cache_to") | not)
        end
      )
      and all((.value.build.cache_to // [])[]; startswith("type=gha,"))
    )
  ' <<< "$output"
  done
}

@test "complete Google configuration enables OAuth2 routing and GraphQL identity boundaries" {
  run env GOOGLE_OAUTH_CLIENT_ID=test.apps.googleusercontent.com sh .scripts/generate-docker-compose.sh

  [ "$status" -eq 0 ]
  # jq variables in the expression must remain literal for jq.
  # shellcheck disable=SC2016
  assert_compose '
    .services.graphql.networks == ["auth-ingress", "intranet"]
    and .services.graphql.environment.MODE == "testing"
    and (.services.graphql | has("ports") | not)
    and .services.graphql.secrets == ["auth-accounts.json"]
    and .services.graphql.environment.NATS_URL == "nats://nats:4222"
    and .services.browse.environment.GOOGLE_OAUTH_CLIENT_ID == "test.apps.googleusercontent.com"
    and .services["oauth2-proxy"].user == $expected_uid
    and .services["oauth2-proxy"].environment.OAUTH2_PROXY_COOKIE_SECURE == "${OAUTH2_COOKIE_SECURE:-false}"
    and .services["oauth2-proxy"].environment.OAUTH2_PROXY_COOKIE_EXPIRE == "168h"
    and .services["oauth2-proxy"].environment.OAUTH2_PROXY_COOKIE_REFRESH == "50m"
    and .services["oauth2-proxy"].environment.OAUTH2_PROXY_REDIRECT_URL == "${GOOGLE_OAUTH_REDIRECT_URL:-http://localhost:8080/oauth2/callback}"
    and .services["oauth2-proxy"].secrets == ["google-oauth-client-secret", "oauth2-cookie-secret"]
    and .services.redis.networks == ["oauth2-sessions"]
    and .services.traefik.networks["auth-ingress"] == {}
    and .networks["auth-ingress"].internal == true
    and .networks["oauth2-sessions"].internal == true
    and (.networks["oauth2-egress"] | has("internal") | not)
    and (.services.traefik.command | index("--entrypoints.web.http.middlewares=identity-strip@docker") != null)
    and (.services.traefik.labels | index("traefik.http.middlewares.identity-strip.headers.customrequestheaders.X-Internal-Ingress-Token=") != null)
    and (.services.graphql.labels | index("traefik.http.routers.graphql-cookie.priority=200") != null)
    and (.services.graphql.labels | index("traefik.http.routers.graphql-bearer.priority=300") != null)
    and (.services.graphql.labels | index("traefik.http.middlewares.oauth2-forward-auth.forwardAuth.authRequestHeaders=Cookie,Authorization") != null)
    and (.services.graphql.labels | index("traefik.http.middlewares.oauth2-forward-auth.forwardAuth.authResponseHeaders=X-Auth-Request-User,X-Auth-Request-Issuer,X-Auth-Request-Email,X-Auth-Request-Email-Verified") != null)
    and (.services.graphql.labels | index("traefik.http.middlewares.oauth2-forward-auth.forwardAuth.addAuthCookiesToResponse=_oauth2_proxy") != null)
    and (.secrets["google-oauth-client-secret"].file | contains("./.secrets/google-oauth-client-secret"))
  ' "$(id -u):$(id -g)"
  run yq -o=json '.' oauth2-proxy-alpha.yml
  [ "$status" -eq 0 ]
  jq -e '
    .providers[0].clientID == "test.apps.googleusercontent.com"
    and .providers[0].oidcConfig.skipDiscovery == true
    and .providers[0].loginURL == "https://accounts.google.com/o/oauth2/v2/auth"
    and .providers[0].loginURLParameters == [
      {"name":"access_type","default":["offline"]},
      {"name":"prompt","default":["consent"]}
    ]
  ' <<< "$output"
}

@test "search persistence, dependency ordering, and private Typesense configuration remain" {
  run sh .scripts/generate-docker-compose.sh

  [ "$status" -eq 0 ]
  assert_compose '
    .services.search.volumes == ["search-data:/data"]
    and .services.search.environment.STATE_DIRECTORY == "/data"
    and .services.search.depends_on["nats-init"].condition == "service_completed_successfully"
    and .services.search.depends_on.nats.condition == "service_healthy"
    and .services.search.depends_on.typesense.condition == "service_started"
    and .services.search.depends_on.graphql.condition == "service_healthy"
    and .services.typesense.volumes == ["typesense-data:/data"]
    and .services.typesense.secrets == ["typesense-api-key"]
    and (.services.typesense | has("ports") | not)
    and .services["nats-init"].depends_on.nats.condition == "service_healthy"
    and .services.graphql.depends_on["nats-init"].condition == "service_completed_successfully"
    and .services.graphql.depends_on.nats.condition == "service_healthy"
    and .services.browse.depends_on.nats.condition == "service_healthy"
    and .services.graphql.depends_on.backend.condition == "service_healthy"
    and .services.graphql.depends_on.images.condition == "service_healthy"
    and .services.graphql.depends_on.tags.condition == "service_healthy"
    and (.services.graphql.depends_on | has("search") | not)
  '
}

@test "all frontends wait for the gateway" {
  for project in mcp images-edit recipes-edit design another-frontend; do
    mkdir "$project"
    cat > "$project/.project.yaml" << 'EOF'
devcontainer:
  ports: [80]
traefik: {}
---
category: frontend
EOF
  done
  run sh .scripts/generate-docker-compose.sh

  [ "$status" -eq 0 ]
  # shellcheck disable=SC2016
  assert_compose '
    . as $compose
    | all(["browse", "pwa", "mcp", "images-edit", "recipes-edit", "design", "another-frontend"][];
        $compose.services[.].depends_on.graphql.condition == "service_healthy")
  '
}

@test "rendered services preserve build inputs, labels, and browser maintenance behavior" {
  awk '
    /^devcontainer:$/ {
      print
      print "  build:"
      print "    args:"
      print "      VERSION: 7"
      next
    }
    { print }
  ' backend/.project.yaml > backend/.project.yaml.tmp
  mv backend/.project.yaml.tmp backend/.project.yaml
  mkdir design
  cat > design/.project.yaml << 'EOF'
devcontainer:
  ports: [80]
traefik: {}
---
category: frontend
EOF

  run sh .scripts/generate-docker-compose.sh
  [ "$status" -eq 0 ]
  assert_compose '
    .services.backend.build.context == "backend"
    and (.services.backend.build | has("dockerfile") | not)
    and .services.design.build.context == "."
    and .services.design.build.dockerfile == "design/Dockerfile"
    and .services.backend.build.args.VERSION == "7"
    and .services.browse.depends_on["nats-init"].condition == "service_completed_successfully"
    and .services["browse-maintenance"].read_only == true
    and (.services["browse-maintenance"].labels | any(contains("browse-maintenance")))
  '
}

@test "production route template retains production authentication and administrative protections" {
  . .scripts/lib/project-metadata.sh
  project_metadata_to_jsonl "$PWD" projects.jsonl
  jq -e 'select(.name == "backend" and .buildInputs.cacheRepository == "ghcr.io/dhhyi/recipe-db-backend-cache")' projects.jsonl
  jq -n --arg id "test.apps.googleusercontent.com" --slurpfile projects projects.jsonl \
    '{projects:$projects,googleOAuthClientId:$id}' > route-values.json

  run --separate-stderr mise exec -- ytt \
    -f .scripts/templates/traefik-template.yml \
    -f .scripts/templates/browse-maintenance-template.lib.yml \
    -f .scripts/templates/service-template.lib.yml \
    --data-values-file route-values.json -o json

  [ "$status" -eq 0 ]
  # jq variables in the expression must remain literal for jq.
  # shellcheck disable=SC2016
  jq -e '
    .http.routers["browse-maintenance"].rule as $maintenance_rule |
    .http.services.backend.loadBalancer.servers == [{"url": "h2c://backend:8001"}]
    and (.http.services.backend.loadBalancer | has("server") | not)
    and .http.services.backend.loadBalancer.healthCheck == {"port": 8000, "scheme": "http"}
    and .http.services["recipe-db-pwa"].loadBalancer.servers == [{"url": "http://pwa:80"}]
    and .http.services.search.loadBalancer.servers == [{"url": "http://search:8100"}]
    and .http.services["recipe-db-images"].loadBalancer.servers == [{"url": "h2c://images:8000"}]
    and
    .http.routers.browse.rule == "PathPrefix(`/`)"
    and .http.routers.browse.service == "recipe-db-browse"
    and .http.routers.browse.middlewares == ["frontend-compress", "browse-unavailable"]
    and .http.routers.browse.priority > .http.routers["browse-maintenance"].priority
    and .http.middlewares["frontend-compress"].compress == true
    and .http.routers["browse-maintenance"].entrypoints == ["web"]
    and .http.routers["browse-maintenance"].priority == 1
    and .http.routers["browse-maintenance"].service == "browse-maintenance"
    and ($maintenance_rule | contains("PathPrefix(`/`)"))
    and ($maintenance_rule | contains("Method(`GET`) || Method(`HEAD`)"))
    and ($maintenance_rule | contains("HeaderRegexp(`Accept`, `(?i)text/html`)"))
    and all(["/graphql", "/mcp", "/public", "/images", "/edit", "/design", "/pwa"][];
      . as $excluded_path | $maintenance_rule | contains("!PathPrefix(`" + $excluded_path + "`)"))
    and .http.routers.pwa.rule == "PathPrefix(`/pwa`)"
    and .http.routers.pwa.entrypoints == ["web"]
    and .http.routers.pwa.service == "recipe-db-pwa"
    and .http.services["recipe-db-pwa"].loadBalancer.healthCheck ==
      {"interval": "10s", "timeout": "1s", "path": "/health"}
    and .http.middlewares["browse-unavailable"].errors.status == ["502-504"]
    and .http.middlewares["browse-unavailable"].errors.statusRewrites == {"502-504": 503}
    and .http.middlewares["browse-unavailable"].errors.service == "browse-maintenance"
    and .http.middlewares["browse-unavailable"].errors.query == "/unavailable.html"
    and .http.services["browse-maintenance"].loadBalancer.servers == [{"url": "http://browse-maintenance:80"}]
    and .http.services["recipe-db-browse"].loadBalancer.healthCheck == {"interval": "10s", "timeout": "1s", "path": "/health"}
    and .http.routers.backend.entrypoints == ["rest-internal"]
    and .http.routers.backend.service == "backend"
    and (.http.routers.backend | has("middlewares") | not)
    and .http.routers.graphql.priority == 100
    and .http.routers.graphql.middlewares == ["graphql-ingress"]
    and .http.routers["graphql-cookie"].priority == 200
    and .http.routers["graphql-cookie"].middlewares == ["oauth2-forward-auth", "graphql-ingress"]
    and .http.routers["graphql-bearer"].priority == 300
    and .http.routers.traefik.rule == "Method(`GET`) && (Path(`/api/http/routers`) || Path(`/api/http/services`))"
    and .http.routers["oauth2-public"].rule == "PathRegexp(`^/oauth2/(start|callback|sign_in|sign_out)$`)"
    and .http.middlewares["oauth2-forward-auth"].forwardAuth.trustForwardHeader == false
    and .http.middlewares["identity-strip"].headers.customRequestHeaders["X-Internal-Ingress-Token"] == ""
    and (.http.middlewares | has("graphql-ingress") | not)
    and (tostring | contains("rest-internal-unrouted") | not)
    and (tostring | contains("@docker") | not)
  ' <<< "$output"
}

@test "a failure in the second ytt render preserves both last-good outputs" {
  run sh .scripts/generate-docker-compose.sh
  [ "$status" -eq 0 ]
  cp docker-compose.yml original-compose
  cp oauth2-proxy-alpha.yml original-oauth
  printf '%s\n' '#@ invalid ytt' >> .scripts/templates/oauth2-proxy-alpha-template.yml

  run sh .scripts/generate-docker-compose.sh

  [ "$status" -ne 0 ]
  cmp original-compose docker-compose.yml
  cmp original-oauth oauth2-proxy-alpha.yml
}
