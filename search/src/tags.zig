const std = @import("std");
const Allocator = std.mem.Allocator;
const Config = @import("config.zig").Config;
const Index = @import("index.zig").Index;
const escape = @import("index.zig").escape;
const State = @import("state.zig").State;
const Client = @import("http.zig").Client;
const json = @import("json.zig");
const operations = @import("operations.zig");
const name_sort = @import("name_sort.zig");

const collection = "/collections/tags";
const schema =
    \\{"name":"tags","fields":[{"name":"name_key","type":"string","infix":true}]}
;

pub const SearchMode = enum { automatic, prefix, infix };

fn inventory(root: json.Value) ![]json.Value {
    if (root != .object) return error.InvalidDependencyResponse;
    if (root.object.get("errors")) |errors| {
        if ((try json.array(errors)).len != 0) return error.GraphqlError;
    }
    return json.array(try json.get(try json.get(root, "data"), "tags"));
}

pub fn rebuild(cfg: Config, client: *Client, a: Allocator) !void {
    var index = Index{ .cfg = cfg };
    const source = try client.post(a, cfg.graphql, try json.encode(a, .{ .query = operations.IndexTags, .variables = json.object(a) }));
    if (source.status != 200) return error.GraphqlUnavailable;
    const items = try inventory(try json.parse(a, source.body));
    var ids = std.StringHashMap(void).init(a);
    for (items) |item| {
        const id = try json.text(try json.get(item, "id"));
        const name = try json.text(try json.get(item, "name"));
        if (id.len == 0 or ids.contains(id)) return error.InvalidDependencyResponse;
        try ids.put(id, {});
        _ = try name_sort.key(a, name);
    }
    const existing = try index.typesense(a, "GET", collection, null);
    if (existing.status == 404) {
        const created = try index.typesense(a, "POST", "/collections", schema);
        if (created.status != 201) return error.TypesenseSchema;
    } else if (existing.status != 200) return error.TypesenseUnavailable else {
        const fields = try json.array(try json.get(try json.parse(a, existing.body), "fields"));
        var valid = false;
        for (fields) |field| {
            if (std.mem.eql(u8, try json.text(try json.get(field, "name")), "name_key")) {
                const infix = try json.get(field, "infix");
                valid = std.mem.eql(u8, try json.text(try json.get(field, "type")), "string") and infix == .bool and infix.bool;
            }
        }
        if (!valid) return error.TypesenseSchema;
    }
    for (items) |item| {
        const id = try json.text(try json.get(item, "id"));
        const name = try json.text(try json.get(item, "name"));
        const doc = try json.encode(a, .{ .id = id, .name_key = try name_sort.key(a, name) });
        const written = try index.typesense(a, "POST", collection ++ "/documents?action=upsert", doc);
        if (written.status != 200 and written.status != 201) return error.TypesenseWriteFailed;
    }
    const exported = try index.typesense(a, "GET", collection ++ "/documents/export", null);
    if (exported.status != 200) return error.TypesenseUnavailable;
    var lines = std.mem.tokenizeScalar(u8, exported.body, '\n');
    while (lines.next()) |line| {
        const id = try json.text(try json.get(try json.parse(a, line), "id"));
        if (!ids.contains(id)) {
            const path = try std.mem.concat(a, u8, &.{ collection, "/documents/", try escape(a, id) });
            const removed = try index.typesense(a, "DELETE", path, null);
            if (removed.status != 200 and removed.status != 404) return error.TypesenseWriteFailed;
        }
    }
}

pub fn worker(cfg: Config, state: *State) void {
    var client = Client{};
    defer client.deinit();
    var next_rebuild: i64 = 0;
    while (true) {
        const now = std.time.timestamp();
        state.mutex.lock();
        if (now >= next_rebuild and state.requested <= state.completed) state.requested += 1;
        const job = if (state.requested > state.completed) state.requested else 0;
        if (job != 0) {
            state.active = job;
            state.ready = false;
        }
        state.mutex.unlock();
        if (job != 0) {
            var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
            const result = rebuild(cfg, &client, arena.allocator());
            arena.deinit();
            state.mutex.lock();
            if (result) {
                state.complete(job, null);
                next_rebuild = std.time.timestamp() + 24 * 60 * 60;
            } else |err| {
                state.complete(job, @errorName(err));
                next_rebuild = std.time.timestamp() + 30;
                std.log.err("tag rebuild {d} failed: {s}", .{ job, @errorName(err) });
            }
            state.mutex.unlock();
        }
        std.Thread.sleep(200 * std.time.ns_per_ms);
    }
}

