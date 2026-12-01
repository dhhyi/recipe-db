module Editor.View exposing (view)

import Crop exposing (Crop)
import Editor.Drag as Drag
import Editor.Types exposing (GalleryFeedbackKind(..), Model, MoveDirection(..), Msg(..), Phase(..), Session, canAdd, canDelete, canMove, imageLimit)
import File exposing (File)
import Html exposing (Html, a, article, button, div, h1, img, input, label, li, p, span, text)
import Html.Attributes exposing (accept, alt, attribute, class, classList, disabled, href, id, src, style, type_)
import Html.Events exposing (custom, on, onClick, stopPropagationOn)
import Html.Keyed
import Json.Decode as D
import RecipeDB
import RemoteData
import Set exposing (Set)


view : Model -> Html Msg
view model =
    case model.capabilities of
        RemoteData.Success capabilities ->
            if capabilities.maintenance then
                accessPage model "Wartungsarbeiten" "Während der Wartungsarbeiten ist das Bearbeiten vorübergehend deaktiviert. Lesen bleibt verfügbar; es kann zu Unterbrechungen kommen."

            else if capabilities.canManageImages then
                if model.phase == Viewing then
                    galleryView model

                else
                    editorView model

            else if capabilities.role == "anonymous" then
                accessPage model "Anmeldung erforderlich" "Zum Verwalten von Bildern ist eine Anmeldung erforderlich."

            else
                accessPage model "Keine Berechtigung" "Dein Konto darf Rezeptbilder nicht verwalten."

        RemoteData.Failure _ ->
            accessPage model "Zugriff nicht verfügbar" "Die Anmeldung konnte nicht geprüft werden."

        _ ->
            Html.main_ [ class "image-editor" ]
                [ div [ attribute "aria-busy" "true", attribute "aria-label" "Zugriff wird geprüft" ] []
                , a [ href ("/recipe/" ++ model.recipeId) ] [ text "Zurück zum Rezept" ]
                ]


accessPage : Model -> String -> String -> Html Msg
accessPage model title message =
    Html.main_ [ class "image-editor" ]
        [ h1 [ id "gallery-heading", attribute "tabindex" "-1" ] [ text title ]
        , p [ attribute "role" "alert", class "feedback error" ] [ text message ]
        , a [ href ("/recipe/" ++ model.recipeId) ] [ text "Zurück zum Rezept" ]
        ]


editorView : Model -> Html Msg
editorView model =
    let
        busy : Bool
        busy =
            model.phase == Saving
    in
    editorPage model
        [ h1 [] [ text (model.recipeName |> Maybe.map (\name -> "Bild für " ++ name ++ " bearbeiten") |> Maybe.withDefault "Bild bearbeiten") ]
        , Maybe.withDefault (text "") (Maybe.map errorMessage model.error)
        , if model.phase == Editing then
            p [ attribute "role" "status", class "feedback warning" ]
                [ text "Ungespeicherter Zuschnitt. Verschieben Sie die Auswahl oder ziehen Sie an einem der acht Griffe." ]

          else
            text ""
        , case model.session of
            Just session ->
                sourceView model session

            Nothing ->
                loadingPlaceholder "Bild wird geladen"
        , div [ class "flex flex-wrap gap-2" ]
            [ button
                ([ type_ "button"
                 , disabled (not ((model.phase == Editing || model.phase == SaveFailed) && (model.session |> Maybe.map .previewReady |> Maybe.withDefault False)))
                 , onClick Save
                 ]
                    ++ (if busy then
                            [ attribute "aria-busy" "true" ]

                        else
                            []
                       )
                )
                [ text
                    (if model.phase == SaveFailed then
                        "Erneut speichern"

                     else
                        "Speichern"
                    )
                ]
            , button [ type_ "button", class "outline", disabled (busy || model.phase == Loading), onClick Close ]
                [ text "Abbrechen" ]
            ]
        , p []
            [ a
                [ href ("/recipe/" ++ model.recipeId)
                , attribute "aria-disabled" (boolString busy)
                , attribute "tabindex"
                    (if busy then
                        "-1"

                     else
                        "0"
                    )
                ]
                [ text "Zurück zum Rezept" ]
            ]
        ]


