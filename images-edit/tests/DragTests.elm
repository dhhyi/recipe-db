module DragTests exposing (suite)

import Browser.Dom
import Editor.Bridge
import Editor.Drag as Drag
import Editor.State
import Editor.Types as Editor exposing (Msg(..))
import Editor.View
import Expect
import Json.Decode as D
import Json.Encode as E
import RemoteData
import Test exposing (Test, describe, test)
import Test.Html.Event as Event
import Test.Html.Query as Query
import Test.Html.Selector as Selector


pointer : Float -> Drag.Pointer
pointer y =
    { id = 7, point = { x = 20, y = y }, buttons = 1 }


rows : List Drag.Row
rows =
    [ { id = "a", rect = { x = 0, y = 40, width = 300, height = 100 } }
    , { id = "b", rect = { x = 0, y = 140, width = 300, height = 200 } }
    , { id = "c", rect = { x = 0, y = 340, width = 300, height = 120 } }
    ]


gesture : Drag.Gesture
gesture =
    { target = Drag.Gallery "a"
    , pointer = 7
    , start = { x = 20, y = 90 }
    , latest = { x = 20, y = 90 }
    , generation = 1
    , measuring = False
    , measurement = 1
    , pending = 0
    , measured = []
    , released = False
    , moved = False
    , stage = rows |> List.head |> Maybe.map .rect
    , rows = rows
    }


model : Editor.Model
model =
    let
        initial : Editor.Model
        initial =
            Editor.init "recipe"
    in
    { initial
        | recipe = RemoteData.Success (Just { name = "Recipe", images = Just (List.map (\id -> { id = id, thumbUrl = "/" ++ id }) [ "a", "b", "c" ]) })
        , capabilities = RemoteData.Success { role = "owner", canManageImages = True, maintenance = False }
        , galleryRefreshing = False
    }


apply : Msg -> Editor.Model -> Editor.Model
apply msg =
    Editor.State.update msg >> Tuple.first


started : Editor.Model
started =
    apply (DragStarted (Drag.Gallery "a") (pointer 90)) model


measured : Editor.Model
measured =
    finishMeasurement 1 started


element : Drag.Row -> Browser.Dom.Element
element row =
    { scene = { width = 1000, height = 1000 }
    , viewport = { x = 0, y = 0, width = 800, height = 600 }
    , element = row.rect
    }


finishMeasurement : Int -> Editor.Model -> Editor.Model
finishMeasurement generation current =
    List.foldl
        (\row next -> apply (DragElementMeasured generation row.id (Ok (element row))) next)
        current
        (List.map (\row -> { row | id = "gallery-image-" ++ row.id }) rows)


pointerLeave : Int -> Editor.Model -> Result String Msg
pointerLeave id current =
    Editor.View.view current
        |> Query.fromHtml
        |> Query.find [ Selector.class "drag-capture" ]
        |> Event.simulate
            (Event.custom "pointerleave"
                (E.object
                    [ ( "pointerId", E.int id )
                    , ( "relatedTarget", E.null )
                    ]
                )
            )
        |> Event.toResult


expectMeasurementFailure : Int -> Editor.Model -> Expect.Expectation
expectMeasurementFailure generation pending =
    let
        failed : Editor.Model
        failed =
            apply (DragElementMeasured generation "gallery-image-b" (Err (Browser.Dom.NotFound "gallery-image-b"))) pending

        late : Editor.Model
        late =
            failed |> finishMeasurement generation |> apply (DragReleased (pointer 220))
    in
    Expect.all
        [ \_ -> Expect.equal ( 0, Nothing, Nothing ) ( late.mutationToken, late.gesture, late.galleryPreview )
        , \_ -> Expect.equal model.recipe late.recipe
        , \_ -> Expect.equal Nothing late.galleryMutation
        , \_ -> Expect.equal failed late
        ]
        ()


