const std = @import("std");
const Allocator = std.mem.Allocator;
const c = @import("c.zig").c;
const Config = @import("config.zig").Config;
const Index = @import("index.zig").Index;
const collection = @import("index.zig").collection;
const escape = @import("index.zig").escape;
const State = @import("state.zig").State;
const Response = @import("http.zig").Response;
const json = @import("json.zig");
const Value = json.Value;
const parse = json.parse;
const encode = json.encode;
const str = json.str;
const get = json.get;
const text = json.text;
const array = json.array;
const tags = @import("tags.zig");
const transport = @import("server.zig");

fn search(index: *Index, a: Allocator, options: Value) !Response {
    if (options != .object) return error.InvalidSearchOptions;
    const default_fields = !options.object.contains("query_by");
    var query = std.ArrayList(u8).init(a);
    try query.appendSlice(collection ++ "/documents/search?");
    if (default_fields) try query.appendSlice("query_by=name,tag_names,method,ingredients&");
    if (!options.object.contains("num_typos")) try query.appendSlice("num_typos=2&");
    var entries = options.object.iterator();
    while (entries.next()) |entry| {
        const key = entry.key_ptr.*;
        if (std.mem.eql(u8, key, "highlight_fields") or std.mem.eql(u8, key, "highlight_full_fields") or
            std.mem.eql(u8, key, "include_fields") or std.mem.eql(u8, key, "exclude_fields")) continue;
        const value = switch (entry.value_ptr.*) {
            .string => |v| v,
            .integer, .float, .bool => try encode(a, entry.value_ptr.*),
            else => return error.InvalidSearchOptions,
        };
        const forwarded = if (default_fields) try expandDefaultFieldOption(a, key, value) else value;
        try query.writer().print("{s}={s}&", .{ try escape(a, key), try escape(a, forwarded) });
    }
    try query.appendSlice("highlight_fields=none&highlight_full_fields=none&include_fields=id,name,rating_average,rating_count,tag_ids,thumbnail_url");
    const response = try index.typesense(a, "GET", query.items, null);
    if (response.status != 200) return response;
    return .{ .status = 200, .body = try searchResponse(a, try parse(a, response.body)) };
}

fn expandDefaultFieldOption(a: Allocator, key: []const u8, value: []const u8) ![]const u8 {
    const tag_value: ?[]const u8 = if (std.mem.eql(u8, key, "num_typos"))
        "2"
    else if (std.mem.eql(u8, key, "prefix"))
        "true"
    else if (std.mem.eql(u8, key, "infix"))
        "off"
    else if (std.mem.eql(u8, key, "query_by_weights"))
        null
    else
        return value;
    var parts = std.mem.splitScalar(u8, value, ',');
    const name = parts.next() orelse return value;
    const method = parts.next() orelse return value;
    const ingredients = parts.next() orelse return value;
    if (parts.next() != null) return value;
    return std.fmt.allocPrint(a, "{s},{s},{s},{s}", .{ name, tag_value orelse method, method, ingredients });
}

test "legacy per-field options keep their existing field positions with default query fields" {
    const a = std.testing.allocator;
    for ([_][3][]const u8{
        .{ "num_typos", "0,1,2", "0,2,1,2" },
        .{ "prefix", "false,true,false", "false,true,true,false" },
        .{ "infix", "off,fallback,off", "off,off,fallback,off" },
        .{ "query_by_weights", "9,5,1", "9,5,5,1" },
    }) |example| {
        const actual = try expandDefaultFieldOption(a, example[0], example[1]);
        defer a.free(actual);
        try std.testing.expectEqualStrings(example[2], actual);
    }
    try std.testing.expectEqualStrings("1", try expandDefaultFieldOption(a, "num_typos", "1"));
    try std.testing.expectEqualStrings("1,2,3,4", try expandDefaultFieldOption(a, "num_typos", "1,2,3,4"));
    try std.testing.expectEqualStrings("x,y,z", try expandDefaultFieldOption(a, "other", "x,y,z"));
}

fn searchResponse(a: Allocator, root: Value) ![]const u8 {
    var hits_out = std.ArrayList(Value).init(a);
    if (root != .object) return error.InvalidDependencyResponse;
    const cutoff = try get(root, "search_cutoff");
    if (cutoff != .bool) return error.InvalidDependencyResponse;
    if (root.object.get("hits")) |hits| {
        for (try array(hits)) |hit| try hits_out.append(try searchHit(a, hit));
    } else {
        for (try array(try get(root, "grouped_hits"))) |group| {
            for (try array(try get(group, "hits"))) |hit| try hits_out.append(try searchHit(a, hit));
        }
    }
    return try encode(a, .{
        .hits = hits_out.items,
        .facetCounts = try get(root, "facet_counts"),
        .found = try get(root, "found"),
        .outOf = try get(root, "out_of"),
        .page = try get(root, "page"),
        .perPage = try get(try get(root, "request_params"), "per_page"),
        .searchCutoff = cutoff.bool,
    });
}

fn searchHit(a: Allocator, hit: Value) !Value {
    const doc = try get(hit, "document");
    const id = try text(try get(doc, "id"));
    const name = try text(try get(doc, "name"));
    const average = try get(doc, "rating_average");
    if (average != .integer and average != .float) return error.InvalidDependencyResponse;
    const count = try get(doc, "rating_count");
    if (count != .integer or count.integer < 0) return error.InvalidDependencyResponse;
    const ids = try get(doc, "tag_ids");
    for (try array(ids)) |tag_id| _ = try text(tag_id);
    const thumbnail = doc.object.get("thumbnail_url") orelse Value.null;
    if (thumbnail != .null) _ = try text(thumbnail);
    var result = json.object(a);
    try result.object.put("id", str(id));
    try result.object.put("name", str(name));
    try result.object.put("ratingAverage", average);
    try result.object.put("ratingCount", count);
    try result.object.put("tagIds", ids);
    try result.object.put("thumbnailUrl", thumbnail);
    return result;
}

fn invalidTypesenseOptions(response: Response) bool {
    if (response.status == 400 or response.status == 422) return true;
    return response.status == 404 and
        std.mem.indexOf(u8, response.body, "Could not find a field named") != null;
}

fn invalidOptionPointer(a: Allocator, options: Value) !?[]const u8 {
    if (options != .object) return "";
    var entries = options.object.iterator();
    while (entries.next()) |entry| {
        const key = entry.key_ptr.*;
        if (std.mem.eql(u8, key, "highlight_fields") or std.mem.eql(u8, key, "highlight_full_fields") or
            std.mem.eql(u8, key, "include_fields") or std.mem.eql(u8, key, "exclude_fields")) continue;
        switch (entry.value_ptr.*) {
            .string, .integer, .float, .bool => {},
            else => {
                var pointer = std.ArrayList(u8).init(a);
                try pointer.append('/');
                for (key) |ch| {
                    switch (ch) {
                        '~' => try pointer.appendSlice("~0"),
                        '/' => try pointer.appendSlice("~1"),
                        else => try pointer.append(ch),
                    }
                }
                return try pointer.toOwnedSlice();
            },
        }
    }
    return null;
}

test "invalid option locations escape JSON pointer tokens and identify the root" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("", (try invalidOptionPointer(a, try parse(a, "[]"))).?);
    try std.testing.expectEqualStrings("/a~1b~0c", (try invalidOptionPointer(a, try parse(a, "{\"include_fields\":[],\"a/b~c\":{}}"))).?);
    try std.testing.expect((try invalidOptionPointer(a, try parse(a, "{\"q\":\"*\"}"))) == null);
}

