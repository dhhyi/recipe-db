local json = require "dkjson"
local signal = require "posix.signal"
local root, location

local function exists(path)
    local file = io.open(path, "r")
    if not file then return false end
    file:close()
    return true
end

local function read_data(path)
    local file = io.open(path or location, "r")
    if not file then return nil end
    local contents = file:read("*a")
    file:close()
    return contents
end

local function write_data(contents, path)
    local file = assert(io.open(path or location, "w"))
    assert(file:write(contents))
    assert(file:close())
end

local function start(mode, options)
    options = options or {}
    local selected_location = options.location or location
    if selected_location:sub(-5) ~= ".json" then
        selected_location = selected_location .. "/db.json"
    end
    local handlers, started, messages, shutdown = {}, false, {}, nil
    package.loaded["posix.signal"] = {
        SIGTERM = signal.SIGTERM,
        signal = function(signum, handler)
            assert.are.equal(signal.SIGTERM, signum)
            shutdown = handler
            return true
        end
    }
    package.loaded.milua = {
        add_handler = function(method, path, handler)
            handlers[method .. " " .. path] = handler
        end,
        start = function() started = true end
    }
    package.loaded.milua_log = {add_logger = function() end}
    local environment = setmetatable({
        os = setmetatable({}, {__index = os}),
        io = setmetatable({}, {__index = io}),
        print = function() end
    }, {__index = _G})
    environment.os.getenv = function(name)
        if name == "MODE" then return mode end
        if name == "DATA_LOCATION" then
            return options.location or location
        end
        return nil
    end
    environment.os.exit = function(code, close_state)
        error({exit_code = code, close_state = close_state})
    end
    environment.io.stderr = {
        write = function(_, ...)
            table.insert(messages, table.concat({...}))
        end
    }
    environment.io.open = function(path, access)
        if options.read_error and path == selected_location and access == "r" then
            return nil, "Permission denied", 13
        end
        if options.write_error and path == selected_location .. ".tmp" then
            return nil, "Permission denied", 13
        end
        return io.open(path, access)
    end
    local ok, failure = pcall(assert(loadfile("server.lua", "t", environment)))
    if not ok then
        assert(type(failure) == "table" and failure.exit_code == 1,
               tostring(failure))
    end
    assert(started == ok)
    return ok, handlers, table.concat(messages), shutdown
end

local function status(handlers, route, expected, ...)
    local _, headers = assert(handlers[route], route)(...)
    assert.are.equal(tostring(expected), headers[":status"] or "200", route)
end

