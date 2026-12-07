RESTAPI := Object clone

RESTAPI trimBytes := method(text, bytes,
    start := 0
    end := text size
    while(start < end and bytes contains(text at(start)), start = start + 1)
    while(end > start and bytes contains(text at(end - 1)), end = end - 1)
    return text exSlice(start, end)
)

RESTAPI isUtf8TextPlain := method(contentType,
    if(contentType == nil, return false)
    parts := contentType split(";")
    if(parts size == 0 or trimBytes(parts at(0), list(9, 10, 11, 12, 13, 32)) asLowercase != "text/plain",
        return false
    )
    parts exSlice(1) foreach(param,
        separator := param findSeq("=")
        name := if(separator == nil, param, param exSlice(0, separator))
        if(trimBytes(name, list(9, 10, 11, 12, 13, 32)) asLowercase == "charset",
            if(separator == nil, return false)
            value := trimBytes(param exSlice(separator + 1), list(9, 10, 11, 12, 13, 32))
            if(trimBytes(value, list(34)) asLowercase != "utf-8", return false)
        )
    )
    return true
)

RESTAPI get := method(request,
    path := request at("path")

    if (path at(0) == "health",
        db checkReady
        return request sendNoContent
    )

    if (path at(0) == "maintenance",
        if (runtimeMode != "backup", return request errorNotFound)
        if (path size == 2 and path at(1) == "status",
            return request sendData("{\"service\":\"ratings\",\"mode\":\"backup\"}")
        )
        if (path size == 2 and path at(1) == "recipe-ids",
            recipeIds := db getAllRecipeIds
            return request sendData("{\"recipeIds\":" .. recipeIds asJson .. "}")
        )
        return request errorNotFound
    )

    if (path at(0) == "ratings",
        if (path size == 1,
            allRatings := db getAllAverageRatings
            return request sendData(allRatings asJson)
        )
        if (path size == 2,
            id := path at(1)
            userId := request at("query") at("userId")
            if (userId != nil,
                rating := db getUserRating(id, userId)
                if (rating == nil, return request sendData("{\"rating\":null}"))
                return request sendData(Map clone atPut("rating", rating) asJson)
            )
            rating := db getAverageRating(id)
            return request sendData(rating asJson)
        )
    )

    return request errorNotFound
)

RESTAPI head := method(request,
    path := request at("path")
    if (runtimeMode == "testing" and path size == 1 and path at(0) == "ratings",
        return request sendNoContent
    )
    return request errorMethodNotAllowed
)

RESTAPI put := method(request,
    if (runtimeMode == "backup", return request errorMaintenanceMode)
    if (request at("path") at(0) == "ratings",
        id := request at("path") at(1)
        if (id != nil,
        if (request at("payload") != nil,
            if (request at("payload") at("rating") == nil, return request errorBadRequest("Missing rating", "missing-field", "formParameter", "rating"))
            if (request at("payload") at("userId") == nil, return request errorBadRequest("Missing userId", "missing-field", "formParameter", "userId"))

            rating := request at("payload") at("rating") asNumber
            if (list(1, 2, 3, 4, 5) contains(rating) == false, return request errorBadRequest("Rating must be one of 1, 2, 3, 4, or 5", "invalid-field", "formParameter", "rating"))

            userId := request at("payload") at("userId")
            data := db addRating(id, rating, userId) asJson
            return request sendData(data)
            )
        )
        return request errorBadRequest("Missing rating", "missing-field", "formParameter", "rating")
    )

    return request errorNotFound
)

RESTAPI post := method(request,
    path := request at("path")
    if (runtimeMode != "backup" or path size != 3 or
        path at(0) != "maintenance" or path at(1) != "recipes" or
        path at(2) != "purge",
        return request errorNotFound
    )
    contentType := request at("headers") at("content-type")
    if (isUtf8TextPlain(contentType) not,
        return request errorUnsupportedContentType
    )
    id := request at("rawPayload")
    if (id size == 0 or id containsSeq("\0") or Encoding validUtf8(id) not,
        return request errorBadRequest("Invalid recipe ID", "invalid-input", nil, nil)
    )
    db deleteRecipeRatings(id)
    return request sendNoContent
)

RESTAPI delete := method(request,
    path := request at("path")
    if (runtimeMode == "backup", return request errorMaintenanceMode)
    if (path at(0) == "ratings" and path size == 2 and path at(1) != "",
        userId := request at("query") at("userId")
        if (userId == nil,
            return request errorBadRequest("Missing userId", "missing-field", "queryParameter", "userId")
        )
        data := db deleteRating(path at(1), userId) asJson
        return request sendData(data)
    )
    collection := path size == 1 or (path size == 2 and path at(1) == "")
    if (runtimeMode == "testing",
    if (collection,
    if (path at(0) == "ratings",
        db clear
        return request sendNoContent
    )))

    return request errorMethodNotAllowed
)

RESTAPI routeRequest := method(request,
    httpMethod := request at("method") asLowercase
    if (self getSlot(httpMethod) == nil,
        return request errorMethodNotAllowed,
        return self getSlot(httpMethod) call(request)
    )
)
