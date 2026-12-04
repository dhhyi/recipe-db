package main

import (
	"bytes"
	"encoding/json"
	"errors"
	"log"
	"mime"
	"net/http"
	"net/url"
	"strings"
	"unicode/utf8"

	"github.com/Khan/genqlient/graphql"
	"github.com/a-h/templ"

	"frontend/src/components"
	gql "frontend/src/generated"
)

var errInvalidTagRequest = errors.New("invalid tag request")
var errTagForbidden = errors.New("tag editing is not allowed")

func loadRecipeTags(r *http.Request, client graphql.Client, id string) ([]gql.RecipeTag, []gql.TagCategoryFields, bool, bool, error) {
	response, err := gql.RecipeTags(r.Context(), client, id)
	if response != nil && response.Maintenance && response.Recipe != nil {
		if response.Recipe.Tags == nil || response.TagCategories == nil {
			return nil, nil, false, true, errTagsUnavailable
		}
		return response.Recipe.Tags, response.TagCategories, false, true, nil
	}
	if err != nil && !tagErrorsOnly(err) {
		return nil, nil, false, false, err
	}
	if response == nil || response.Recipe == nil {
		if err == nil {
			return nil, nil, false, false, errRecipeNotFound
		}
		return nil, nil, false, false, err
	}
	if err != nil || response.Recipe.Tags == nil || response.TagCategories == nil {
		return nil, nil, response.MyCapabilities.CanManageRecipes, false, errTagsUnavailable
	}
	return response.Recipe.Tags, response.TagCategories, response.MyCapabilities.CanManageRecipes, false, nil
}

func loadTagInventory(r *http.Request, client graphql.Client) ([]gql.RecipeTag, error) {
	response, err := gql.TagInventory(r.Context(), client)
	if err != nil {
		return nil, err
	}
	if response == nil || response.Tags == nil {
		return nil, errTagsUnavailable
	}
	return response.Tags, nil
}

func tagQuery(r *http.Request) (string, error) {
	values, err := url.ParseQuery(r.URL.RawQuery)
	if err != nil || len(values) > 1 || len(values["q"]) > 1 {
		return "", errInvalidTagRequest
	}
	for key := range values {
		if key != "q" {
			return "", errInvalidTagRequest
		}
	}
	query := strings.TrimSpace(values.Get("q"))
	if len(query) > 200 || !utf8.ValidString(query) {
		return "", errInvalidTagRequest
	}
	return query, nil
}

func unassignedTagOptions(tags, assigned []gql.RecipeTag) []gql.RecipeTag {
	assignedIDs := make(map[string]bool, len(assigned))
	for _, tag := range assigned {
		assignedIDs[tag.Id] = true
	}
	options := make([]gql.RecipeTag, 0, len(tags))
	for _, tag := range tags {
		if !assignedIDs[tag.Id] {
			options = append(options, tag)
		}
	}
	return options
}

func tagRequestStatus(err error, upstreamStatus int) int {
	if maintenanceModeError(err) {
		return http.StatusServiceUnavailable
	}
	if errors.Is(err, errRecipeNotFound) {
		return http.StatusNotFound
	}
	if errors.Is(err, errInvalidTagRequest) {
		return http.StatusBadRequest
	}
	if errors.Is(err, errTagForbidden) {
		return http.StatusForbidden
	}
	if err != nil {
		if status := ratingAuthorizationStatus(err, upstreamStatus); status != 0 {
			return status
		}
	}
	return http.StatusBadGateway
}

func writeTagComponent(w http.ResponseWriter, r *http.Request, status int, component templ.Component, replace, added, removed bool) {
	var body bytes.Buffer
	if err := component.Render(r.Context(), &body); err != nil {
		log.Printf("failed to render recipe tags: %v", err)
		http.Error(w, "failed to render recipe tags", http.StatusInternalServerError)
		return
	}
	w.Header().Set("Cache-Control", "no-store")
	w.Header().Set("Content-Type", "text/html; charset=utf-8")
	w.Header().Del("ETag")
	if replace {
		w.Header().Set("X-Tag-Replace", "true")
	}
	if added {
		w.Header().Set("HX-Trigger-After-Settle", `{"recipe-tags-added":{"target":"#recipe-tags-dialog"}}`)
	}
	if removed {
		w.Header().Set("HX-Trigger-After-Settle", `{"recipe-tag-removed":{"target":"#recipe-tags-dialog"}}`)
	}
	w.WriteHeader(status)
	if r.Method != http.MethodHead {
		if _, err := w.Write(body.Bytes()); err != nil {
			log.Printf("failed to serve recipe tags: %v", err)
		}
	}
}