errorMessage : String -> Html Msg
errorMessage error =
    case error of
        "maintenance-mode" ->
            div [ attribute "role" "alert", class "feedback warning" ]
                [ p [] [ text "Wartungsarbeiten: Änderungen sind vorübergehend nicht möglich. Lesen bleibt verfügbar." ] ]

        "authentication-required" ->
            div [ attribute "role" "alert", class "feedback error" ]
                [ p [] [ text "Anmeldung erforderlich oder abgelaufen." ] ]

        "forbidden" ->
            div [ attribute "role" "alert", class "feedback error" ]
                [ p [] [ text "Keine Berechtigung zum Verwalten dieses Bildes." ] ]

        _ ->
            p [ attribute "role" "alert", class "feedback error" ] [ text error ]


boolString : Bool -> String
boolString value =
    if value then
        "true"

    else
        "false"


loadingPlaceholder : String -> Html Msg
loadingPlaceholder loadingLabel =
    div
        [ class "editor-image-area"
        , attribute "aria-busy" "true"
        , attribute "aria-label" loadingLabel
        ]
        []


editorPage : Model -> List (Html Msg) -> Html Msg
editorPage model content =
    Html.main_
        [ class "image-editor"

        -- Stop-propagation events make Elm render synchronously inside the view transition.
        , stopPropagationOn "apply-gallery" (D.map (\token -> ( ApplyGallery token, True )) (D.field "detail" D.int))
        , dragEvent "pointermove" DragMoved (activePointer model)
        , dragEvent "pointerup" DragReleased (activePointer model)
        , on "pointercancel" (cancelPointer False model)
        , on "lostpointercapture" (cancelPointer True model)
        ]
        (content
            ++ [ if model.gesture /= Nothing then
                    div
                        [ class "drag-capture"
                        , attribute "aria-hidden" "true"
                        , dragEvent "pointerenter" DragMoved (activePointer model)
                        , on "pointerleave" (D.field "relatedTarget" (D.null DragCancelled))
                        ]
                        []

                 else
                    text ""
               ]
        )


cancelPointer : Bool -> Model -> D.Decoder Msg
cancelPointer afterRelease model =
    D.field "pointerId" D.int
        |> D.andThen
            (\pointerId ->
                if Maybe.map .pointer model.gesture == Just pointerId && not (afterRelease && (model.gesture |> Maybe.map .released |> Maybe.withDefault False)) then
                    D.succeed DragCancelled

                else
                    D.fail "Unrelated pointer"
            )


activePointer : Model -> D.Decoder Drag.Pointer
activePointer model =
    Drag.decoder
        |> D.andThen
            (\pointer ->
                if Maybe.map .pointer model.gesture == Just pointer.id then
                    D.succeed pointer

                else
                    D.fail "No matching drag"
            )


dragEvent : String -> (Drag.Pointer -> Msg) -> D.Decoder Drag.Pointer -> Html.Attribute Msg
dragEvent name message decoder =
    custom name (D.map (\pointer -> { message = message pointer, stopPropagation = True, preventDefault = True }) decoder)


dragStart : Bool -> Drag.Target -> Html.Attribute Msg
dragStart enabled target =
    dragEvent "pointerdown"
        (DragStarted target)
        (if enabled then
            Drag.primary

         else
            D.fail "Drag disabled"
        )


