package main

import (
	"context"
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"net/url"
	"strings"
	"sync"
	"testing"

	"github.com/Khan/genqlient/graphql"
)

type testTag struct {
	id       string
	category string
	name     string
}

type tagHandlerState struct {
	mu                   sync.Mutex
	assigned             []testTag
	inventory            []testTag
	searchResults        []testTag
	searchQuery          string
	searchExcludedIDs    []string
	operations           []string
	inventoryFailed      bool
	inventoryDenied      bool
	mutationFailed       bool
	failNextTags         bool
	categoriesFailed     bool
	failConfirm          bool
	tagsHTTPStatus       int
	maintenance          bool
	maintenanceWrite     bool
	maintenanceOnConfirm bool
}

func (state *tagHandlerState) graphqlHandler(w http.ResponseWriter, r *http.Request) {
	var request struct {
		OperationName string                     `json:"operationName"`
		Variables     map[string]json.RawMessage `json:"variables"`
	}
	if err := json.NewDecoder(r.Body).Decode(&request); err != nil {
		http.Error(w, "invalid graphql request", http.StatusBadRequest)
		return
	}
	state.mu.Lock()
	defer state.mu.Unlock()
	state.operations = append(state.operations, request.OperationName)
	owner := r.Header.Get("Authorization") == "******"
	capabilities := map[string]any{"role": "member", "canManageRecipes": false}
	if owner {
		capabilities = map[string]any{"role": "owner", "canManageRecipes": true}
	}
	var data map[string]any
	var response map[string]any
	switch request.OperationName {
	case "RecipeTags":
		if state.tagsHTTPStatus != 0 {
			w.WriteHeader(state.tagsHTTPStatus)
			_, _ = w.Write([]byte(`{"errors":[{"message":"access denied"}]}`))
			return
		}
		if state.categoriesFailed {
			response = map[string]any{
				"data": map[string]any{
					"maintenance": state.maintenance, "myCapabilities": capabilities,
					"tagCategories": nil, "recipe": map[string]any{"id": "42", "tags": testTagsJSON(state.assigned)},
				},
				"errors": []any{map[string]any{
					"message": "categories unavailable", "path": []any{"tagCategories"},
					"extensions": map[string]any{"code": "service-unavailable", "status": 503, "service": "tags"},
				}},
			}
		} else if state.failNextTags {
			state.failNextTags = false
			response = map[string]any{
				"data": map[string]any{
					"maintenance":    state.maintenance,
					"myCapabilities": capabilities,
					"tagCategories":  testCategoriesJSON(),
					"recipe":         map[string]any{"id": "42", "tags": nil},
				},
				"errors": []any{map[string]any{
					"message": "tags unavailable", "path": []any{"recipe", "tags"},
					"extensions": map[string]any{"code": "service-unavailable", "status": 503, "service": "tags"},
				}},
			}
		} else {
			data = map[string]any{
				"maintenance":    state.maintenance,
				"myCapabilities": capabilities,
				"tagCategories":  testCategoriesJSON(),
				"recipe":         map[string]any{"id": "42", "tags": testTagsJSON(state.assigned)},
			}
		}
	case "TagInventory", "SearchTags":
		field := "tags"
		tags := state.inventory
		if request.OperationName == "SearchTags" {
			field = "searchTags"
			tags = state.searchResults
			if err := json.Unmarshal(request.Variables["query"], &state.searchQuery); err != nil {
				http.Error(w, "invalid query", http.StatusBadRequest)
				return
			}
			if err := json.Unmarshal(request.Variables["excludedTagIds"], &state.searchExcludedIDs); err != nil || state.searchExcludedIDs == nil {
				http.Error(w, "invalid excluded tag IDs", http.StatusBadRequest)
				return
			}
		}
		if state.inventoryDenied {
			response = map[string]any{
				"data":   map[string]any{field: nil},
				"errors": []any{map[string]any{"message": "authentication required", "path": []any{field}}},
			}
		} else if state.inventoryFailed {
			response = map[string]any{
				"data":   map[string]any{field: nil},
				"errors": []any{map[string]any{"message": "tags unavailable", "path": []any{field}}},
			}
		} else {
			data = map[string]any{field: testTagsJSON(tags)}
		}
	case "AddRecipeTag":
		if state.maintenanceWrite {
			response = map[string]any{
				"data": map[string]any{"addRecipeTag": nil},
				"errors": []any{map[string]any{
					"message":    "maintenance active",
					"extensions": map[string]any{"code": "maintenance-mode", "status": 503},
				}},
			}
			break
		}
		if state.mutationFailed {
			response = map[string]any{
				"data":   map[string]any{"addRecipeTag": nil},
				"errors": []any{map[string]any{"message": "assignment unavailable", "path": []any{"addRecipeTag"}}},
			}
			break
		}
		var tagID string
		if err := json.Unmarshal(request.Variables["tagId"], &tagID); err != nil {
			http.Error(w, "invalid tag id", http.StatusBadRequest)
			return
		}
		found := false
		for _, tag := range state.inventory {
			if tag.id == tagID {
				state.assigned = append(state.assigned, tag)
				found = true
				break
			}
		}
		if !found {
			response = map[string]any{
				"data": map[string]any{"addRecipeTag": nil},
				"errors": []any{map[string]any{
					"message": "Tag not found", "path": []any{"addRecipeTag"},
					"extensions": map[string]any{"code": "tag-not-found", "status": 404},
				}},
			}
			break
		}
		if state.failConfirm {
			state.failConfirm = false
			state.failNextTags = true
			if state.maintenanceOnConfirm {
				state.maintenance = true
			}
		}
		data = map[string]any{"addRecipeTag": true}
	case "RemoveRecipeTag":
		if state.maintenanceWrite {
			response = map[string]any{
				"data": map[string]any{"removeRecipeTag": nil},
				"errors": []any{map[string]any{
					"message":    "maintenance active",
					"extensions": map[string]any{"code": "maintenance-mode", "status": 503},
				}},
			}
			break
		}
		var tagID string
		if err := json.Unmarshal(request.Variables["tagId"], &tagID); err != nil {
			http.Error(w, "invalid tag id", http.StatusBadRequest)
			return
		}
		remaining := state.assigned[:0]
		for _, tag := range state.assigned {
			if tag.id != tagID {
				remaining = append(remaining, tag)
			}
		}
		state.assigned = remaining
		data = map[string]any{"removeRecipeTag": true}
	default:
		http.Error(w, "unexpected graphql operation: "+request.OperationName, http.StatusBadRequest)
		return
	}
	if response == nil {
		response = map[string]any{"data": data}
	}
	_ = json.NewEncoder(w).Encode(response)
}