func tagsWidget(id string, tags []gql.RecipeTag, owner, edit bool, feedback string, failed bool, categories ...[]gql.TagCategoryFields) templ.Component {
	return components.RecipeTagsWidget(id, tags, owner, edit, feedback, failed, categories...)
}

func writeTagFailure(w http.ResponseWriter, r *http.Request, id string, status int, message string, replace bool) {
	writeTagComponent(w, r, status, tagsWidget(id, nil, false, false, message, true), replace, false, false)
}

func writeTagEditorFailure(w http.ResponseWriter, r *http.Request, status int, message string) {
	w.Header().Set("HX-Retarget", "#recipe-tag-feedback")
	w.Header().Set("HX-Reswap", "outerHTML")
	writeTagComponent(w, r, status, components.RecipeTagFeedback(message), true, false, false)
}

func writeTagMaintenance(w http.ResponseWriter, r *http.Request, id string, tags []gql.RecipeTag, categories ...[]gql.TagCategoryFields) {
	w.Header().Set("HX-Retarget", "#recipe-tags")
	w.Header().Set("HX-Reswap", "outerHTML")
	writeTagComponent(w, r, http.StatusServiceUnavailable,
		components.RecipeTagsWidget(id, tags, false, false, maintenanceMessage, true, categories...),
		true, false, false)
}

func writeTagMaintenanceUnavailable(w http.ResponseWriter) {
	trigger, _ := json.Marshal(map[string]any{
		"tags-unavailable": map[string]string{
			"target":  "#recipe-tags",
			"message": maintenanceMessage,
		},
	})
	w.Header().Set("Cache-Control", "no-store")
	w.Header().Set("Content-Type", "text/html; charset=utf-8")
	w.Header().Set("HX-Trigger", string(trigger))
	w.WriteHeader(http.StatusServiceUnavailable)
}

func parseTagEditMode(r *http.Request) (bool, error) {
	values, err := url.ParseQuery(r.URL.RawQuery)
	if err != nil || len(values) > 1 || len(values["edit"]) > 1 {
		return false, errInvalidTagRequest
	}
	for key := range values {
		if key != "edit" {
			return false, errInvalidTagRequest
		}
	}
	if len(values["edit"]) == 0 || values.Get("edit") == "0" {
		return false, nil
	}
	if values.Get("edit") == "1" {
		return true, nil
	}
	return false, errInvalidTagRequest
}

func recipeTagsHandler(endpoint string) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		id := r.PathValue("id")
		if id == "" {
			writeTagFailure(w, r, id, http.StatusBadRequest, "Rezept-ID fehlt.", true)
			return
		}
		edit, err := parseTagEditMode(r)
		if err != nil {
			writeTagFailure(w, r, id, http.StatusBadRequest, "Ungültige Tags-Anfrage.", true)
			return
		}
		client, upstreamStatus := requestScopedClient(endpoint, r, w)
		tags, categories, owner, maintenance, err := loadRecipeTags(r, client, id)
		if maintenance {
			if edit || err != nil {
				if !edit && errors.Is(err, errTagsUnavailable) {
					writeTagMaintenanceUnavailable(w)
					return
				}
				writeTagMaintenance(w, r, id, tags, categories)
			} else {
				writeTagComponent(w, r, http.StatusOK, tagsWidget(id, tags, false, false, "", false, categories), true, false, false)
			}
			return
		}
		if err != nil {
			if maintenanceModeError(err) {
				writeTagMaintenance(w, r, id, nil)
				return
			}
			status := tagRequestStatus(err, *upstreamStatus)
			message := "Tags konnten nicht geladen werden."
			if status == http.StatusNotFound {
				message = "Rezept nicht gefunden."
			} else if status == http.StatusUnauthorized || status == http.StatusForbidden {
				message = "Tags bearbeiten ist nicht erlaubt."
			}
			if edit {
				if status != http.StatusUnauthorized && status != http.StatusForbidden {
					message = "Tags konnten nicht geladen werden. Der angezeigte Stand ist möglicherweise nicht aktuell. Bitte erneut laden."
				}
				writeTagEditorFailure(w, r, status, message)
			} else {
				writeTagFailure(w, r, id, status, message, status != http.StatusBadGateway)
			}
			return
		}
		if edit && !owner {
			writeTagComponent(w, r, http.StatusForbidden,
				components.RecipeTagAssignments(id, tags, false, "Tags bearbeiten ist nicht erlaubt.", true, categories),
				true, false, false)
			return
		}
		writeTagComponent(w, r, http.StatusOK, tagsWidget(id, tags, owner, edit, "", false, categories), true, false, false)
	}
}