describe("inspirations storage and modes", function()
    local original_milua, original_milua_log, original_signal

    before_each(function()
        root, location = nil, nil
        original_milua, original_milua_log = package.loaded.milua,
                                             package.loaded.milua_log
        original_signal = package.loaded["posix.signal"]
        local temporary = assert(io.popen("mktemp -d"))
        root = assert(temporary:read("*l"))
        assert(temporary:close())
        location = root .. "/db.json"
    end)

    after_each(function()
        package.loaded.milua, package.loaded.milua_log = original_milua,
                                                         original_milua_log
        package.loaded["posix.signal"] = original_signal
        if not root then return end
        for _, path in ipairs({
            root .. "/db.json.tmp", root .. "/db.json",
            root .. "/fresh-root/db.json.tmp", root .. "/fresh-root/db.json",
            root .. "/fresh-root", root .. "/missing-backup-root/db.json.tmp",
            root .. "/missing-backup-root/db.json",
            root .. "/missing-backup-root", root
        }) do
            local removed, message, code = os.remove(path)
            assert(removed or code == 2, message)
        end
    end)

    it("initializes missing storage in application modes", function()
        assert(start())
        assert(read_data() == "[]")
        assert(os.remove(location))
        for _, mode in ipairs({"production", "testing"}) do
            assert(start(mode))
            assert(read_data() == "[]")
            assert(os.remove(location))
        end
    end)

    it("does not create missing backup storage", function()
        local ok, _, message = start("backup")
        assert(not ok and message:find("application data missing", 1, true))
        assert(read_data() == nil and not exists(location .. ".tmp"))
        local missing_root = root .. "/missing-backup-root"
        ok = start("backup", {location = missing_root .. "/db.json"})
        assert(not ok and not exists(missing_root))
    end)

    it("creates the storage directory in testing mode", function()
        local fresh_root = root .. "/fresh-root"
        assert(start("testing", {location = fresh_root}))
        assert(read_data(fresh_root .. "/db.json") == "[]")
    end)

    it("reports initialization write failures", function()
        for _, mode in ipairs({"production", "testing"}) do
            local ok, _, message = start(mode, {write_error = true})
            assert(not ok and message:find("Cannot initialize", 1, true))
            assert(read_data() == nil and not exists(location .. ".tmp"))
        end
    end)

    local populated =
        '{"recipe":["https://example.com"],"second":["https://second.example.com"]}'

    it("handles SIGTERM with runtime cleanup without changing stored data", function()
        write_data(populated)
        for _, mode in ipairs({"production", "testing", "backup"}) do
            local loaded, _, _, shutdown = start(mode)
            assert(loaded)
            local ok, stopped = pcall(shutdown)
            assert.is_false(ok)
            assert.are.same({exit_code = 0, close_state = true}, stopped)
            assert.are.equal(populated, read_data())
        end
    end)

    it("defaults to production mode", function()
        write_data(populated)
        local loaded, default_handlers = start()
        assert(loaded)
        for _, route in
            ipairs({"DELETE /inspirations", "DELETE /inspirations/"}) do
            status(default_handlers, route, 404)
        end
        for _, route in ipairs({"HEAD /inspirations", "HEAD /inspirations/"}) do
            assert(default_handlers[route] == nil, route)
        end
        assert(read_data() == populated)
        status(default_handlers, "DELETE /inspirations/...", 204, {"recipe"})
        assert(json.decode(read_data()).recipe == nil)
    end)

    it("preserves storage and memory when writes fail", function()
        for _, operation in ipairs({
            {
                mode = "production",
                route = "PUT /inspirations/...",
                args = {
                    {"recipe"}, false, false, '["https://changed.example.com"]'
                }
            },
            {
                mode = "production",
                route = "DELETE /inspirations/...",
                args = {{"recipe"}}
            }, {mode = "testing", route = "DELETE /inspirations", args = {}}, {
                mode = "backup",
                route = "POST /maintenance/recipes/purge",
                args = {
                    false, false, {["content-type"] = "text/plain"}, "recipe"
                }
            }
        }) do
            write_data(populated)
            local started, handlers =
                start(operation.mode, {write_error = true})
            assert(started)
            local body, headers = handlers[operation.route](table.unpack(
                                                                operation.args))
            assert(headers[":status"] == "500" and json.decode(body).code ==
                       "storage-error", operation.route)
            assert(read_data() == populated,
                   operation.route .. " changed storage")
            for id, url in pairs({
                recipe = "https://example.com",
                second = "https://second.example.com"
            }) do
                local current = handlers["GET /inspirations/..."]({id})
                local urls = json.decode(current)
                assert(#urls == 1 and urls[1] == url,
                       operation.route .. " changed memory")
            end
        end
    end)

    it("rejects storage read failures without modifying data", function()
        for _, mode in ipairs({"production", "testing", "backup"}) do
            write_data(populated)
            local ok, _, message = start(mode, {read_error = true})
            assert(not ok and message:find("Permission denied", 1, true))
            assert(read_data() == populated)
        end
    end)

    it("rejects invalid storage without modifying it", function()
        for _, invalid in ipairs({
            "not JSON", '{"recipe":"not a list"}', '{"recipe":[4]}'
        }) do
            write_data(invalid)
            for _, mode in ipairs({"production", "testing", "backup"}) do
                local ok = start(mode)
                assert(not ok,
                       "Invalid inspirations storage was accepted in " .. mode)
                assert(read_data() == invalid,
                       "Rejected startup changed inspirations data")
            end
        end
    end)

    it("rejects invalid modes without modifying storage", function()
        write_data(populated)
        for _, mode in ipairs({"", "invalid"}) do
            local original = read_data()
            local ok = start(mode)
            assert(not ok, "Invalid runtime mode was accepted")
            assert(read_data() == original,
                   "Invalid mode startup changed inspirations data")
        end
    end)

    it("enforces health, maintenance, reset and mutation mode boundaries",
       function()
        for _, mode in ipairs({"production", "testing", "backup"}) do
            write_data(populated)
            local loaded, handlers = start(mode)
            assert(loaded)
            status(handlers, "GET /health", 204)

            local expected = mode == "backup" and "200" or "404"
            for _, suffix in ipairs({"", "/"}) do
                local status_body, status_headers =
                    handlers["GET /maintenance/status" .. suffix]()
                local ids_body, ids_headers =
                    handlers["GET /maintenance/recipe%-ids" .. suffix]()
                assert((status_headers[":status"] or "200") == expected)
                assert((ids_headers[":status"] or "200") == expected)
                if mode == "backup" then
                    assert(json.decode(status_body).service == "inspirations")
                    assert(json.decode(status_body).mode == "backup")
                    local ids = json.decode(ids_body).recipeIds
                    assert(#ids == 2 and ids[1] == "recipe" and ids[2] ==
                               "second")
                end
            end
            for _, route in ipairs({
                "POST /maintenance/recipes/purge",
                "POST /maintenance/recipes/purge/"
            }) do
                if mode == "backup" then
                    status(handlers, route, 415)
                else
                    status(handlers, route, 404, nil, nil,
                           {["content-type"] = "text/plain"}, "recipe")
                    assert(read_data() == populated)
                end
            end

            for _, route in ipairs({
                "DELETE /inspirations", "DELETE /inspirations/"
            }) do
                if mode == "testing" then
                    write_data(populated)
                    loaded, handlers = start(mode)
                    assert(loaded)
                end
                status(handlers, route, mode == "testing" and 204 or 404)
                if mode == "testing" then
                    assert(read_data() == "[]")
                else
                    assert(read_data() == populated)
                end
            end

            for _, route in
                ipairs({"HEAD /inspirations", "HEAD /inspirations/"}) do
                if mode == "testing" then
                    local body, headers = assert(handlers[route])()
                    assert(body == nil and headers[":status"] == "204", route)
                else
                    assert(handlers[route] == nil, route)
                end
            end

            if mode == "backup" then
                status(handlers, "PUT /inspirations/...", 503, {"recipe"}, nil,
                       nil, '["https://changed.example.com"]')
                status(handlers, "DELETE /inspirations/...", 503, {"recipe"})
                assert(read_data() == populated)
            elseif mode == "production" then
                status(handlers, "DELETE /inspirations/...", 204, {"recipe"})
                assert(json.decode(read_data()).recipe == nil)
            end
        end
    end)

    it("purges recipe data in backup mode", function()
        local opaque_id = "  café/%\" \n"
        for _, route in ipairs({
            "POST /maintenance/recipes/purge",
            "POST /maintenance/recipes/purge/"
        }) do
            write_data(json.encode({
                [opaque_id] = {"https://example.com"},
                ["café/%\""] = {"https://similar.example.com"},
                second = {"https://second.example.com"}
            }))
            local loaded, handlers = start("backup")
            assert(loaded)
            local original = read_data()
            local body, headers
            for _, content_type in ipairs({
                "image/png", "text/plain; charset=iso-8859-1",
                "text/plain; charset=utf-8; charset=ascii",
                "text/plain; charset"
            }) do
                body, headers = handlers[route](nil, nil,
                    {["content-type"] = content_type}, opaque_id)
                assert(headers[":status"] == "415" and
                           json.decode(body).code == "unsupported-content-type")
                assert(read_data() == original)
            end
            for _, invalid in ipairs({"", "\255"}) do
                body, headers = handlers[route](nil, nil,
                    {["content-type"] = "text/plain"}, invalid)
                assert(headers[":status"] == "400" and
                           json.decode(body).code == "invalid-input")
            end
            assert(read_data() == original)
            for _, content_type in ipairs({
                "text/plain", "Text/Plain; charset=utf-8",
                'text/plain; charset="UTF-8"'
            }) do
                write_data(original)
                loaded, handlers = start("backup")
                assert(loaded)
                status(handlers, route, 204, nil, nil,
                       {["content-type"] = content_type}, opaque_id)
                local remaining = json.decode(read_data())
                assert(remaining[opaque_id] == nil and remaining.second ~= nil and
                           remaining["café/%\""] ~= nil)
                status(handlers, route, 204, nil, nil,
                       {["content-type"] = content_type}, opaque_id)
            end
            assert(start("backup"))
        end
    end)

end)
