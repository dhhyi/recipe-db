Regex clone
doFile("lib/routes.io")

RESTAPI parseRequest := method(aSocket,
    requestData := aSocket readUntilSeq("\r\n\r\n")

    header := requestData split("\r\n") at(0) split(" ")
    httpMethod := header at(0)

    request := Request clone
    request setMethod (httpMethod)
    request setTarget (header at(1))

    headers := Map clone
    headerRegex := "([^:\r\n]+):\\s*([^\r\n]*)" asRegex
    requestData split("\r\n") foreach(line,
        matches := line allMatchesOfRegex(headerRegex)
        if (matches size > 0,
            values := matches at(0)
            headers atPut(values at(1) asLowercase, values at(2))
        )
    )
    request setHeaders(headers)

    contentLength := self contentLength(headers)
    if (contentLength != nil,
        payload := aSocket readBytes(contentLength)
        request setPayload (payload asString)
    )

    return request
)

RESTAPI contentLength := method(headers,
    value := headers at("content-length")
    if (value == nil, return nil)
    matches := value allMatchesOfRegex("^\\s*(\\d+)\\s*$" asRegex)
    if (matches size == 0, return nil)
    matches at(0) at(1) asNumber
)

RESTAPI verbose := System getEnvironmentVariable("VERBOSE") == "true"

RESTAPI handleSocketFromServer := method(aSocket, aServer, db,
    self db := db

    db formatSingle := method(id, rating, count,
        roundedRating := ((rating * 2) round) / 2
        return Map clone atPut("id", id) atPut("rating", roundedRating) atPut("count", count)
    )

    while(aSocket isOpen,
        request := parseRequest(aSocket)
        if (verbose,
            writeln(request at("method") .. " " .. request prettyPath)
        )

        e := try(
            data := routeRequest(request)
            if (data != nil, aSocket write(data))
        )
        e catch(Exception,
            writeln("Exception: " .. e showStack)
            aSocket write(Request errorInternalServerError)
        )

        aSocket readBuffer empty
        aSocket close
    )
)
