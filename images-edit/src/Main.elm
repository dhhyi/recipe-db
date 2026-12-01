module Main exposing (main)

import Browser
import Browser.Events
import Editor.Bridge
import Editor.State
import Editor.Types exposing (Model, Msg(..))
import Editor.View
import Json.Decode as D
import RecipeDB


main : Program { recipeId : String } Model Msg
main =
    Browser.element
        { init =
            \flags ->
                ( Editor.Types.init flags.recipeId
                , Cmd.batch
                    [ RecipeDB.makeRecipeRequest flags.recipeId (GotRecipe 0)
                    , RecipeDB.makeCapabilitiesRequest GotCapabilities
                    ]
                )
        , update = Editor.State.update
        , view = Editor.View.view
        , subscriptions =
            \model ->
                Sub.batch
                    [ Editor.Bridge.events Bridge
                    , if model.gesture /= Nothing then
                        Sub.batch
                            [ Browser.Events.onResize (\_ _ -> DragCancelled)
                            , Browser.Events.onKeyDown
                                (D.field "key" D.string
                                    |> D.andThen
                                        (\key ->
                                            if key == "Escape" then
                                                D.succeed DragCancelled

                                            else
                                                D.fail "Not Escape"
                                        )
                                )
                            , Browser.Events.onVisibilityChange (\_ -> DragCancelled)
                            ]

                      else
                        Sub.none
                    ]
        }
