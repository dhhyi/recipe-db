module Editor.Drag exposing (Gesture, Pointer, Rect, Row, Target(..), advance, decoder, offset, primary, slots, targetIndex)

import Crop exposing (Point)
import Json.Decode as D


type Target
    = Gallery String
    | Selection String


type alias Pointer =
    { id : Int, point : Point, buttons : Int }


type alias Rect =
    { x : Float, y : Float, width : Float, height : Float }


type alias Row =
    { id : String, rect : Rect }


type alias Gesture =
    { target : Target
    , pointer : Int
    , start : Point
    , latest : Point
    , generation : Int
    , measuring : Bool
    , measurement : Int
    , pending : Int
    , measured : List Row
    , released : Bool
    , moved : Bool
    , stage : Maybe Rect
    , rows : List Row
    }


decoder : D.Decoder Pointer
decoder =
    D.map3 Pointer
        (D.field "pointerId" D.int)
        (D.map2 Point (D.field "clientX" D.float) (D.field "clientY" D.float))
        (D.field "buttons" D.int)


primary : D.Decoder Pointer
primary =
    D.map2 Tuple.pair (D.field "isPrimary" D.bool) (D.field "button" D.int)
        |> D.andThen
            (\( isPrimary, button ) ->
                if isPrimary && button == 0 then
                    decoder

                else
                    D.fail "Not a primary drag"
            )


advance : Pointer -> Bool -> Gesture -> Gesture
advance pointer released gesture =
    { gesture
        | latest = pointer.point
        , released = released
        , moved = gesture.moved || abs (pointer.point.y - gesture.start.y) >= 5
    }


slots : List String -> List Row -> List Row
slots order rows =
    let
        gaps : List Float
        gaps =
            List.map2 (\row next -> next.rect.y - row.rect.y - row.rect.height) rows (List.drop 1 rows)

        add : ( Int, String ) -> ( Float, List Row ) -> ( Float, List Row )
        add ( index, id ) ( top, placed ) =
            case List.filter (.id >> (==) id) rows |> List.head of
                Just row ->
                    let
                        rect : Rect
                        rect =
                            row.rect
                    in
                    ( top + rect.height + (gaps |> List.drop index |> List.head |> Maybe.withDefault 0), placed ++ [ { row | rect = { rect | y = top } } ] )

                Nothing ->
                    ( top, placed )
    in
    List.foldl add ( rows |> List.head |> Maybe.map (.rect >> .y) |> Maybe.withDefault 0, [] ) (List.indexedMap Tuple.pair order)
        |> Tuple.second


offset : String -> List String -> Gesture -> Float
offset id order gesture =
    let
        top : List Row -> Float
        top entries =
            entries |> List.filter (.id >> (==) id) |> List.head |> Maybe.map (.rect >> .y) |> Maybe.withDefault 0
    in
    case gesture.target of
        Gallery dragged ->
            if id == dragged then
                if gesture.moved then
                    (gesture.stage |> Maybe.map .y |> Maybe.withDefault (top gesture.rows)) + gesture.latest.y - gesture.start.y - top gesture.rows

                else
                    0

            else
                top (slots order gesture.rows) - top gesture.rows

        Selection _ ->
            0


targetIndex : String -> List String -> Gesture -> Int
targetIndex id order gesture =
    let
        current : Int
        current =
            order |> List.indexedMap Tuple.pair |> List.filter (Tuple.second >> (==) id) |> List.head |> Maybe.map Tuple.first |> Maybe.withDefault 0

        original : Maybe Row
        original =
            gesture.rows |> List.filter (.id >> (==) id) |> List.head
    in
    case original of
        Just row ->
            if not gesture.moved then
                current

            else
                let
                    positioned : List Row
                    positioned =
                        slots order gesture.rows

                    top : Float
                    top =
                        (gesture.stage |> Maybe.map .y |> Maybe.withDefault row.rect.y) + gesture.latest.y - gesture.start.y

                    bottom : Float
                    bottom =
                        top + row.rect.height

                    below : Maybe ( Int, Row )
                    below =
                        positioned |> List.indexedMap Tuple.pair |> List.reverse |> List.filter (\( index, entry ) -> index > current && bottom >= entry.rect.y + entry.rect.height * 0.65) |> List.head
                in
                (case below of
                    Just _ ->
                        below

                    Nothing ->
                        positioned |> List.indexedMap Tuple.pair |> List.filter (\( index, entry ) -> index < current && top <= entry.rect.y + entry.rect.height * 0.35) |> List.head
                )
                    |> Maybe.map Tuple.first
                    |> Maybe.withDefault current

        Nothing ->
            current
