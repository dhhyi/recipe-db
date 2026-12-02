DB := Object clone

DB execute := method(statement, parameters,
    result := SQLite execute(statement, parameters)
    if (sqlFailed,
        Exception raise("Cannot access rating storage")
    )
    return (result parseJson) at("rows")
)

DB initialize := method(mode,
    tables := execute("SELECT name FROM sqlite_master WHERE type='table' AND name='Ratings';", list())
    if (tables size == 0,
        if (mode == "backup",
            Exception raise("Ratings table missing; backup mode cannot initialize")
        )
        execute("CREATE TABLE Ratings (
                key varchar(100) NOT NULL,
                userId varchar(500) NOT NULL,
                value int NOT NULL,
                CONSTRAINT pk PRIMARY KEY (key, userId)
        );", list())
    ,
        columns := execute("PRAGMA table_info(Ratings);", list())
        hasKey := false
        hasUserId := false
        hasValue := false
        keyColumns := 0
        requiredExtra := false
        columns foreach(column,
            name := column at("name")
            primaryKey := column at("pk") asNumber > 0
            if (primaryKey, keyColumns = keyColumns + 1)
            if (name == "key" and primaryKey, hasKey = true)
            if (name == "userId" and primaryKey, hasUserId = true)
            if (name == "value", hasValue = true)
            if (name != "key" and name != "userId" and name != "value" and
                column at("notnull") asNumber == 1 and
                (column at("dflt_value") == nil or column at("dflt_value") asString asUppercase == "NULL"),
                requiredExtra = true
            )
        )
        if (hasKey == false or hasUserId == false or hasValue == false or keyColumns != 2 or requiredExtra,
            Exception raise("Incompatible Ratings schema")
        )
        indexes := execute("SELECT name FROM pragma_index_list(?) WHERE origin = 'pk';", list("Ratings"))
        if (indexes size != 1, Exception raise("Incompatible Ratings schema"))
        indexColumns := execute("SELECT coll FROM pragma_index_xinfo(?) WHERE key = 1;", list(indexes at(0) at("name")))
        indexColumns foreach(column,
            if (column at("coll") asString asUppercase != "BINARY",
                Exception raise("Incompatible Ratings schema: non-binary primary key collation")
            )
        )
    )
)

DB checkReady := method(
    execute("SELECT 1 FROM Ratings LIMIT 1;", list())
    return nil
)

DB formatSingle := method(id, rating, count,
    roundedRating := ((rating * 2) round) / 2
    return Map clone atPut("id", id) atPut("rating", roundedRating) atPut("count", count)
)

DB clear := method(
    execute("DELETE FROM Ratings;", list())
    return nil
)

DB getAllRecipeIds := method(
    rows := execute("SELECT DISTINCT key FROM Ratings ORDER BY key;", list())
    return rows map(row, row at("key"))
)

DB deleteRecipeRatings := method(id,
    execute("DELETE FROM Ratings WHERE key = ?;", list(id))
    return nil
)

DB getAverageRating := method(id,
    row := execute("SELECT AVG(value) AS average, COUNT(value) AS count FROM Ratings WHERE key = ?;", list(id)) at(0)
    average := if (row at("average") == nil, 0, row at("average") asNumber)
    return formatSingle(id, average, row at("count") asNumber)
)

DB getAllAverageRatings := method(
    rows := execute("SELECT key, AVG(value) AS average, COUNT(value) AS count FROM Ratings GROUP BY key;", list())
    return rows map(row, formatSingle(row at("key"), row at("average") asNumber, row at("count") asNumber))
)

DB getUserRating := method(id, userId,
    rows := execute("SELECT value FROM Ratings WHERE key = ? AND userId = ?;", list(id, userId))
    return if (rows size == 0, nil, rows at(0) at("value") asNumber)
)

DB addRating := method(id, rating, userId,
    execute("INSERT OR REPLACE INTO Ratings (key, userId, value) VALUES (?, ?, ?);", list(id, userId, rating))
    return getAverageRating(id)
)