func testCategoriesJSON() []any {
	return []any{
		map[string]any{"id": "cuisine", "name": "Küche", "color": "#93c5fd"},
		map[string]any{"id": "dietary-style", "name": "Ernährungsweise", "color": "#86efac"},
		map[string]any{"id": "course", "name": "Gang", "color": "#d8b4fe"},
		map[string]any{"id": "other", "name": "Sonstiges", "color": "#9ca3af"},
		map[string]any{"id": "new", "name": "Neue Kategorie", "color": "#123456"},
	}
}

func testTagsJSON(tags []testTag) []any {
	result := make([]any, len(tags))
	for index, tag := range tags {
		categoryID := strings.ToLower(strings.ReplaceAll(tag.category, "_", "-"))
		for _, raw := range testCategoriesJSON() {
			category := raw.(map[string]any)
			if category["id"] == categoryID {
				result[index] = map[string]any{"id": tag.id, "category": category, "name": tag.name}
				break
			}
		}
	}
	return result
}

func newTagHandlerTest(t *testing.T, state *tagHandlerState, cache *pageCache) (http.Handler, *httptest.Server) {
	t.Helper()
	upstream := httptest.NewServer(http.HandlerFunc(state.graphqlHandler))
	t.Cleanup(upstream.Close)
	return newHandlerWithEndpoint(graphql.NewClient(upstream.URL, upstream.Client()), cache, upstream.URL), upstream
}

func tagRequest(handler http.Handler, method, path, body string, owner bool) *httptest.ResponseRecorder {
	request := httptest.NewRequest(method, "http://recipes.example"+path, strings.NewReader(body))
	request.Host = "recipes.example"
	if owner {
		request.Header.Set("Authorization", "******")
	}
	if method == http.MethodPost {
		request.Header.Set("Content-Type", "application/x-www-form-urlencoded")
		request.Header.Set("Origin", "http://recipes.example")
	}
	response := httptest.NewRecorder()
	handler.ServeHTTP(response, request)
	return response
}

func TestRecipeTagLegendIncludesDiscoveredEmptyCategories(t *testing.T) {
	state := &tagHandlerState{assigned: []testTag{{id: "assigned", category: "CUISINE", name: "Apfelkuchen"}}}
	handler, _ := newTagHandlerTest(t, state, nil)
	response := tagRequest(handler, http.MethodGet, "/recipe/42/tags", "", false)
	if response.Code != http.StatusOK ||
		!strings.Contains(response.Body.String(), "Neue Kategorie") ||
		!strings.Contains(response.Body.String(), "--category-color: #123456") {
		t.Fatalf("discovered empty category missing: %d %s", response.Code, response.Body.String())
	}
}

func TestRecipeTagLegendDiscoveryFailureIsExplicit(t *testing.T) {
	state := &tagHandlerState{
		assigned:         []testTag{{id: "assigned", category: "CUISINE", name: "Apfelkuchen"}},
		categoriesFailed: true,
	}
	handler, _ := newTagHandlerTest(t, state, nil)
	response := tagRequest(handler, http.MethodGet, "/recipe/42/tags", "", false)
	if response.Code != http.StatusBadGateway || !strings.Contains(response.Body.String(), "Tags konnten nicht geladen werden.") {
		t.Fatalf("category outage was not reported: %d %s", response.Code, response.Body.String())
	}
}

func TestTagSearchSendsEmptyExclusionsAndPreservesFallbackResults(t *testing.T) {
	state := &tagHandlerState{
		searchResults: []testTag{{id: "fallback", category: "COURSE", name: "Apfelkuchen"}},
	}
	handler, _ := newTagHandlerTest(t, state, nil)
	response := tagRequest(handler, http.MethodGet, "/recipe/42/tags/options?q=kuchen", "", true)
	if response.Code != http.StatusOK || !strings.Contains(response.Body.String(), "Apfelkuchen") ||
		state.searchQuery != "kuchen" || state.searchExcludedIDs == nil || len(state.searchExcludedIDs) != 0 {
		t.Fatalf("search must send an empty exclusion list and render fallback results: %d %s", response.Code, response.Body.String())
	}
}

