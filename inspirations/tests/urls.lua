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

    it("preserves legacy data in memory and on disk after rejections", function()
        local original = '{"recipe":["legacy invalid URL"]}'
        local file = assert(io.open(location, "w"))
        assert(file:write(original))
        assert(file:close())
        local put, get = start()
        assert.are.same({"legacy invalid URL"}, get_urls(get))
        local body, headers = put({"recipe"}, nil, nil,
                                  json.encode({"https://", "https://example.com", "http://127.1"}))
        assert.are.equal("422", headers[":status"])
        local problem = json.decode(body)
        assert.is_nil(problem.field)
        assert.are.equal(original, read_data())
        assert.are.same({"legacy invalid URL"}, get_urls(get))
        local malformed, malformed_headers = put({"recipe"}, nil, nil,
                                         '[null,"https://valid.example.com","invalid"]')
        assert.are.equal("400", malformed_headers[":status"])
        local malformed_problem = json.decode(malformed)
        assert.are.equal("invalid-input", malformed_problem.code)
        assert.are.same({{pointer = "/0", detail = malformed_problem.detail}},
                        malformed_problem.errors)
        assert.is_nil(malformed_problem.field)
        assert.are.equal(original, read_data())
        assert.are.same({"legacy invalid URL"}, get_urls(get))
        local _, reopened = start()
        assert.are.same({"legacy invalid URL"}, get_urls(reopened))
    end)

    it("locates invalid JSON roots but not malformed JSON", function()
        local put = start()
        for _, input in ipairs({'{}', '[]', '"text"'}) do
            local body, headers = put({"recipe"}, nil, nil, input)
            local problem = json.decode(body)
            assert.are.equal("400", headers[":status"])
            assert.are.same({{pointer = "", detail = problem.detail}}, problem.errors)
            assert.is_nil(problem.field)
        end
        local body = put({"recipe"}, nil, nil, "{")
        local problem = json.decode(body)
        assert.is_nil(problem.errors)
        assert.is_nil(problem.field)
    end)

    it("rejects malformed UTF-8 bytes", function()
        local put = start()
        local _, headers = put({"recipe"}, nil, nil, json.encode({"https://example.com/\255"}))
        assert.are.equal("422", headers[":status"])
    end)
end)