test "search cutoff is explicitly forwarded and missing or malformed metadata fails closed" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var root = try parse(a,
        \\{"hits":[{"document":{"id":"r1","name":"One","rating_average":4.5,"rating_count":2,"tag_ids":["t1"],"thumbnail_url":"/thumb"}}],"facet_counts":[],"found":1,"out_of":1,
        \\"page":1,"request_params":{"per_page":10},"search_cutoff":false}
    );
    for ([_]bool{ false, true }) |cutoff| {
        try root.object.put("search_cutoff", .{ .bool = cutoff });
        const result = try parse(a, try searchResponse(a, root));
        try std.testing.expectEqual(cutoff, (try get(result, "searchCutoff")).bool);
        const hit = (try array(try get(result, "hits")))[0];
        try std.testing.expectEqualStrings("r1", try text(try get(hit, "id")));
        try std.testing.expectEqualStrings("One", try text(try get(hit, "name")));
        try std.testing.expectEqual(@as(f64, 4.5), (try get(hit, "ratingAverage")).float);
        try std.testing.expectEqual(@as(i64, 2), (try get(hit, "ratingCount")).integer);
        try std.testing.expectEqualStrings("t1", try text((try array(try get(hit, "tagIds")))[0]));
        try std.testing.expectEqualStrings("/thumb", try text(try get(hit, "thumbnailUrl")));
    }
    for ([_]Value{ .null, .{ .integer = 0 }, str("false") }) |invalid| {
        try root.object.put("search_cutoff", invalid);
        try std.testing.expectError(error.InvalidDependencyResponse, searchResponse(a, root));
    }
    _ = root.object.swapRemove("search_cutoff");
    try std.testing.expectError(error.InvalidDependencyResponse, searchResponse(a, root));
}

test "grouped hits preserve order, pagination, facets and absent thumbnails" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try parse(a,
        \\{"grouped_hits":[{"hits":[{"document":{"id":"b","name":"Beta","rating_average":0,"rating_count":0,"tag_ids":[]}}]},
        \\{"hits":[{"document":{"id":"a","name":"Alpha","rating_average":3.5,"rating_count":2,"tag_ids":["x","y"],"thumbnail_url":"/a"}}]}],
        \\"facet_counts":[{"field_name":"ingredients","counts":[]}],"found":2,"out_of":12,
        \\"page":3,"request_params":{"per_page":2},"search_cutoff":false}
    );
    const result = try parse(a, try searchResponse(a, root));
    const hits = try array(try get(result, "hits"));
    try std.testing.expectEqual(@as(usize, 2), hits.len);
    try std.testing.expectEqualStrings("b", try text(try get(hits[0], "id")));
    try std.testing.expectEqual(.null, try get(hits[0], "thumbnailUrl"));
    try std.testing.expectEqualStrings("a", try text(try get(hits[1], "id")));
    try std.testing.expectEqualStrings("/a", try text(try get(hits[1], "thumbnailUrl")));
    try std.testing.expectEqual(@as(i64, 2), (try get(result, "found")).integer);
    try std.testing.expectEqual(@as(i64, 12), (try get(result, "outOf")).integer);
    try std.testing.expectEqual(@as(i64, 3), (try get(result, "page")).integer);
    try std.testing.expectEqual(@as(i64, 2), (try get(result, "perPage")).integer);
    try std.testing.expectEqualStrings("ingredients", try text(try get((try array(try get(result, "facetCounts")))[0], "field_name")));
    var malformed = try parse(a, "{\"document\":{\"id\":\"x\",\"name\":\"X\",\"rating_average\":0,\"rating_count\":0}}");
    try std.testing.expectError(error.InvalidDependencyResponse, searchHit(a, malformed));
    malformed = try parse(a, "{\"document\":{\"id\":\"x\",\"name\":\"X\",\"rating_average\":0,\"rating_count\":0,\"tag_ids\":[3]}}");
    try std.testing.expectError(error.InvalidDependencyResponse, searchHit(a, malformed));
}

test "Typesense unknown search fields are invalid options, not dependency outages" {
    try std.testing.expect(invalidTypesenseOptions(.{
        .status = 404,
        .body = "{\"message\":\"Could not find a field named `unknown_sort_field` in the schema.\"}",
    }));
    try std.testing.expect(!invalidTypesenseOptions(.{
        .status = 404,
        .body = "{\"message\":\"Collection not found.\"}",
    }));
    try std.testing.expect(!invalidTypesenseOptions(.{
        .status = 503,
        .body = "{\"message\":\"Could not find a field named `unknown_sort_field` in the schema.\"}",
    }));
}

