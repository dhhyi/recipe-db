package main

import (
	"testing"

	"github.com/vektah/gqlparser/v2/ast"
	"github.com/vektah/gqlparser/v2/gqlerror"
)

func TestTagErrorsOnlyAcceptsStructuredTagOutageErrors(t *testing.T) {
	err := gqlerror.List{{
		Message: "tags unavailable",
		Extensions: map[string]interface{}{
			"code":    "service-unavailable",
			"status":  503,
			"service": "tags",
		},
		Path: ast.Path{
			ast.PathName("searchRecipes"),
			ast.PathName("recipes"),
			ast.PathIndex(2),
			ast.PathName("tags"),
		},
	}}
	if !tagErrorsOnly(err) {
		t.Fatal("structured tag outages should not fail recipe loading")
	}
}

func TestTagErrorsOnlyRejectsCoreFieldErrors(t *testing.T) {
	err := gqlerror.List{{
		Message: "recipe unavailable",
		Path:    ast.Path{ast.PathName("recipe"), ast.PathName("name")},
	}}
	if tagErrorsOnly(err) {
		t.Fatal("core recipe errors must not be treated as tag-only degradation")
	}
}

func TestInvalidSearchOptionsRequiresTypesenseBadRequest(t *testing.T) {
	for _, gqlErr := range []*gqlerror.Error{
		{
			Message: "invalid filter",
			Extensions: map[string]interface{}{
				"code": "invalid-search-options", "status": 400,
			},
		},
		{
			Message: "unavailable",
			Extensions: map[string]interface{}{
				"code": "service-unavailable", "status": 503,
			},
		},
		{
			Message: "unstructured",
			Extensions: map[string]interface{}{
				"code": "invalid-search-options", "status": 500,
			},
		},
	} {
		got := invalidSearchOptions(gqlerror.List{gqlErr})
		want := gqlErr.Extensions["status"] == 400 && gqlErr.Extensions["code"] == "invalid-search-options"
		if got != want {
			t.Fatalf("unexpected invalid-search-options classification for %#v: %t", gqlErr, got)
		}
	}
	if invalidSearchOptions(nil) {
		t.Fatal("nil error cannot be an invalid filter")
	}
}

func TestOptionalServiceErrorsAcceptsIndependentRecipeEnrichmentOutages(t *testing.T) {
	err := gqlerror.List{
		{
			Message: "ratings unavailable",
			Extensions: map[string]interface{}{
				"code": "service-unavailable", "status": 503, "service": "ratings",
			},
			Path: ast.Path{ast.PathName("searchRecipes"), ast.PathName("recipes"), ast.PathIndex(1), ast.PathName("rating")},
		},
		{
			Message: "images unavailable",
			Extensions: map[string]interface{}{
				"code": "service-unavailable", "status": 503, "service": "images",
			},
			Path: ast.Path{ast.PathName("searchRecipes"), ast.PathName("recipes"), ast.PathIndex(2), ast.PathName("image")},
		},
		{
			Message: "image collection unavailable",
			Extensions: map[string]interface{}{
				"code": "service-unavailable", "status": 503, "service": "images",
			},
			Path: ast.Path{ast.PathName("recipe"), ast.PathName("images")},
		},
		{
			Message: "recipe unavailable",
			Extensions: map[string]interface{}{
				"code": "service-unavailable", "status": 503, "service": "recipes",
			},
			Path: ast.Path{ast.PathName("searchRecipes"), ast.PathName("recipes"), ast.PathIndex(3)},
		},
	}
	if !optionalServiceErrors(err) {
		t.Fatal("optional enrichment outages should preserve usable recipe data")
	}
}

func TestOptionalServiceErrorsRejectsNonOutageRecipeErrors(t *testing.T) {
	for _, path := range []ast.Path{
		{ast.PathName("recipe")},
		{ast.PathName("searchRecipes"), ast.PathName("recipes"), ast.PathIndex(0), ast.PathName("name")},
	} {
		err := gqlerror.List{{
			Message: "recipe unavailable",
			Extensions: map[string]interface{}{
				"code": "service-unavailable", "status": 503, "service": "recipes",
			},
			Path: path,
		}}
		if optionalServiceErrors(err) {
			t.Fatalf("non-item recipe error was accepted: %#v", path)
		}
	}
}

func TestOptionalServiceErrorsRejectsNonOutageAndAvailabilityErrors(t *testing.T) {
	for _, gqlErr := range []*gqlerror.Error{
		{
			Message: "forbidden",
			Extensions: map[string]interface{}{
				"code": "forbidden", "status": 403, "service": "tags",
			},
			Path: ast.Path{ast.PathName("recipe"), ast.PathName("tags")},
		},
		{
			Message: "discovery unavailable",
			Extensions: map[string]interface{}{
				"code": "service-unavailable", "status": 503, "service": "traefik",
			},
			Path: ast.Path{ast.PathName("isServiceOnline")},
		},
	} {
		if optionalServiceErrors(gqlerror.List{gqlErr}) {
			t.Fatalf("non-optional error was accepted: %#v", gqlErr)
		}
	}
}

func TestStructuredBackendOutagesRequireMatchingServiceAndPath(t *testing.T) {
	for _, status := range []int{502, 503, 504} {
		err := gqlerror.List{{
			Message: "backend unavailable",
			Extensions: map[string]interface{}{
				"code": "storage-error", "status": status, "service": "images",
			},
			Path: ast.Path{ast.PathName("recipe"), ast.PathName("images")},
		}}
		if !optionalServiceErrors(err) || !serviceUnavailableField(err, "images", "images") {
			t.Fatalf("structured %d outage not recognized", status)
		}
		err[0].Extensions["service"] = "ratings"
		if optionalServiceErrors(err) || serviceUnavailableField(err, "images", "images") {
			t.Fatalf("mismatched service accepted for %d", status)
		}
		err[0].Extensions["service"] = "images"
		err[0].Path = ast.Path{ast.PathName("recipe"), ast.PathName("name")}
		if optionalServiceErrors(err) || serviceUnavailableField(err, "images", "images") {
			t.Fatalf("core field accepted for %d", status)
		}
	}
	for _, status := range []int{400, 500} {
		err := gqlerror.List{{Path: ast.Path{ast.PathName("recipe"), ast.PathName("images")},
			Extensions: map[string]interface{}{"code": "storage-error", "status": status, "service": "images"}}}
		if optionalServiceErrors(err) {
			t.Fatalf("status %d should not be classified as outage", status)
		}
	}
}