const Pages = struct {
    ids: std.ArrayList(json.Value),
    seen: std.StringHashMap(void),
    expected_count: ?usize = null,

    fn add(self: *Pages, root: json.Value) !bool {
        const found = try json.get(root, "found");
        const cutoff = try json.get(root, "search_cutoff");
        if (found != .integer or found.integer < 0 or cutoff != .bool or cutoff.bool) return error.InvalidDependencyResponse;
        const count: usize = @intCast(found.integer);
        if (self.expected_count) |expected| {
            if (count != expected) return error.InvalidDependencyResponse;
        } else self.expected_count = count;
        const hits = try json.array(try json.get(root, "hits"));
        for (hits) |hit| {
            const id = try json.text(try json.get(try json.get(hit, "document"), "id"));
            if (id.len == 0 or self.seen.contains(id)) return error.InvalidDependencyResponse;
            try self.seen.put(id, {});
            try self.ids.append(json.str(id));
        }
        if (self.ids.items.len == count) return true;
        if (self.ids.items.len > count or hits.len == 0) return error.InvalidDependencyResponse;
        return false;
    }
};

fn searchPass(index: *Index, a: Allocator, normalized: []const u8, infix: []const u8, excluded: *const std.StringHashMap(void)) ![]json.Value {
    var pages = Pages{ .ids = std.ArrayList(json.Value).init(a), .seen = std.StringHashMap(void).init(a) };
    var page: usize = 1;
    while (true) : (page += 1) {
        const path = try std.fmt.allocPrint(a, collection ++ "/documents/search?q={s}&query_by=name_key&prefix=true&infix={s}&per_page=250&page={d}&include_fields=id&highlight_fields=none", .{ try escape(a, normalized), infix, page });
        const response = try index.typesense(a, "GET", path, null);
        if (response.status != 200) return error.TypesenseUnavailable;
        if (try pages.add(try json.parse(a, response.body))) break;
    }
    var filtered = std.ArrayList(json.Value).init(a);
    for (pages.ids.items) |id| if (!excluded.contains(id.string)) {
        try filtered.append(id);
    };
    return filtered.items;
}

pub fn search(index: *Index, a: Allocator, query: []const u8, excluded_ids: []const json.Value, mode: SearchMode) ![]const u8 {
    const normalized = try name_sort.key(a, query);
    var excluded = std.StringHashMap(void).init(a);
    for (excluded_ids) |id| try excluded.put(try json.text(id), {});
    if (normalized.len == 0) {
        const ids = try searchPass(index, a, "*", "off", &excluded);
        return encodeResult(a, ids, mode);
    }
    var ids = try searchPass(index, a, normalized, if (mode == .infix) "always" else "off", &excluded);
    if (mode == .automatic and ids.len == 0) ids = try searchPass(index, a, normalized, "always", &excluded);
    return encodeResult(a, ids, mode);
}

fn encodeResult(a: Allocator, ids: []json.Value, mode: SearchMode) ![]const u8 {
    if (mode == .automatic) return json.encode(a, .{ .tagIds = ids });
    return json.encode(a, .{ .tagIds = ids, .mode = @tagName(mode) });
}

test "tag inventory rejects errors, null and malformed data" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqual(@as(usize, 0), (try inventory(try json.parse(a, "{\"data\":{\"tags\":[]}}"))).len);
    try std.testing.expectError(error.GraphqlError, inventory(try json.parse(a, "{\"data\":{\"tags\":[]},\"errors\":[{}]}")));
    try std.testing.expectError(error.InvalidDependencyResponse, inventory(try json.parse(a, "{\"data\":{\"tags\":null}}")));
}