fn problem(request: *std.http.Server.Request, a: Allocator, status: std.http.Status, code: []const u8, detail: []const u8) !void {
    const body = try encode(a, .{ .type = "about:blank", .title = status.phrase(), .status = @intFromEnum(status), .detail = detail, .code = code });
    try transport.respond(request, body, .{ .status = status, .extra_headers = &.{.{ .name = "Content-Type", .value = "application/problem+json" }} });
}
fn problemAt(request: *std.http.Server.Request, a: Allocator, status: std.http.Status, code: []const u8, detail: []const u8, pointer: []const u8) !void {
    const body = try encode(a, .{ .type = "about:blank", .title = status.phrase(), .status = @intFromEnum(status), .detail = detail, .code = code, .errors = [_]@TypeOf(.{ .detail = detail, .pointer = pointer }){.{ .detail = detail, .pointer = pointer }} });
    try transport.respond(request, body, .{ .status = status, .extra_headers = &.{.{ .name = "Content-Type", .value = "application/problem+json" }} });
}
fn serve(request: *std.http.Server.Request, a: Allocator, cfg: Config, state: *State, tag_state: *State, tag_active: *std.atomic.Value(usize), backup_mode: bool, testing_mode: bool, input: ?[]const u8) !void {
    const path = request.head.target;
    if (backup_mode) {
        if (std.mem.eql(u8, path, "/health")) {
            if (request.head.method != .GET) return problem(request, a, .method_not_allowed, "method-not-allowed", "Use GET for health.");
            return transport.respond(request, "{\"ready\":true}", .{ .extra_headers = &.{.{ .name = "Content-Type", .value = "application/json" }} });
        }
        return problem(request, a, .service_unavailable, "maintenance-mode", "Application requests are unavailable during backup maintenance.");
    }
    if (testing_mode and request.head.method == .HEAD and std.mem.eql(u8, path, "/search")) {
        try transport.respond(request, "", .{ .status = .no_content });
        return;
    }
    if (std.mem.eql(u8, path, "/search/schema")) {
        if (request.head.method != .GET) return problem(request, a, .method_not_allowed, "method-not-allowed", "Use GET to inspect the search schema.");
        var index = Index{ .cfg = cfg };
        const response = index.typesense(a, "GET", collection, null) catch |err| {
            std.log.err("search schema request failed: {s}", .{@errorName(err)});
            return problem(request, a, .service_unavailable, "search-dependency-unavailable", "Search could not reach or validate its Typesense dependency.");
        };
        if (response.status != 200) {
            return problem(request, a, .service_unavailable, "search-dependency-unavailable", "Search could not reach or validate its Typesense dependency.");
        }
        const schema = projectSchema(a, response.body) catch {
            return problem(request, a, .service_unavailable, "search-dependency-unavailable", "Search could not reach or validate its Typesense dependency.");
        };
        return transport.respond(request, schema, .{ .extra_headers = &.{.{ .name = "Content-Type", .value = "application/json" }} });
    }
    if (std.mem.eql(u8, path, "/search/tags/reindex")) {
        if (request.head.method != .POST) return problem(request, a, .method_not_allowed, "method-not-allowed", "Use POST to request a tag rebuild.");
        const job = tag_state.request();
        return transport.respond(request, try encode(a, .{ .jobId = job }), .{ .status = .accepted, .extra_headers = &.{.{ .name = "Content-Type", .value = "application/json" }} });
    }
    if (std.mem.eql(u8, path, "/search/tags")) {
        if (request.head.method != .POST) return problem(request, a, .method_not_allowed, "method-not-allowed", "Use POST with a query.");
        if (tag_active.fetchAdd(1, .monotonic) >= 16) {
            _ = tag_active.fetchSub(1, .monotonic);
            return problem(request, a, .service_unavailable, "tag-search-busy", "Tag search capacity is temporarily exhausted.");
        }
        defer _ = tag_active.fetchSub(1, .monotonic);
        tag_state.mutex.lock();
        const ready = tag_state.ready;
        tag_state.mutex.unlock();
        if (!ready) return problem(request, a, .service_unavailable, "tag-index-not-ready", "Tag index baseline or rebuild incomplete.");
        const body = input orelse return problem(request, a, .bad_request, "invalid-search-options", "Expected a JSON object, at most 16384 bytes.");
        const options = parse(a, body) catch return problem(request, a, .bad_request, "invalid-search-options", "Invalid JSON.");
        if (options != .object) return problemAt(request, a, .bad_request, "invalid-search-options", "Expected a JSON object.", "");
        const query = text(get(options, "query") catch return problemAt(request, a, .bad_request, "invalid-search-options", "Expected a string query.", "/query")) catch return problemAt(request, a, .bad_request, "invalid-search-options", "Expected a string query.", "/query");
        const excluded = if (options.object.get("excludedTagIds")) |value|
            array(value) catch return problemAt(request, a, .bad_request, "invalid-search-options", "Expected excludedTagIds to be an array of strings.", "/excludedTagIds")
        else
            &.{};
        for (excluded, 0..) |id, i| {
            _ = text(id) catch return problemAt(request, a, .bad_request, "invalid-search-options", "Expected excludedTagIds to be an array of strings.", try std.fmt.allocPrint(a, "/excludedTagIds/{d}", .{i}));
        }
        const mode: tags.SearchMode = if (options.object.get("mode")) |value| blk: {
            const name = text(value) catch return problemAt(request, a, .bad_request, "invalid-search-options", "Expected a tag search mode.", "/mode");
            break :blk std.meta.stringToEnum(tags.SearchMode, name) orelse return problemAt(request, a, .bad_request, "invalid-search-options", "Unknown tag search mode.", "/mode");
        } else .automatic;
        var index = Index{ .cfg = cfg };
        const result = tags.search(&index, a, query, excluded, mode) catch |err| {
            std.log.err("tag search failed: {s}", .{@errorName(err)});
            return problem(request, a, .service_unavailable, "search-dependency-unavailable", "Tag search could not reach or validate its dependency.");
        };
        return transport.respond(request, result, .{ .extra_headers = &.{.{ .name = "Content-Type", .value = "application/json" }} });
    }
    if (std.mem.startsWith(u8, path, "/search/reindex/")) {
        if (request.head.method != .GET) return problem(request, a, .method_not_allowed, "method-not-allowed", "Use GET to inspect a rebuild job.");
        const id = std.fmt.parseInt(u64, path["/search/reindex/".len..], 10) catch return problem(request, a, .bad_request, "invalid-job-id", "Expected a numeric rebuild job ID.");
        state.mutex.lock();
        const result = state.results[id % state.results.len];
        const requested = state.requested;
        const completed = state.completed;
        const active = state.active;
        state.mutex.unlock();
        if (id == 0 or id > requested) return problem(request, a, .not_found, "job-not-found", "Unknown rebuild job.");
        if (result) |job| if (job.jobId == id) {
            if (job.failed) |failure| return problem(request, a, .internal_server_error, "reindex-failed", try std.fmt.allocPrint(a, "The rebuild failed ({s}); inspect service logs and restore the affected dependency before retrying.", .{failure}));
            return transport.respond(request, try encode(a, .{ .jobId = id, .status = "succeeded" }), .{ .extra_headers = &.{.{ .name = "Content-Type", .value = "application/json" }} });
        };
        if (id <= completed) return problem(request, a, .gone, "job-result-expired", "Result is no longer retained; success is unknown.");
        return transport.respond(request, try encode(a, .{ .jobId = id, .status = if (active == id) "running" else "pending" }), .{ .status = .accepted, .extra_headers = &.{.{ .name = "Content-Type", .value = "application/json" }} });
    }
    if (std.mem.eql(u8, path, "/health") or std.mem.eql(u8, path, "/search/reindex")) {
        if (std.mem.eql(u8, path, "/search/reindex") and request.head.method == .POST) {
            const job = state.request();
            try transport.respond(request, try encode(a, .{ .jobId = job }), .{ .status = .accepted, .extra_headers = &.{.{ .name = "Content-Type", .value = "application/json" }} });
            return;
        }
        if (request.head.method != .GET) return problem(request, a, .method_not_allowed, "method-not-allowed", "Use GET, or POST to request a rebuild.");
        try transport.respond(request, try state.status(a), .{ .extra_headers = &.{.{ .name = "Content-Type", .value = "application/json" }} });
        return;
    }
    if (!std.mem.eql(u8, path, "/search")) return problem(request, a, .not_found, "route-not-found", "Unknown search route.");
    if (request.head.method != .POST) return problem(request, a, .method_not_allowed, "method-not-allowed", "Use POST /search with a JSON object of Typesense options.");
    state.mutex.lock();
    const ready = state.ready;
    state.mutex.unlock();
    if (!ready) return problem(request, a, .service_unavailable, "index-not-ready", "Baseline or rebuild incomplete.");
    const body = input orelse return problem(request, a, .bad_request, "invalid-search-options", "Expected a JSON object, at most 16384 bytes.");
    const options = parse(a, body) catch return problem(request, a, .bad_request, "invalid-search-options", "Invalid JSON.");
    var index = Index{ .cfg = cfg };
    const response = search(&index, a, options) catch |err| {
        if (err != error.InvalidSearchOptions) std.log.err("search failed: {s}", .{@errorName(err)});
        if (err == error.InvalidSearchOptions) {
            if (try invalidOptionPointer(a, options)) |pointer| return problemAt(request, a, .bad_request, "invalid-search-options", "Expected a flat JSON object of string, number or boolean Typesense options.", pointer);
        }
        return problem(request, a, if (err == error.InvalidSearchOptions) .bad_request else .service_unavailable, if (err == error.InvalidSearchOptions) "invalid-search-options" else "search-dependency-unavailable", if (err == error.InvalidSearchOptions) "Expected a flat JSON object of string, number or boolean Typesense options." else "Search could not reach or validate its Typesense dependency.");
    };
    if (response.status != 200) {
        const invalid = invalidTypesenseOptions(response);
        return problem(request, a, if (invalid) .bad_request else .service_unavailable, if (invalid) "invalid-search-options" else "search-dependency-unavailable", if (invalid) response.body else "Typesense rejected the search request.");
    }
    try transport.respond(request, response.body, .{ .extra_headers = &.{.{ .name = "Content-Type", .value = "application/json" }} });
}

const SchemaType = enum { string, boolean, integer, strings };