func TestTagSearchSendsAssignedIDsBeforeFallback(t *testing.T) {
	state := &tagHandlerState{
		assigned:      []testTag{{id: "prefix", category: "COURSE", name: "Kuchen"}},
		searchResults: []testTag{{id: "infix", category: "COURSE", name: "Apfelkuchen"}},
	}
	handler, _ := newTagHandlerTest(t, state, nil)
	response := tagRequest(handler, http.MethodGet, "/recipe/42/tags/options?q=kuchen", "", true)
	if response.Code != http.StatusOK || !strings.Contains(response.Body.String(), "Apfelkuchen") ||
		len(state.searchExcludedIDs) != 1 || state.searchExcludedIDs[0] != "prefix" {
		t.Fatalf("assigned prefixes must be excluded before search fallback: %d %s", response.Code, response.Body.String())
	}
}

func TestRecipeTagFragmentsEnforceOwnerCapabilityAndSearchInventory(t *testing.T) {
	state := &tagHandlerState{
		assigned: []testTag{{id: "assigned", category: "CUISINE", name: "Apfelkuchen"}},
		inventory: []testTag{
			{id: "course", category: "COURSE", name: "Dessert"},
			{id: "vegan", category: "DIETARY_STYLE", name: "Vegan"},
			{id: "assigned", category: "CUISINE", name: "Apfelkuchen"},
			{id: "cuisine", category: "CUISINE", name: "Ägyptisch"},
		},
		searchResults: []testTag{
			{id: "vegan", category: "DIETARY_STYLE", name: "Vegan"},
			{id: "assigned", category: "CUISINE", name: "Apfelkuchen"},
			{id: "course", category: "COURSE", name: "Dessert"},
		},
	}
	handler, _ := newTagHandlerTest(t, state, nil)

	for _, testCase := range []struct {
		name   string
		owner  bool
		path   string
		status int
		want   []string
		unwant []string
	}{
		{
			name:   "public read fragment",
			path:   "/recipe/42/tags",
			status: http.StatusOK,
			want:   []string{"Apfelkuchen", "Kategorisierte Tags"},
			unwant: []string{"Tags bearbeiten", "Tag hinzufügen", "entfernen"},
		},
		{
			name:   "owner read fragment",
			owner:  true,
			path:   "/recipe/42/tags",
			status: http.StatusOK,
			want:   []string{"Tags bearbeiten", "Apfelkuchen", `id="recipe-tags-dialog"`},
			unwant: []string{"Apfelkuchen entfernen"},
		},
		{
			name:   "owner edit fragment",
			owner:  true,
			path:   "/recipe/42/tags?edit=1",
			status: http.StatusOK,
			want:   []string{`id="recipe-tag-assigned"`, "Apfelkuchen entfernen"},
			unwant: []string{"Fertig", "Tags bearbeiten", `id="recipe-tags-dialog"`, `id="recipe-tag-search"`},
		},
		{
			name:   "non-owner edit denied",
			path:   "/recipe/42/tags?edit=1",
			status: http.StatusForbidden,
			want:   []string{"Tags bearbeiten ist nicht erlaubt."},
			unwant: []string{"Tag hinzufügen", "entfernen"},
		},
	} {
		t.Run(testCase.name, func(t *testing.T) {
			response := tagRequest(handler, http.MethodGet, testCase.path, "", testCase.owner)
			body := response.Body.String()
			if response.Code != testCase.status || response.Header().Get("Cache-Control") != "no-store" ||
				response.Header().Get("ETag") != "" {
				t.Fatalf("unexpected fragment response: status=%d headers=%v body=%s", response.Code, response.Header(), body)
			}
			for _, text := range testCase.want {
				if !strings.Contains(body, text) {
					t.Errorf("missing %q: %s", text, body)
				}
			}
			for _, text := range testCase.unwant {
				if strings.Contains(body, text) {
					t.Errorf("unexpected %q: %s", text, body)
				}
			}
		})
	}

	state.searchResults = []testTag{state.inventory[3], state.inventory[2], state.inventory[1], state.inventory[0]}
	all := tagRequest(handler, http.MethodGet, "/recipe/42/tags/options?q=%20", "", true)
	if all.Code != http.StatusOK || strings.Contains(all.Body.String(), "Apfelkuchen") ||
		!strings.Contains(all.Body.String(), "Vegan") || !strings.Contains(all.Body.String(), "Ägyptisch") ||
		strings.Index(all.Body.String(), "Ägyptisch") >= strings.Index(all.Body.String(), "Vegan") ||
		state.operations[len(state.operations)-1] != "SearchTags" || state.searchQuery != "" ||
		len(state.searchExcludedIDs) != 1 || state.searchExcludedIDs[0] != "assigned" {
		t.Fatalf("empty search must preserve search order and exclude assigned tags: %d %s", all.Code, all.Body.String())
	}
	state.searchResults = []testTag{state.inventory[1], state.inventory[2], state.inventory[0]}
	options := tagRequest(handler, http.MethodGet, "/recipe/42/tags/options?q=VEG", "", true)
	if options.Code != http.StatusOK || strings.Contains(options.Body.String(), "Apfelkuchen") ||
		!strings.Contains(options.Body.String(), "Vegan") || !strings.Contains(options.Body.String(), `data-query="VEG"`) ||
		strings.Index(options.Body.String(), "Vegan") >= strings.Index(options.Body.String(), "Dessert") || state.searchQuery != "VEG" ||
		len(state.searchExcludedIDs) != 1 || state.searchExcludedIDs[0] != "assigned" {
		t.Fatalf("search should preserve ranked results and exclude assignments: %d %s", options.Code, options.Body.String())
	}
	spacedOptions := tagRequest(handler, http.MethodGet, "/recipe/42/tags/options?q=%20VEG%20", "", true)
	if spacedOptions.Code != http.StatusOK || !strings.Contains(spacedOptions.Body.String(), `data-query=" VEG "`) || state.searchQuery != "VEG" {
		t.Fatalf("options must preserve the raw search for the Enter guard: %d %s", spacedOptions.Code, spacedOptions.Body.String())
	}
	state.searchResults = nil
	matchesNone := tagRequest(handler, http.MethodGet, "/recipe/42/tags/options?q=not-found", "", true)
	if matchesNone.Code != http.StatusOK || !strings.Contains(matchesNone.Body.String(), "Keine passenden Tags gefunden.") {
		t.Fatalf("no matches must be distinct from inventory failure: %d %s", matchesNone.Code, matchesNone.Body.String())
	}
	state.mu.Lock()
	before := strings.Count(strings.Join(state.operations, ","), "SearchTags")
	state.mu.Unlock()
	denied := tagRequest(handler, http.MethodGet, "/recipe/42/tags/options?q=veg", "", false)
	state.mu.Lock()
	after := strings.Count(strings.Join(state.operations, ","), "SearchTags")
	state.mu.Unlock()
	if denied.Code != http.StatusForbidden || strings.Contains(denied.Body.String(), "Vegan") || before != after {
		t.Fatalf("non-owner inventory access was not denied before inventory fetch: %d %s", denied.Code, denied.Body.String())
	}
	state.mu.Lock()
	state.inventoryFailed = true
	state.mu.Unlock()
	failed := tagRequest(handler, http.MethodGet, "/recipe/42/tags/options?q=veg", "", true)
	if failed.Code != http.StatusBadGateway || failed.Header().Get("X-Tag-Replace") != "true" ||
		!strings.Contains(failed.Body.String(), "Tag-Auswahl konnte nicht geladen werden.") ||
		!strings.Contains(failed.Body.String(), "Erneut versuchen") ||
		strings.Contains(failed.Body.String(), "Keine passenden Tags gefunden.") {
		t.Fatalf("inventory dependency failure must be explicit and retryable: %d %s", failed.Code, failed.Body.String())
	}
	state.mu.Lock()
	state.inventoryFailed = false
	state.searchResults = []testTag{{id: "vegan", category: "DIETARY_STYLE", name: "Vegan"}}
	state.mu.Unlock()
	retry := tagRequest(handler, http.MethodGet, "/recipe/42/tags/options?q=veg", "", true)
	if retry.Code != http.StatusOK || !strings.Contains(retry.Body.String(), "Vegan") || state.searchQuery != "veg" {
		t.Fatalf("search retry must repeat the query: %d %s", retry.Code, retry.Body.String())
	}
	invalidSearch := tagRequest(handler, http.MethodGet, "/recipe/42/tags/options?q=one&q=two", "", true)
	if invalidSearch.Code != http.StatusBadRequest || invalidSearch.Header().Get("X-Tag-Replace") != "true" ||
		!strings.Contains(invalidSearch.Body.String(), "Ungültige Suchanfrage.") {
		t.Fatalf("server-rendered invalid search feedback must be safe to swap: %d %v %s", invalidSearch.Code, invalidSearch.Header(), invalidSearch.Body.String())
	}
	state.mu.Lock()
	state.inventoryFailed = false
	state.inventoryDenied = true
	state.mu.Unlock()
	deniedInventory := tagRequest(handler, http.MethodGet, "/recipe/42/tags/options?q=veg", "", true)
	if deniedInventory.Code != http.StatusUnauthorized || !strings.Contains(deniedInventory.Body.String(), "Tags bearbeiten ist nicht erlaubt.") ||
		strings.Contains(deniedInventory.Body.String(), "Tag hinzufügen") ||
		deniedInventory.Header().Get("HX-Retarget") != "#recipe-tag-feedback" ||
		strings.Contains(deniedInventory.Body.String(), `id="recipe-tags-dialog"`) {
		t.Fatalf("expired inventory credentials must remove edit controls with an explicit denial: %d %v %s", deniedInventory.Code, deniedInventory.Header(), deniedInventory.Body.String())
	}
}