editorStatus : Model -> Html Msg
editorStatus model =
    let
        message : String
        message =
            if model.galleryPreview /= Nothing && model.galleryError /= Nothing then
                "Reihenfolge gespeichert. Die angezeigte Reihenfolge ist vorgemerkt; der aktuelle Stand konnte nicht geladen werden."

            else if model.galleryMutation /= Nothing && model.galleryError /= Nothing then
                "Der aktuelle Stand konnte nicht bestätigt werden. Die angezeigten Bilder stammen aus dem letzten erfolgreichen Laden."

            else if model.galleryPreview /= Nothing && model.galleryMutation /= Nothing then
                if model.galleryMutation |> Maybe.map .writing |> Maybe.withDefault False then
                    "Die vorgemerkte Bildreihenfolge wird gespeichert."

                else
                    "Reihenfolge gespeichert. Die aktuelle Bildreihenfolge wird geladen."

            else if model.galleryMutation /= Nothing && model.galleryRefreshing then
                "Galerie wird aktualisiert. Die angezeigten Bilder zeigen den zuletzt geladenen Stand."

            else if model.galleryMutation /= Nothing then
                case model.galleryMutation |> Maybe.andThen .movement of
                    Just _ ->
                        "Bildreihenfolge wird gespeichert."

                    Nothing ->
                        "Bild wird gelöscht."

            else if model.phase == Viewing && model.savedFeedback then
                "Bild gespeichert."

            else if model.galleryRefreshing then
                "Rezeptbilder werden geladen."

            else
                ""
    in
    p
        [ id "editor-status"
        , attribute "role" "status"
        , attribute "tabindex" "-1"
        , class
            (if model.phase == Viewing && model.savedFeedback && model.galleryMutation == Nothing then
                "feedback success save-feedback"

             else
                "sr-only"
            )
        ]
        [ text message ]


galleryFeedback : Model -> Html Msg
galleryFeedback model =
    case model.galleryFeedback of
        Just feedback ->
            case feedback.kind of
                DeletionSucceeded ->
                    p
                        [ attribute "role" "status"
                        , class
                            (if model.galleryError /= Nothing then
                                "feedback warning"

                             else
                                "sr-only"
                            )
                        ]
                        [ text feedback.message ]

                ImageAlreadyAbsent ->
                    p [ attribute "role" "status", class "feedback warning" ] [ text feedback.message ]

                DeletionUnconfirmed ->
                    p [ attribute "role" "alert", class "feedback error" ] [ text feedback.message ]

                ReorderingSucceeded ->
                    p
                        [ attribute "role" "status"
                        , class
                            (if model.galleryError /= Nothing then
                                "feedback warning"

                             else
                                "sr-only"
                            )
                        ]
                        [ text feedback.message ]

                ReorderingRejected ->
                    p [ attribute "role" "alert", class "feedback error" ] [ text feedback.message ]

                ReorderingUnconfirmed ->
                    p [ attribute "role" "alert", class "feedback error" ] [ text feedback.message ]

        Nothing ->
            text ""


galleryLoadError : Model -> Html Msg
galleryLoadError model =
    case model.galleryError of
        Just _ ->
            let
                message : String
                message =
                    case model.galleryMutation of
                        Just _ ->
                            if model.galleryPreview /= Nothing then
                                "Rezeptbilder konnten nicht aktualisiert werden. Die gespeicherte Reihenfolge wird vorgemerkt angezeigt, der aktuelle Stand ist unbekannt."

                            else
                                "Rezeptbilder konnten nicht aktualisiert werden. Die angezeigten Bilder stammen aus dem letzten erfolgreichen Laden."

                        Nothing ->
                            "Rezeptbilder konnten nicht geladen werden."
            in
            p [ attribute "role" "alert", class "feedback error" ] [ text message ]

        Nothing ->
            text ""