suite : Test
suite =
    describe "Elm drag ownership"
        [ test "primary mouse, touch and pen use one decoder; other buttons and pointers are rejected" <|
            \_ ->
                let
                    event : Bool -> Int -> String -> E.Value
                    event primary button kind =
                        E.object
                            [ ( "pointerId", E.int 7 )
                            , ( "clientX", E.int 20 )
                            , ( "clientY", E.int 90 )
                            , ( "buttons", E.int 1 )
                            , ( "isPrimary", E.bool primary )
                            , ( "button", E.int button )
                            , ( "pointerType", E.string kind )
                            ]

                    accepted : E.Value -> Bool
                    accepted value =
                        D.decodeValue Drag.primary value |> Result.toMaybe |> (/=) Nothing
                in
                Expect.equal [ True, True, True, False, False ]
                    [ accepted (event True 0 "mouse"), accepted (event True 0 "touch"), accepted (event True 0 "pen"), accepted (event False 0 "touch"), accepted (event True 2 "mouse") ]
        , test "only vertical movement of at least five pixels activates preview" <|
            \_ ->
                let
                    horizontal : Drag.Pointer
                    horizontal =
                        { id = 7, point = { x = 500, y = 94.99 }, buttons = 1 }
                in
                Expect.equal ( False, True ) ( (Drag.advance horizontal False gesture).moved, (Drag.advance (pointer 95) False gesture).moved )
        , test "unequal row coverage crosses at exactly 65 percent" <|
            \_ ->
                Expect.equal [ 0, 1 ]
                    (List.map (\y -> Drag.targetIndex "a" [ "a", "b", "c" ] (Drag.advance (pointer y) False gesture)) [ 219, 220 ])
        , test "coverage hysteresis avoids oscillation after the preview swaps" <|
            \_ ->
                Expect.equal [ 1, 1, 0 ]
                    (List.map (\y -> Drag.targetIndex "a" [ "b", "a", "c" ] (Drag.advance (pointer y) False gesture)) [ 219, 161, 160 ])
        , test "a single pointer update can cross several cards" <|
            \_ ->
                Expect.equal 2 (Drag.targetIndex "a" [ "a", "b", "c" ] (Drag.advance (pointer 500) False gesture))
        , test "card follows the frozen grab offset when layout shifts" <|
            \_ ->
                let
                    shifted : Drag.Gesture
                    shifted =
                        { gesture
                            | rows =
                                List.map
                                    (\row ->
                                        let
                                            box : Drag.Rect
                                            box =
                                                row.rect
                                        in
                                        { row | rect = { box | y = box.y + 120 } }
                                    )
                                    rows
                        }

                    moved : Drag.Gesture
                    moved =
                        Drag.advance (pointer 220) False shifted
                in
                Expect.equal ( 10, 0 ) ( Drag.offset "a" [ "a", "b", "c" ] moved, Drag.targetIndex "a" [ "a", "b", "c" ] moved )
        , test "other cards slide to the preview's variable-height slots" <|
            \_ ->
                Expect.equal [ 200, -100, 0 ] (List.map (\id -> Drag.offset id [ "b", "a", "c" ] { gesture | moved = True, latest = { x = 20, y = 290 } }) [ "a", "b", "c" ])
        , test "preview slots retain the real first offset and individual measured interrow gaps" <|
            \_ ->
                [ { id = "a", rect = { x = 0, y = 40, width = 300, height = 100 } }
                , { id = "b", rect = { x = 0, y = 145, width = 300, height = 200 } }
                , { id = "c", rect = { x = 0, y = 362, width = 300, height = 120 } }
                ]
                    |> Drag.slots [ "b", "a", "c" ]
                    |> List.map (.rect >> .y)
                    |> Expect.equal [ 40, 245, 362 ]
        , test "moves during a pending measurement retain the latest pointer instead of starving the response" <|
            \_ ->
                let
                    moving : Editor.Model
                    moving =
                        started |> apply (DragMoved (pointer 150)) |> apply (DragMoved (pointer 220)) |> finishMeasurement 1
                in
                Expect.equal ( Just [ "b", "a", "c" ], 0 ) ( moving.galleryPreview |> Maybe.map (List.map .id), moving.mutationToken )
        , test "a changed preview remeasures badge reflow even when the pointer stops" <|
            \_ ->
                let
                    preview : Editor.Model
                    preview =
                        measured |> apply (DragMoved (pointer 220)) |> finishMeasurement 1

                    settled : Editor.Model
                    settled =
                        finishMeasurement 1 preview
                in
                Expect.equal ( Just True, Just False ) ( Maybe.map .measuring preview.gesture, Maybe.map .measuring settled.gesture )
        , test "release awaits a fresh final measurement before exactly one mutation" <|
            \_ ->
                let
                    released : Editor.Model
                    released =
                        measured |> apply (DragReleased (pointer 220))

                    stale : Editor.Model
                    stale =
                        finishMeasurement 1 released

                    finished : Editor.Model
                    finished =
                        finishMeasurement 2 stale

                    duplicate : Editor.Model
                    duplicate =
                        finishMeasurement 2 finished |> apply (DragReleased (pointer 220))
                in
                Expect.equal [ 0, 0, 1, 1 ] [ released.mutationToken, stale.mutationToken, finished.mutationToken, duplicate.mutationToken ]
        , test "a final position returning to the origin does not write an earlier preview" <|
            \_ ->
                let
                    preview : Editor.Model
                    preview =
                        measured |> apply (DragMoved (pointer 220)) |> finishMeasurement 1

                    released : Editor.Model
                    released =
                        preview |> apply (DragReleased (pointer 90)) |> finishMeasurement 2
                in
                Expect.equal ( 0, Nothing, Nothing ) ( released.mutationToken, released.galleryDrag, released.galleryPreview )
        , test "cancelling while final measurement is pending restores order without writing" <|
            \_ ->
                let
                    cancelled : Editor.Model
                    cancelled =
                        measured |> apply (DragReleased (pointer 220)) |> apply DragCancelled |> finishMeasurement 2
                in
                Expect.equal ( 0, Nothing, Nothing ) ( cancelled.mutationToken, cancelled.gesture, cancelled.galleryPreview )
        , test "outside-window recovery with no pressed buttons cancels and cannot later drop" <|
            \_ ->
                let
                    releasedPointer : Drag.Pointer
                    releasedPointer =
                        pointer 220

                    recovered : Editor.Model
                    recovered =
                        measured |> apply (DragMoved { releasedPointer | buttons = 0 }) |> apply (DragReleased (pointer 220)) |> finishMeasurement 2
                in
                Expect.equal ( 0, Nothing ) ( recovered.mutationToken, recovered.galleryPreview )
        , test "entering the capture overlay checks released buttons before a later pointerup" <|
            \_ ->
                Editor.View.view measured
                    |> Query.fromHtml
                    |> Query.find [ Selector.class "drag-capture" ]
                    |> Event.simulate
                        (Event.custom "pointerenter"
                            (E.object
                                [ ( "pointerId", E.int 7 )
                                , ( "clientX", E.int 20 )
                                , ( "clientY", E.int 220 )
                                , ( "buttons", E.int 0 )
                                ]
                            )
                        )
                    |> Event.expect (DragMoved { id = 7, point = { x = 20, y = 220 }, buttons = 0 })
        , test "only the active pointer can cancel by leaving the capture overlay" <|
            \_ ->
                Expect.equal ( Nothing, Just DragCancelled )
                    ( pointerLeave 99 measured |> Result.toMaybe, pointerLeave 7 measured |> Result.toMaybe )
        , test "natural pointerleave after release cannot cancel the pending final measurement" <|
            \_ ->
                measured
                    |> apply (DragReleased (pointer 220))
                    |> pointerLeave 7
                    |> Result.toMaybe
                    |> Expect.equal Nothing
        , test "an active measurement failure restores the original order and ignores late replies" <|
            \_ ->
                measured |> apply (DragMoved (pointer 220)) |> expectMeasurementFailure 1
        , test "a final release measurement failure restores order without writing or accepting late replies" <|
            \_ ->
                measured |> apply (DragReleased (pointer 220)) |> expectMeasurementFailure 2
        , test "unrelated pointers cannot move or end the active gesture" <|
            \_ ->
                let
                    other : Drag.Pointer
                    other =
                        pointer 220
                in
                Expect.equal measured (measured |> apply (DragMoved { other | id = 8 }) |> apply (DragReleased { other | id = 8 }))
        , test "a crop whose preview is no longer ready cancels pending start measurements" <|
            \_ ->
                let
                    cropGesture : Drag.Gesture
                    cropGesture =
                        { gesture | target = Drag.Selection "move", stage = Nothing, rows = [], measuring = True, pending = 1 }

                    starting : Editor.Model
                    starting =
                        { model | gesture = Just cropGesture, dragGeneration = 1, phase = Editor.Editing }

                    pending : Editor.Model
                    pending =
                        starting |> apply (DragMoved (pointer 110)) |> apply (DragReleased (pointer 130))

                    firstBox : Drag.Row
                    firstBox =
                        { id = "crop-stage", rect = { x = 20, y = 10, width = 600, height = 450 } }

                    finished : Editor.Model
                    finished =
                        apply (DragElementMeasured 1 "crop-stage" (Ok (element firstBox))) pending
                in
                Expect.equal Nothing finished.gesture
        , test "stale measurement failures cannot cancel a later gesture" <|
            \_ ->
                let
                    restarted : Editor.Model
                    restarted =
                        measured |> apply DragCancelled |> apply (DragStarted (Drag.Gallery "b") (pointer 190))
                in
                Expect.equal restarted (apply (DragElementMeasured 1 "gallery-list" (Err (Browser.Dom.NotFound "gone"))) restarted)
        , test "the bridge rejects legacy pointer and hit-test events" <|
            \_ ->
                [ "pointer", "end", "gallery-drag-start", "gallery-drag-move", "gallery-drag-end" ]
                    |> List.map (\kind -> D.decodeValue Editor.Bridge.incoming (E.object [ ( "kind", E.string kind ) ]) |> Result.toMaybe)
                    |> Expect.equal (List.repeat 5 Nothing)
        ]