fn copySchemaProperty(target: *Value, source: Value, key: []const u8, kind: SchemaType) !void {
    const value = source.object.get(key) orelse return;
    switch (kind) {
        .string => if (value != .string) return error.InvalidDependencyResponse,
        .boolean => if (value != .bool) return error.InvalidDependencyResponse,
        .integer => if (value != .integer) return error.InvalidDependencyResponse,
        .strings => {
            for (try array(value)) |item| _ = try text(item);
        },
    }
    try target.object.put(key, value);
}

fn projectSchema(a: Allocator, body: []const u8) ![]const u8 {
    const root = try parse(a, body);
    if (!std.mem.eql(u8, try text(try get(root, "name")), "recipes")) return error.InvalidDependencyResponse;
    const fields = try array(try get(root, "fields"));
    var projected = json.object(a);
    inline for (.{ "name", "default_sorting_field" }) |key| try copySchemaProperty(&projected, root, key, .string);
    inline for (.{ "num_documents", "created_at" }) |key| try copySchemaProperty(&projected, root, key, .integer);
    try copySchemaProperty(&projected, root, "enable_nested_fields", .boolean);
    inline for (.{ "token_separators", "symbols_to_index" }) |key| try copySchemaProperty(&projected, root, key, .strings);
    var safe_fields = std.ArrayList(Value).init(a);
    for (fields) |field| {
        _ = try text(try get(field, "name"));
        _ = try text(try get(field, "type"));
        var safe_field = json.object(a);
        inline for (.{ "name", "type", "locale", "vec_dist", "reference", "stem_dictionary" }) |key| try copySchemaProperty(&safe_field, field, key, .string);
        inline for (.{ "facet", "optional", "index", "sort", "infix", "store", "range_index", "stem" }) |key| try copySchemaProperty(&safe_field, field, key, .boolean);
        inline for (.{ "token_separators", "symbols_to_index" }) |key| try copySchemaProperty(&safe_field, field, key, .strings);
        try copySchemaProperty(&safe_field, field, "num_dim", .integer);
        try safe_fields.append(safe_field);
    }
    try projected.object.put("fields", .{ .array = safe_fields });
    return encode(a, projected);
}

const ServerContext = struct {
    cfg: Config,
    state: *State,
    tag_state: *State,
    backup_mode: bool,
    testing_mode: bool,
    tag_active: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
};

fn handleConnection(ctx: *ServerContext, connection: std.net.Server.Connection) void {
    transport.handleConnection(connection, ctx, handleRequest, .{});
}

fn handleRequest(context: *anyopaque, request: *std.http.Server.Request, a: Allocator, body: ?[]const u8) !void {
    const ctx: *ServerContext = @ptrCast(@alignCast(context));
    try serve(request, a, ctx.cfg, ctx.state, ctx.tag_state, &ctx.tag_active, ctx.backup_mode, ctx.testing_mode, body);
}

pub fn run(cfg: Config, state: *State, tag_state: *State, backup_mode: bool, testing_mode: bool) !void {
    var ctx = ServerContext{ .cfg = cfg, .state = state, .tag_state = tag_state, .backup_mode = backup_mode, .testing_mode = testing_mode };
    var pool = transport.Pool{ .context = &ctx, .handler = handleRequest };
    defer pool.deinit();
    var listener = try (try std.net.Address.parseIp("0.0.0.0", cfg.port)).listen(.{ .reuse_address = true });
    defer listener.deinit();
    std.log.info("search listening on {d}", .{cfg.port});
    while (true) {
        const connection = try listener.accept();
        _ = pool.admit(connection) catch |err| {
            std.log.err("could not start HTTP handler: {s}", .{@errorName(err)});
            continue;
        };
    }
}

test "schema endpoint projects live capabilities and sanitizes dependency failures" {
    const Fixture = struct {
        server: *std.net.Server,
        failure: ?anyerror = null,
        fn run(self: *@This()) void {
            self.serve() catch |err| {
                self.failure = err;
            };
        }
        fn serve(self: *@This()) !void {
            const bodies = [_][]const u8{
                "{\"name\":\"recipes\",\"fields\":[{\"name\":\"first\",\"type\":\"string\",\"index\":true,\"sort\":true,\"token_separators\":[\"/\"],\"symbols_to_index\":[\"+\"],\"embed\":{\"model_config\":{\"api_key\":\"embedded-secret\"}},\"metadata\":{\"password\":\"field-secret\"}}],\"num_documents\":1,\"token_separators\":[\"-\"],\"metadata\":{\"nested\":{\"api_key\":\"metadata-secret\"}}}",
                "{\"name\":\"recipes\",\"fields\":[{\"name\":\"changed\",\"type\":\"int32\",\"facet\":true}],\"num_documents\":2}",
                "{\"message\":\"private dependency detail secret-key\"}",
                "{\"name\":\"recipes\",\"fields\":\"invalid\"}",
                "{\"name\":\"recipes\",\"fields\":[],\"token_separators\":[{\"secret\":\"nested-secret\"}]}",
                "{\"name\":\"recipes\",\"fields\":[{\"name\":\"bad\",\"type\":\"string\",\"symbols_to_index\":[{\"secret\":\"nested-secret\"}]}]}",
            };
            for (bodies, 0..) |body, i| {
                const connection = try self.server.accept();
                defer connection.stream.close();
                var buffer: [8192]u8 = undefined;
                var server = std.http.Server.init(connection, &buffer);
                var request = try server.receiveHead();
                try std.testing.expectEqual(std.http.Method.GET, request.head.method);
                try std.testing.expectEqualStrings("/collections/recipes", request.head.target);
                try request.respond(body, .{ .status = if (i == 2) .internal_server_error else .ok, .keep_alive = false });
            }
        }
    };
    const Client = struct {
        fn request(a: Allocator, server: *std.net.Server, ctx: *ServerContext, raw: []const u8) ![]const u8 {
            const client = try std.net.tcpConnectToAddress(server.listen_address);
            defer client.close();
            const handler = try std.Thread.spawn(.{}, handleConnection, .{ ctx, try server.accept() });
            try client.writeAll(raw);
            const response = try client.reader().readAllAlloc(a, 8192);
            handler.join();
            return response;
        }
    };
    if (c.curl_global_init(c.CURL_GLOBAL_DEFAULT) != c.CURLE_OK) return error.CurlInit;
    defer c.curl_global_cleanup();
    defer {
        @import("http.zig").typesense_pool.deinit();
        @import("http.zig").typesense_pool = .{};
    }
    var backend = try (try std.net.Address.parseIp("127.0.0.1", 0)).listen(.{});
    defer backend.deinit();
    var frontend = try (try std.net.Address.parseIp("127.0.0.1", 0)).listen(.{});
    defer frontend.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}", .{backend.listen_address.getPort()});
    var recipe_state = State{};
    var tag_state = State{};
    var ctx = ServerContext{
        .cfg = .{ .graphql = base, .typesense = base, .key = "secret-key", .nats = "", .port = 0, .state_dir = "", .checkpoint = 0 },
        .state = &recipe_state,
        .tag_state = &tag_state,
        .backup_mode = false,
        .testing_mode = false,
    };
    var fixture = Fixture{ .server = &backend };
    const thread = try std.Thread.spawn(.{}, Fixture.run, .{&fixture});
    const get_schema = "GET /search/schema HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n";
    const first = try Client.request(a, &frontend, &ctx, get_schema);
    try std.testing.expect(std.mem.indexOf(u8, first, "200 OK") != null);
    try std.testing.expect(std.mem.indexOf(u8, first, "application/json") != null);
    try std.testing.expect(std.mem.indexOf(u8, first, "secret-key") == null);
    try std.testing.expect(std.mem.indexOf(u8, first, "embedded-secret") == null);
    try std.testing.expect(std.mem.indexOf(u8, first, "field-secret") == null);
    try std.testing.expect(std.mem.indexOf(u8, first, "metadata-secret") == null);
    try std.testing.expect(std.mem.endsWith(u8, first, "{\"name\":\"recipes\",\"num_documents\":1,\"token_separators\":[\"-\"],\"fields\":[{\"name\":\"first\",\"type\":\"string\",\"index\":true,\"sort\":true,\"token_separators\":[\"/\"],\"symbols_to_index\":[\"+\"]}]}"));
    ctx.testing_mode = true;
    const changed = try Client.request(a, &frontend, &ctx, get_schema);
    try std.testing.expect(std.mem.indexOf(u8, changed, "200 OK") != null);
    try std.testing.expect(std.mem.endsWith(u8, changed, "{\"name\":\"recipes\",\"num_documents\":2,\"fields\":[{\"name\":\"changed\",\"type\":\"int32\",\"facet\":true}]}"));
    for (0..4) |_| {
        const failed = try Client.request(a, &frontend, &ctx, get_schema);
        try std.testing.expect(std.mem.indexOf(u8, failed, "503 Service Unavailable") != null);
        try std.testing.expect(std.mem.indexOf(u8, failed, "application/problem+json") != null);
        try std.testing.expect(std.mem.indexOf(u8, failed, "search-dependency-unavailable") != null);
        try std.testing.expect(std.mem.indexOf(u8, failed, "secret-key") == null);
        try std.testing.expect(std.mem.indexOf(u8, failed, "private dependency detail") == null);
        try std.testing.expect(std.mem.indexOf(u8, failed, "nested-secret") == null);
    }
    thread.join();
    if (fixture.failure) |err| return err;
    const method = try Client.request(a, &frontend, &ctx, "POST /search/schema HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\nContent-Length: 0\r\n\r\n");
    try std.testing.expect(std.mem.indexOf(u8, method, "405 Method Not Allowed") != null);
    ctx.backup_mode = true;
    const backup = try Client.request(a, &frontend, &ctx, get_schema);
    try std.testing.expect(std.mem.indexOf(u8, backup, "503 Service Unavailable") != null);
    try std.testing.expect(std.mem.indexOf(u8, backup, "maintenance-mode") != null);
}

