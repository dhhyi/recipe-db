package main

import (
	"errors"
	"net/http"
	"strings"

	"github.com/vektah/gqlparser/v2/ast"
	"github.com/vektah/gqlparser/v2/gqlerror"
)

func identityAuthenticationRejected(err error, upstreamStatus int) bool {
	if upstreamStatus == http.StatusUnauthorized {
		return true
	}
	var list gqlerror.List
	if !errors.As(err, &list) {
		return false
	}
	for _, gqlErr := range list {
		if gqlErr != nil && (gqlErr.Extensions["code"] == "invalid-credentials" ||
			gqlErr.Extensions["code"] == "authentication-required") {
			return true
		}
	}
	return false
}

func maintenanceModeError(err error) bool {
	var list gqlerror.List
	if !errors.As(err, &list) {
		return false
	}
	for _, gqlErr := range list {
		if gqlErr != nil && gqlErr.Extensions["code"] == "maintenance-mode" {
			return true
		}
	}
	return false
}

func tagErrorsOnly(err error) bool {
	return serviceUnavailableOnly(err, map[string]string{"tags": "tags,tagCategories"})
}

func browseTagEnrichmentErrorsOnly(err error, includeTag bool) bool {
	var list gqlerror.List
	if !errors.As(err, &list) || len(list) == 0 {
		return false
	}
	for _, gqlErr := range list {
		if gqlErr == nil {
			return false
		}
		status := statusCode(gqlErr.Extensions["status"])
		if status == http.StatusUnauthorized || status == http.StatusForbidden ||
			gqlErr.Extensions["code"] == "authentication-required" ||
			gqlErr.Extensions["code"] == "forbidden" ||
			gqlErr.Extensions["code"] == "invalid-credentials" {
			return false
		}
		if includeTag && len(gqlErr.Path) == 1 && gqlErr.Path[0] == ast.PathName("tag") {
			continue
		}
		if len(gqlErr.Path) != 4 || gqlErr.Path[0] != ast.PathName("searchRecipes") ||
			gqlErr.Path[1] != ast.PathName("hits") ||
			gqlErr.Path[3] != ast.PathName("tags") {
			return false
		}
		if _, ok := gqlErr.Path[2].(ast.PathIndex); !ok {
			return false
		}
	}
	return true
}

func invalidSearchOptions(err error) bool {
	if err == nil {
		return false
	}
	var list gqlerror.List
	if !errors.As(err, &list) || len(list) == 0 {
		return false
	}
	for _, gqlErr := range list {
		if gqlErr == nil || gqlErr.Extensions["code"] != "invalid-search-options" ||
			statusCode(gqlErr.Extensions["status"]) != http.StatusBadRequest {
			return false
		}
	}
	return true
}

func browseSearchUnavailable(err error) bool {
	var list gqlerror.List
	if !errors.As(err, &list) || len(list) == 0 {
		return false
	}
	for _, gqlErr := range list {
		if gqlErr == nil || len(gqlErr.Path) != 1 || gqlErr.Path[0] != ast.PathName("searchRecipes") ||
			gqlErr.Extensions["code"] != "service-unavailable" ||
			gqlErr.Extensions["service"] != "search" ||
			statusCode(gqlErr.Extensions["status"]) != http.StatusServiceUnavailable {
			return false
		}
	}
	return true
}

func optionalServiceErrors(err error) bool {
	return serviceUnavailableOnly(err, map[string]string{
		"ratings":      "rating,myRating",
		"images":       "image,images",
		"inspirations": "inspirations",
		"tags":         "tags,tagCategories",
		"link-extract": "extracted",
		"image-inline": "inlinedFavicon",
	})
}

func serviceUnavailableOnly(err error, allowed map[string]string) bool {
	if err == nil {
		return false
	}
	var list gqlerror.List
	if !errors.As(err, &list) || len(list) == 0 {
		return false
	}
	for _, gqlErr := range list {
		if gqlErr == nil || len(gqlErr.Path) == 0 || !serviceOutageStatus(gqlErr.Extensions["status"]) {
			return false
		}
		service, ok := gqlErr.Extensions["service"].(string)
		if !ok {
			return false
		}
		if service == "recipes" && isSearchRecipeItemPath(gqlErr.Path) {
			continue
		}
		fields, ok := allowed[service]
		if !ok || !isOptionalFieldPath(gqlErr.Path, fields) {
			return false
		}
	}
	return true
}

func isSearchRecipeItemPath(path ast.Path) bool {
	if len(path) != 3 {
		return false
	}
	root, rootOK := path[0].(ast.PathName)
	field, fieldOK := path[1].(ast.PathName)
	_, itemOK := path[2].(ast.PathIndex)
	return rootOK && string(root) == "searchRecipes" &&
		fieldOK && string(field) == "recipes" && itemOK
}

func serviceUnavailableField(err error, service, field string) bool {
	list, ok := err.(gqlerror.List)
	if !ok {
		return false
	}
	for _, gqlErr := range list {
		if gqlErr == nil || len(gqlErr.Path) == 0 || !serviceOutageStatus(gqlErr.Extensions["status"]) ||
			gqlErr.Extensions["service"] != service {
			continue
		}
		if isOptionalFieldPath(gqlErr.Path, field) {
			return true
		}
	}
	return false
}

func serviceOutageStatus(value any) bool {
	switch statusCode(value) {
	case http.StatusBadGateway, http.StatusServiceUnavailable, http.StatusGatewayTimeout:
		return true
	default:
		return false
	}
}

func statusCode(value any) int {
	switch value := value.(type) {
	case int:
		return value
	case int32:
		return int(value)
	case int64:
		return int(value)
	case float64:
		if value >= 100 && value <= 599 && value == float64(int(value)) {
			return int(value)
		}
		return 0
	default:
		return 0
	}
}

func isOptionalFieldPath(path ast.Path, fields string) bool {
	last, ok := path[len(path)-1].(ast.PathName)
	if !ok {
		return false
	}
	for _, field := range strings.Split(fields, ",") {
		if string(last) == field {
			return true
		}
	}
	return false
}