func recipeTagOptionsHandler(endpoint string) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		id := r.PathValue("id")
		query, err := tagQuery(r)
		if err != nil {
			component := components.TagOptionsError(r.URL.RequestURI(), "Ungültige Suchanfrage.")
			writeTagComponent(w, r, http.StatusBadRequest, component, true, false, false)
			return
		}
		client, upstreamStatus := requestScopedClient(endpoint, r, w)
		assigned, categories, owner, maintenance, err := loadRecipeTags(r, client, id)
		if maintenance {
			writeTagMaintenance(w, r, id, assigned, categories)
			return
		}
		if err == nil && !owner {
			err = errTagForbidden
		}
		if err != nil {
			if maintenanceModeError(err) {
				writeTagMaintenance(w, r, id, assigned, categories)
				return
			}
			status := tagRequestStatus(err, *upstreamStatus)
			message := "Tag-Auswahl ist nicht verfügbar."
			if status == http.StatusUnauthorized || status == http.StatusForbidden {
				message = "Tags bearbeiten ist nicht erlaubt."
				writeTagEditorFailure(w, r, status, message)
				return
			}
			if status == http.StatusNotFound {
				message = "Rezept nicht gefunden."
			}
			component := components.TagOptionsError(r.URL.RequestURI(), message)
			writeTagComponent(w, r, status, component, true, false, false)
			return
		}
		var inventory []gql.RecipeTag
		if query == "" {
			inventory, err = loadTagInventory(r, client)
		} else {
			excludedIDs := make([]string, 0, len(assigned))
			for _, tag := range assigned {
				excludedIDs = append(excludedIDs, tag.Id)
			}
			var response *gql.SearchTagsResponse
			response, err = gql.SearchTags(r.Context(), client, query, excludedIDs)
			if err == nil {
				if response == nil || response.SearchTags == nil {
					err = errTagsUnavailable
				} else {
					inventory = response.SearchTags
				}
			}
		}
		if err != nil {
			if maintenanceModeError(err) {
				writeTagMaintenance(w, r, id, assigned, categories)
				return
			}
			log.Printf("failed to fetch tag options: %v", err)
			status := tagRequestStatus(err, *upstreamStatus)
			if status == http.StatusUnauthorized || status == http.StatusForbidden {
				writeTagEditorFailure(w, r, status, "Tags bearbeiten ist nicht erlaubt.")
				return
			}
			message := "Tag-Auswahl konnte nicht geladen werden. Die zugeordneten Tags bleiben erhalten."
			if status == http.StatusNotFound {
				message = "Rezept nicht gefunden."
			}
			component := components.TagOptionsError(r.URL.RequestURI(), message)
			writeTagComponent(w, r, status, component, true, false, false)
			return
		}
		options := unassignedTagOptions(inventory, assigned)
		writeTagComponent(w, r, http.StatusOK, components.TagOptions(id, r.URL.Query().Get("q"), options), false, false, false)
	}
}

func parseTagID(w http.ResponseWriter, r *http.Request) (string, error) {
	if r.URL.RawQuery != "" || !isFormURLEncoded(r) {
		return "", errInvalidTagRequest
	}
	r.Body = http.MaxBytesReader(w, r.Body, 4<<10)
	if err := r.ParseForm(); err != nil {
		return "", errInvalidTagRequest
	}
	if len(r.PostForm) != 1 || len(r.PostForm["tagId"]) != 1 {
		return "", errInvalidTagRequest
	}
	id := r.PostForm.Get("tagId")
	if strings.TrimSpace(id) == "" || !utf8.ValidString(id) {
		return "", errInvalidTagRequest
	}
	return id, nil
}