test "stalled tag dependency does not block a recipe request" {
    const Fixture = struct {
        server: *std.net.Server,
        started: std.Thread.Semaphore = .{},
        release: std.Thread.Semaphore = .{},
        failure: ?anyerror = null,
        fn run(self: *@This()) void {
            self.serve() catch |err| {
                self.failure = err;
                self.started.post();
            };
        }
        fn serve(self: *@This()) !void {
            const tag = try self.server.accept();
            defer tag.stream.close();
            var tag_buffer: [8192]u8 = undefined;
            var tag_server = std.http.Server.init(tag, &tag_buffer);
            var tag_request = try tag_server.receiveHead();
            try std.testing.expect(std.mem.startsWith(u8, tag_request.head.target, "/collections/tags/"));
            self.started.post();
            const recipe = try self.server.accept();
            defer recipe.stream.close();
            var recipe_buffer: [8192]u8 = undefined;
            var recipe_server = std.http.Server.init(recipe, &recipe_buffer);
            var recipe_request = try recipe_server.receiveHead();
            try std.testing.expect(std.mem.startsWith(u8, recipe_request.head.target, "/collections/recipes/"));
            try std.testing.expect(std.mem.indexOf(u8, recipe_request.head.target, "include_fields=id,name,rating_average,rating_count,tag_ids,thumbnail_url") != null);
            try recipe_request.respond(
                \\{"hits":[{"document":{"id":"r1","name":"One","rating_average":0,"rating_count":0,"tag_ids":[]}}],"facet_counts":[],"found":1,"out_of":1,"page":1,"request_params":{"per_page":10},"search_cutoff":false}
            , .{ .keep_alive = false });
            self.release.wait();
            try tag_request.respond(
                \\{"found":1,"search_cutoff":false,"hits":[{"document":{"id":"tag1"}}]}
            , .{ .keep_alive = false });
        }
    };
    if (c.curl_global_init(c.CURL_GLOBAL_DEFAULT) != c.CURLE_OK) return error.CurlInit;
    defer c.curl_global_cleanup();
    defer {
        @import("http.zig").typesense_pool.deinit();
        @import("http.zig").typesense_pool = .{};
    }
    var backend = try (try std.net.Address.parseIp("127.0.0.1", 0)).listen(.{});
    defer backend.deinit();
    var frontend = try (try std.net.Address.parseIp("127.0.0.1", 0)).listen(.{});
    defer frontend.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}", .{backend.listen_address.getPort()});
    var recipe_state = State{ .ready = true };
    var tag_state = State{ .ready = true };
    var ctx = ServerContext{
        .cfg = .{ .graphql = base, .typesense = base, .key = "", .nats = "", .port = 0, .state_dir = "", .checkpoint = 0 },
        .state = &recipe_state,
        .tag_state = &tag_state,
        .backup_mode = false,
        .testing_mode = false,
    };
    var fixture = Fixture{ .server = &backend };
    const fixture_thread = try std.Thread.spawn(.{}, Fixture.run, .{&fixture});
    const tag_client = try std.net.tcpConnectToAddress(frontend.listen_address);
    defer tag_client.close();
    const tag_handler = try std.Thread.spawn(.{}, handleConnection, .{ &ctx, try frontend.accept() });
    try tag_client.writeAll("POST /search/tags HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\nContent-Length: 17\r\n\r\n{\"query\":\"apfel\"}");
    fixture.started.wait();
    const recipe_client = try std.net.tcpConnectToAddress(frontend.listen_address);
    defer recipe_client.close();
    const recipe_handler = try std.Thread.spawn(.{}, handleConnection, .{ &ctx, try frontend.accept() });
    try recipe_client.writeAll("POST /search HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\nContent-Length: 9\r\n\r\n{\"q\":\"*\"}");
    const response = try recipe_client.reader().readAllAlloc(a, 8192);
    ctx.tag_active.store(16, .monotonic);
    const excess_client = try std.net.tcpConnectToAddress(frontend.listen_address);
    defer excess_client.close();
    const excess_handler = try std.Thread.spawn(.{}, handleConnection, .{ &ctx, try frontend.accept() });
    try excess_client.writeAll("POST /search/tags HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\nContent-Length: 17\r\n\r\n{\"query\":\"apfel\"}");
    const excess = try excess_client.reader().readAllAlloc(a, 8192);
    excess_handler.join();
    ctx.tag_active.store(1, .monotonic);
    fixture.release.post();
    recipe_handler.join();
    tag_handler.join();
    fixture_thread.join();
    if (fixture.failure) |err| return err;
    try std.testing.expect(std.mem.indexOf(u8, response, "\"hits\":[{\"id\":\"r1\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, excess, "503 Service Unavailable") != null);
    try std.testing.expect(std.mem.indexOf(u8, excess, "tag-search-busy") != null);
    try std.testing.expectEqual(@as(usize, 0), ctx.tag_active.load(.monotonic));
}

fn testClient(address: std.net.Address) !std.net.Stream {
    const stream = try std.net.tcpConnectToAddress(address);
    errdefer stream.close();
    const timeout = std.posix.timeval{ .sec = 3, .usec = 0 };
    try std.posix.setsockopt(stream.handle, std.posix.SOL.SOCKET, std.posix.SO.RCVTIMEO, std.mem.asBytes(&timeout));
    try std.posix.setsockopt(stream.handle, std.posix.SOL.SOCKET, std.posix.SO.SNDTIMEO, std.mem.asBytes(&timeout));
    return stream;
}

fn testAccept(server: *std.net.Server) !std.net.Server.Connection {
    var fds = [_]std.posix.pollfd{.{ .fd = server.stream.handle, .events = std.posix.POLL.IN, .revents = 0 }};
    if (try std.posix.poll(&fds, 3000) == 0) return error.FixtureAcceptTimeout;
    const connection = try server.accept();
    errdefer connection.stream.close();
    const timeout = std.posix.timeval{ .sec = 3, .usec = 0 };
    try std.posix.setsockopt(connection.stream.handle, std.posix.SOL.SOCKET, std.posix.SO.RCVTIMEO, std.mem.asBytes(&timeout));
    try std.posix.setsockopt(connection.stream.handle, std.posix.SOL.SOCKET, std.posix.SO.SNDTIMEO, std.mem.asBytes(&timeout));
    return connection;
}

fn testResponse(stream: std.net.Stream, status: u16, marker: []const u8, head_only: bool, closing: bool) !void {
    var headers = std.ArrayList(u8).init(std.testing.allocator);
    defer headers.deinit();
    while (!std.mem.endsWith(u8, headers.items, "\r\n\r\n")) {
        try headers.append(try stream.reader().readByte());
        if (headers.items.len > 8192) return error.ResponseTooLarge;
    }
    try std.testing.expectEqual(status, try std.fmt.parseInt(u16, headers.items[9..12], 10));
    try std.testing.expectEqual(closing, std.mem.indexOf(u8, headers.items, "connection: close\r\n") != null);
    if (head_only) return;
    const start = (std.mem.indexOf(u8, headers.items, "content-length: ") orelse return error.MissingLength) + "content-length: ".len;
    const end = std.mem.indexOfPos(u8, headers.items, start, "\r\n").?;
    const length = try std.fmt.parseInt(usize, headers.items[start..end], 10);
    if (length > 16384) return error.ResponseTooLarge;
    const body = try std.testing.allocator.alloc(u8, length);
    defer std.testing.allocator.free(body);
    try stream.reader().readNoEof(body);
    try std.testing.expect(std.mem.indexOf(u8, body, marker) != null);
}

fn testClosed(stream: std.net.Stream) !void {
    var byte: [1]u8 = undefined;
    const n = stream.read(&byte) catch |err| switch (err) {
        error.ConnectionResetByPeer => return,
        else => return err,
    };
    try std.testing.expectEqual(@as(usize, 0), n);
}

test "indexing recipe and tag writes share the pool without blocking API search" {
    const Fixture = struct {
        server: *std.net.Server,
        source: bool = false,
        writes: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
        writing: std.Thread.ResetEvent = .{},
        release: std.Thread.ResetEvent = .{},
        completed: std.Thread.ResetEvent = .{},
        failure: ?anyerror = null,
        const ThisFixture = @This();

        const Peer = struct {
            fixture: *ThisFixture,
            connection: std.net.Server.Connection,
            failure: ?anyerror = null,

            fn run(self: *@This()) void {
                defer self.connection.stream.close();
                self.serve() catch |err| {
                    self.failure = err;
                };
            }

            fn serve(self: *@This()) !void {
                var buffer: [8192]u8 = undefined;
                var server = std.http.Server.init(self.connection, &buffer);
                var request = try server.receiveHead();
                var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
                defer arena.deinit();
                const a = arena.allocator();
                const body = try (try request.reader()).readAllAlloc(a, 65536);
                if (self.fixture.source) {
                    try std.testing.expectEqual(std.http.Method.POST, request.head.method);
                    const query = try text(try get(try parse(a, body), "query"));
                    if (std.mem.indexOf(u8, query, "IndexRecipe") != null) {
                        try request.respond(
                            \\{"data":{"recipe":{"id":"r1","name":"Indexed recipe","createdAt":"2026-10-08T13:00:00Z","updatedAt":"2026-10-09T14:00:00Z","method":null,"ingredients":[],"rating":{"average":5,"count":2},"image":null,"inspirations":[],"tags":[]}}}
                        , .{ .keep_alive = false });
                    } else {
                        try std.testing.expect(std.mem.indexOf(u8, query, "IndexTags") != null);
                        try request.respond("{\"data\":{\"tags\":[{\"id\":\"t1\",\"name\":\"Indexed tag\"}]}}", .{ .keep_alive = false });
                    }
                    return;
                }

                var headers = request.iterateHeaders();
                var key: ?[]const u8 = null;
                while (headers.next()) |header| {
                    if (std.ascii.eqlIgnoreCase(header.name, "x-typesense-api-key")) key = header.value;
                }
                try std.testing.expectEqualStrings("shared-fixture-key", key orelse return error.MissingKey);
                const path = request.head.target;
                if (std.mem.eql(u8, path, "/collections/recipes/documents/r1")) {
                    try std.testing.expectEqual(std.http.Method.GET, request.head.method);
                    try request.respond("{}", .{ .status = .not_found, .keep_alive = false });
                } else if (std.mem.eql(u8, path, "/collections/tags")) {
                    try std.testing.expectEqual(std.http.Method.GET, request.head.method);
                    try request.respond("{\"fields\":[{\"name\":\"name_key\",\"type\":\"string\",\"infix\":true}]}", .{ .keep_alive = false });
                } else if (std.mem.endsWith(u8, path, "/documents?action=upsert")) {
                    try std.testing.expectEqual(std.http.Method.POST, request.head.method);
                    const doc = try parse(a, body);
                    const recipe = std.mem.startsWith(u8, path, "/collections/recipes/");
                    try std.testing.expectEqualStrings(if (recipe) "r1" else "t1", try text(try get(doc, "id")));
                    try std.testing.expectEqualStrings(if (recipe) "Indexed recipe" else "indexed tag", try text(try get(doc, if (recipe) "name" else "name_key")));
                    if (self.fixture.writes.fetchAdd(1, .seq_cst) == 1) self.fixture.writing.set();
                    try self.fixture.release.timedWait(3 * std.time.ns_per_s);
                    try request.respond(if (recipe) "{\"id\":\"r1\"}" else "{\"id\":\"t1\"}", .{ .status = if (recipe) .created else .ok, .keep_alive = false });
                } else if (std.mem.eql(u8, path, "/collections/tags/documents/export")) {
                    try std.testing.expectEqual(std.http.Method.GET, request.head.method);
                    try request.respond("{\"id\":\"t1\"}", .{ .keep_alive = false });
                } else {
                    try std.testing.expectEqual(std.http.Method.GET, request.head.method);
                    try std.testing.expect(std.mem.startsWith(u8, path, "/collections/recipes/documents/search?"));
                    try std.testing.expect(std.mem.indexOf(u8, path, "q=visible&") != null);
                    const pool = &@import("http.zig").typesense_pool;
                    pool.mutex.lock();
                    var leased: usize = 0;
                    for (pool.slots) |slot| {
                        if (slot.leased) leased += 1;
                    }
                    pool.mutex.unlock();
                    try std.testing.expectEqual(@as(usize, 3), leased);
                    try request.respond(
                        \\{"hits":[{"document":{"id":"visible","name":"Visible search","rating_average":0,"rating_count":0,"tag_ids":[]}}],"facet_counts":[],"found":1,"out_of":1,"page":1,"request_params":{"per_page":10},"search_cutoff":false}
                    , .{ .keep_alive = false });
                }
            }
        };

        fn run(self: *@This()) void {
            defer self.completed.set();
            self.serve() catch |err| {
                self.failure = err;
            };
        }

        fn serve(self: *@This()) !void {
            var peers: [6]Peer = undefined;
            var threads: [6]std.Thread = undefined;
            var count: usize = 0;
            defer {
                for (threads[0..count]) |thread| thread.join();
            }
            for (0..if (self.source) @as(usize, 2) else 6) |i| {
                peers[i] = .{ .fixture = self, .connection = try testAccept(self.server) };
                threads[i] = try std.Thread.spawn(.{}, Peer.run, .{&peers[i]});
                count += 1;
            }
            for (threads[0..count]) |thread| thread.join();
            count = 0;
            for (peers[0..if (self.source) @as(usize, 2) else 6]) |peer| {
                if (peer.failure) |err| return err;
            }
        }
    };
    const Worker = struct {
        cfg: Config,
        tag: bool,
        failure: ?anyerror = null,
        completed: std.Thread.ResetEvent = .{},

        fn run(self: *@This()) void {
            defer self.completed.set();
            self.execute() catch |err| {
                self.failure = err;
            };
        }

        fn execute(self: *@This()) !void {
            var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
            defer arena.deinit();
            if (self.tag) {
                var client = @import("http.zig").Client{ .h2c = false };
                defer client.deinit();
                try tags.rebuild(self.cfg, &client, arena.allocator());
            } else {
                var index = Index{ .cfg = self.cfg, .graphql_client = .{ .h2c = false } };
                defer index.graphql_client.deinit();
                try std.testing.expect(try index.reload(arena.allocator(), "r1"));
            }
        }
    };

    if (c.curl_global_init(c.CURL_GLOBAL_DEFAULT) != c.CURLE_OK) return error.CurlInit;
    defer c.curl_global_cleanup();
    defer {
        @import("http.zig").typesense_pool.deinit();
        @import("http.zig").typesense_pool = .{};
    }
    var source = try (try std.net.Address.parseIp("127.0.0.1", 0)).listen(.{});
    defer source.deinit();
    var backend = try (try std.net.Address.parseIp("127.0.0.1", 0)).listen(.{});
    defer backend.deinit();
    var frontend = try (try std.net.Address.parseIp("127.0.0.1", 0)).listen(.{});
    defer frontend.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cfg = Config{
        .graphql = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}/graphql", .{source.listen_address.getPort()}),
        .typesense = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}", .{backend.listen_address.getPort()}),
        .key = "shared-fixture-key",
        .nats = "",
        .port = 0,
        .state_dir = "",
        .checkpoint = 0,
    };
    var source_fixture = Fixture{ .server = &source, .source = true };
    var backend_fixture = Fixture{ .server = &backend };
    const source_thread = try std.Thread.spawn(.{}, Fixture.run, .{&source_fixture});
    defer source_thread.join();
    const backend_thread = try std.Thread.spawn(.{}, Fixture.run, .{&backend_fixture});
    defer backend_thread.join();
    var recipe_worker = Worker{ .cfg = cfg, .tag = false };
    var tag_worker = Worker{ .cfg = cfg, .tag = true };
    const recipe_thread = try std.Thread.spawn(.{}, Worker.run, .{&recipe_worker});
    defer {
        backend_fixture.release.set();
        recipe_thread.join();
    }
    const tag_thread = try std.Thread.spawn(.{}, Worker.run, .{&tag_worker});
    defer {
        backend_fixture.release.set();
        tag_thread.join();
    }
    try backend_fixture.writing.timedWait(3 * std.time.ns_per_s);
    var recipe_state = State{ .ready = true };
    var tag_state = State{ .ready = true };
    var ctx = ServerContext{ .cfg = cfg, .state = &recipe_state, .tag_state = &tag_state, .backup_mode = false, .testing_mode = false };
    const client = try testClient(frontend.listen_address);
    defer client.close();
    const handler = try std.Thread.spawn(.{}, handleConnection, .{ &ctx, try testAccept(&frontend) });
    defer {
        std.posix.shutdown(client.handle, .both) catch {};
        handler.join();
    }
    try client.writeAll("POST /search HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\nContent-Length: 15\r\n\r\n{\"q\":\"visible\"}");
    try testResponse(client, 200, "\"id\":\"visible\",\"name\":\"Visible search\"", false, true);
    try std.testing.expectError(error.Timeout, recipe_worker.completed.timedWait(std.time.ns_per_ms));
    try std.testing.expectError(error.Timeout, tag_worker.completed.timedWait(std.time.ns_per_ms));
    backend_fixture.release.set();
    try recipe_worker.completed.timedWait(3 * std.time.ns_per_s);
    try tag_worker.completed.timedWait(3 * std.time.ns_per_s);
    if (recipe_worker.failure) |err| return err;
    if (tag_worker.failure) |err| return err;
    try source_fixture.completed.timedWait(3 * std.time.ns_per_s);
    try backend_fixture.completed.timedWait(3 * std.time.ns_per_s);
    if (source_fixture.failure) |err| return err;
    if (backend_fixture.failure) |err| return err;
}

