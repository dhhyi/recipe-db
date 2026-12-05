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

    it("validates web URLs while preserving trimmed input", function()
        local put, get = start()
        local accepted = {
            "HTTPS://Example.COM.:443/a%20b?q=✓#章",
            "https://例え.テスト/食べ物?料理=美味しい#部分",
            "https://xn--bcher-kva.example/path",
            "https://faß.de/",
            "https://b%C3%BCcher.example/",
            "https://example.com/?private=\238\128\128",
            "https://example.com:0/",
            "https://example.com./"
        }
        for _, value in ipairs(accepted) do
            local body, headers = put({"recipe"}, nil, nil,
                                      json.encode({" \194\160" .. value .. "\227\128\128 "}))
            assert.are.equal("201", headers[":status"], value .. " " .. tostring(body))
            assert.are.same({value}, get_urls(get))
        end
        local rejected = {
            "https://", "/path", "ftp://example.com",
            "https://user@example.com",
            "https://" .. "user" .. ":" .. "password" .. "@example.com",
            "https://127.0.0.1", "https://[::1]", "http://127.1",
            "http://0x7f000001", "http://2130706433",
            "http://localhost", "http://myserver", "http://a.LOCALHOST.",
            "http://x.local.", "http://HOME.ARPA.", "http://x.home.arpa",
            "http://x。ＬＯＣＡＬＨＯＳＴ。", "http://x。ｈｏｍｅ。ａｒｐａ。",
            "https://example.com/%", "https://example.com/%xz",
            "https://%zz.example", "https://xn--.example",
            "https://xn--a.example", "https://ab--cd.example",
            "https://a\226\128\141b.example",
            "https://-bad.example", "https://a..example",
            "https://example.com:65536", "https://example.com:abc",
            "https://example.com:", "https://example.com/has space",
            "https://example.com/\194\160inside", "https://example.com/\nmore",
            "https://example.com/path|junk", "https://example.com/#fragment#junk",
            "https://example.com/#fragment?private=\238\128\128",
            "https://example.com/\255", "https://example.com/\0"
        }
        for _, value in ipairs(rejected) do
            local body, headers = put({"recipe"}, nil, nil, json.encode({value}))
            assert.are.equal("422", headers[":status"], value .. " " .. tostring(body))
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

    it("reports actionable details for malformed escapes and ports", function()
        local put = start()
        local body, headers = put({"recipe"}, nil, nil, json.encode({
            "https://example.com:abc", "https://example.com:65536",
            "https://example.com:", "https://example.com/%xz",
            "https://example.com/%", "not a URL"
        }))
        assert.are.equal("422", headers[":status"])
        local errors = json.decode(body).errors
        for i = 1, 3 do
            assert.are.equal("Enter a port number between 0 and 65535.", errors[i].detail)
        end
        for i = 4, 5 do
            assert.are.equal("Percent escapes must contain two hexadecimal digits.", errors[i].detail)
        end
        assert.are.equal("Remove whitespace within the URL, or encode spaces in the path or query as %20.", errors[6].detail)
    end)

    it("reports local-use hosts and embedded whitespace without changing stored data", function()
        local put, get = start()
        assert.are.equal("201", select(2, put({"recipe"}, nil, nil,
                                             json.encode({"https://example.com/retained"})))[":status"])
        local before = read_data()
        local body, headers = put({"recipe"}, nil, nil, json.encode({
            "http://localhost", "http://x.local.", "http://x。ＬＯＣＡＬＨＯＳＴ。",
            "http://home.arpa", "http://x.home.arpa.",
            "https://example.com/has space", "https://example.com/\194\160inside",
            "https://example.com/\nmore", "https://127.1"
        }))
        assert.are.equal("422", headers[":status"])
        local errors = json.decode(body).errors
        assert.are.equal(9, #errors)
        for i = 1, 9 do assert.are.equal("/" .. (i - 1), errors[i].pointer) end
        for i = 1, 5 do
            assert.are.equal("Use a host outside localhost, local, and home.arpa and their subdomains.", errors[i].detail)
        end
        for i = 6, 8 do
            assert.are.equal("Remove whitespace within the URL, or encode spaces in the path or query as %20.", errors[i].detail)
        end
        assert.are.equal("Enter a valid HTTP or HTTPS URL with a multi-label domain name and no credentials.", errors[9].detail)
        assert.are.equal(before, read_data())
        assert.are.same({"https://example.com/retained"}, get_urls(get))
    end)

    it("rejects malformed or non-string arrays atomically", function()
        local original = '{"recipe":["https://retained.example.com"]}'
        local file = assert(io.open(location, "w"))
        assert(file:write(original))
        assert(file:close())
        local put, get = start()
        for _, body in ipairs({
            '[null,"https://valid.example.com","invalid"]',
            '["https://valid.example.com",null,"invalid"]',
            '["https://valid.example.com","invalid",null]',
            '["https://valid.example.com",true]',
            '{"1":"https://valid.example.com"}', '[]', 'null', '["unterminated"'
        }) do
            local response, headers = put({"recipe"}, nil, nil, body)
            assert.are.equal("400", headers[":status"], body)
            assert.are.equal("invalid-input", json.decode(response).code)
            assert.are.equal(original, read_data())
            assert.are.same({"https://retained.example.com"}, get_urls(get))
        end
        local _, reopened = start()
        assert.are.same({"https://retained.example.com"}, get_urls(reopened))
    end)
end)
