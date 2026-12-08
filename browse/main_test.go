package main

import (
	"bytes"
	"context"
	"encoding/json"
	"html"
	"io"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"strings"
	"sync/atomic"
	"testing"

	"github.com/Khan/genqlient/graphql"

	"frontend/page_metadata"
	"frontend/src/components"
)

func TestTestingRootHeadProbeIsExactAndDoesNotQueryGraphQL(t *testing.T) {
	t.Setenv("MODE", "testing")
	var calls atomic.Int32
	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		calls.Add(1)
		w.WriteHeader(http.StatusInternalServerError)
	}))
	defer upstream.Close()
	handler := newHandler(graphql.NewClient(upstream.URL, upstream.Client()), nil)
	server := httptest.NewServer(handler)
	defer server.Close()

	response, err := server.Client().Head(server.URL + "/")
	if err != nil {
		t.Fatal(err)
	}
	defer response.Body.Close()
	body, err := io.ReadAll(response.Body)
	if err != nil {
		t.Fatal(err)
	}
	if response.StatusCode != http.StatusNoContent || len(body) != 0 ||
		response.Header.Get("Cache-Control") != "no-store" {
		t.Fatalf("unexpected testing HEAD response: status=%d headers=%v", response.StatusCode, response.Header)
	}
	if calls.Load() != 0 {
		t.Fatalf("testing HEAD probe made %d GraphQL calls", calls.Load())
	}

	response, err = server.Client().Head(server.URL + "/not-root")
	if err != nil {
		t.Fatal(err)
	}
	defer response.Body.Close()
	if response.StatusCode != http.StatusNotFound {
		t.Fatalf("non-root HEAD was intercepted: %d", response.StatusCode)
	}
	if calls.Load() != 0 {
		t.Fatalf("non-root HEAD made %d GraphQL calls", calls.Load())
	}
}

func TestProductionRootHeadKeepsExistingPageResponse(t *testing.T) {
	for _, mode := range []string{"production", "unset", "backup"} {
		t.Run(mode, func(t *testing.T) {
			if mode == "unset" {
				previous, found := os.LookupEnv("MODE")
				_ = os.Unsetenv("MODE")
				t.Cleanup(func() {
					if found {
						_ = os.Setenv("MODE", previous)
					} else {
						_ = os.Unsetenv("MODE")
					}
				})
			} else {
				t.Setenv("MODE", mode)
			}
			var calls atomic.Int32
			upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
				calls.Add(1)
				w.WriteHeader(http.StatusInternalServerError)
			}))
			defer upstream.Close()
			server := httptest.NewServer(newHandler(graphql.NewClient(upstream.URL, upstream.Client()), nil))
			defer server.Close()

			response, err := server.Client().Head(server.URL + "/")
			if err != nil {
				t.Fatal(err)
			}
			defer response.Body.Close()
			if response.StatusCode != http.StatusBadGateway ||
				response.Header.Get("Content-Type") != "text/html; charset=utf-8" ||
				response.Header.Get("Cache-Control") != "no-store" {
				t.Fatalf("production HEAD behavior changed: status=%d headers=%v", response.StatusCode, response.Header)
			}
			if calls.Load() == 0 {
				t.Fatal("production HEAD did not use the existing page handler")
			}
		})
	}
}

func assertStyledErrorPage(t *testing.T, response *httptest.ResponseRecorder, status int, title, message string, head bool) {
	t.Helper()
	body := response.Body.String()
	if response.Code != status || response.Header().Get("Content-Type") != "text/html; charset=utf-8" ||
		response.Header().Get("Cache-Control") != "no-store" || response.Header().Get("ETag") != "" {
		t.Fatalf("incorrect styled error response headers: status=%d headers=%v", response.Code, response.Header())
	}
	if head {
		if body != "" {
			t.Fatalf("HEAD error response has a body: %s", body)
		}
		return
	}
	if strings.Count(body, "<header-component ") != 1 || strings.Count(body, "<main>") != 1 ||
		!strings.Contains(body, `<link rel="stylesheet" href="/design/styles.css">`) ||
		!strings.Contains(body, `<script src="/design/htmx.min.js"></script>`) ||
		!strings.Contains(body, "<title>"+title+"</title>") {
		t.Fatalf("incorrect styled error response body: %s", body)
	}
	if !strings.Contains(body, `<p class="feedback error">`+message+`</p>`) || strings.Contains(body, "<form") ||
		strings.Contains(body, "data-recipe-id") || strings.Contains(body, "<script>alert") {
		t.Fatalf("error page is not message-only or escaped: %s", body)
	}
}

