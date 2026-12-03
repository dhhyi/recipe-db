DB := Object clone
DB directory := "/data"

DB path := method(id,
    return directory .. "/" .. id asHex .. ".rating"
)

DB read := method(id,
    file := File with(path(id))
    if(file exists not, return Map clone)
    contents := file contents
    if(contents endsWithSeq("\n") not, Exception raise("Invalid rating file"))
    lines := contents split("\n")
    if(lines size < 2, Exception raise("Invalid rating file"))
    entries := Map clone
    for(index, 2, lines size - 1,
        line := lines at(index)
        separator := line findSeq("\t")
        if(separator != 1 or list("1", "2", "3", "4", "5") contains(line exSlice(0, 1)) not,
            Exception raise("Invalid rating entry")
        )
        encoded := line exSlice(2)
        user := Encoding fromHex(encoded)
        if(Encoding validUtf8(user) not or user asHex != encoded or entries hasKey(encoded),
            Exception raise("Invalid rating identity")
        )
        entries atPut(encoded, line exSlice(0, 1) asNumber)
    )
    if(entries size asString != lines at(0), Exception raise("Invalid rating count"))
    average := roundedAverage(entries)
    storedAverage := lines at(1) asNumber
    if(storedAverage isNan or storedAverage != average,
        Exception raise("Invalid rating average")
    )
    return entries
)

DB getAllRecipeIds := method(
    ids := list()
    Directory with(directory) files foreach(file,
        name := file name
        if(name endsWithSeq(".rating"),
            encoded := name exSlice(0, name size - 7)
            id := Encoding fromHex(encoded)
            if(Encoding validUtf8(id) not or id asHex != encoded,
                Exception raise("Invalid rating filename")
            )
            ids append(id)
        )
    )
    return ids sort
)

DB checkReady := method(
    getAllRecipeIds foreach(id, read(id))
    return nil
)

DB roundedAverage := method(entries,
    return if(entries size == 0, 0, ((entries values sum / entries size * 2) round) / 2)
)

DB formatSingle := method(id, average, count,
    return Map clone atPut("id", id) atPut("rating", average) atPut("count", count)
)

DB getAverageRating := method(id,
    file := File with(path(id))
    if(file exists not, return formatSingle(id, 0, 0))
    countText := nil
    averageText := nil
    complete := false
    failure := try(
        file openForReading
        countText = file readLine
        averageText = file readLine
        complete = file isAtEnd not
    )
    file close
    if(failure, failure pass)
    if(countText == nil or averageText == nil or complete not,
        Exception raise("Invalid rating header")
    )
    count := countText asNumber
    average := averageText asNumber
    if(count isNan or count == Number constants inf or count < 0 or
       count floor != count or count asString != countText,
        Exception raise("Invalid rating count")
    )
    if(average isNan or average asString != averageText or
       (average * 2) floor != average * 2 or
       (count == 0 and average != 0) or
       (count > 0 and (average < 1 or average > 5)),
        Exception raise("Invalid rating average")
    )
    return formatSingle(id, average, count)
)

DB getAllAverageRatings := method(
    return getAllRecipeIds map(id, getAverageRating(id))
)

DB getUserRating := method(id, userId,
    return read(id) at(userId asHex)
)

DB addRating := method(id, rating, userId,
    entries := read(id)
    entries atPut(userId asHex, rating)
    average := roundedAverage(entries)
    output := (entries size asString .. "\n" .. average asString .. "\n") asMutable
    entries foreach(user, value,
        output appendSeq(value asString .. "\t" .. user .. "\n")
    )
    temporary := File with("/transaction/" .. id asHex .. ".rating")
    temporary openForUpdating
    temporary write(output)
    temporary flush
    temporary close
    return formatSingle(id, average, entries size)
)

DB deleteRating := method(id, userId,
    entries := read(id)
    userKey := userId asHex
    if(entries hasKey(userKey),
        entries removeAt(userKey)
        if(entries size == 0,
            deleteRecipeRatings(id),
            average := roundedAverage(entries)
            output := (entries size asString .. "\n" .. average asString .. "\n") asMutable
            entries foreach(user, value,
                output appendSeq(value asString .. "\t" .. user .. "\n")
            )
            temporary := File with("/transaction/" .. id asHex .. ".rating")
            temporary openForUpdating
            temporary write(output)
            temporary flush
            temporary close
        )
    )
    return formatSingle(id, roundedAverage(entries), entries size)
)

DB deleteRecipeRatings := method(id,
    file := File with(path(id))
    if(file exists, file remove)
    return nil
)

DB clear := method(
    getAllRecipeIds foreach(id, deleteRecipeRatings(id))
    return nil
)