fn testWaitIdle(pool: *transport.Pool, expected: usize) !void {
    var timer = try std.time.Timer.start();
    while (timer.read() < 3 * std.time.ns_per_s) {
        pool.mutex.lock();
        var idle: usize = 0;
        for (pool.slots) |slot| {
            if (slot.phase == .idle) idle += 1;
        }
        pool.mutex.unlock();
        if (idle == expected) return;
        std.Thread.yield() catch {};
    }
    return error.FixtureIdleTimeout;
}

test "inbound API reuse drains early errors without leaking mode or rebuild state" {
    for (0..3) |mode| {
        var frontend = try (try std.net.Address.parseIp("127.0.0.1", 0)).listen(.{});
        defer frontend.deinit();
        var recipe_state = State{ .requested = 0 };
        var tag_state = State{ .requested = 0 };
        var ctx = ServerContext{
            .cfg = .{ .graphql = "", .typesense = "", .key = "", .nats = "", .port = 0, .state_dir = "", .checkpoint = 0 },
            .state = &recipe_state,
            .tag_state = &tag_state,
            .backup_mode = mode == 2,
            .testing_mode = mode == 1,
        };
        const client = try testClient(frontend.listen_address);
        defer client.close();
        const handler = try std.Thread.spawn(.{}, handleConnection, .{ &ctx, try testAccept(&frontend) });
        defer {
            std.posix.shutdown(client.handle, .both) catch {};
            handler.join();
        }
        // The ignored bodies look like valid requests, but must never execute.
        const ignored = "POST /search/reindex HTTP/1.1\r\n\r\n";
        for ([_][]const u8{
            "POST /search/schema",
            "GET /unknown",
            "POST /search",
            "POST /search/tags",
            "GET /health",
            "POST /search/reindex",
            "POST /search/tags/reindex",
            "GET /search/reindex/1",
            "HEAD /search",
        }, 0..) |route, i| {
            var buffer: [512]u8 = undefined;
            const raw = try std.fmt.bufPrint(&buffer, "{s} HTTP/1.1\r\nHost: localhost\r\nContent-Length: {d}\r\n{s}\r\n{s}", .{
                route, ignored.len, if (i == 8) "Connection: close\r\n" else "", ignored,
            });
            try client.writeAll(raw);
        }

        const statuses = [_]u16{ 405, 404, 503, 503, 200, 202, 202, 202, if (mode == 1) 204 else 405 };
        const markers = [_][]const u8{ "method-not-allowed", "route-not-found", "index-not-ready", "tag-index-not-ready", "\"ready\":false", "\"jobId\":1", "\"jobId\":1", "\"status\":\"pending\"", "" };
        for (statuses, markers, 0..) |status, marker, i| {
            try testResponse(client, if (mode == 2 and i != 4) 503 else status, if (mode == 2) (if (i == 4) "\"ready\":true" else "maintenance-mode") else marker, i == 8, i == 8);
        }
        try testClosed(client);
        if (mode == 2) {
            try std.testing.expectEqual(@as(u64, 0), recipe_state.requested);
            try std.testing.expectEqual(@as(u64, 0), tag_state.requested);
        } else {
            try std.testing.expectEqual(@as(u64, 1), recipe_state.requested);
            try std.testing.expectEqual(@as(u64, 1), tag_state.requested);
        }
    }
}

