module MetadataTests exposing (suite)

import Bytes exposing (Bytes)
import Bytes.Encode as E
import Editor.Metadata as Metadata
import Editor.Source as Source
import Editor.State
import Editor.Types as Editor exposing (Msg(..))
import Expect
import Test exposing (Test, describe, test)


suite : Test
suite =
    describe "Source metadata before native decoding"
        [ describe "TIFF orientation"
            (List.concatMap
                (\little ->
                    List.concatMap
                        (\orientation ->
                            List.map
                                (\( mime, fixture ) ->
                                    test (mime ++ " " ++ endianName little ++ " " ++ String.fromInt orientation)
                                        (\_ ->
                                            Metadata.dimensions mime (bytes (fixture little orientation))
                                                |> Expect.equal
                                                    (Just
                                                        (if orientation >= 5 then
                                                            { width = 900, height = 1200 }

                                                         else
                                                            { width = 1200, height = 900 }
                                                        )
                                                    )
                                        )
                                )
                                [ ( "image/jpeg", jpeg ), ( "image/png", png ) ]
                        )
                        (List.range 1 8)
                )
                [ True, False ]
            )
        , test "PNG without EXIF and alpha keeps original dimensions" <|
            \_ ->
                Metadata.dimensions "image/png" (bytes (pngHeader ++ iend))
                    |> Expect.equal (Just { width = 1200, height = 900 })
        , describe "Malformed metadata is unreadable"
            (List.indexedMap
                (\index ( mime, fixture ) ->
                    test (String.fromInt index) <|
                        \_ ->
                            Metadata.dimensions mime (bytes fixture) |> Expect.equal Nothing
                )
                ([ ( "image/gif", jpeg True 1 )
                 , ( "image/jpeg", List.repeat 32 0 )
                 , ( "image/png", List.take 32 pngHeader )
                 , ( "image/png", replace 0 0 (png True 1) )
                 , ( "image/png", replace 11 12 (png True 1) )
                 ]
                    ++ List.concatMap
                        (\little ->
                            [ ( "image/jpeg", jpeg little 0 )
                            , ( "image/jpeg", jpeg little 9 )
                            , ( "image/jpeg", replace 12 0 (jpeg little 1) )
                            , ( "image/jpeg", replace 14 0 (jpeg True 1) )
                            , ( "image/jpeg", replace 16 255 (jpeg little 1) |> replace 17 255 |> replace 18 255 |> replace 19 255 )
                            , ( "image/jpeg", replace 20 255 (jpeg little 1) |> replace 21 255 )
                            , ( "image/jpeg", replace 24 0 (jpeg little 1) |> replace 25 0 )
                            , ( "image/jpeg", replace 26 2 (jpeg True 1) )
                            , ( "image/jpeg", List.take 35 (jpeg little 1) )
                            , ( "image/jpeg", replace 4 255 (jpeg little 1) )
                            , ( "image/jpeg", replace 41 1 (jpeg little 1) )
                            , ( "image/png", png little 9 )
                            , ( "image/png", List.take 70 (png little 1) )
                            , ( "image/png", replace 33 255 (png little 1) )
                            , ( "image/png", replace 43 0 (png True 1) )
                            ]
                        )
                        [ True, False ]
                )
            )
        , test "zero dimensions are rejected" <|
            \_ ->
                Metadata.dimensions "image/jpeg" (bytes (replace 45 0 (jpeg True 1) |> replace 46 0))
                    |> Expect.equal Nothing
        , test "truncated JPEG headers never expose partial dimensions" <|
            \_ ->
                List.range 0 47
                    |> List.map (\length -> Metadata.dimensions "image/jpeg" (bytes (List.take length (jpeg True 1))))
                    |> Expect.equal (List.repeat 48 Nothing)
        , test "unsigned PNG dimensions survive parsing for source pixel rejection" <|
            \_ ->
                Metadata.dimensions "image/png" (bytes (replace 16 255 (png True 1) |> replace 17 255 |> replace 18 255 |> replace 19 255))
                    |> Expect.equal (Just { width = 4294967295, height = 900 })
        , test "unknown JPEG segments and repeated marker padding remain supported" <|
            \_ ->
                Metadata.dimensions "image/jpeg" (bytes ([ 255, 216, 255, 254, 0, 3, 0, 255 ] ++ List.drop 2 (jpeg True 1)))
                    |> Expect.equal (Just { width = 1200, height = 900 })
        , test "many JPEG segments do not exhaust the call stack" <|
            \_ ->
                Metadata.dimensions "image/jpeg" (bytes ([ 255, 216 ] ++ List.concat (List.repeat 20000 [ 255, 254, 0, 2 ]) ++ List.drop 2 (jpeg True 1)))
                    |> Expect.equal (Just { width = 1200, height = 900 })
        , test "many PNG chunks do not exhaust the call stack" <|
            \_ ->
                Metadata.dimensions "image/png" (bytes (pngHeader ++ List.concat (List.repeat 20000 [ 0, 0, 0, 0, 116, 69, 88, 116, 0, 0, 0, 0 ]) ++ iend))
                    |> Expect.equal (Just { width = 1200, height = 900 })
        , test "source applies the pixel limit before decode authorization" <|
            \_ ->
                Source.metadata "image/png" (bytes (replace 16 255 (png True 1)))
                    |> Expect.equal (Err Source.TooManyPixels)
        , test "source applies minimum crop size before decode authorization" <|
            \_ ->
                Source.metadata "image/jpeg" (bytes (replace 45 0 (jpeg True 1) |> replace 46 10))
                    |> Expect.equal (Err Source.TooSmall)
        , test "stale byte completions do not change another session" <|
            \_ ->
                let
                    model : Editor.Model
                    model =
                        Editor.init "recipe"

                    ( next, _ ) =
                        Editor.State.update (SourceBytes 6 (Ok (bytes (jpeg True 1)))) { model | token = 7 }
                in
                Expect.equal { model | token = 7 } next
        ]