func TestRecipeTagMutationsUseDedicatedGraphQLAndRefreshCache(t *testing.T) {
	state := &tagHandlerState{
		assigned: []testTag{{id: "assigned", category: "CUISINE", name: "Apfelkuchen"}},
		inventory: []testTag{
			{id: "assigned", category: "CUISINE", name: "Apfelkuchen"},
			{id: "dessert", category: "COURSE", name: "Dessert"},
		},
	}
	var renders int
	cache := testCache(t, func(context.Context, string) ([]byte, error) {
		renders++
		return []byte(fmt.Sprintf("render %d", renders)), nil
	})
	getPage(t, cache, "42")
	handler, _ := newTagHandlerTest(t, state, cache)

	add := tagRequest(handler, http.MethodPost, "/recipe/42/tags", url.Values{"tagId": {"dessert"}}.Encode(), true)
	if add.Code != http.StatusOK || !strings.Contains(add.Body.String(), "Dessert") ||
		add.Header().Get("HX-Trigger-After-Settle") == "" ||
		strings.Contains(add.Body.String(), `<details class="dropdown" open`) {
		t.Fatalf("tag addition was not confirmed in returned panel: %d %v %s", add.Code, add.Header(), add.Body.String())
	}
	cache.mu.Lock()
	_, cached := cache.entries["42"]
	cache.mu.Unlock()
	if cached {
		t.Fatal("successful tag addition did not invalidate recipe HTML")
	}
	if refreshed := getPage(t, cache, "42"); renders != 2 || string(refreshed.html) != "render 2" {
		t.Fatalf("invalidated recipe page was not rendered again: %d %s", renders, refreshed.html)
	}

	remove := tagRequest(handler, http.MethodPost, "/recipe/42/tags/assigned/remove", "", true)
	if remove.Code != http.StatusOK || !strings.Contains(remove.Body.String(), "Dessert") ||
		!strings.Contains(remove.Header().Get("HX-Trigger-After-Settle"), "recipe-tag-removed") {
		t.Fatalf("tag removal did not return refreshed assignments: %d %v %s", remove.Code, remove.Header(), remove.Body.String())
	}
	removeLast := tagRequest(handler, http.MethodPost, "/recipe/42/tags/dessert/remove", "", true)
	if removeLast.Code != http.StatusOK || strings.Contains(removeLast.Body.String(), "recipe-tags-detail") ||
		!strings.Contains(removeLast.Body.String(), `id="recipe-tag-assigned"`) {
		t.Fatalf("removing the final assignment must leave the empty owner editor: %d %s", removeLast.Code, removeLast.Body.String())
	}
	state.mu.Lock()
	defer state.mu.Unlock()
	for _, operation := range state.operations {
		if operation == "ChangeRecipeTags" {
			t.Fatal("UI must not use the bulk tag mutation")
		}
		if operation == "TagInventory" {
			t.Fatal("assignment must not fetch the full tag inventory")
		}
	}
}