func TestUnknownBrowseURLAndEscapedError(t *testing.T) {
	var calls atomic.Int32
	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		calls.Add(1)
		t.Error("unknown URL queried GraphQL")
	}))
	defer upstream.Close()
	handler := newHandler(graphql.NewClient(upstream.URL, upstream.Client()), nil)

	for _, method := range []string{"GET", "HEAD"} {
		request := httptest.NewRequest(method, "/does-not-exist", nil)
		request.Header.Set("If-None-Match", "*")
		response := httptest.NewRecorder()
		handler.ServeHTTP(response, request)
		assertStyledErrorPage(t, response, http.StatusNotFound, "Seite nicht gefunden | RezeptDB", "Seite nicht gefunden.", method == "HEAD")
	}
	if calls.Load() != 0 {
		t.Fatal("unknown URL queried backend")
	}
	for _, testCase := range []struct {
		path string
		code int
	}{
		{path: "/does-not-exist", code: http.StatusNotFound},
		{path: "/recipe/42", code: http.StatusMethodNotAllowed},
	} {
		response := httptest.NewRecorder()
		handler.ServeHTTP(response, httptest.NewRequest("POST", testCase.path, nil))
		if response.Code != testCase.code {
			t.Fatalf("unexpected POST response for %s: %d", testCase.path, response.Code)
		}
	}

	response := httptest.NewRecorder()
	writeErrorPage(response, httptest.NewRequest("GET", "/", nil), http.StatusBadRequest, "error | RezeptDB", `<script>alert(1)</script>`)
	assertStyledErrorPage(t, response, http.StatusBadRequest, "error | RezeptDB", "&lt;script&gt;alert(1)&lt;/script&gt;", false)
}

func TestOpenGraphMetadataEscapesValues(t *testing.T) {
	if got := absolutePublicURL("https://recipes.example.test", "/images/42"); got != "https://recipes.example.test/images/42" {
		t.Fatalf("relative image URL was not made absolute: %s", got)
	}
	if got := absolutePublicURL("https://recipes.example.test", "javascript:alert(1)"); got != "https://recipes.example.test/design/og-image.svg" {
		t.Fatalf("unsafe image URL did not use the fallback: %s", got)
	}

	var body bytes.Buffer
	metadata := pagemetadata.PageMetadata{
		DocumentTitle:  `<recipe> " &`,
		OpenGraphTitle: `<recipe> " &`,
		OpenGraphType:  "article",
		OpenGraphImage: "https://recipes.example.test/image.png?one=1&two=2",
		OpenGraphURL:   "https://recipes.example.test/recipe/42",
		Description:    `<description> &`,
	}
	ctx := pagemetadata.WithContext(context.Background(), metadata)
	if err := components.Layout().Render(ctx, &body); err != nil {
		t.Fatal(err)
	}
	rendered := body.String()
	for _, raw := range []string{"<recipe>", `<description>`, `?one=1&two=2`} {
		if strings.Contains(rendered, raw) {
			t.Errorf("Open Graph metadata was not escaped: %s", raw)
		}
	}
	for _, escaped := range []string{"&lt;recipe&gt;", "&lt;description&gt;", "?one=1&amp;two=2"} {
		if !strings.Contains(rendered, escaped) {
			t.Errorf("escaped Open Graph value missing %q: %s", escaped, rendered)
		}
	}
	if strings.Count(rendered, `content="&lt;description&gt; &amp;"`) != 2 {
		t.Errorf("description must populate both metadata tags: %s", rendered)
	}

	body.Reset()
	if err := components.Layout().Render(context.Background(), &body); err != nil {
		t.Fatalf("layout without metadata context failed: %v", err)
	}
	if !strings.Contains(body.String(), "<title></title>") ||
		strings.Contains(body.String(), "og:") ||
		strings.Contains(body.String(), `name="description"`) {
		t.Fatalf("layout without metadata context was not safely rendered: %s", body.String())
	}
}

func TestInstallMetadata(t *testing.T) {
	var body bytes.Buffer
	ctx := pagemetadata.WithContext(context.Background(), pagemetadata.PageMetadata{DocumentTitle: "Test"})
	if err := components.Layout().Render(ctx, &body); err != nil {
		t.Fatal(err)
	}

	for _, tag := range []string{
		`<link rel="manifest" href="/pwa/manifest.webmanifest">`,
		`<link rel="apple-touch-icon" href="/pwa/icons/apple-touch-icon.png">`,
		`<meta name="theme-color" content="#014463">`,
		`<link rel="icon" type="image/png" sizes="192x192" href="/pwa/icons/chef-hat-192.png">`,
	} {
		if !strings.Contains(body.String(), tag) {
			t.Errorf("install metadata missing %q: %s", tag, body.String())
		}
	}
}

