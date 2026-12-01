module Editor.Metadata exposing (dimensions)

import Bytes exposing (Bytes, Endianness(..))
import Bytes.Decode as D exposing (Decoder)
import Crop exposing (Size)


type alias Header =
    { width : Int, height : Int, orientation : Int }


dimensions : String -> Bytes -> Maybe Size
dimensions mime bytes =
    (if mime == "image/png" then
        png bytes

     else if mime == "image/jpeg" then
        if at bytes 0 (D.unsignedInt16 BE) == Just 65496 then
            jpeg bytes 2 { width = 0, height = 0, orientation = 1 }

        else
            Nothing

     else
        Nothing
    )
        |> Maybe.andThen
            (\header ->
                if header.width <= 0 || header.height <= 0 then
                    Nothing

                else if header.orientation >= 5 then
                    Just { width = header.height, height = header.width }

                else
                    Just { width = header.width, height = header.height }
            )


at : Bytes -> Int -> Decoder a -> Maybe a
at bytes offset decoder =
    if offset < 0 || offset > Bytes.width bytes then
        Nothing

    else
        D.decode (D.map2 (\_ value -> value) (D.bytes offset) decoder) bytes


u16 : Bytes -> Endianness -> Int -> Maybe Int
u16 bytes endian offset =
    at bytes offset (D.unsignedInt16 endian)


u32 : Bytes -> Endianness -> Int -> Maybe Int
u32 bytes endian offset =
    at bytes offset (D.unsignedInt32 endian)


png : Bytes -> Maybe Header
png bytes =
    if Bytes.width bytes < 33 || u32 bytes BE 0 /= Just 2303741511 || u32 bytes BE 4 /= Just 218765834 || u32 bytes BE 8 /= Just 13 || u32 bytes BE 12 /= Just 1229472850 then
        Nothing

    else
        Maybe.map2 (\width height -> { width = width, height = height, orientation = 1 })
            (u32 bytes BE 16)
            (u32 bytes BE 20)
            |> Maybe.andThen (pngChunks bytes 8)


pngChunks : Bytes -> Int -> Header -> Maybe Header
pngChunks bytes offset header =
    if offset + 12 > Bytes.width bytes then
        Just header

    else
        case u32 bytes BE offset of
            Just length ->
                if length > Bytes.width bytes - offset - 12 then
                    Nothing

                else
                    case
                        if u32 bytes BE (offset + 4) == Just 1700284774 then
                            exif bytes (offset + 8) length header.orientation

                        else
                            Just header.orientation
                    of
                        Just orientation ->
                            pngChunks bytes (offset + length + 12) { header | orientation = orientation }

                        Nothing ->
                            Nothing

            Nothing ->
                Nothing


jpeg : Bytes -> Int -> Header -> Maybe Header
jpeg bytes offset header =
    if offset + 4 > Bytes.width bytes then
        Just header

    else if at bytes offset D.unsignedInt8 /= Just 255 then
        Nothing

    else
        case markerAt bytes (offset + 1) of
            Just ( marker, position ) ->
                if marker == 218 || marker == 217 then
                    Just header

                else
                    case u16 bytes BE position of
                        Just length ->
                            if length < 2 || length > Bytes.width bytes - position then
                                Nothing

                            else
                                case jpegSegment bytes marker position length header of
                                    Just next ->
                                        jpeg bytes (position + length) next

                                    Nothing ->
                                        Nothing

                        Nothing ->
                            Nothing

            Nothing ->
                Nothing


markerAt : Bytes -> Int -> Maybe ( Int, Int )
markerAt bytes position =
    case at bytes position D.unsignedInt8 of
        Just marker ->
            if marker == 255 then
                markerAt bytes (position + 1)

            else
                Just ( marker, position + 1 )

        Nothing ->
            Nothing


jpegSegment : Bytes -> Int -> Int -> Int -> Header -> Maybe Header
jpegSegment bytes marker position length header =
    if marker == 225 && length >= 8 && u32 bytes BE (position + 2) == Just 1165519206 && u16 bytes BE (position + 6) == Just 0 then
        exif bytes (position + 8) (length - 8) header.orientation
            |> Maybe.map (\orientation -> { header | orientation = orientation })

    else if marker >= 192 && marker <= 207 && not (List.member marker [ 196, 200, 204 ]) then
        if length < 8 then
            Nothing

        else
            Maybe.map2 (\height width -> { header | width = width, height = height })
                (u16 bytes BE (position + 3))
                (u16 bytes BE (position + 5))

    else
        Just header


exif : Bytes -> Int -> Int -> Int -> Maybe Int
exif bytes start length orientation =
    let
        endian : Endianness
        endian =
            if u16 bytes BE start == Just 18761 then
                LE

            else
                BE
    in
    if length < 8 || start + length > Bytes.width bytes || not (List.member (u16 bytes BE start) [ Just 18761, Just 19789 ]) || u16 bytes endian (start + 2) /= Just 42 then
        Nothing

    else
        u32 bytes endian (start + 4)
            |> Maybe.andThen
                (\offset ->
                    if offset < 8 || offset > length - 2 then
                        Nothing

                    else
                        u16 bytes endian (start + offset)
                            |> Maybe.andThen
                                (\count ->
                                    if count * 12 > length - offset - 2 then
                                        Nothing

                                    else
                                        entries bytes endian (start + offset + 2) count orientation
                                )
                )


entries : Bytes -> Endianness -> Int -> Int -> Int -> Maybe Int
entries bytes endian position count orientation =
    if count == 0 then
        Just orientation

    else if u16 bytes endian position == Just 274 then
        if u16 bytes endian (position + 2) /= Just 3 || u32 bytes endian (position + 4) /= Just 1 then
            Nothing

        else
            case u16 bytes endian (position + 8) of
                Just value ->
                    if value < 1 || value > 8 then
                        Nothing

                    else
                        entries bytes endian (position + 12) (count - 1) value

                Nothing ->
                    Nothing

    else
        entries bytes endian (position + 12) (count - 1) orientation