test "ranked pages fail closed on changing counts, duplicates and cutoff" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const first = try json.parse(a, "{\"found\":2,\"search_cutoff\":false,\"hits\":[{\"document\":{\"id\":\"b\"}}]}");
    const second = try json.parse(a, "{\"found\":2,\"search_cutoff\":false,\"hits\":[{\"document\":{\"id\":\"a\"}}]}");
    var pages = Pages{ .ids = std.ArrayList(json.Value).init(a), .seen = std.StringHashMap(void).init(a) };
    try std.testing.expect(!try pages.add(first));
    try std.testing.expectError(error.InvalidDependencyResponse, pages.add(try json.parse(a, "{\"found\":3,\"search_cutoff\":false,\"hits\":[]}")));
    try std.testing.expectError(error.InvalidDependencyResponse, pages.add(first));
    try std.testing.expectError(error.InvalidDependencyResponse, pages.add(try json.parse(a, "{\"found\":2,\"search_cutoff\":true,\"hits\":[]}")));
    try std.testing.expect(try pages.add(second));
    try std.testing.expectEqualStrings("b", try json.text(pages.ids.items[0]));
    try std.testing.expectEqualStrings("a", try json.text(pages.ids.items[1]));
}

test "tag rebuild readiness and requests are independent of recipes" {
    var recipe = State{};
    var tag = State{};
    recipe.complete(1, null);
    tag.complete(1, "GraphqlError");
    try std.testing.expect(recipe.ready);
    try std.testing.expect(!tag.ready);
    try std.testing.expectEqual(@as(u64, 2), tag.request());
    try std.testing.expectEqual(@as(u64, 1), recipe.requested);
}

test "tag rebuild requests during an active job queue another rebuild" {
    var state = State{};
    state.active = 1;
    try std.testing.expectEqual(@as(u64, 2), state.request());
    try std.testing.expectEqual(@as(u64, 2), state.request());
    state.complete(1, null);
    try std.testing.expectEqual(@as(u64, 2), state.requested);
    state.active = 2;
    try std.testing.expectEqual(@as(u64, 3), state.request());
    state.complete(2, "TypesenseUnavailable");
    try std.testing.expect(!state.ready);
    try std.testing.expectEqual(@as(u64, 3), state.requested);
    state.complete(3, null);
    try std.testing.expect(state.ready);
}

test "excluded prefix matches trigger ranked infix fallback" {
    const Fixture = struct {
        server: *std.net.Server,
        failure: ?anyerror = null,
        fn run(self: *@This()) void {
            self.serve() catch |err| {
                self.failure = err;
            };
        }
        fn serve(self: *@This()) !void {
            for (0..4) |step| {
                var fds = [_]std.posix.pollfd{.{ .fd = self.server.stream.handle, .events = std.posix.POLL.IN, .revents = 0 }};
                if (try std.posix.poll(&fds, 5000) == 0) return error.FixtureTimeout;
                const connection = try self.server.accept();
                defer connection.stream.close();
                var buffer: [8192]u8 = undefined;
                var server = std.http.Server.init(connection, &buffer);
                var request = try server.receiveHead();
                try std.testing.expect(std.mem.indexOf(u8, request.head.target, if (step == 0 or step == 2) "infix=off" else "infix=always") != null);
                try request.respond(if (step == 0 or step == 2)
                    "{\"found\":1,\"search_cutoff\":false,\"hits\":[{\"document\":{\"id\":\"assigned\"}}]}"
                else
                    "{\"found\":3,\"search_cutoff\":false,\"hits\":[{\"document\":{\"id\":\"assigned\"}},{\"document\":{\"id\":\"infix2\"}},{\"document\":{\"id\":\"infix1\"}}]}", .{ .keep_alive = false });
            }
        }
    };
    const c = @import("c.zig").c;
    if (c.curl_global_init(c.CURL_GLOBAL_DEFAULT) != c.CURLE_OK) return error.CurlInit;
    defer c.curl_global_cleanup();
    defer {
        @import("http.zig").typesense_pool.deinit();
        @import("http.zig").typesense_pool = .{};
    }
    var server = try (try std.net.Address.parseIp("127.0.0.1", 0)).listen(.{});
    defer server.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}", .{server.listen_address.getPort()});
    var index = Index{ .cfg = .{ .graphql = base, .typesense = base, .key = "", .nats = "", .port = 0, .state_dir = "", .checkpoint = 0 } };
    var fixture = Fixture{ .server = &server };
    const thread = try std.Thread.spawn(.{}, Fixture.run, .{&fixture});
    const result = search(&index, a, "apfel", &.{json.str("assigned")}, .automatic);
    const prefix = search(&index, a, "apfel", &.{json.str("assigned")}, .prefix);
    const infix = search(&index, a, "apfel", &.{json.str("assigned")}, .infix);
    thread.join();
    if (fixture.failure) |err| return err;
    try std.testing.expectEqualStrings("{\"tagIds\":[\"infix2\",\"infix1\"]}", try result);
    try std.testing.expectEqualStrings("{\"tagIds\":[],\"mode\":\"prefix\"}", try prefix);
    try std.testing.expectEqualStrings("{\"tagIds\":[\"infix2\",\"infix1\"],\"mode\":\"infix\"}", try infix);
}