func parseEmptyTagForm(w http.ResponseWriter, r *http.Request) error {
	if r.URL.RawQuery != "" || !isFormURLEncoded(r) {
		return errInvalidTagRequest
	}
	r.Body = http.MaxBytesReader(w, r.Body, 4<<10)
	if err := r.ParseForm(); err != nil || len(r.PostForm) != 0 {
		return errInvalidTagRequest
	}
	return nil
}

func isFormURLEncoded(r *http.Request) bool {
	mediaType, _, err := mime.ParseMediaType(r.Header.Get("Content-Type"))
	return err == nil && mediaType == "application/x-www-form-urlencoded"
}

func invalidateRecipeTags(cache *pageCache, id string) error {
	if cache == nil {
		return nil
	}
	return cache.invalidate(id)
}

func writeCurrentTagEdit(w http.ResponseWriter, r *http.Request, id string, status int, tags []gql.RecipeTag, categories []gql.TagCategoryFields, message string, added, removed bool) {
	component := components.RecipeTagsWidget(id, tags, true, true, message, message != "", categories)
	writeTagComponent(w, r, status, component, true, added, removed)
}

func writeTagEditDenied(w http.ResponseWriter, r *http.Request, id string, status int, tags []gql.RecipeTag, categories []gql.TagCategoryFields, message string) {
	writeTagComponent(w, r, status,
		components.RecipeTagAssignments(id, tags, false, message, true, categories), true, false, false)
}

