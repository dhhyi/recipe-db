local app = require "milua"
local json = require "dkjson"
local logger = require("milua_log")
local url_validator = require "inspirations_url"
local signal = require "posix.signal"

assert(signal.signal(signal.SIGTERM, function()
    io.stdout:write("Shutting down inspirations\n")
    -- Finalize Lua-owned files and native sockets before exiting.
    os.exit(0, true)
end))

local mode = os.getenv("MODE") or "production"
if mode ~= "production" and mode ~= "testing" and mode ~= "backup" then
    io.stderr:write("Invalid MODE; expected production, testing or backup\n")
    os.exit(1)
end

local data = {}

local function database_location()
    local location = os.getenv("DATA_LOCATION")
    if location == nil then
        location = "data/db.json"
    else
        local ending = ".json"
        if location:sub(-#ending) ~= ending then
            location = location .. "/db.json"
        end
    end
    return location
end

local db_location = database_location()
local data_root = db_location:match("^(.*)/[^/]*$") or "."
if data_root == "" then data_root = "/" end
print("Database location: " .. db_location)

local function shell_quote(value) return "'" .. value:gsub("'", "'\\''") .. "'" end

-- function that loads data from a file
local function load_data()
    local file, open_error, error_code = io.open(db_location, "r")
    if not file then
        if error_code == 2 then return false end
        io.stderr:write("Cannot read inspirations storage: ",
                        tostring(open_error), "\n")
        os.exit(1)
    end
    if file then
        local contents = file:read("*a")
        file:close()
        local loaded, _, decode_error = json.decode(contents)
        if type(loaded) ~= "table" then
            io.stderr:write("Cannot read inspirations storage: ",
                            tostring(decode_error or "expected a JSON object"),
                            "\n")
            os.exit(1)
        end
        for recipe_id, urls in pairs(loaded) do
            if type(recipe_id) ~= "string" or type(urls) ~= "table" then
                io.stderr:write(
                    "Cannot read inspirations storage: invalid recipe record\n")
                os.exit(1)
            end
            for _, url in pairs(urls) do
                if type(url) ~= "string" then
                    io.stderr:write(
                        "Cannot read inspirations storage: invalid URL record\n")
                    os.exit(1)
                end
            end
        end
        data = loaded
    end
    return true
end

-- function that saves data to a file
local function save_data(updated_data)
    local temporary_location = db_location .. ".tmp"
    local file, open_error = io.open(temporary_location, "w")
    if not file then return false, open_error end
    local written, write_error = file:write(json.encode(updated_data))
    local closed, close_error = file:close()
    if not written or not closed then
        os.remove(temporary_location)
        return false, write_error or close_error
    end
    local renamed, rename_error = os.rename(temporary_location, db_location)
    if not renamed then
        os.remove(temporary_location)
        return false, rename_error
    end
    return true
end

local function check_input(array)
    if type(array) ~= "table" or not getmetatable(array) or
        getmetatable(array).__jsontype ~= "array" or #array == 0 then
        return false, ""
    end

    local count = 0
    for k, v in pairs(array) do
        if type(k) ~= "number" or k < 1 or k % 1 ~= 0 or type(v) ~= "string" then
            return false, type(k) == "number" and "/" .. (k - 1) or ""
        end
        count = count + 1
    end
    if count ~= #array then return false, "" end

    return true
end

-- RFC 9457 Problem Details body, mirroring the recipes service's error shape.
local function problem_details(status, title, detail, code, errors)
    local problem = {
        type = "about:blank",
        title = title,
        status = status,
        detail = detail,
        code = code
    }
    if errors then problem.errors = errors end
    local body = json.encode(problem)
    return body, {
        ["Content-Type"] = "application/problem+json",
        [":status"] = tostring(status)
    }
end

local function maintenance_status()
    if mode ~= "backup" then
        return problem_details(404, "Not Found", "Route not found", "not-found")
    end
    return json.encode({service = "inspirations", mode = "backup"}),
           {["Content-Type"] = "application/json"}
end

local function maintenance_recipe_ids()
    if mode ~= "backup" then
        return problem_details(404, "Not Found", "Route not found", "not-found")
    end
    local ids = {}
    for recipe_id in pairs(data) do table.insert(ids, recipe_id) end
    table.sort(ids)
    return json.encode({recipeIds = ids}),
           {["Content-Type"] = "application/json"}
end

local function is_utf8_text_plain(content_type)
    if type(content_type) ~= "string" then return false end
    local media_type, parameters = content_type:match("^([^;]*)(.*)$")
    if media_type:match("^%s*(.-)%s*$"):lower() ~= "text/plain" then
        return false
    end
    for parameter in parameters:gmatch("[^;]+") do
        local name, value = parameter:match("^%s*([^=]-)%s*=(.*)$")
        name = (name or parameter):match("^%s*(.-)%s*$"):lower()
        if name == "charset" then
            if not value then return false end
            value = value:match("^%s*(.-)%s*$"):gsub('^"+', ""):gsub('"+$', "")
            if value:lower() ~= "utf-8" then return false end
        end
    end
    return true
end

local function purge_recipe(_captures, _query, headers, body)
    if mode ~= "backup" then
        return problem_details(404, "Not Found", "Route not found", "not-found")
    end
    local content_type = headers and
                             (headers["content-type"] or headers["Content-Type"])
    if not is_utf8_text_plain(content_type) then
        return problem_details(415, "Unsupported Media Type",
                               "Expected UTF-8 text/plain",
                               "unsupported-content-type")
    end
    if type(body) ~= "string" or body == "" or not utf8.len(body) then
        return problem_details(400, "Bad Request",
                               "Expected a non-empty UTF-8 recipeId",
                               "invalid-input")
    end

    local updated_data = {}
    for key, values in pairs(data) do
        if key ~= body then updated_data[key] = values end
    end
    local saved, save_error = save_data(updated_data)
    if not saved then
        io.stderr:write("Cannot purge inspirations: ", tostring(save_error),
                        "\n")
        return problem_details(500, "Internal Server Error",
                               "Cannot delete inspirations", "storage-error")
    end
    data = updated_data
    return nil, {[":status"] = "204"}
end

app.add_handler("GET", "/maintenance/status", maintenance_status)
app.add_handler("GET", "/maintenance/status/", maintenance_status)
app.add_handler("GET", "/maintenance/recipe%-ids", maintenance_recipe_ids)
app.add_handler("GET", "/maintenance/recipe%-ids/", maintenance_recipe_ids)
app.add_handler("POST", "/maintenance/recipes/purge", purge_recipe)
app.add_handler("POST", "/maintenance/recipes/purge/", purge_recipe)

local function delete_all()
    if mode ~= "testing" then
        return problem_details(404, "Not Found", "Route not found", "not-found")
    end
    local saved, save_error = save_data({})
    if not saved then
        io.stderr:write("Cannot clear inspirations file: ",
                        tostring(save_error), "\n")
        return problem_details(500, "Internal Server Error",
                               "Cannot delete inspirations", "storage-error")
    end
    data = {}
    return nil, {[":status"] = "204"}
end

app.add_handler("DELETE", "/inspirations", delete_all)
app.add_handler("DELETE", "/inspirations/", delete_all)

local function service_online() return nil, {[":status"] = "204"} end

app.add_handler("GET", "/health", service_online)
if mode == "testing" then
    app.add_handler("HEAD", "/inspirations", service_online)
    app.add_handler("HEAD", "/inspirations/", service_online)
end

app.add_handler("GET", "/inspirations/...", function(captures)
    local recipe_id = captures[1]
    local inspirations = data[recipe_id]

    if inspirations == nil then
        return problem_details(404, "Not Found", "Inspiration not found",
                               "inspiration-not-found")
    end

    return json.encode(inspirations), {["content-type"] = "application/json"}
end)

app.add_handler("PUT", "/inspirations/...", function(captures, _q, _h, body)
    if mode == "backup" then
        return problem_details(503, "Service Unavailable",
                               "Application writes are unavailable during backup maintenance",
                               "maintenance-mode")
    end
    local recipe_id = captures[1]

    local decoded, next_position, decode_error
    if type(body) == "string" then
        decoded, next_position, decode_error = json.decode(body, 1, json.null)
    end

    if decode_error or not next_position then
        return problem_details(400, "Bad Request",
                               "Input must be a JSON array of strings.",
                               "invalid-input")
    end
    local valid_input, pointer = check_input(decoded)
    if not valid_input then
        local detail = "Input must be a JSON array of strings."
        return problem_details(400, "Bad Request", detail, "invalid-input",
                               {{pointer = pointer, detail = detail}})
    end

    local normalized, errors = {}, {}
    for index, value in ipairs(decoded) do
        local trimmed = url_validator.trim(value)
        normalized[index] = trimmed
        local valid, detail = url_validator.valid(trimmed)
        if not valid then
            table.insert(errors, {
                pointer = "/" .. (index - 1),
                detail = detail or
                    "Enter a valid HTTP or HTTPS URL with a multi-label domain name and no credentials."
            })
        end
    end
    if #errors > 0 then
        return problem_details(422, "Unprocessable Content",
                               "Inspiration URL validation failed.",
                               "invalid-url", errors)
    end

    local updated_data = {}
    for key, values in pairs(data) do updated_data[key] = values end
    updated_data[recipe_id] = normalized
    local saved, save_error = save_data(updated_data)
    if not saved then
        io.stderr:write("Cannot save inspirations file: ", tostring(save_error),
                        "\n")
        return problem_details(500, "Internal Server Error",
                               "Cannot save inspirations", "storage-error")
    end
    data = updated_data

    return nil, {[":status"] = "201"}
end)

app.add_handler("DELETE", "/inspirations/...", function(captures)
    if mode == "backup" then
        return problem_details(503, "Service Unavailable",
                               "Application writes are unavailable during backup maintenance",
                               "maintenance-mode")
    end
    local recipe_id = captures[1]
    local inspirations = data[recipe_id]

    if inspirations == nil then
        return problem_details(404, "Not Found", "Inspiration not found",
                               "inspiration-not-found")
    end

    local updated_data = {}
    for key, values in pairs(data) do
        if key ~= recipe_id then updated_data[key] = values end
    end
    local saved, save_error = save_data(updated_data)
    if not saved then
        io.stderr:write("Cannot delete inspiration: ", tostring(save_error),
                        "\n")
        return problem_details(500, "Internal Server Error",
                               "Cannot delete inspiration", "storage-error")
    end
    data = updated_data

    return nil, {[":status"] = "204"}
end)

if not load_data() then
    if mode == "backup" then
        io.stderr:write("Cannot initialize inspirations storage: ",
                        "application data missing; backup mode cannot initialize\n")
        os.exit(1)
    end
    local directory_status =
        os.execute("mkdir -p -- " .. shell_quote(data_root))
    if directory_status ~= true and directory_status ~= 0 then
        io.stderr:write("Cannot initialize inspirations storage: ",
                        "cannot create data root\n")
        os.exit(1)
    end
    local saved, save_error = save_data(data)
    if not saved then
        io.stderr:write("Cannot initialize inspirations storage: ",
                        tostring(save_error), "\n")
        os.exit(1)
    end
end

if os.getenv("VERBOSE") ~= "true" then
    local function noop() end
    logger:add_logger("INFO", noop)
    logger:add_logger("DEBUG", noop)
end

local config = {HOST = "0.0.0.0", PORT = 8800}
print("Starting server on " .. config.HOST .. ":" .. config.PORT .. "...")
app.start(config)
