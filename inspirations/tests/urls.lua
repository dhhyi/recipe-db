local json = require "dkjson"
local location, handlers, original_milua, original_log, owned

local function read_data()
    local file = assert(io.open(location, "r"))
    local data = assert(file:read("*a"))
    assert(file:close())
    return data
end

local function get_urls(get)
    local body = get({"recipe"})
    return json.decode(body)
end

local function start()
    handlers = {}
    package.loaded.milua = {
        add_handler = function(method, path, handler)
            handlers[method .. " " .. path] = handler
        end,
        start = function() end
    }
    package.loaded.milua_log = {add_logger = function() end}
    local env = setmetatable({
        os = setmetatable({}, {__index = os}),
        print = function() end
    }, {__index = _G})
    env.os.getenv = function(name)
        if name == "MODE" then return "testing" end
        if name == "DATA_LOCATION" then return location end
    end
    assert(loadfile("server.lua", "t", env))()
    return handlers["PUT /inspirations/..."], handlers["GET /inspirations/..."]
end

describe("inspiration URL validation", function()
    before_each(function()
        original_milua, original_log = package.loaded.milua, package.loaded.milua_log
        location = "lua_modules/.url-validation-test.json"
        owned = false
        assert(os.execute("set -C; : > " .. location),
               "URL validation fixture is already in use")
        owned = true
        local existing = io.open(location .. ".tmp", "r")
        if existing then
            assert(existing:close())
            assert(os.remove(location))
            owned = false
            error("URL validation temporary file already exists")
        end
        local file = assert(io.open(location, "w"))
        assert(file:write("{}"))
        assert(file:close())
    end)

    after_each(function()
        package.loaded.milua, package.loaded.milua_log = original_milua, original_log
        if owned then
            for _, path in ipairs({location .. ".tmp", location}) do
                local removed, message, code = os.remove(path)
                assert(removed or code == 2, message)
            end
        end
    end)

    it("reports all invalid URLs without changing memory or persisted data", function()
        local original = '{"recipe":["legacy invalid URL"]}'
        local file = assert(io.open(location, "w"))
        assert(file:write(original))
        assert(file:close())
        local put, get = start()
        assert.are.same({"legacy invalid URL"}, get_urls(get))
        local body, headers = put({"recipe"}, nil, nil,
                                  json.encode({"https://", "https://example.com", "http://127.1"}))
        assert.are.equal("422", headers[":status"])
        assert.are.equal("application/problem+json", headers["Content-Type"])
        local problem = json.decode(body)
        assert.are.equal("schema-validation-failed", problem.code)
        assert.is_nil(problem.field)
        assert.are.equal("/0", problem.errors[1].pointer)
        assert.are.equal("/2", problem.errors[2].pointer)
        assert.are.equal(2, #problem.errors)
        assert.is_truthy(problem.errors[1].detail)
        assert.is_truthy(problem.errors[2].detail)
        assert.are.equal(original, read_data())
        assert.are.same({"legacy invalid URL"}, get_urls(get))
        local _, reopened = start()
        assert.are.same({"legacy invalid URL"}, get_urls(reopened))
    end)

    it("rejects malformed UTF-8 bytes", function()
        local put = start()
        local _, headers = put({"recipe"}, nil, nil, json.encode({"https://example.com/\255"}))
        assert.are.equal("422", headers[":status"])
    end)
end)