func recipeTagMutationHandler(endpoint string, cache *pageCache, remove bool) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		id, tagID := r.PathValue("id"), r.PathValue("tagId")
		if id == "" || remove && tagID == "" {
			writeTagFailure(w, r, id, http.StatusBadRequest, "Ungültige Tags-Anfrage.", false)
			return
		}
		if !sameOriginRequest(r) {
			writeTagFailure(w, r, id, http.StatusForbidden, "Anfrage wurde aus Sicherheitsgründen abgelehnt.", false)
			return
		}
		client, upstreamStatus := requestScopedClient(endpoint, r, w)
		tags, categories, owner, maintenance, err := loadRecipeTags(r, client, id)
		if maintenance {
			writeTagMaintenance(w, r, id, tags, categories)
			return
		}
		if err != nil {
			if maintenanceModeError(err) {
				writeTagMaintenance(w, r, id, nil)
				return
			}
			status := tagRequestStatus(err, *upstreamStatus)
			message := "Tags konnten nicht geladen werden; Änderung wurde nicht ausgeführt."
			if status == http.StatusUnauthorized || status == http.StatusForbidden {
				message = "Tags bearbeiten ist nicht erlaubt."
			}
			writeTagEditorFailure(w, r, status, message)
			return
		}
		if !owner {
			writeTagEditDenied(w, r, id, http.StatusForbidden, tags, categories, "Tags bearbeiten ist nicht erlaubt.")
			return
		}
		var formTagID string
		if remove {
			err = parseEmptyTagForm(w, r)
		} else {
			formTagID, err = parseTagID(w, r)
		}
		if err != nil {
			writeCurrentTagEdit(w, r, id, http.StatusBadRequest, tags, categories, "Ungültige Tags-Anfrage.", false, false)
			return
		}
		if remove {
			if tagID == "" {
				writeCurrentTagEdit(w, r, id, http.StatusBadRequest, tags, categories, "Ungültige Tags-Anfrage.", false, false)
				return
			}
			found := false
			for _, tag := range tags {
				found = found || tag.Id == tagID
			}
			if !found {
				writeCurrentTagEdit(w, r, id, http.StatusBadRequest, tags, categories, "Dieser Tag ist dem Rezept nicht zugeordnet.", false, false)
				return
			}
		} else {
			inventory, inventoryErr := loadTagInventory(r, client)
			if inventoryErr != nil {
				if maintenanceModeError(inventoryErr) {
					writeTagMaintenance(w, r, id, tags, categories)
					return
				}
				log.Printf("failed to verify tag before assignment: %v", inventoryErr)
				status := tagRequestStatus(inventoryErr, *upstreamStatus)
				if status == http.StatusUnauthorized || status == http.StatusForbidden {
					writeTagEditDenied(w, r, id, status, tags, categories, "Tags bearbeiten ist nicht erlaubt.")
				} else {
					writeCurrentTagEdit(w, r, id, status, tags, categories, "Tag-Auswahl konnte nicht geladen werden. Bitte erneut laden.", false, false)
				}
				return
			}
			found := false
			assigned := false
			for _, tag := range inventory {
				found = found || tag.Id == formTagID
			}
			for _, tag := range tags {
				assigned = assigned || tag.Id == formTagID
			}
			if !found || assigned {
				writeCurrentTagEdit(w, r, id, http.StatusBadRequest, tags, categories, "Dieser Tag ist nicht verfügbar.", false, false)
				return
			}
			tagID = formTagID
		}
		var changed bool
		if remove {
			response, mutationErr := gql.RemoveRecipeTag(r.Context(), client, id, tagID)
			err = mutationErr
			changed = response != nil && response.RemoveRecipeTag != nil && *response.RemoveRecipeTag
		} else {
			response, mutationErr := gql.AddRecipeTag(r.Context(), client, id, tagID)
			err = mutationErr
			changed = response != nil && response.AddRecipeTag != nil && *response.AddRecipeTag
		}
		if err == nil && !changed {
			err = errors.New("tag mutation was not confirmed")
		}
		if err != nil {
			log.Printf("failed to change recipe tag assignment: %v", err)
			if maintenanceModeError(err) {
				writeTagMaintenance(w, r, id, tags, categories)
				return
			}
			if cacheErr := invalidateRecipeTags(cache, id); cacheErr != nil {
				log.Printf("failed to invalidate uncertain recipe tag assignment: %v", cacheErr)
			}
			status := tagRequestStatus(err, *upstreamStatus)
			message := "Änderung konnte nicht bestätigt werden. Die angezeigten Tags sind der letzte bestätigte Stand; bitte neu laden oder erneut versuchen."
			if status == http.StatusUnauthorized || status == http.StatusForbidden {
				message = "Tags bearbeiten ist nicht erlaubt."
				writeTagEditDenied(w, r, id, status, tags, categories, message)
				return
			}
			writeCurrentTagEdit(w, r, id, status, tags, categories, message, false, false)
			return
		}
		if err := invalidateRecipeTags(cache, id); err != nil {
			log.Printf("failed to invalidate tagged recipe: %v", err)
			writeCurrentTagEdit(w, r, id, http.StatusInternalServerError, tags, categories,
				"Änderung wurde möglicherweise gespeichert, konnte aber nicht bestätigt werden. Bitte neu laden.",
				false, false)
			return
		}
		confirmedTags, confirmedCategories, confirmedOwner, maintenance, err := loadRecipeTags(r, client, id)
		if err != nil {
			if maintenance || maintenanceModeError(err) {
				writeTagMaintenance(w, r, id, tags, categories)
				return
			}
			log.Printf("failed to confirm recipe tag assignment: %v", err)
			status := tagRequestStatus(err, *upstreamStatus)
			message := "Änderung wurde möglicherweise gespeichert, konnte aber nicht bestätigt werden. Bitte neu laden."
			if status == http.StatusUnauthorized || status == http.StatusForbidden {
				writeTagEditDenied(w, r, id, status, tags, categories, message+" Tags bearbeiten ist nicht erlaubt.")
			} else {
				writeCurrentTagEdit(w, r, id, status, tags, categories, message, false, false)
			}
			return
		}
		if maintenance {
			writeTagMaintenance(w, r, id, confirmedTags, confirmedCategories)
			return
		}
		if !confirmedOwner {
			writeTagEditDenied(w, r, id, http.StatusForbidden, confirmedTags, confirmedCategories, "Tags bearbeiten ist nicht erlaubt.")
			return
		}
		added, removed := !remove, remove
		writeTagComponent(w, r, http.StatusOK,
			components.RecipeTagsWidget(id, confirmedTags, true, true, "", false, confirmedCategories),
			true, added, removed)
	}
}