func TestRecipeTagMutationRejectsUnknownOrAssignedTags(t *testing.T) {
	state := &tagHandlerState{assigned: []testTag{{id: "assigned", category: "COURSE", name: "Dessert"}}}
	handler, _ := newTagHandlerTest(t, state, nil)
	for _, id := range []string{"unknown", "assigned"} {
		response := tagRequest(handler, http.MethodPost, "/recipe/42/tags", url.Values{"tagId": {id}}.Encode(), true)
		if response.Code != http.StatusBadRequest || !strings.Contains(response.Body.String(), "Dieser Tag ist nicht verfügbar.") {
			t.Fatalf("invalid tag %q must be rejected: %d %s", id, response.Code, response.Body.String())
		}
	}
	if len(state.assigned) != 1 {
		t.Fatalf("invalid additions changed assignments: %v", state.assigned)
	}
}

func TestRecipeTagMutationAcceptsLegacyLongIDsAndBoundsRequests(t *testing.T) {
	legacyID := "cuisine-" + strings.Repeat("a", 300)
	largeID := strings.Repeat("z", 3000)
	limitID := strings.Repeat("l", (4<<10)-len("tagId="))
	escapedID := strings.Repeat("a", 300) + "/%?"
	removeOnlyID := strings.Repeat("r", 4200)
	state := &tagHandlerState{
		assigned: []testTag{{id: removeOnlyID, category: "OTHER", name: "Long removal"}},
		inventory: []testTag{
			{id: legacyID, category: "CUISINE", name: "Legacy"},
			{id: largeID, category: "COURSE", name: "Large"},
			{id: limitID, category: "COURSE", name: "Limit"},
			{id: escapedID, category: "OTHER", name: "Escaped"},
		},
	}
	handler, _ := newTagHandlerTest(t, state, nil)
	for _, id := range []string{legacyID, largeID, limitID, escapedID} {
		add := tagRequest(handler, http.MethodPost, "/recipe/42/tags", url.Values{"tagId": {id}}.Encode(), true)
		if add.Code != http.StatusOK {
			t.Fatalf("adding %d-byte ID failed: %d %s", len(id), add.Code, add.Body.String())
		}
		remove := tagRequest(handler, http.MethodPost, "/recipe/42/tags/"+url.PathEscape(id)+"/remove", "", true)
		if remove.Code != http.StatusOK {
			t.Fatalf("removing %d-byte ID failed: %d %s", len(id), remove.Code, remove.Body.String())
		}
	}
	remove := tagRequest(handler, http.MethodPost, "/recipe/42/tags/"+url.PathEscape(removeOnlyID)+"/remove", "", true)
	if remove.Code != http.StatusOK {
		t.Fatalf("removing %d-byte ID failed: %d %s", len(removeOnlyID), remove.Code, remove.Body.String())
	}

	state.mu.Lock()
	mutationsBefore := 0
	for _, operation := range state.operations {
		if operation == "AddRecipeTag" || operation == "RemoveRecipeTag" {
			mutationsBefore++
		}
	}
	state.mu.Unlock()
	for _, body := range []string{
		"tagId=" + strings.Repeat("x", 4<<10),
		"tagId=%FF",
		"tagId=+++",
	} {
		response := tagRequest(handler, http.MethodPost, "/recipe/42/tags", body, true)
		if response.Code != http.StatusBadRequest {
			t.Fatalf("oversized or malformed form accepted: %d", response.Code)
		}
	}
	state.mu.Lock()
	defer state.mu.Unlock()
	if len(state.assigned) != 0 {
		t.Fatalf("oversized requests changed assignments: %v", state.assigned)
	}
	mutationsAfter := 0
	for _, operation := range state.operations {
		if operation == "AddRecipeTag" || operation == "RemoveRecipeTag" {
			mutationsAfter++
		}
	}
	if mutationsAfter != mutationsBefore {
		t.Fatal("oversized requests reached a GraphQL mutation")
	}
}

