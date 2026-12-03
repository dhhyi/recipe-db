package main

import (
	"context"
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/Khan/genqlient/graphql"
)

func TestMockSessionPropagationAndModeGate(t *testing.T) {
	for _, mode := range []string{"testing", "production", "backup", ""} {
		t.Run("mode="+mode, func(t *testing.T) {
			t.Setenv("MODE", mode)
			var mu sync.Mutex
			operations := map[string]int{}
			upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				var request struct{ OperationName string }
				if err := json.NewDecoder(r.Body).Decode(&request); err != nil {
					t.Error(err)
					return
				}
				mu.Lock()
				operations[request.OperationName]++
				mu.Unlock()
				public := request.OperationName == "BrowseServices" || request.OperationName == "BrowseSearch" ||
					request.OperationName == "RecipeById" || request.OperationName == "RecipeInspirations"
				wantCookie := ""
				if mode == "testing" {
					wantCookie = "recipe_db_mock_session=session-1"
				}
				if got := r.Header.Get("Cookie"); got != wantCookie {
					t.Errorf("%s cookie = %q, want %q", request.OperationName, got, wantCookie)
				}
				wantAuth := "******"
				if public {
					wantAuth = ""
				}
				if got := r.Header.Get("Authorization"); got != wantAuth {
					t.Errorf("%s authorization = %q, want %q", request.OperationName, got, wantAuth)
				}
				if r.Header.Get("X-Auth-Request-Email") != "" {
					t.Error("untrusted identity forwarded")
				}
				var data any
				switch request.OperationName {
				case "BrowseServices":
					data = map[string]any{"searchOnline": true, "ratingsOnline": true}
				case "BrowseSearch":
					data = map[string]any{"searchRecipes": map[string]any{"recipes": []any{}, "found": 0, "page": 1, "perPage": 24}}
				case "RecipeById":
					data = map[string]any{"recipe": mockRecipe("Fixture"), "tagCategories": []any{}}
				case "RecipeInspirations":
					data = map[string]any{"recipe": map[string]any{"id": "42", "inspirations": []any{}}, "inspirationsOnline": true}
				case "BrowseIdentity":
					data = map[string]any{"myCapabilities": map[string]any{"role": "member"}}
				case "BrowseControls":
					data = map[string]any{"myCapabilities": map[string]any{"role": "member"}}
				case "RecipeControls":
					data = map[string]any{"myCapabilities": map[string]any{"role": "member"}}
				case "RatingCapabilities":
					data = map[string]any{"myCapabilities": map[string]any{"role": "member", "canRate": true}, "rating": map[string]any{"recipeId": "42", "average": 5, "count": 1}}
				case "RecipeRating":
					data = map[string]any{"myCapabilities": map[string]any{"role": "member", "canRate": true}, "recipe": map[string]any{"id": "42", "rating": map[string]any{"recipeId": "42", "average": 5, "count": 1, "myRating": 5}}}
				case "SimilarRecipeIds":
					data = map[string]any{"similarRecipeIds": []any{}}
				case "RecipeTags":
					data = map[string]any{"myCapabilities": map[string]any{"role": "member"}, "tagCategories": []any{}, "recipe": map[string]any{"id": "42", "tags": []any{}}}
				default:
					t.Errorf("unexpected operation %s", request.OperationName)
				}
				_ = json.NewEncoder(w).Encode(map[string]any{"data": data})
			}))
			defer upstream.Close()
			client := graphql.NewClient(upstream.URL, upstream.Client())
			cache := testCache(t, func(ctx context.Context, id string) ([]byte, error) {
				return renderRecipe(ctx, client, id)
			})
			handler := newHandlerWithEndpoint(client, cache, upstream.URL)
			for _, path := range []string{"/?q=soup", "/recipe/42", "/recipe/42/inspirations", "/identity", "/controls", "/recipe/42/controls", "/recipe/42/rating", "/recipe/42/similar", "/recipe/42/tags"} {
				r := httptest.NewRequest("GET", path, nil)
				r.Header.Set("Authorization", "******")
				r.Header.Set("Cookie", "other=private; _oauth2_proxy=private; recipe_db_mock_session=session-1; recipe_db_test_auth=private")
				r.Header.Set("X-Auth-Request-Email", "spoof")
				w := httptest.NewRecorder()
				handler.ServeHTTP(w, r)
				if w.Code != http.StatusOK {
					t.Errorf("%s: status=%d body=%s", path, w.Code, w.Body.String())
				}
			}
			for _, operation := range []string{"BrowseServices", "BrowseSearch", "RecipeById", "RecipeInspirations", "BrowseIdentity", "BrowseControls", "RecipeControls", "RatingCapabilities", "RecipeRating", "SimilarRecipeIds", "RecipeTags"} {
				if operations[operation] != 1 {
					t.Errorf("%s calls = %d, want 1", operation, operations[operation])
				}
			}
		})
	}
}