galleryView : Model -> Html Msg
galleryView model =
    let
        fileDecoder : D.Decoder File
        fileDecoder =
            D.at [ "target", "files", "0" ] File.decoder

        images : Maybe (List RecipeDB.GalleryImage)
        images =
            case model.galleryPreview of
                Just preview ->
                    Just preview

                Nothing ->
                    case model.recipe of
                        RemoteData.Success (Just recipe) ->
                            recipe.images

                        _ ->
                            Nothing
    in
    editorPage model
        [ div [ class "flex flex-wrap items-center justify-between gap-2" ]
            [ h1
                ([ id "gallery-heading", attribute "tabindex" "-1", class "focus:outline-2 focus:outline-offset-2" ]
                    ++ (if model.savedFeedback then
                            [ attribute "aria-describedby" "editor-status" ]

                        else
                            []
                       )
                )
                [ text (model.recipeName |> Maybe.map (\name -> "Bilder für " ++ name ++ " verwalten") |> Maybe.withDefault "Rezeptbilder verwalten") ]
            , label [ class "relative inline-block cursor-pointer rounded border border-current px-3 py-2 focus-within:outline-2 focus-within:outline-offset-2 has-disabled:cursor-default has-disabled:opacity-50" ]
                [ text "Bild hinzufügen"
                , input
                    [ id "upload-image"
                    , class "absolute inset-0 m-0 h-full w-full cursor-pointer opacity-0 disabled:cursor-default"
                    , type_ "file"
                    , accept "image/jpeg,image/png,.jpg,.jpeg,.png"
                    , attribute "aria-describedby" "gallery-file-help"
                    , disabled (not (canAdd model))
                    , on "change" (D.map GotFile fileDecoder)
                    ]
                    []
                ]
            ]
        , editorStatus model
        , p [ id "gallery-drag-status", class "sr-only", attribute "role" "status" ]
            [ text
                (if model.galleryDrag /= Nothing then
                    "Bildreihenfolge wird vorgemerkt."

                 else
                    ""
                )
            ]
        , galleryFeedback model
        , p [ id "gallery-file-help" ] [ text "JPEG oder PNG, maximal 10 MiB." ]
        , Maybe.withDefault (text "")
            (if model.galleryRefreshing || model.galleryError /= Nothing then
                Nothing

             else
                Maybe.map (\warning -> p [ class "feedback warning", attribute "role" "status" ] [ text warning ]) (Editor.Types.capacityWarning images)
            )
        , Maybe.withDefault (text "") (Maybe.map errorMessage model.error)
        , galleryLoadError model
        , if model.galleryError /= Nothing then
            button [ type_ "button", class "outline", onClick RetryGallery ] [ text "Erneut laden" ]

          else
            text ""
        , galleryContent model images model.failedThumbnails
        , p [] [ a [ href ("/recipe/" ++ model.recipeId) ] [ text "Zurück zum Rezept" ] ]
        ]


galleryContent : Model -> Maybe (List RecipeDB.GalleryImage) -> Set String -> Html Msg
galleryContent model images failed =
    case ( model.recipe, images ) of
        ( RemoteData.Success (Just _), Just entries ) ->
            div []
                [ p [] [ text (String.fromInt (List.length entries) ++ " / " ++ String.fromInt imageLimit) ]
                , if List.isEmpty entries then
                    p [] [ text "Kein Bild vorhanden." ]

                  else
                    Html.Keyed.node "ol"
                        [ id "gallery-list", class "gallery-list flex list-none flex-col gap-2 p-0", attribute "aria-label" "Rezeptbilder", attribute "data-dragging" (boolString (model.galleryDrag /= Nothing)) ]
                        (List.indexedMap (galleryRow model failed)
                            (if model.galleryDrag /= Nothing then
                                case model.recipe of
                                    RemoteData.Success (Just recipe) ->
                                        recipe.images |> Maybe.withDefault entries

                                    _ ->
                                        entries

                             else
                                entries
                            )
                        )
                ]

        ( RemoteData.Success Nothing, _ ) ->
            errorMessage "Rezept nicht gefunden."

        ( RemoteData.Loading, _ ) ->
            div [ attribute "aria-busy" "true", attribute "aria-label" "Rezeptbilder werden geladen" ] []

        _ ->
            text ""


