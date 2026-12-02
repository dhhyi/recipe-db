Encoding := Object clone

Encoding hexValue := method(byte,
    if(byte >= 48 and byte <= 57, return byte - 48)
    if(byte >= 65 and byte <= 70, return byte - 55)
    if(byte >= 97 and byte <= 102, return byte - 87)
    return -1
)

Encoding fromHex := method(text,
    if(text size % 2 != 0, Exception raise("Invalid hexadecimal identifier"))
    result := "" asMutable
    for(index, 0, text size - 1, 2,
        high := hexValue(text at(index))
        low := hexValue(text at(index + 1))
        if(high < 0 or low < 0, Exception raise("Invalid hexadecimal identifier"))
        result append(high * 16 + low)
    )
    return result asString
)

Encoding validUtf8 := method(text,
    index := 0
    while(index < text size,
        first := text at(index)
        length := 1
        minimum := 128
        maximum := 191
        if(first > 127,
            if(first >= 194 and first <= 223,
                length = 2,
                if(first >= 224 and first <= 239,
                    length = 3
                    if(first == 224, minimum = 160)
                    if(first == 237, maximum = 159),
                    if(first >= 240 and first <= 244,
                        length = 4
                        if(first == 240, minimum = 144)
                        if(first == 244, maximum = 143),
                        return false
                    )
                )
            )
            if(index + length > text size, return false)
            second := text at(index + 1)
            if(second < minimum or second > maximum, return false)
            for(offset, 2, length - 1,
                byte := text at(index + offset)
                if(byte < 128 or byte > 191, return false)
            )
        )
        index = index + length
    )
    return true
)

Encoding decodeFormValue := method(text,
    output := "" asMutable
    index := 0
    while(index < text size,
        byte := text at(index)
        if(byte == 43,
            output append(32),
            high := if(index + 2 < text size, hexValue(text at(index + 1)), -1)
            low := if(index + 2 < text size, hexValue(text at(index + 2)), -1)
            // The original CGI decoder recognizes uppercase percent escapes only.
            if(byte == 37 and high >= 0 and low >= 0 and
               text at(index + 1) <= 70 and text at(index + 2) <= 70,
                output append(high * 16 + low)
                index = index + 2,
                output append(byte)
            )
        )
        index = index + 1
    )
    value := output asString
    if(validUtf8(value) not, Exception raise("Invalid UTF-8 in request"))
    return value
)

Sequence asJson := method(
    output := "\"" asMutable
    hex := "0123456789abcdef"
    self foreach(byte,
        if(byte == 34 or byte == 92,
            output append(92) append(byte),
            if(byte < 32,
                output appendSeq("\\u00")
                output append(hex at((byte / 16) floor)) append(hex at(byte % 16)),
                output append(byte)
            )
        )
    )
    output append(34)
    return output asString
)
