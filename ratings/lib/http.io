CGI := Object clone
CGI parseString := method(input,
    result := Map clone
    if(input == nil, return result)
    input splitNoEmpties("&") foreach(pair,
        fields := pair splitNoEmpties("=")
        if(fields size == 2,
            key := fields at(0) asMutable replaceSeq("+", " ") asString
            value := Encoding decodeFormValue(fields at(1))
            if(result hasKey(key),
                previous := result at(key)
                if(previous type == "List",
                    previous append(value),
                    result atPut(key, list(previous, value))
                ),
                result atPut(key, value)
            ),
            if(fields size > 0, result atPut(fields at(0), nil))
        )
    )
    return result
)

RESTAPI db := DB
RESTAPI runtimeMode := System getEnvironmentVariable("MODE")
if(RESTAPI runtimeMode == nil, RESTAPI runtimeMode = "production")

handle := method(
    request := Request clone
    request setMethod(System getEnvironmentVariable("REQUEST_METHOD"))
    request setPath(System getEnvironmentVariable("PATH_INFO"))
    headers := Map clone
    headers atPut("content-type", System getEnvironmentVariable("HTTP_CONTENT_TYPE"))
    request setHeaders(headers)
    body := File standardInput readToEnd asString
    failure := try(
        request setQuery(System getEnvironmentVariable("QUERY_STRING"))
        if(request at("method") == "POST",
            request atPut("rawPayload", body),
            request setPayload(body)
        )
    )
    response := nil
    if(failure,
        response = request errorBadRequest("Invalid UTF-8 in request", "invalid-input", nil),
        failure = try(response = RESTAPI routeRequest(request))
        if(failure,
            File standardError write("Rating storage request failed: ", failure error, "\n")
            response = request errorStorage
        )
    )
    File standardOutput write(response)
    return nil
)
