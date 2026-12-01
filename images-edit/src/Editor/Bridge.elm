port module Editor.Bridge exposing (Incoming(..), command, events, incoming, release)

import Crop exposing (Size)
import Json.Decode as D
import Json.Encode as E


port editorCommand : E.Value -> Cmd msg


port editorEvent : (D.Value -> msg) -> Sub msg


type Incoming
    = SourceSelected Int String
    | Loaded Int String Size Size
    | LoadFailed Int
    | DeleteConfirmation String Int Bool
    | CancelDrag


command : String -> List ( String, E.Value ) -> Cmd msg
command action fields =
    editorCommand (E.object (( "action", E.string action ) :: fields))


release : Int -> Cmd msg
release token =
    command "release" [ ( "token", E.int token ) ]


events : (D.Value -> msg) -> Sub msg
events =
    editorEvent


incoming : D.Decoder Incoming
incoming =
    D.field "kind" D.string
        |> D.andThen
            (\kind ->
                case kind of
                    "source-url" ->
                        D.map2 SourceSelected (D.field "token" D.int) (D.field "url" D.string)

                    "loaded" ->
                        D.map4 Loaded
                            (D.field "token" D.int)
                            (D.field "url" D.string)
                            size
                            (D.map2 Size (D.field "naturalWidth" D.int) (D.field "naturalHeight" D.int))

                    "failed" ->
                        D.map LoadFailed (D.field "token" D.int)

                    "delete-confirmation" ->
                        D.map3 DeleteConfirmation
                            (D.field "imageId" D.string)
                            (D.field "session" D.int)
                            (D.field "accepted" D.bool)

                    "cancel-drag" ->
                        D.succeed CancelDrag

                    _ ->
                        D.fail "Unbekanntes Editorereignis"
            )


size : D.Decoder Size
size =
    D.map2 Size (D.field "width" D.int) (D.field "height" D.int)
