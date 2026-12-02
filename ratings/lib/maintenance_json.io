MaintenanceJson := Object clone do(
    whitespace := method(
        while(index < source size and list(9, 10, 13, 32) contains(source at(index)),
            index = index + 1
        )
        return nil
    )

    expect := method(byte,
        whitespace
        if(index >= source size or source at(index) != byte, Exception raise("Invalid maintenance JSON"))
        index = index + 1
        return nil
    )

    hex4 := method(
        if(index + 4 > source size, Exception raise("Incomplete Unicode escape"))
        value := 0
        for(offset, 0, 3,
            digit := Encoding hexValue(source at(index + offset))
            if(digit < 0, Exception raise("Invalid Unicode escape"))
            value = value * 16 + digit
        )
        index = index + 4
        return value
    )

    appendCodePoint := method(output, value,
        if(value <= 127,
            output append(value),
            if(value <= 2047,
                output append(192 + (value / 64) floor),
                if(value <= 65535,
                    output append(224 + (value / 4096) floor),
                    output append(240 + (value / 262144) floor)
                    output append(128 + ((value / 4096) floor % 64))
                )
                output append(128 + ((value / 64) floor % 64))
            )
            output append(128 + (value % 64))
        )
        return nil
    )

    string := method(
        expect(34)
        output := "" asMutable
        while(index < source size,
            byte := source at(index)
            index = index + 1
            if(byte == 34, return output asString)
            if(byte < 32, Exception raise("Unescaped control character"))
            if(byte == 92,
                if(index >= source size, Exception raise("Incomplete JSON escape"))
                escape := source at(index)
                index = index + 1
                if(escape == 117,
                    value := hex4
                    if(value >= 55296 and value <= 56319,
                        if(index + 2 > source size or source exSlice(index, index + 2) != "\\u",
                            Exception raise("Missing low surrogate")
                        )
                        index = index + 2
                        low := hex4
                        if(low < 56320 or low > 57343, Exception raise("Invalid low surrogate"))
                        value = 65536 + (value - 55296) * 1024 + low - 56320,
                        if(value >= 56320 and value <= 57343, Exception raise("Unpaired surrogate"))
                    )
                    appendCodePoint(output, value),
                    position := "\"\\/bfnrt" findSeq(escape asCharacter)
                    if(position == nil, Exception raise("Invalid JSON escape"))
                    output append(list(34, 92, 47, 8, 12, 10, 13, 9) at(position))
                ),
                output append(byte)
            )
        )
        Exception raise("Unterminated JSON string")
    )

    parse := method(input,
        self source := input
        self index := 0
        if(Encoding validUtf8(input) not, Exception raise("Invalid UTF-8 in maintenance JSON"))
        expect(123)
        key := string
        if(key != "recipeId", Exception raise("Expected recipeId"))
        expect(58)
        id := string
        expect(125)
        whitespace
        if(index != source size or id size == 0 or id containsSeq("\0"),
            Exception raise("Invalid recipeId or trailing JSON")
        )
        return Map clone atPut("recipeId", id)
    )
)
