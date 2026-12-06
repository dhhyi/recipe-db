Request := Map clone

Request setMethod := method(method,
    return self atPut("method", method)
)

Request setPath := method(path,
    return self atPut("path", path split("/") exSlice(1))
)

Request setQuery := method(query,
    return self atPut("query", CGI parseString(query))
)

Request setTarget := method(target,
    separator := target findSeq("?")
    return if (separator,
        setPath(target exSlice(0, separator))
        setQuery(target exSlice(separator + 1)),
        setPath(target)
        setQuery("")
    )
)

Request setPayload := method(payload,
    self atPut("rawPayload", payload)
    return self atPut("payload", CGI parseString(payload))
)

Request setHeaders := method(headers,
    return self atPut("headers", headers)
)

Request prettyPath := method(
    path := self at("path")
    return if (path == nil, "", "/" .. path join("/"))
)

Request verbose := System getEnvironmentVariable("VERBOSE") == "true"

Request send := method(code, message, data, contentType,
    if (verbose,
        File standardError write((self at("method")), " ", self prettyPath, " ", code, " ", message, "\n")
    )

    return "Status: " .. code .. " " .. message .. "\r\nContent-Type: " ..
        if(contentType == nil, "application/json", contentType) .. "\r\n\r\n" ..
        if(data == nil, "", data)
)

Request sendData := method(data,
    return self send("200", "OK", data)
)

Request sendNoContent := method(
    return self send("204", "No Content", nil)
)

Request error := method(code, message,
    return self send(code, message, nil)
)

Request errorBadRequest := method(detail, code, locator, field,
    ## RFC 9457 Problem Details body, mirroring the recipes service's error shape.
    problem := Map clone atPut("type", "about:blank") atPut("title", "Bad Request") atPut("status", 400) atPut("detail", detail) atPut("code", code)
    if (locator != nil, problem atPut("errors", list(Map clone atPut("detail", detail) atPut(locator, field))))
    return self send("400", "Bad Request", problem asJson, "application/problem+json")
)

Request errorUnsupportedContentType := method(
    problem := Map clone atPut("type", "about:blank") atPut("title", "Unsupported Media Type") atPut("status", 415) atPut("detail", "Expected UTF-8 text/plain") atPut("code", "unsupported-content-type")
    return self send("415", "Unsupported Media Type", problem asJson, "application/problem+json")
)

Request errorMaintenanceMode := method(
    problem := Map clone atPut("type", "about:blank") atPut("title", "Service Unavailable") atPut("status", 503) atPut("detail", "Application writes are unavailable during backup maintenance") atPut("code", "maintenance-mode")
    return self send("503", "Service Unavailable", problem asJson, "application/problem+json")
)

Request errorStorage := method(
    problem := Map clone atPut("type", "about:blank") atPut("title", "Internal Server Error") atPut("status", 500) atPut("detail", "Cannot access rating storage") atPut("code", "storage-error")
    return self send("500", "Internal Server Error", problem asJson, "application/problem+json")
)

Request errorNotFound := method(
    problem := Map clone atPut("type", "about:blank") atPut("title", "Not Found") atPut("status", 404) atPut("detail", "Route not found") atPut("code", "not-found")
    return self send("404", "Not Found", problem asJson, "application/problem+json")
)

Request errorMethodNotAllowed := method(
    problem := Map clone atPut("type", "about:blank") atPut("title", "Method Not Allowed") atPut("status", 405) atPut("detail", "Method not allowed") atPut("code", "method-not-allowed")
    return self send("405", "Method Not Allowed", problem asJson, "application/problem+json")
)

Request errorInternalServerError := method(
    problem := Map clone atPut("type", "about:blank") atPut("title", "Internal Server Error") atPut("status", 500) atPut("detail", "The request could not be completed") atPut("code", "internal-server-error")
    return self send("500", "Internal Server Error", problem asJson, "application/problem+json")
)