func TestRatingRouteRejectsCrossOriginBeforeGraphQL(t *testing.T) {
	var calls atomic.Int32
	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		calls.Add(1)
		var request struct {
			OperationName string
			Variables     struct {
				ID     string `json:"id"`
				Rating int    `json:"rating"`
			}
		}
		if err := json.NewDecoder(r.Body).Decode(&request); err != nil {
			t.Error(err)
			w.WriteHeader(http.StatusBadRequest)
			return
		}
		if request.OperationName != "RateRecipe" || request.Variables.ID != "42" || request.Variables.Rating != 5 ||
			r.Header.Get("Authorization") != "Bearer member-token" || r.Header.Get("Origin") != "http://traefik" {
			t.Errorf("unexpected rating mutation or forwarded identity: %+v", request)
		}
		w.Header().Set("Content-Type", "application/json")
		_, _ = io.WriteString(w, `{"data":{"rate":{"recipeId":"42","average":5,"count":1,"myRating":5}}}`)
	}))
	defer upstream.Close()
	cache, err := newPageCache(t.TempDir(), cacheTTL, cacheMaxBytes, nil)
	if err != nil {
		t.Fatal(err)
	}
	handler := newHandlerWithEndpoint(graphql.NewClient(upstream.URL, upstream.Client()), cache, upstream.URL)
	for _, identity := range []struct {
		name          string
		authorization string
	}{
		{name: "anonymous"},
		{name: "member", authorization: "Bearer member-token"},
		{name: "owner", authorization: "Bearer owner-token"},
	} {
		t.Run(identity.name, func(t *testing.T) {
			request := httptest.NewRequest(http.MethodPost, "/recipe/42/rate", strings.NewReader("rating=1"))
			request.Header.Set("Content-Type", "application/x-www-form-urlencoded")
			request.Header.Set("Origin", "https://attacker.test")
			if identity.authorization != "" {
				request.Header.Set("Authorization", identity.authorization)
			}
			response := httptest.NewRecorder()
			handler.ServeHTTP(response, request)
			if response.Code != http.StatusForbidden {
				t.Fatalf("cross-origin rating status = %d, want 403", response.Code)
			}
			if calls.Load() != 0 {
				t.Fatal("rejected rating reached GraphQL and could change stored data")
			}
		})
	}

	request := httptest.NewRequest(http.MethodPost, "/recipe/42/rate", strings.NewReader("rating=5"))
	request.Header.Set("Content-Type", "application/x-www-form-urlencoded")
	request.Header.Set("Origin", "http://example.com")
	request.Header.Set("Authorization", "Bearer member-token")
	response := httptest.NewRecorder()
	handler.ServeHTTP(response, request)
	if response.Code != http.StatusOK || calls.Load() != 1 ||
		!strings.Contains(response.Body.String(), `my-rating="5"`) ||
		!strings.Contains(response.Body.String(), "data-rating-saved") {
		t.Fatalf("same-origin member rating failed: status=%d calls=%d body=%s", response.Code, calls.Load(), response.Body.String())
	}
}

func TestRatingWithTestingCookieRequiresSameOrigin(t *testing.T) {
	var calls atomic.Int32
	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		calls.Add(1)
		if r.Header.Get("Cookie") != "recipe_db_test_auth=member" ||
			r.Header.Get("Authorization") != "" || r.Header.Get("Origin") != "http://traefik" ||
			r.Header.Get("X-Auth-Request-Email") != "" {
			t.Error("rating mutation received unexpected credentials or identity")
		}
		w.Header().Set("Content-Type", "application/json")
		_, _ = io.WriteString(w, `{"data":{"rate":{"recipeId":"42","average":5,"count":1,"myRating":5}}}`)
	}))
	defer upstream.Close()
	cache := testCache(t, nil)
	handler := newHandlerWithEndpoint(nil, cache, upstream.URL)
	for _, origin := range []string{"", "http://attacker.example", "http://example.com"} {
		request := httptest.NewRequest(http.MethodPost, "/recipe/42/rate", strings.NewReader("rating=5"))
		request.Header.Set("Content-Type", "application/x-www-form-urlencoded")
		request.Header.Set("Cookie", "recipe_db_test_auth=member; unrelated=ignored")
		request.Header.Set("X-Auth-Request-Email", "spoof@example.test")
		if origin != "" {
			request.Header.Set("Origin", origin)
		}
		response := httptest.NewRecorder()
		handler.ServeHTTP(response, request)
		if origin != "http://example.com" {
			if response.Code != http.StatusForbidden || calls.Load() != 0 {
				t.Fatalf("cross-origin cookie rating reached GraphQL: status=%d calls=%d", response.Code, calls.Load())
			}
		} else if response.Code != http.StatusOK || calls.Load() != 1 {
			t.Fatalf("same-origin cookie rating failed: status=%d calls=%d", response.Code, calls.Load())
		}
	}
}