func TestRecipeTagMutationFailuresRetainConfirmedAssignments(t *testing.T) {
	state := &tagHandlerState{
		assigned:       []testTag{{id: "assigned", category: "CUISINE", name: "Apfelkuchen"}},
		inventory:      []testTag{{id: "new", category: "COURSE", name: "Dessert"}},
		mutationFailed: true,
	}
	cache := testCache(t, func(context.Context, string) ([]byte, error) { return []byte("page"), nil })
	getPage(t, cache, "42")
	handler, _ := newTagHandlerTest(t, state, cache)
	response := tagRequest(handler, http.MethodPost, "/recipe/42/tags", url.Values{"tagId": {"new"}}.Encode(), true)
	body := response.Body.String()
	if response.Code != http.StatusBadGateway || !strings.Contains(body, "Apfelkuchen") ||
		strings.Contains(body, "Dessert") || !strings.Contains(body, "Änderung konnte nicht bestätigt werden") ||
		!strings.Contains(body, "Tags neu laden") || response.Header().Get("X-Tag-Replace") != "true" ||
		strings.Contains(body, `id="recipe-tags-dialog"`) || strings.Contains(body, `id="recipe-tag-search"`) {
		t.Fatalf("failed write lost the last confirmed state or omitted retry: %d %v %s", response.Code, response.Header(), body)
	}
	cache.mu.Lock()
	_, cached := cache.entries["42"]
	cache.mu.Unlock()
	if cached {
		t.Fatal("uncertain mutation response left potentially stale recipe HTML cached")
	}
}

func TestRecipeTagEditorLoadFailureStaysInsideDialog(t *testing.T) {
	state := &tagHandlerState{failNextTags: true}
	handler, _ := newTagHandlerTest(t, state, nil)
	response := tagRequest(handler, http.MethodGet, "/recipe/42/tags?edit=1", "", true)
	body := response.Body.String()
	if response.Code != http.StatusBadGateway || response.Header().Get("X-Tag-Replace") != "true" ||
		response.Header().Get("HX-Retarget") != "#recipe-tag-feedback" ||
		response.Header().Get("HX-Reswap") != "outerHTML" ||
		!strings.Contains(body, `id="recipe-tag-feedback"`) || !strings.Contains(body, "möglicherweise nicht aktuell") ||
		strings.Contains(body, `id="recipe-tag-assigned"`) ||
		strings.Contains(body, `id="recipe-tags-dialog"`) || strings.Contains(body, `id="recipe-tag-search"`) {
		t.Fatalf("editor load failure must preserve assignments and show retryable feedback: %d %v %s", response.Code, response.Header(), body)
	}
}

func TestRecipeTagMutationCredentialFailurePreservesAssignments(t *testing.T) {
	for _, status := range []int{http.StatusUnauthorized, http.StatusForbidden} {
		t.Run(http.StatusText(status), func(t *testing.T) {
			state := &tagHandlerState{
				assigned:       []testTag{{id: "assigned", category: "CUISINE", name: "Apfelkuchen"}},
				tagsHTTPStatus: status,
			}
			handler, _ := newTagHandlerTest(t, state, nil)
			for _, request := range []struct{ path, body string }{
				{"/recipe/42/tags", "tagId=new"},
				{"/recipe/42/tags/assigned/remove", ""},
			} {
				response := tagRequest(handler, http.MethodPost, request.path, request.body, true)
				if response.Code != status || response.Header().Get("HX-Retarget") != "#recipe-tag-feedback" ||
					response.Header().Get("HX-Reswap") != "outerHTML" || response.Header().Get("X-Tag-Replace") != "true" ||
					!strings.Contains(response.Body.String(), "Tags bearbeiten ist nicht erlaubt.") ||
					strings.Contains(response.Body.String(), `id="recipe-tag-assigned"`) ||
					strings.Contains(response.Body.String(), "nicht bestätigt") {
					t.Fatalf("credential failure must preserve assignments and report denial: %d %v %s", response.Code, response.Header(), response.Body.String())
				}
			}
			state.mu.Lock()
			defer state.mu.Unlock()
			for _, operation := range state.operations {
				if operation == "AddRecipeTag" || operation == "RemoveRecipeTag" {
					t.Fatal("credential failure reached mutation")
				}
			}
		})
	}
}