galleryRow : Model -> Set String -> Int -> RecipeDB.GalleryImage -> ( String, Html Msg )
galleryRow model failed index image =
    let
        description : String
        description =
            "Rezeptbild " ++ String.fromInt (index + 1)

        imageCount : Int
        imageCount =
            case model.recipe of
                RemoteData.Success (Just recipe) ->
                    recipe.images |> Maybe.map List.length |> Maybe.withDefault 0

                _ ->
                    0

        dragging : Bool
        dragging =
            Maybe.map Tuple.first model.galleryDrag == Just image.id

        transform : String
        transform =
            case model.gesture of
                Just gesture ->
                    model.galleryPreview |> Maybe.withDefault [] |> List.map .id |> (\order -> Drag.offset image.id order gesture) |> String.fromFloat |> (\value -> "translateY(" ++ value ++ "px)")

                Nothing ->
                    "none"
    in
    ( image.id
    , li
        [ id ("gallery-image-" ++ image.id)
        , attribute "data-gallery-id" image.id
        , attribute "tabindex" "-1"
        , classList [ ( "relative z-10", dragging ) ]
        , class "gallery-row m-0"
        , style "order"
            (String.fromInt
                (if model.galleryDrag /= Nothing then
                    case model.recipe of
                        RemoteData.Success (Just recipe) ->
                            recipe.images |> Maybe.withDefault [] |> List.indexedMap Tuple.pair |> List.filter (Tuple.second >> .id >> (==) image.id) |> List.head |> Maybe.map Tuple.first |> Maybe.withDefault index

                        _ ->
                            index

                 else
                    index
                )
            )
        , style "transform" transform
        , attribute "data-dragged" (boolString dragging)
        ]
        [ article [ class "m-0 flex flex-wrap items-center gap-1 p-2 sm:gap-2", classList [ ( "shadow-xl", dragging ) ], attribute "data-gallery-card" "" ]
            [ if imageCount > 1 then
                span
                    [ class "grid size-8 select-none place-items-center data-[enabled=true]:cursor-grab data-[enabled=true]:touch-none"
                    , attribute "data-gallery-handle" image.id
                    , attribute "data-enabled" (boolString (canMove model image.id MoveUp || canMove model image.id MoveDown))
                    , attribute "aria-hidden" "true"
                    , dragStart (canMove model image.id MoveUp || canMove model image.id MoveDown) (Drag.Gallery image.id)
                    ]
                    [ text "⠿" ]

              else
                text ""
            , if imageCount > 1 then
                div [ class "gallery-move-controls flex flex-col gap-1" ]
                    [ button
                        [ type_ "button"
                        , class "outline m-0 flex aspect-square items-center justify-center"
                        , id ("move-up-" ++ image.id)
                        , attribute "aria-label" ("Bild " ++ String.fromInt (index + 1) ++ " aus " ++ (model.recipeName |> Maybe.withDefault "Rezept") ++ " nach oben verschieben")
                        , disabled (not (canMove model image.id MoveUp))
                        , onClick (MoveImage image.id MoveUp)
                        ]
                        [ Html.node "recipe-chevron" [ class "inline-block h-3 w-3 -rotate-90 [&>svg]:block [&>svg]:h-full [&>svg]:w-full", attribute "aria-hidden" "true" ] [] ]
                    , button
                        [ type_ "button"
                        , class "outline m-0 flex aspect-square items-center justify-center"
                        , id ("move-down-" ++ image.id)
                        , attribute "aria-label" ("Bild " ++ String.fromInt (index + 1) ++ " aus " ++ (model.recipeName |> Maybe.withDefault "Rezept") ++ " nach unten verschieben")
                        , disabled (not (canMove model image.id MoveDown))
                        , onClick (MoveImage image.id MoveDown)
                        ]
                        [ Html.node "recipe-chevron" [ class "inline-block h-3 w-3 rotate-90 [&>svg]:block [&>svg]:h-full [&>svg]:w-full", attribute "aria-hidden" "true" ] [] ]
                    ]

              else
                text ""
            , div [ class "flex flex-col items-center gap-1 sm:flex-row sm:gap-2" ]
                [ if Set.member image.id failed then
                    span
                        [ class "grid aspect-4/3 w-21 max-w-full place-items-center border border-current text-center"
                        , attribute "role" "img"
                        , attribute "aria-label" description
                        ]
                        [ text "Vorschaubild nicht verfügbar" ]

                  else
                    img
                        [ src image.thumbUrl
                        , alt description
                        , class "aspect-4/3 w-21 max-w-full object-contain"
                        , on "error" (D.succeed (ThumbnailFailed image.id))
                        ]
                        []
                , if model.galleryPreview |> Maybe.andThen List.head |> Maybe.map (.id >> (==) image.id) |> Maybe.withDefault (index == 0) then
                    span [] [ text "Standardbild" ]

                  else
                    text ""
                ]
            , button
                [ type_ "button"
                , class "outline m-0 ml-auto"
                , id ("delete-image-" ++ image.id)
                , attribute "aria-label" ("Bild " ++ String.fromInt (index + 1) ++ " aus " ++ (model.recipeName |> Maybe.withDefault "Rezept") ++ " löschen")
                , disabled (not (canDelete model image.id))
                , onClick (DeleteImage image.id)
                ]
                [ text "Löschen" ]
            ]
        ]
    )