func TestDetailHTTPAndLiveWidgets(t *testing.T) {
	const imageURL = "https://cdn.example.test/opaque/full-token.png?signature=abc&version=two"
	const thumbURL = "/assets/unrelated/thumb-token.png?rev=opaque&size=small"
	var recipeCalls atomic.Int32
	var version atomic.Int32
	var deleted, ratingsOffline, imagesOffline, malformedImages, editOnline atomic.Bool
	var hasImage atomic.Bool
	var tagsOffline atomic.Bool
	var inspirationsOnline, hasInspirations atomic.Bool
	var canRate atomic.Bool
	var maintenance atomic.Bool
	var imageEditOnline atomic.Bool
	var imagesOnline atomic.Bool
	canRate.Store(true)
	hasImage.Store(true)
	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		var request struct{ OperationName string }
		if err := json.NewDecoder(r.Body).Decode(&request); err != nil {
			t.Error(err)
			w.WriteHeader(http.StatusBadRequest)
			return
		}
		var data any
		switch request.OperationName {
		case "BrowseSearch":
			_ = json.NewEncoder(w).Encode(map[string]any{"errors": []any{map[string]any{
				"message": "search unavailable", "path": []any{"searchRecipes"},
				"extensions": map[string]any{"code": "service-unavailable", "status": 503, "service": "search"},
			}}})
			return
		case "BrowseControls":
			data = map[string]any{
				"maintenance":      maintenance.Load(),
				"myCapabilities":   map[string]any{"role": "owner", "canManageRecipes": editOnline.Load(), "canManageImages": false},
				"recipeEditOnline": editOnline.Load(),
			}
		case "Overview":
			data = map[string]any{
				"recipes": []any{map[string]any{
					"id": "42", "name": "Original",
					"tags":  []any{},
					"image": map[string]any{"url": imageURL, "thumbUrl": thumbURL},
				}},
				"ratingsOnline": false, "recipeEditOnline": false,
			}
		case "RecipeById":
			recipeCalls.Add(1)
			if r.Header.Get("Authorization") != "" || r.Header.Get("Cookie") != "" ||
				r.Header.Get("X-Auth-Request-Email") != "" {
				t.Error("public cache fill forwarded request credentials or identity")
			}
			var recipe any
			if !deleted.Load() {
				var rating any = map[string]any{"recipeId": "42", "average": 4, "count": 2}
				if ratingsOffline.Load() {
					rating = nil
				}
				var image any
				var images any = []any{
					map[string]any{"id": "default-image-id", "url": imageURL},
					map[string]any{"id": "older-image-id", "url": "https://cdn.example.test/opaque/older.png"},
				}
				if hasImage.Load() {
					image = map[string]any{"url": imageURL, "thumbUrl": thumbURL}
				} else {
					images = []any{}
				}
				if imagesOffline.Load() {
					image = nil
					images = nil
				} else if malformedImages.Load() {
					images = nil
				}
				name := "Original"
				if version.Load() > 0 {
					name = "Updated"
				}
				recipe = map[string]any{
					"id": "42", "name": name, "method": "Cook", "ingredients": []any{
						map[string]any{"name": "Rice", "amount": "200", "unit": "g"},
					},
					"tags":      []any{},
					"createdAt": "2020-01-01T00:00:00.123456Z", "updatedAt": "2020-01-01T00:00:00.123456Z",
					"rating": rating, "image": image, "images": images,
				}
				if tagsOffline.Load() {
					recipe.(map[string]any)["tags"] = nil
				}
			}
			data = map[string]any{"recipe": recipe, "tagCategories": []any{}}
		case "RecipeControls":
			data = map[string]any{
				"maintenance":      maintenance.Load(),
				"myCapabilities":   map[string]any{"role": "owner", "canManageRecipes": editOnline.Load(), "canManageImages": imageEditOnline.Load()},
				"recipeEditOnline": editOnline.Load(), "imagesOnline": imagesOnline.Load(), "imageEditOnline": imageEditOnline.Load(),
			}
		case "RatingCapabilities":
			data = map[string]any{
				"maintenance":    maintenance.Load(),
				"myCapabilities": map[string]any{"role": "member", "canRate": canRate.Load()},
				"rating":         map[string]any{"recipeId": "42", "average": 5, "count": 3},
			}
		case "RecipeRating":
			data = map[string]any{
				"myCapabilities": map[string]any{"role": "member", "canRate": true},
				"recipe":         map[string]any{"id": "42", "rating": map[string]any{"recipeId": "42", "average": 5, "count": 3, "myRating": 3}},
			}
		case "RecipeInspirations":
			var recipe any
			if !deleted.Load() {
				inspirations := []any{}
				if hasInspirations.Load() {
					inspirations = append(inspirations, map[string]any{"url": "https://example.com/recipe"})
				}
				recipe = map[string]any{"id": "42", "inspirations": inspirations}
			}
			data = map[string]any{"recipe": recipe, "inspirationsOnline": inspirationsOnline.Load()}
		case "RateRecipe":
			if maintenance.Load() {
				data = map[string]any{"rate": nil}
			} else {
				data = map[string]any{"rate": map[string]any{"recipeId": "42", "average": 5, "count": 3, "myRating": 5}}
				version.Add(1)
			}
		default:
			t.Errorf("unexpected operation: %s", request.OperationName)
		}
		response := map[string]any{"data": data}
		var errors []any
		if request.OperationName == "RecipeById" && ratingsOffline.Load() {
			errors = append(errors, map[string]any{
				"message": "ratings unavailable",
				"path":    []any{"recipe", "rating"},
				"extensions": map[string]any{
					"code": "service-unavailable", "status": 503, "service": "ratings",
				},
			})
		}
		if request.OperationName == "RecipeById" && imagesOffline.Load() {
			errors = append(errors, map[string]any{
				"message": "images unavailable",
				"path":    []any{"recipe", "image"},
				"extensions": map[string]any{
					"code": "service-unavailable", "status": 503, "service": "images",
				},
			}, map[string]any{
				"message": "image collection unavailable",
				"path":    []any{"recipe", "images"},
				"extensions": map[string]any{
					"code": "service-unavailable", "status": 503, "service": "images",
				},
			})
		}
		if request.OperationName == "RecipeById" && tagsOffline.Load() {
			errors = append(errors, map[string]any{
				"message": "tags unavailable",
				"path":    []any{"recipe", "tags"},
				"extensions": map[string]any{
					"code": "service-unavailable", "status": 503, "service": "tags",
				},
			})
		}
		if request.OperationName == "RateRecipe" && maintenance.Load() {
			errors = append(errors, map[string]any{
				"message": "maintenance active",
				"path":    []any{"rate"},
				"extensions": map[string]any{
					"code": "maintenance-mode", "status": 503,
				},
			})
		}
		if len(errors) > 0 {
			response["errors"] = errors
		}
		if err := json.NewEncoder(w).Encode(response); err != nil {
			t.Error(err)
		}
	}))
	defer upstream.Close()
	client := graphql.NewClient(upstream.URL, upstream.Client())
	t.Setenv("PUBLIC_ORIGIN", "https://recipes.example.test")
	c := testCache(t, func(ctx context.Context, id string) ([]byte, error) { return renderRecipe(ctx, client, id) })
	handler := newHandlerWithEndpoint(client, c, upstream.URL)
	request := func(method, path, etag string) *httptest.ResponseRecorder {
		t.Helper()
		form := url.Values{"rating": {"5"}}.Encode()
		r := httptest.NewRequest(method, path, strings.NewReader(form))
		r.Header.Set("Content-Type", "application/x-www-form-urlencoded")
		r.Header.Set("If-None-Match", etag)
		if method == "POST" {
			r.Header.Set("Origin", "http://example.com")
			r.Header.Set("HX-Request", "true")
		}
		if strings.Contains(path, "variant=2") {
			r.Header.Set("HX-Request", "true")
		}
		if strings.Contains(path, "variant=1") {
			r.Header.Set("Cookie", "recipe_db_test_auth=owner; _oauth2_proxy=session")
			r.Header.Set("Authorization", "******")
			r.Header.Set("X-Auth-Request-Email", "spoof@example.test")
		} else if strings.Contains(path, "variant=2") {
			r.Header.Set("Cookie", "recipe_db_test_auth=member")
		}
		w := httptest.NewRecorder()
		handler.ServeHTTP(w, r)
		return w
	}
	overview := request("GET", "/", "")
	if overview.Code != 200 || !strings.Contains(html.UnescapeString(overview.Body.String()), `src="`+thumbURL+`"`) {
		t.Fatalf("overview did not preserve opaque backend thumbnail URL: %d %s", overview.Code, overview.Body.String())
	}
	overviewBody := overview.Body.String()
	if results := strings.Index(overviewBody, `id="browse-results"`); results < 0 ||
		strings.Index(overviewBody, `hx-get="/controls"`) < results {
		t.Fatal("add-recipe control placeholder must follow the recipe results")
	}
	if !strings.Contains(overviewBody, `<header-component hx-get="/identity"`) ||
		strings.Contains(overviewBody, "auth-role") || strings.Contains(overviewBody, "auth-email") ||
		strings.Contains(overviewBody, `id="browse-identity"`) {
		t.Fatal("public layout must load identity into the header separately")
	}
	first := request("GET", "/recipe/42?variant=1", "")
	if first.Code != 200 || !strings.Contains(first.Body.String(), "Original") {
		t.Fatalf("detail failed: %d %s", first.Code, first.Body.String())
	}
	pageHTML := first.Body.String()
	if strings.Contains(pageHTML, "auth-email") {
		t.Fatal("cached recipe HTML must not include the current user's email")
	}
	if strings.Contains(pageHTML, "maintenance") || strings.Contains(pageHTML, maintenanceMessage) {
		t.Fatal("cached recipe HTML must not contain maintenance state")
	}
	for _, markup := range []string{
		`itemscope itemtype="https://schema.org/Recipe"`,
		`<h1 itemprop="name">Original</h1>`,
		`itemprop="recipeIngredient"`,
		`Rice`,
		`itemprop="recipeInstructions"`,
		`Cook`,
		`itemprop="image"`,
		`itemtype="https://schema.org/AggregateRating"`,
		`itemprop="ratingValue" content="4"`,
		`itemprop="ratingCount" content="2"`,
		`url=https%3A%2F%2Frecipes.example.test%2Frecipe%2F42`,
	} {
		if !strings.Contains(pageHTML, markup) {
			t.Fatalf("anonymous server-rendered detail lacks recipe markup: %s", markup)
		}
	}
	if !strings.Contains(html.UnescapeString(pageHTML), `src="`+imageURL+`"`) {
		t.Fatal("detail did not preserve opaque backend image URL")
	}
	if !strings.Contains(pageHTML, `data-image-id="default-image-id"`) ||
		!strings.Contains(pageHTML, `data-image-id="older-image-id"`) ||
		strings.Index(pageHTML, `data-image-id="default-image-id"`) > strings.Index(pageHTML, `data-image-id="older-image-id"`) {
		t.Fatal("detail did not render the ordered image collection with its backend identities")
	}
	if !strings.Contains(pageHTML, "Zuletzt aktualisiert: vor langer Zeit") {
		t.Fatal("recipe update time must be displayed in German")
	}
	for _, markup := range []string{
		`<title>Original | RezeptDB</title>`,
		`property="og:title" content="Original"`,
		`property="og:type" content="article"`,
		`property="og:image" content="https://cdn.example.test/opaque/full-token.png?signature=abc&amp;version=two"`,
		`property="og:url" content="https://recipes.example.test/recipe/42"`,
		`property="og:description" content="` + siteDescription + `"`,
		`name="description" content="` + siteDescription + `"`,
	} {
		if !strings.Contains(pageHTML, markup) {
			t.Errorf("recipe Open Graph metadata missing %q", markup)
		}
	}
	if strings.Contains(pageHTML, "<h2>Inspirationen</h2>") {
		t.Fatal("shared page must not contain the lazy inspirations heading")
	}
	if !strings.Contains(pageHTML, "/recipe/42/controls") || !strings.Contains(pageHTML, "/recipe/42/inspirations") ||
		strings.Contains(pageHTML, "Rezept bearbeiten") || !strings.Contains(html.UnescapeString(pageHTML), imageURL) ||
		!strings.Contains(pageHTML, "aggregateRating") || strings.Contains(pageHTML, `value="test"`) {
		t.Fatal("shared page does not separate live content or contains user data")
	}
	if !strings.Contains(pageHTML, `hx-get="/recipe/42/tags"`) ||
		strings.Contains(pageHTML, "Tags bearbeiten") || strings.Contains(pageHTML, "data-tag-remove") ||
		strings.Contains(pageHTML, "hx-post") {
		t.Fatal("cached recipe HTML must contain only read-only tag markup and the live tag-fragment placeholder")
	}
	etag := first.Header().Get("ETag")
	if etag == "" || first.Header().Get("Cache-Control") != "private, no-store" {
		t.Fatal("missing browser revalidation headers")
	}
	if second := request("GET", "/recipe/42?variant=2", "W/"+etag); second.Code != 304 || second.Body.Len() != 0 {
		t.Fatal("valid cached page did not revalidate")
	}
	if head := request("HEAD", "/recipe/42", ""); head.Code != 200 || head.Body.Len() != 0 {
		t.Fatal("HEAD response must not include HTML")
	}
	if recipeCalls.Load() != 1 {
		t.Fatal("cache hit queried GraphQL")
	}
	for _, online := range []bool{false, true, false} {
		editOnline.Store(online)
		widget := request("GET", "/controls", "")
		body := widget.Body.String()
		if widget.Code != 200 || strings.Contains(body, `data-add-recipe`) != online ||
			strings.Contains(body, `role="button"`) != online ||
			strings.Contains(body, `class="outline pointer-events-auto mr-2"`) != online ||
			!strings.Contains(body, `class="sticky bottom-0 z-10 flex justify-end pb-3 pointer-events-none"`) ||
			strings.Contains(body, "Rezept hinzufügen") != online ||
			widget.Header().Get("Cache-Control") != "no-store" {
			t.Fatalf("add-recipe control placement or permission gating is incorrect: %s", body)
		}
	}
	editOnline.Store(true)
	imageEditOnline.Store(true)
	imagesOnline.Store(true)
	editableControls := request("GET", "/recipe/42/controls", "")
	if editableControls.Code != http.StatusOK ||
		!strings.Contains(editableControls.Body.String(), "Rezept bearbeiten") ||
		!strings.Contains(editableControls.Body.String(), "Bilder bearbeiten") {
		t.Fatalf("available role-based editor controls changed outside maintenance: %s", editableControls.Body.String())
	}
	maintenance.Store(true)
	if err := c.invalidate("42"); err != nil {
		t.Fatal(err)
	}
	freshDuringMaintenance := request("GET", "/recipe/42?maintenance-fresh=true", "")
	if freshDuringMaintenance.Code != http.StatusOK ||
		strings.Contains(freshDuringMaintenance.Body.String(), "maintenance") ||
		strings.Contains(freshDuringMaintenance.Body.String(), maintenanceMessage) ||
		recipeCalls.Load() != 2 {
		t.Fatalf("fresh recipe HTML must not capture maintenance state: %d %s", freshDuringMaintenance.Code, freshDuringMaintenance.Body.String())
	}
	maintenanceControls := request("GET", "/controls", "")
	if maintenanceControls.Code != http.StatusOK ||
		strings.Contains(maintenanceControls.Body.String(), "Rezept hinzufügen") ||
		strings.Contains(maintenanceControls.Body.String(), `data-add-recipe`) {
		t.Fatalf("maintenance must hide add-recipe controls: %s", maintenanceControls.Body.String())
	}
	maintenanceEditControls := request("GET", "/recipe/42/controls", "")
	if maintenanceEditControls.Code != http.StatusOK ||
		strings.Contains(maintenanceEditControls.Body.String(), "Rezept bearbeiten") ||
		strings.Contains(maintenanceEditControls.Body.String(), "Bilder bearbeiten") {
		t.Fatalf("maintenance must hide recipe and image editor links: %s", maintenanceEditControls.Body.String())
	}
	maintenanceRating := request("GET", "/recipe/42/rating", "")
	if body := maintenanceRating.Body.String(); maintenanceRating.Code != http.StatusOK ||
		!strings.Contains(body, `rating="5"`) || strings.Contains(body, "hx-post") ||
		strings.Contains(body, "data-rating-saved") {
		t.Fatalf("maintenance must preserve aggregate ratings without rating controls: %s", body)
	}
	interruptedRating := request("POST", "/recipe/42/rate", "")
	if interruptedRating.Code != http.StatusServiceUnavailable ||
		!strings.Contains(interruptedRating.Body.String(), maintenanceMessage) ||
		strings.Contains(interruptedRating.Body.String(), "Bewertung konnte derzeit nicht gespeichert werden") ||
		interruptedRating.Header().Get("X-Browse-Full-Page-Error") != "true" ||
		interruptedRating.Header().Get("HX-Retarget") != "main" ||
		interruptedRating.Header().Get("HX-Reswap") != "innerHTML" ||
		interruptedRating.Header().Get("HX-Reselect") != "main > *" {
		t.Fatalf("maintenance-mode rating error was not explained: %d %s", interruptedRating.Code, interruptedRating.Body.String())
	}
	maintenance.Store(false)
	imageEditOnline.Store(false)
	imagesOnline.Store(false)
	for _, tc := range []struct {
		name                             string
		online, hasLinks, missing, shown bool
	}{
		{name: "offline without links"},
		{name: "online without links", online: true},
		{name: "online with links", online: true, hasLinks: true, shown: true},
		{name: "offline with links", hasLinks: true},
		{name: "missing recipe", online: true, hasLinks: true, missing: true},
	} {
		t.Run(tc.name, func(t *testing.T) {
			inspirationsOnline.Store(tc.online)
			hasInspirations.Store(tc.hasLinks)
			deleted.Store(tc.missing)
			widget := request("GET", "/recipe/42/inspirations", "")
			if widget.Code != 200 || widget.Header().Get("Cache-Control") != "no-store" {
				t.Fatal("inspirations must stay uncached")
			}
			body := widget.Body.String()
			if tc.shown {
				if !strings.Contains(body, "<section>") || !strings.Contains(body, "<h2>Inspirationen</h2>") ||
					!strings.Contains(body, `href="https://example.com/recipe"`) {
					t.Fatalf("missing inspirations section or link: %s", body)
				}
			} else if strings.TrimSpace(body) != "" {
				t.Fatalf("hidden inspirations must return no section: %s", body)
			}
		})
	}
	deleted.Store(false)
	ratingWidget := request("GET", "/recipe/42/rating", "")
	if body := ratingWidget.Body.String(); ratingWidget.Code != http.StatusOK ||
		strings.Count(body, "<rating-component") != 1 ||
		!strings.Contains(body, `rating="5"`) || !strings.Contains(body, `my-rating="3"`) ||
		strings.Contains(body, "Deine Bewertung") || strings.Contains(body, "data-rating-saved") ||
		!strings.Contains(body, `hx-target="#recipe-rating-42"`) {
		t.Fatalf("personalized rating must combine public and own values in one widget: %s", body)
	}
	canRate.Store(false)
	publicRating := request("GET", "/recipe/42/rating", "")
	if body := publicRating.Body.String(); publicRating.Code != http.StatusOK ||
		strings.Count(body, "<rating-component") != 1 || !strings.Contains(body, `rating="5"`) ||
		strings.Contains(body, "my-rating") || strings.Contains(body, "hx-post") || strings.Contains(body, "data-rating-saved") {
		t.Fatalf("public rating must retain one non-editable aggregate widget: %s", body)
	}
	canRate.Store(true)
	if health := request("GET", "/health", ""); health.Code != 200 || health.Header().Get("Cache-Control") != "no-store" {
		t.Fatal("health check must stay uncached")
	}
	if rating := request("POST", "/recipe/42/rate", ""); rating.Code != 200 || rating.Header().Get("Cache-Control") != "no-store" ||
		!strings.Contains(rating.Body.String(), "data-rating-saved") {
		t.Fatal("rating submission failed")
	}
	updated := request("GET", "/recipe/42", etag)
	if updated.Code != 200 || !strings.Contains(updated.Body.String(), "Updated") || updated.Header().Get("ETag") == etag ||
		recipeCalls.Load() != 3 {
		t.Fatal("local mutation did not invalidate detail variants")
	}
	for _, path := range []string{"/recipe/42?variant=1", "/recipe/42?variant=2"} {
		page := request("GET", path, etag)
		if page.Code != 200 || !strings.Contains(page.Body.String(), "Updated") || recipeCalls.Load() != 3 {
			t.Fatal("query/HTMX variant retained invalidated HTML")
		}
	}
	for _, offline := range []*atomic.Bool{&ratingsOffline, &imagesOffline} {
		if err := c.invalidate("42"); err != nil {
			t.Fatal(err)
		}
		offline.Store(true)
		page := request("GET", "/recipe/42", etag)
		if page.Code != http.StatusOK || page.Header().Get("Cache-Control") != "no-store" ||
			page.Header().Get("ETag") != "" || !strings.Contains(page.Body.String(), "Updated") {
			t.Fatalf("optional outage did not preserve uncached recipe data: %d %v %s", page.Code, page.Header(), page.Body.String())
		}
		head := request("HEAD", "/recipe/42", etag)
		if head.Code != http.StatusOK || head.Header().Get("Cache-Control") != "no-store" ||
			head.Header().Get("ETag") != "" || head.Body.Len() != 0 {
			t.Fatalf("optional outage HEAD response was not uncached: %d %v", head.Code, head.Header())
		}
		offline.Store(false)
		if page := request("GET", "/recipe/42", ""); page.Code != 200 {
			t.Fatal("recovery failed")
		}
	}
	if err := c.invalidate("42"); err != nil {
		t.Fatal(err)
	}
	tagsOffline.Store(true)
	callsBeforeDegraded := recipeCalls.Load()
	degraded := request("GET", "/recipe/42", etag)
	if degraded.Code != http.StatusOK || degraded.Header().Get("Cache-Control") != "no-store" ||
		degraded.Header().Get("ETag") != "" || strings.Contains(degraded.Body.String(), "Tags nicht verfügbar") ||
		strings.Contains(degraded.Body.String(), "recipe-tag--") ||
		!strings.Contains(degraded.Body.String(), "Updated") || recipeCalls.Load() != callsBeforeDegraded+1 {
		t.Fatalf("partial tag failure did not preserve the detail without caching: %d %v %s", degraded.Code, degraded.Header(), degraded.Body.String())
	}
	if next := request("GET", "/recipe/42", ""); next.Code != http.StatusOK ||
		recipeCalls.Load() != callsBeforeDegraded+2 {
		t.Fatal("tag-degraded HTML was inserted into the shared cache")
	}
	tagsOffline.Store(false)
	if recovered := request("GET", "/recipe/42", ""); recovered.Code != http.StatusOK ||
		recovered.Header().Get("ETag") == "" || recipeCalls.Load() != callsBeforeDegraded+3 {
		t.Fatal("tag display did not recover to cacheable HTML")
	}
	malformedImages.Store(true)
	if err := c.invalidate("42"); err != nil {
		t.Fatal(err)
	}
	malformedCollection := request("GET", "/recipe/42", "")
	if malformedCollection.Code != http.StatusInternalServerError ||
		strings.Contains(malformedCollection.Body.String(), "recipe-image-frame") {
		t.Fatalf("a null collection without an outage error must not render as a successful empty collection: %d %s", malformedCollection.Code, malformedCollection.Body.String())
	}
	malformedImages.Store(false)
	hasImage.Store(false)
	if err := c.invalidate("42"); err != nil {
		t.Fatal(err)
	}
	imageMissing := request("GET", "/recipe/42", "")
	if imageMissing.Code != http.StatusOK ||
		!strings.Contains(imageMissing.Body.String(), `property="og:image" content="https://recipes.example.test/design/og-image.svg"`) {
		t.Fatalf("missing recipe image did not use the site fallback: %s", imageMissing.Body.String())
	}
	if err := c.invalidate("42"); err != nil {
		t.Fatal(err)
	}
	hasImage.Store(true)
	deleted.Store(true)
	if err := c.invalidate("42"); err != nil {
		t.Fatal(err)
	}
	for _, method := range []string{"GET", "HEAD"} {
		page := request(method, "/recipe/42", etag)
		assertStyledErrorPage(t, page, http.StatusNotFound, "Rezept nicht gefunden | RezeptDB", "Rezept nicht gefunden.", method == "HEAD")
	}
}