func mockRecipe(name string) map[string]any {
	return map[string]any{
		"id": "42", "name": name, "method": "Cook", "ingredients": []any{}, "tags": []any{},
		"createdAt": "2020-01-01T00:00:00Z", "updatedAt": "2020-01-01T00:00:00Z",
		"rating": map[string]any{"recipeId": "42", "average": 5, "count": 1}, "images": []any{},
	}
}

func TestTestingCacheBypassConcurrentSessionsAndExistingCache(t *testing.T) {
	t.Setenv("MODE", "testing")
	var calls atomic.Int32
	started := make(chan string, 2)
	release := make(chan struct{})
	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		var request struct{ OperationName string }
		_ = json.NewDecoder(r.Body).Decode(&request)
		calls.Add(1)
		name := "cached"
		if cookie, err := r.Cookie("recipe_db_mock_session"); err == nil {
			name = cookie.Value
			started <- name
			<-release
		}
		_ = json.NewEncoder(w).Encode(map[string]any{"data": map[string]any{"recipe": mockRecipe(name), "tagCategories": []any{}}})
	}))
	defer upstream.Close()
	client := graphql.NewClient(upstream.URL, upstream.Client())
	cache := testCache(t, func(ctx context.Context, id string) ([]byte, error) {
		return renderRecipe(ctx, client, id)
	})
	handler := newHandlerWithEndpoint(client, cache, upstream.URL)
	request := func(session, control string) *httptest.ResponseRecorder {
		r := httptest.NewRequest("GET", "/recipe/42", nil)
		if session != "" {
			r.Header.Set("Cookie", "recipe_db_mock_session="+session)
			r.Header.Set("Authorization", "******")
		}
		if control != "" {
			r.Header.Set("Cache-Control", control)
		}
		w := httptest.NewRecorder()
		handler.ServeHTTP(w, r)
		return w
	}
	if w := request("", ""); w.Code != 200 || !strings.Contains(w.Body.String(), "cached") {
		t.Fatal("failed to populate cache")
	}
	type result struct {
		session  string
		response *httptest.ResponseRecorder
	}
	results := make(chan result, 2)
	for _, session := range []string{"session-one", "session-two"} {
		go func() {
			results <- result{session, request(session, "max-age=0, NO-CACHE, no-store")}
		}()
	}
	for range 2 {
		select {
		case <-started:
		case <-time.After(5 * time.Second):
			close(release)
			t.Fatal("bypassed requests shared an in-flight render or read the cache")
		}
	}
	close(release)
	for range 2 {
		got := <-results
		w := got.response
		if w.Code != 200 {
			t.Fatalf("bypass response status=%d", w.Code)
		}
		if !strings.Contains(w.Body.String(), "<h1 itemprop=\"name\">"+got.session+"</h1>") {
			t.Errorf("session %q received another session's response", got.session)
		}
	}
	if w := request("", ""); w.Code != 200 || !strings.Contains(w.Body.String(), "cached") || calls.Load() != 3 {
		t.Fatalf("bypass changed existing cached page or call count: %d", calls.Load())
	}
	if err := cache.invalidate("42"); err != nil {
		t.Fatal(err)
	}
	if w := request("", ""); w.Code != 200 || calls.Load() != 4 {
		t.Fatal("ordinary request did not repopulate cache")
	}
}