test "inbound ready search reuses a socket across success input and dependency errors" {
    const Fixture = struct {
        server: *std.net.Server,
        failure: ?anyerror = null,

        fn run(self: *@This()) void {
            self.serve() catch |err| {
                self.failure = err;
            };
        }

        fn serve(self: *@This()) !void {
            for ([_][]const u8{ "first", "second", "rejected" }, 0..) |query, i| {
                const connection = try testAccept(self.server);
                defer connection.stream.close();
                var buffer: [8192]u8 = undefined;
                var server = std.http.Server.init(connection, &buffer);
                var request = try server.receiveHead();
                var expected: [64]u8 = undefined;
                try std.testing.expect(std.mem.indexOf(u8, request.head.target, try std.fmt.bufPrint(&expected, "q={s}&", .{query})) != null);
                if (i == 2) {
                    try request.respond("{\"message\":\"invalid query option\"}", .{ .status = .bad_request, .keep_alive = false });
                } else {
                    var body: [1024]u8 = undefined;
                    const response = try std.fmt.bufPrint(&body,
                        \\{{"hits":[{{"document":{{"id":"{s}","name":"{s}","rating_average":0,"rating_count":0,"tag_ids":[]}}}}],"facet_counts":[],"found":1,"out_of":1,"page":1,"request_params":{{"per_page":10}},"search_cutoff":false}}
                    , .{ query, query });
                    try request.respond(response, .{ .keep_alive = false });
                }
            }
        }
    };
    if (c.curl_global_init(c.CURL_GLOBAL_DEFAULT) != c.CURLE_OK) return error.CurlInit;
    defer c.curl_global_cleanup();
    defer {
        @import("http.zig").typesense_pool.deinit();
        @import("http.zig").typesense_pool = .{};
    }
    var backend = try (try std.net.Address.parseIp("127.0.0.1", 0)).listen(.{});
    defer backend.deinit();
    var frontend = try (try std.net.Address.parseIp("127.0.0.1", 0)).listen(.{});
    defer frontend.deinit();
    const base = try std.fmt.allocPrint(std.testing.allocator, "http://127.0.0.1:{d}", .{backend.listen_address.getPort()});
    defer std.testing.allocator.free(base);
    var recipe_state = State{ .ready = true };
    var tag_state = State{};
    var ctx = ServerContext{
        .cfg = .{ .graphql = base, .typesense = base, .key = "fixture", .nats = "", .port = 0, .state_dir = "", .checkpoint = 0 },
        .state = &recipe_state,
        .tag_state = &tag_state,
        .backup_mode = false,
        .testing_mode = false,
    };
    var fixture = Fixture{ .server = &backend };
    const dependency = try std.Thread.spawn(.{}, Fixture.run, .{&fixture});
    defer dependency.join();
    var pool = transport.Pool{ .context = &ctx, .handler = handleRequest, .options = .{ .allocator = std.testing.allocator } };
    defer pool.deinit();
    var idle: [16]std.net.Stream = undefined;
    var idle_count: usize = 0;
    defer for (idle[0..idle_count]) |stream| stream.close();
    for (&idle) |*stream| {
        stream.* = try testClient(frontend.listen_address);
        idle_count += 1;
        try std.testing.expect(try pool.admit(try testAccept(&frontend)));
        try stream.writeAll("GET /health HTTP/1.1\r\nHost: localhost\r\n\r\n");
        try testResponse(stream.*, 200, "\"ready\":true", false, false);
    }
    // Both health and ready search must be admitted with all sixteen slots held
    // by idle API clients, not just by the generic transport fixture.
    try testWaitIdle(&pool, 16);
    const health = try testClient(frontend.listen_address);
    defer health.close();
    try std.testing.expect(try pool.admit(try testAccept(&frontend)));
    try health.writeAll("GET /health HTTP/1.1\r\nHost: localhost\r\n\r\n");
    try testResponse(health, 200, "\"ready\":true", false, false);
    try testWaitIdle(&pool, 16);
    const client = try testClient(frontend.listen_address);
    defer client.close();
    try std.testing.expect(try pool.admit(try testAccept(&frontend)));
    // Pipelining forces all results to share exactly one accepted connection.
    for ([_][]const u8{ "{\"q\":\"first\"}", "not-json", "{\"q\":[]}", "{\"q\":\"second\"}", "{\"q\":\"rejected\"}" }) |body| {
        var buffer: [256]u8 = undefined;
        try client.writeAll(try std.fmt.bufPrint(&buffer, "POST /search HTTP/1.1\r\nHost: localhost\r\nContent-Length: {d}\r\n\r\n{s}", .{ body.len, body }));
    }
    try client.writeAll("GET /health HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n");
    for ([_]u16{ 200, 400, 400, 200, 400, 200 }, [_][]const u8{
        "\"id\":\"first\"", "Invalid JSON", "invalid-search-options", "\"id\":\"second\"", "invalid query option", "\"ready\":true",
    }, 0..) |status, marker, i| try testResponse(client, status, marker, false, i == 5);
    try testClosed(client);
    try std.testing.expectEqual(@as(u64, 1), recipe_state.requested);
}