func TestMaintenanceHidesTagEditorAndReportsInterruptedWrites(t *testing.T) {
	maintenance := &tagHandlerState{
		assigned:    []testTag{{id: "assigned", category: "CUISINE", name: "Apfelkuchen"}},
		inventory:   []testTag{{id: "new", category: "COURSE", name: "Dessert"}},
		maintenance: true,
	}
	handler, _ := newTagHandlerTest(t, maintenance, nil)

	read := tagRequest(handler, http.MethodGet, "/recipe/42/tags", "", true)
	if read.Code != http.StatusOK || !strings.Contains(read.Body.String(), "Apfelkuchen") ||
		strings.Contains(read.Body.String(), "Tags bearbeiten") || strings.Contains(read.Body.String(), "hx-post") {
		t.Fatalf("maintenance must preserve public tag reading without edit controls: %d %s", read.Code, read.Body.String())
	}
	for _, path := range []string{
		"/recipe/42/tags?edit=1",
		"/recipe/42/tags/options?q=veg",
	} {
		response := tagRequest(handler, http.MethodGet, path, "", true)
		if response.Code != http.StatusServiceUnavailable || response.Header().Get("X-Tag-Replace") != "true" ||
			!strings.Contains(response.Body.String(), maintenanceMessage) ||
			!strings.Contains(response.Body.String(), "Sonstiges") ||
			strings.Contains(response.Body.String(), "Tag hinzufügen") ||
			strings.Contains(response.Body.String(), "Tags bearbeiten") ||
			strings.Contains(response.Body.String(), "hx-post") {
			t.Fatalf("maintenance tag fragment must remove edit controls: %d %v %s", response.Code, response.Header(), response.Body.String())
		}
	}
	for _, request := range []struct{ path, body string }{
		{"/recipe/42/tags", "tagId=new"},
		{"/recipe/42/tags/assigned/remove", ""},
	} {
		response := tagRequest(handler, http.MethodPost, request.path, request.body, true)
		if response.Code != http.StatusServiceUnavailable || !strings.Contains(response.Body.String(), maintenanceMessage) ||
			strings.Contains(response.Body.String(), "Tag hinzufügen") ||
			strings.Contains(response.Body.String(), "Apfelkuchen entfernen") {
			t.Fatalf("maintenance must reject tag writes without leaving controls active: %d %s", response.Code, response.Body.String())
		}
	}
	maintenance.mu.Lock()
	defer maintenance.mu.Unlock()
	for _, operation := range maintenance.operations {
		if operation == "AddRecipeTag" || operation == "RemoveRecipeTag" || operation == "TagInventory" || operation == "SearchTags" {
			t.Fatalf("maintenance must stop before an inventory or mutation call: %v", maintenance.operations)
		}
	}
}

func TestMaintenanceTagsOutagePreservesCachedSnapshot(t *testing.T) {
	state := &tagHandlerState{
		assigned:     []testTag{{id: "assigned", category: "CUISINE", name: "Apfelkuchen"}},
		maintenance:  true,
		failNextTags: true,
	}
	handler, _ := newTagHandlerTest(t, state, nil)
	response := tagRequest(handler, http.MethodGet, "/recipe/42/tags", "", true)
	trigger := response.Header().Get("HX-Trigger")
	if response.Code != http.StatusServiceUnavailable || response.Header().Get("X-Tag-Replace") != "" ||
		!strings.Contains(trigger, `"tags-unavailable"`) ||
		!strings.Contains(trigger, `"target":"#recipe-tags"`) ||
		!strings.Contains(trigger, maintenanceMessage) ||
		strings.Contains(response.Body.String(), "recipe-tags") {
		t.Fatalf("maintenance tags outage must preserve the rendered snapshot and signal read-only state: %d %v %s", response.Code, response.Header(), response.Body.String())
	}
}

func TestMaintenanceDuringTagConfirmationKeepsLastSnapshotReadOnly(t *testing.T) {
	state := &tagHandlerState{
		assigned:             []testTag{{id: "assigned", category: "CUISINE", name: "Apfelkuchen"}},
		inventory:            []testTag{{id: "new", category: "COURSE", name: "Dessert"}},
		failConfirm:          true,
		maintenanceOnConfirm: true,
	}
	handler, _ := newTagHandlerTest(t, state, nil)
	response := tagRequest(handler, http.MethodPost, "/recipe/42/tags", url.Values{"tagId": {"new"}}.Encode(), true)
	body := response.Body.String()
	if response.Code != http.StatusServiceUnavailable || !strings.Contains(body, maintenanceMessage) ||
		!strings.Contains(body, "Apfelkuchen") || !strings.Contains(body, "Sonstiges") ||
		strings.Contains(body, "Tags bearbeiten") || strings.Contains(body, "Apfelkuchen entfernen") ||
		strings.Contains(body, "hx-post") {
		t.Fatalf("maintenance during confirmation must preserve the last tags without restoring controls: %d %v %s", response.Code, response.Header(), body)
	}
}