func TestTestingCacheBypassDoesNotPopulateEmptyCache(t *testing.T) {
	t.Setenv("MODE", "testing")
	var calls atomic.Int32
	cache := testCache(t, func(context.Context, string) ([]byte, error) {
		return []byte(fmt.Sprintf("render-%d", calls.Add(1))), nil
	})
	handler := newHandlerWithEndpoint(nil, cache, "")
	request := func(control string) *httptest.ResponseRecorder {
		r := httptest.NewRequest("GET", "/recipe/42", nil)
		r.Header.Set("Cache-Control", control)
		w := httptest.NewRecorder()
		handler.ServeHTTP(w, r)
		return w
	}
	if w := request("no-store"); w.Code != 200 || w.Body.String() != "render-1" {
		t.Fatal("bypass did not render the first response")
	}
	if w := request(""); w.Code != 200 || w.Body.String() != "render-2" || calls.Load() != 2 {
		t.Fatal("ordinary request read the bypassed response from an initially empty cache")
	}
	if w := request(""); w.Code != 200 || w.Body.String() != "render-2" || calls.Load() != 2 {
		t.Fatal("ordinary request did not cache its own response")
	}
}

func TestMockSessionWithCookieAuthentication(t *testing.T) {
	for _, mode := range []string{"testing", "production", "backup", ""} {
		t.Run("mode="+mode, func(t *testing.T) {
			t.Setenv("MODE", mode)
			var calls atomic.Int32
			upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				calls.Add(1)
				var request struct{ OperationName string }
				if err := json.NewDecoder(r.Body).Decode(&request); err != nil {
					t.Error(err)
					return
				}
				if r.Header.Get("Authorization") != "" {
					t.Error("unexpected authorization")
				}
				wantCookie := "_oauth2_proxy=session; _oauth2_proxy_0=chunk; recipe_db_test_auth=member"
				if request.OperationName == "RecipeInspirations" {
					wantCookie = ""
				}
				if mode == "testing" {
					if wantCookie != "" {
						wantCookie += "; "
					}
					wantCookie += "recipe_db_mock_session=mock"
				}
				if got := r.Header.Get("Cookie"); got != wantCookie {
					t.Errorf("%s cookie = %q, want %q", request.OperationName, got, wantCookie)
				}
				var data any
				switch request.OperationName {
				case "BrowseIdentity":
					data = map[string]any{"myCapabilities": map[string]any{"role": "member"}}
				case "RecipeInspirations":
					data = map[string]any{"recipe": map[string]any{"id": "42", "inspirations": []any{}}, "inspirationsOnline": true}
				default:
					t.Errorf("unexpected operation %s", request.OperationName)
				}
				_ = json.NewEncoder(w).Encode(map[string]any{"data": data})
			}))
			defer upstream.Close()
			client := graphql.NewClient(upstream.URL, upstream.Client())
			handler := newHandlerWithEndpoint(client, nil, upstream.URL)
			for _, path := range []string{"/identity", "/recipe/42/inspirations"} {
				r := httptest.NewRequest("GET", path, nil)
				r.Header.Set("Cookie", "other=private; _oauth2_proxy=session; recipe_db_mock_session=mock; _oauth2_proxy_0=chunk; recipe_db_test_auth=member")
				w := httptest.NewRecorder()
				handler.ServeHTTP(w, r)
				if w.Code != http.StatusOK {
					t.Errorf("%s: status=%d", path, w.Code)
				}
			}
			if calls.Load() != 2 {
				t.Fatalf("GraphQL calls = %d, want 2", calls.Load())
			}
		})
	}
}

func TestCacheOverrideModeAndDirectives(t *testing.T) {
	for _, tc := range []struct {
		mode, control string
		wantCalls     int32
	}{
		{"testing", "no-cache", 2},
		{"testing", "No-Store", 2},
		{"testing", "max-age=0", 1},
		{"production", "no-cache, no-store", 1},
		{"backup", "no-cache", 1},
		{"", "no-store", 1},
	} {
		t.Run(fmt.Sprintf("%s/%s", tc.mode, tc.control), func(t *testing.T) {
			t.Setenv("MODE", tc.mode)
			var calls atomic.Int32
			cache := testCache(t, func(context.Context, string) ([]byte, error) {
				return []byte(fmt.Sprintf("render-%d", calls.Add(1))), nil
			})
			handler := newHandlerWithEndpoint(nil, cache, "")
			for range 2 {
				r := httptest.NewRequest("GET", "/recipe/42", nil)
				r.Header.Add("Cache-Control", "max-age=60")
				r.Header.Add("Cache-Control", tc.control)
				w := httptest.NewRecorder()
				handler.ServeHTTP(w, r)
				if w.Code != 200 {
					t.Fatalf("response status = %d", w.Code)
				}
			}
			if got := calls.Load(); got != tc.wantCalls {
				t.Fatalf("renders = %d, want %d", got, tc.wantCalls)
			}
		})
	}
}