endianName : Bool -> String
endianName little =
    if little then
        "little"

    else
        "big"


bytes : List Int -> Bytes
bytes =
    List.map E.unsignedInt8 >> E.sequence >> E.encode


word : Bool -> Int -> List Int
word little value =
    if little then
        [ modBy 256 value, value // 256 ]

    else
        [ value // 256, modBy 256 value ]


long : Bool -> Int -> List Int
long little value =
    if little then
        word True (modBy 65536 value) ++ word True (value // 65536)

    else
        word False (value // 65536) ++ word False (modBy 65536 value)


tiff : Bool -> Int -> List Int
tiff little orientation =
    (if little then
        [ 73, 73 ]

     else
        [ 77, 77 ]
    )
        ++ word little 42
        ++ long little 8
        ++ word little 1
        ++ word little 274
        ++ word little 3
        ++ long little 1
        ++ word little orientation
        ++ List.repeat 6 0


jpeg : Bool -> Int -> List Int
jpeg little orientation =
    [ 255, 216, 255, 225, 0, 34, 69, 120, 105, 102, 0, 0 ]
        ++ tiff little orientation
        ++ [ 255, 192, 0, 8, 8, 3, 132, 4, 176, 1, 255, 217 ]


pngHeader : List Int
pngHeader =
    [ 137, 80, 78, 71, 13, 10, 26, 10, 0, 0, 0, 13, 73, 72, 68, 82, 0, 0, 4, 176, 0, 0, 3, 132, 8, 6, 0, 0, 0, 0, 0, 0, 0 ]


iend : List Int
iend =
    [ 0, 0, 0, 0, 73, 69, 78, 68, 0, 0, 0, 0 ]


png : Bool -> Int -> List Int
png little orientation =
    pngHeader ++ [ 0, 0, 0, 26, 101, 88, 73, 102 ] ++ tiff little orientation ++ [ 0, 0, 0, 0 ] ++ iend


replace : Int -> Int -> List Int -> List Int
replace index value =
    List.indexedMap
        (\position old ->
            if position == index then
                value

            else
                old
        )