func TestMaintenanceModeMutationErrorReplacesTagControls(t *testing.T) {
	state := &tagHandlerState{
		assigned:         []testTag{{id: "assigned", category: "CUISINE", name: "Apfelkuchen"}},
		inventory:        []testTag{{id: "new", category: "COURSE", name: "Dessert"}},
		maintenanceWrite: true,
	}
	handler, _ := newTagHandlerTest(t, state, nil)
	response := tagRequest(handler, http.MethodPost, "/recipe/42/tags", "tagId=new", true)
	body := response.Body.String()
	if response.Code != http.StatusServiceUnavailable || response.Header().Get("HX-Retarget") != "#recipe-tags" ||
		!strings.Contains(body, maintenanceMessage) || !strings.Contains(body, "Apfelkuchen") ||
		!strings.Contains(body, "Sonstiges") ||
		strings.Contains(body, "Tags bearbeiten") || strings.Contains(body, "Apfelkuchen entfernen") ||
		strings.Contains(body, "hx-post") {
		t.Fatalf("maintenance-mode write error did not replace editor with read-only state: %d %v %s", response.Code, response.Header(), body)
	}
	state.mu.Lock()
	defer state.mu.Unlock()
	if len(state.assigned) != 1 {
		t.Fatal("maintenance-mode must leave assignments unchanged")
	}
}

func TestRecipeTagRefreshFailureDoesNotClaimMutationSuccess(t *testing.T) {
	state := &tagHandlerState{
		assigned:    []testTag{{id: "assigned", category: "CUISINE", name: "Apfelkuchen"}},
		inventory:   []testTag{{id: "new", category: "COURSE", name: "Dessert"}},
		failConfirm: true,
	}
	handler, _ := newTagHandlerTest(t, state, nil)
	response := tagRequest(handler, http.MethodPost, "/recipe/42/tags", url.Values{"tagId": {"new"}}.Encode(), true)
	body := response.Body.String()
	if response.Code != http.StatusBadGateway || !strings.Contains(body, "Apfelkuchen") ||
		strings.Contains(body, "Dessert") || !strings.Contains(body, "möglicherweise gespeichert") ||
		response.Header().Get("HX-Trigger-After-Settle") != "" || response.Header().Get("X-Tag-Replace") != "true" {
		t.Fatalf("failed refresh must preserve the last confirmed assignment without claiming success: %d %v %s", response.Code, response.Header(), body)
	}
	state.mu.Lock()
	defer state.mu.Unlock()
	if len(state.assigned) != 2 {
		t.Fatal("test setup expected the backend write to have committed before confirmation failed")
	}
}

func TestRecipeTagMutationsRejectMalformedAndCrossOriginRequests(t *testing.T) {
	state := &tagHandlerState{
		assigned:  []testTag{{id: "assigned", category: "CUISINE", name: "Apfelkuchen"}},
		inventory: []testTag{{id: "new", category: "COURSE", name: "Dessert"}},
	}
	handler, _ := newTagHandlerTest(t, state, nil)

	invalid := tagRequest(handler, http.MethodPost, "/recipe/42/tags", "", true)
	if invalid.Code != http.StatusBadRequest || !strings.Contains(invalid.Body.String(), "Ungültige Tags-Anfrage.") {
		t.Fatalf("missing tagId was not explicitly rejected: %d %s", invalid.Code, invalid.Body.String())
	}
	crossOrigin := httptest.NewRequest(http.MethodPost, "http://recipes.example/recipe/42/tags", strings.NewReader("tagId=new"))
	crossOrigin.Host = "recipes.example"
	crossOrigin.Header.Set("Authorization", "******")
	crossOrigin.Header.Set("Content-Type", "application/x-www-form-urlencoded")
	crossOrigin.Header.Set("Origin", "http://attacker.example")
	if sameOriginRequest(crossOrigin) {
		t.Fatal("cross-origin test request unexpectedly passed origin validation")
	}
	crossOriginResponse := httptest.NewRecorder()
	handler.ServeHTTP(crossOriginResponse, crossOrigin)
	if crossOriginResponse.Code != http.StatusForbidden {
		t.Fatalf("cross-origin write was not rejected: %d %s", crossOriginResponse.Code, crossOriginResponse.Body.String())
	}
	member := tagRequest(handler, http.MethodPost, "/recipe/42/tags", url.Values{"tagId": {"new"}}.Encode(), false)
	if member.Code != http.StatusForbidden || strings.Contains(member.Body.String(), "Tag hinzufügen") ||
		strings.Contains(member.Body.String(), "hx-post") {
		t.Fatalf("non-owner write was not denied: %d %s", member.Code, member.Body.String())
	}

	method := tagRequest(handler, http.MethodPut, "/recipe/42/tags", "", true)
	if method.Code != http.StatusMethodNotAllowed {
		t.Fatalf("unsupported method was not rejected: %d", method.Code)
	}
	state.mu.Lock()
	defer state.mu.Unlock()
	for _, operation := range state.operations {
		if operation == "AddRecipeTag" || operation == "RemoveRecipeTag" {
			t.Fatal("invalid or cross-origin write reached GraphQL")
		}
	}
}

func TestParseTagIDReadsSingleFormValue(t *testing.T) {
	request := httptest.NewRequest(http.MethodPost, "http://recipes.example/recipe/42/tags", strings.NewReader("tagId=dessert"))
	request.Header.Set("Content-Type", "application/x-www-form-urlencoded")
	tagID, err := parseTagID(httptest.NewRecorder(), request)
	if err != nil || tagID != "dessert" {
		t.Fatalf("single tagId was rejected: %q %v post=%v", tagID, err, request.PostForm)
	}
}
