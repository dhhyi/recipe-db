CGI := Object clone

CGI parseString := method(input,
    result := Map clone
    if (input == nil, return result)
    normalized := input asMutable replaceSeq("+", " ")
    normalized splitNoEmpties("&") foreach(pair,
        fields := pair splitNoEmpties("=")
        if (fields size == 2,
            key := fields at(0)
            value := URL decode(fields at(1))
            if (result hasKey(key),
                previous := result at(key)
                if (previous type == "List",
                    previous append(value),
                    result atPut(key, list(previous, value))
                ),
                result atPut(key, value)
            ),
            if (fields size > 0, result atPut(fields at(0), nil))
        )
    )
    return result
)

Request send := method(code, message, data, contentType,
    response := Object clone
    response status := code asNumber
    response contentType := if(data == nil, "", if(contentType == nil, "application/json", contentType))
    response body := if(data == nil, "", data)
    return response
)

RESTAPI db := DB
RESTAPI runtimeMode := System getEnvironmentVariable("MODE")

invalidBody := method(
    return Request errorBadRequest("Cannot read request body", "invalid-input", nil)
)

invalidEncoding := method(
    return Request errorBadRequest("Invalid UTF-8 in request", "invalid-input", nil)
)

handle := method(
    request := Request clone
    request setMethod(requestMethod)
    request setTarget(requestPath)
    headers := Map clone
    if (requestContentType != nil, headers atPut("content-type", requestContentType))
    request setHeaders(headers)
    if (requestMethod == "POST",
        request atPut("rawPayload", requestBody),
        request setPayload(requestBody)
    )
    if (invalidInput, return invalidEncoding)
    if (requestMethod == "POST" and requestPath == "/__ratings_startup",
        failure := try(DB initialize(RESTAPI runtimeMode))
        if (failure,
            writeln("Rating storage initialization failed: ", failure error)
            return request errorStorage
        )
        return request sendNoContent
    )
    response := nil
    failure := try(response = RESTAPI routeRequest(request))
    if (failure,
        writeln("Rating request failed: ", failure error)
        return if(sqlFailed, request errorStorage, request errorInternalServerError)
    )
    return response
)