test "inbound oversized announcements preserve API mode route and method errors then close" {
    for (0..3) |mode| {
        for ([_][]const u8{
            "Content-Length: 1048577\r\n\r\n",
            "Transfer-Encoding: chunked\r\n\r\n100001\r\n",
        }) |framing| {
            for ([_][]const u8{ "POST /search/schema", "GET /unknown", "POST /search", "POST /search/tags" }, 0..) |route, i| {
                var frontend = try (try std.net.Address.parseIp("127.0.0.1", 0)).listen(.{});
                defer frontend.deinit();
                var recipe_state = State{ .ready = true };
                var tag_state = State{ .ready = true };
                var ctx = ServerContext{
                    .cfg = .{ .graphql = "", .typesense = "", .key = "", .nats = "", .port = 0, .state_dir = "", .checkpoint = 0 },
                    .state = &recipe_state,
                    .tag_state = &tag_state,
                    .backup_mode = mode == 2,
                    .testing_mode = mode == 1,
                };
                const client = try testClient(frontend.listen_address);
                defer client.close();
                const handler = try std.Thread.spawn(.{}, handleConnection, .{ &ctx, try testAccept(&frontend) });
                defer {
                    std.posix.shutdown(client.handle, .both) catch {};
                    handler.join();
                }
                var raw: [512]u8 = undefined;
                try client.writeAll(try std.fmt.bufPrint(&raw, "{s} HTTP/1.1\r\nHost: localhost\r\n{s}GET /health HTTP/1.1\r\n\r\n", .{ route, framing }));
                const statuses = [_]u16{ 405, 404, 400, 400 };
                const codes = [_][]const u8{ "method-not-allowed", "route-not-found", "invalid-search-options", "invalid-search-options" };
                try testResponse(client, if (mode == 2) 503 else statuses[i], if (mode == 2) "maintenance-mode" else codes[i], false, true);
                try testClosed(client);
            }
        }
    }
}