test "tag search sends normalized options, paginates and isolates dependency failure" {
    const Fixture = struct {
        server: *std.net.Server,
        failure: ?anyerror = null,

        fn run(self: *@This()) void {
            self.serve() catch |err| {
                self.failure = err;
            };
        }
        fn serve(self: *@This()) !void {
            for (0..5) |step| {
                var fds = [_]std.posix.pollfd{.{ .fd = self.server.stream.handle, .events = std.posix.POLL.IN, .revents = 0 }};
                if (try std.posix.poll(&fds, 5000) == 0) return error.FixtureTimeout;
                const connection = try self.server.accept();
                defer connection.stream.close();
                var buffer: [8192]u8 = undefined;
                var server = std.http.Server.init(connection, &buffer);
                var request = try server.receiveHead();
                switch (step) {
                    0, 1 => {
                        const expected = if (step == 0)
                            collection ++ "/documents/search?q=apfel&query_by=name_key&prefix=true&infix=off&per_page=250&page=1&include_fields=id&highlight_fields=none"
                        else
                            collection ++ "/documents/search?q=apfel&query_by=name_key&prefix=true&infix=off&per_page=250&page=2&include_fields=id&highlight_fields=none";
                        try std.testing.expectEqualStrings(expected, request.head.target);
                        try request.respond(if (step == 0)
                            "{\"found\":2,\"search_cutoff\":false,\"hits\":[{\"document\":{\"id\":\"b\"}}]}"
                        else
                            "{\"found\":2,\"search_cutoff\":false,\"hits\":[{\"document\":{\"id\":\"a\"}}]}", .{ .keep_alive = false });
                    },
                    2 => {
                        try std.testing.expectEqualStrings(collection ++ "/documents/search?q=%2A&query_by=name_key&prefix=true&infix=off&per_page=250&page=1&include_fields=id&highlight_fields=none", request.head.target);
                        try request.respond("{\"found\":3,\"search_cutoff\":false,\"hits\":[{\"document\":{\"id\":\"b\"}},{\"document\":{\"id\":\"assigned\"}},{\"document\":{\"id\":\"a\"}}]}", .{ .keep_alive = false });
                    },
                    3 => try request.respond("unavailable", .{ .status = .service_unavailable, .keep_alive = false }),
                    4 => {
                        try std.testing.expectEqualStrings("/collections/recipes", request.head.target);
                        try request.respond("{}", .{ .keep_alive = false });
                    },
                    else => unreachable,
                }
            }
        }
    };
    const c = @import("c.zig").c;
    if (c.curl_global_init(c.CURL_GLOBAL_DEFAULT) != c.CURLE_OK) return error.CurlInit;
    defer c.curl_global_cleanup();
    defer {
        @import("http.zig").typesense_pool.deinit();
        @import("http.zig").typesense_pool = .{};
    }
    var server = try (try std.net.Address.parseIp("127.0.0.1", 0)).listen(.{});
    defer server.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}", .{server.listen_address.getPort()});
    var index = Index{ .cfg = .{ .graphql = base, .typesense = base, .key = "", .nats = "", .port = 0, .state_dir = "", .checkpoint = 0 } };
    var fixture = Fixture{ .server = &server };
    const thread = try std.Thread.spawn(.{}, Fixture.run, .{&fixture});
    const result = search(&index, a, "  A\u{0308}PFEL  ", &.{}, .automatic);
    const empty = search(&index, a, "  ", &.{json.str("assigned")}, .automatic);
    const failure = search(&index, a, "apfel", &.{}, .automatic);
    const recipes = index.typesense(a, "GET", "/collections/recipes", null);
    thread.join();
    if (fixture.failure) |err| return err;
    try std.testing.expectEqualStrings("{\"tagIds\":[\"b\",\"a\"]}", try result);
    try std.testing.expectEqualStrings("{\"tagIds\":[\"b\",\"a\"]}", try empty);
    try std.testing.expectError(error.TypesenseUnavailable, failure);
    try std.testing.expectEqual(@as(c_long, 200), (try recipes).status);
}