sourceView : Model -> Session -> Html Msg
sourceView model session =
    let
        crop : Crop
        crop =
            session.crop

        percent : Int -> Int -> String
        percent value total =
            String.fromFloat (100 * toFloat value / toFloat total) ++ "%"

        handleView : ( String, String, ( String, String ) ) -> Html Msg
        handleView ( name, description, ( left, top ) ) =
            span
                [ class ("crop-handle crop-" ++ name)
                , attribute "data-handle" name
                , attribute "data-testid" ("crop-handle-" ++ name)
                , attribute "aria-label" description
                , style "left" left
                , style "top" top
                , dragStart (session.previewReady && (model.phase == Editing || model.phase == SaveFailed)) (Drag.Selection name)
                ]
                []

        shade : Int -> Int -> Int -> Int -> Html Msg
        shade x y width height =
            div
                [ class "crop-shade"
                , style "left" (percent x session.size.width)
                , style "top" (percent y session.size.height)
                , style "width" (percent width session.size.width)
                , style "height" (percent height session.size.height)
                ]
                []
    in
    div []
        [ div [ class "editor-image-area" ]
            [ div
                [ class "crop-stage"
                , id "crop-stage"
                , attribute "data-width" (String.fromInt session.size.width)
                , attribute "data-height" (String.fromInt session.size.height)
                , attribute "data-editable" (boolString (session.previewReady && model.phase /= Saving && model.phase /= Loading))
                , attribute "aria-label" "Bild mit verschiebbarem 4:3-Zuschnitt"
                ]
                [ img [ src session.url, alt "Originalbild für den Zuschnitt", attribute "draggable" "false", attribute "data-testid" "crop-source", on "load" (D.succeed (PreviewReady session.token)), on "error" (D.succeed (PreviewFailed session.token)) ] []
                , div [ class "crop-overlay", attribute "aria-hidden" "true" ]
                    [ shade 0 0 session.size.width crop.y
                    , shade 0 (crop.y + crop.height) session.size.width (session.size.height - crop.y - crop.height)
                    , shade 0 crop.y crop.x crop.height
                    , shade (crop.x + crop.width) crop.y (session.size.width - crop.x - crop.width) crop.height
                    , div
                        [ class "crop-selection"
                        , attribute "data-handle" "move"
                        , attribute "data-testid" "crop-selection"
                        , attribute "data-x" (String.fromInt crop.x)
                        , attribute "data-y" (String.fromInt crop.y)
                        , attribute "data-width" (String.fromInt crop.width)
                        , attribute "data-height" (String.fromInt crop.height)
                        , style "left" (percent crop.x session.size.width)
                        , style "top" (percent crop.y session.size.height)
                        , style "width" (percent crop.width session.size.width)
                        , style "height" (percent crop.height session.size.height)
                        , dragStart (session.previewReady && (model.phase == Editing || model.phase == SaveFailed)) (Drag.Selection "move")
                        ]
                        (List.map handleView
                            [ ( "nw", "Oben links", ( "0%", "0%" ) )
                            , ( "n", "Obere Kante", ( "50%", "0%" ) )
                            , ( "ne", "Oben rechts", ( "100%", "0%" ) )
                            , ( "e", "Rechte Kante", ( "100%", "50%" ) )
                            , ( "se", "Unten rechts", ( "100%", "100%" ) )
                            , ( "s", "Untere Kante", ( "50%", "100%" ) )
                            , ( "sw", "Unten links", ( "0%", "100%" ) )
                            , ( "w", "Linke Kante", ( "0%", "50%" ) )
                            ]
                        )
                    ]
                ]
            ]
        , p [ class "crop-dimensions" ]
            [ text ("Zuschnitt: " ++ String.fromInt crop.width ++ " × " ++ String.fromInt crop.height ++ " Pixel; Position " ++ String.fromInt crop.x ++ ", " ++ String.fromInt crop.y) ]
        , if crop.width < 648 || crop.height < 486 then
            p [ class "feedback warning", attribute "role" "status" ] [ text "Dieser Zuschnitt ist kleiner als 648 × 486 Pixel und wird vergrößert. Die Bildqualität kann darunter leiden." ]

          else
            text ""
        ]
