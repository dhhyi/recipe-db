const std = @import("std");
const c = @import("c.zig").c;
const http = @import("http.zig");
const Client = http.Client;

const ExpectedRequest = struct {
    method: [:0]const u8,
    path: []const u8,
    body: []const u8,
    key: ?[]const u8,
    response: []const u8,
    status: c_long = 200,
};

const ParsedRequest = struct {
    method: [16]u8 = undefined,
    method_len: usize = 0,
    path: [256]u8 = undefined,
    path_len: usize = 0,
    body: [65536]u8 = undefined,
    body_len: usize = 0,
    key: [256]u8 = undefined,
    key_len: usize = 0,

    fn read(stream: std.net.Stream) !ParsedRequest {
        var result = ParsedRequest{};
        var headers: [8192]u8 = undefined;
        var header_len: usize = 0;
        while (header_len < headers.len and !std.mem.endsWith(u8, headers[0..header_len], "\r\n\r\n")) {
            try readExact(stream, headers[header_len .. header_len + 1]);
            header_len += 1;
        }
        if (!std.mem.endsWith(u8, headers[0..header_len], "\r\n\r\n")) return error.HeaderTooLarge;

        const first_line_end = std.mem.indexOf(u8, headers[0..header_len], "\r\n") orelse return error.InvalidRequest;
        var first_line = std.mem.splitScalar(u8, headers[0..first_line_end], ' ');
        const method = first_line.next() orelse return error.InvalidRequest;
        const path = first_line.next() orelse return error.InvalidRequest;
        const version = first_line.next() orelse return error.InvalidRequest;
        if (!std.mem.eql(u8, version, "HTTP/1.1")) return error.NotHttp1;
        if (method.len > result.method.len or path.len > result.path.len) return error.InvalidRequest;
        @memcpy(result.method[0..method.len], method);
        result.method_len = method.len;
        @memcpy(result.path[0..path.len], path);
        result.path_len = path.len;

        var content_length: usize = 0;
        var lines = std.mem.splitSequence(u8, headers[first_line_end + 2 .. header_len - 2], "\r\n");
        while (lines.next()) |line| {
            const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
            const name = line[0..colon];
            const value = std.mem.trim(u8, line[colon + 1 ..], " \t");
            if (std.ascii.eqlIgnoreCase(name, "Content-Length")) {
                content_length = try std.fmt.parseInt(usize, value, 10);
            } else if (std.ascii.eqlIgnoreCase(name, "X-TYPESENSE-API-KEY")) {
                if (value.len > result.key.len) return error.InvalidRequest;
                @memcpy(result.key[0..value.len], value);
                result.key_len = value.len;
            }
        }
        if (content_length > result.body.len) return error.BodyTooLarge;
        try readExact(stream, result.body[0..content_length]);
        result.body_len = content_length;
        return result;
    }

    fn methodText(self: *const ParsedRequest) []const u8 {
        return self.method[0..self.method_len];
    }

    fn pathText(self: *const ParsedRequest) []const u8 {
        return self.path[0..self.path_len];
    }

    fn bodyText(self: *const ParsedRequest) []const u8 {
        return self.body[0..self.body_len];
    }

    fn keyText(self: *const ParsedRequest) ?[]const u8 {
        if (self.key_len == 0) return null;
        return self.key[0..self.key_len];
    }
};

const PairBarrier = struct {
    arrivals: [2]std.atomic.Value(u32) = .{
        std.atomic.Value(u32).init(0),
        std.atomic.Value(u32).init(0),
    },
    ready: [2]std.Thread.ResetEvent = .{ .{}, .{} },

    fn wait(self: *PairBarrier, pair: usize) !void {
        if (self.arrivals[pair].fetchAdd(1, .seq_cst) == 1) self.ready[pair].set();
        try self.ready[pair].timedWait(5 * std.time.ns_per_s);
    }
};

const Http1Fixture = struct {
    server: *std.net.Server,
    expected: []const ExpectedRequest,
    connections: usize = 1,
    requests_per_connection: usize,
    overlap: ?*PairBarrier = null,
    close_after_response: bool = false,
    response_delay_ns: u64 = 0,
    allow_response_write_error: bool = false,
    failure: ?anyerror = null,
    seen: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),

    const Http1Peer = struct {
        stream: std.net.Stream,
        fixture: *Http1Fixture,
        connection: usize,
        failure: ?anyerror = null,

        fn run(self: *Http1Peer) void {
            defer self.stream.close();
            self.serve() catch |err| {
                self.failure = err;
            };
        }

        fn serve(self: *Http1Peer) !void {
            for (0..self.fixture.requests_per_connection) |ordinal| {
                var request = try ParsedRequest.read(self.stream);
                const match = try self.fixture.matchRequest(&request);
                if (self.fixture.overlap) |overlap| try overlap.wait(ordinal);
                if (self.fixture.response_delay_ns > 0) std.Thread.sleep(self.fixture.response_delay_ns);
                self.respond(match) catch |err| {
                    if (!self.fixture.allow_response_write_error) return err;
                    return;
                };
                if (self.fixture.close_after_response) break;
            }
        }

        fn respond(self: *Http1Peer, match: usize) !void {
            const expected = self.fixture.expected[match];
            var header: [256]u8 = undefined;
            const connection = if (self.fixture.close_after_response) "close" else "keep-alive";
            const bytes = try std.fmt.bufPrint(&header, "HTTP/1.1 {d} Test\r\nContent-Length: {d}\r\nConnection: {s}\r\n\r\n", .{
                expected.status,
                expected.response.len,
                connection,
            });
            try self.stream.writeAll(bytes);
            try self.stream.writeAll(expected.response);
        }
    };

    fn run(self: *Http1Fixture) void {
        self.serve() catch |err| {
            self.failure = err;
        };
    }

    fn accept(self: *Http1Fixture, connection: usize) !Http1Peer {
        try waitReadable(self.server.stream.handle);
        return .{
            .stream = (try self.server.accept()).stream,
            .fixture = self,
            .connection = connection,
        };
    }

    fn serve(self: *Http1Fixture) !void {
        if (self.overlap != null) {
            if (self.connections != 2) return error.InvalidFixture;
            var first = try self.accept(0);
            const first_thread = try std.Thread.spawn(.{}, Http1Peer.run, .{&first});
            {
                defer first_thread.join();
                var second = try self.accept(1);
                second.run();
                if (second.failure) |err| return err;
            }
            if (first.failure) |err| return err;
            return;
        }

        for (0..self.connections) |connection| {
            var peer = try self.accept(connection);
            peer.run();
            if (peer.failure) |err| {
                if (!self.allow_response_write_error) return err;
            }
        }
    }

    fn matchRequest(self: *Http1Fixture, request: *const ParsedRequest) !usize {
        for (self.expected, 0..) |expected, index| {
            if (!std.mem.eql(u8, request.methodText(), expected.method) or
                !std.mem.eql(u8, request.pathText(), expected.path) or
                !std.mem.eql(u8, request.bodyText(), expected.body)) continue;
            if (expected.key) |key| {
                if (request.keyText() == null or !std.mem.eql(u8, request.keyText().?, key)) continue;
            } else if (request.keyText() != null) continue;

            const bit = @as(u64, 1) << @intCast(index);
            const previous = self.seen.fetchOr(bit, .seq_cst);
            if (previous & bit != 0) return error.DuplicateRequest;
            return index;
        }
        return error.UnexpectedRequest;
    }

    fn expectAllRequests(self: *const Http1Fixture) !void {
        const expected = (@as(u64, 1) << @intCast(self.expected.len)) - 1;
        try std.testing.expectEqual(expected, self.seen.load(.seq_cst));
    }
};

fn initCurlForTest() !void {
    try std.testing.expect(c.curl_global_init(c.CURL_GLOBAL_DEFAULT) == c.CURLE_OK);
}

const ThreadGuard = struct {
    thread: ?std.Thread = null,

    fn spawn(self: *ThreadGuard, comptime function: anytype, args: anytype) !void {
        self.thread = try std.Thread.spawn(.{}, function, args);
    }

    fn join(self: *ThreadGuard) void {
        if (self.thread) |thread| {
            thread.join();
            self.thread = null;
        }
    }
};

const LeaseSet = struct {
    pool: *http.Pool,
    leases: [24]?*c.CURL = .{null} ** 24,

    fn deinit(self: *LeaseSet) void {
        for (&self.leases) |*lease| {
            if (lease.*) |curl| {
                self.pool.release(curl);
                lease.* = null;
            }
        }
    }
};

test "pool reuses HTTP/1 connection and isolates methods, keys, bodies and allocators" {
    try initCurlForTest();
    defer c.curl_global_cleanup();

    var server = try (try std.net.Address.parseIp("127.0.0.1", 0)).listen(.{});
    defer server.deinit();
    const expected = [_]ExpectedRequest{
        .{ .method = "POST", .path = "/post", .body = "{\"post\":1}", .key = "post-key", .response = "post-response" },
        .{ .method = "PATCH", .path = "/patch", .body = "{\"patch\":2}", .key = "patch-key", .response = "patch-response", .status = 503 },
        .{ .method = "DELETE", .path = "/delete", .body = "", .key = "delete-key", .response = "delete-response" },
        .{ .method = "GET", .path = "/get", .body = "", .key = null, .response = "get-response" },
    };
    var fixture = Http1Fixture{ .server = &server, .expected = &expected, .requests_per_connection = expected.len };
    var server_thread = ThreadGuard{};
    defer server_thread.join();
    try server_thread.spawn(Http1Fixture.run, .{&fixture});

    var pool = http.Pool{};
    defer pool.deinit();
    var url: [128]u8 = undefined;
    const origin = try std.fmt.bufPrint(&url, "http://127.0.0.1:{d}", .{server.listen_address.getPort()});

    for (expected) |request| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const request_url = try std.fmt.allocPrint(arena.allocator(), "{s}{s}", .{ origin, request.path });
        const body: ?[]const u8 = if (request.body.len == 0) null else request.body;
        const response = try pool.http(arena.allocator(), request.method, request_url, body, request.key);
        try std.testing.expectEqual(request.status, response.status);
        try std.testing.expectEqualStrings(request.response, response.body);
    }

    server_thread.join();
    if (fixture.failure) |err| return err;
    try fixture.expectAllRequests();
}

test "pool reuses both connections across two overlapping HTTP/1 request pairs" {
    try initCurlForTest();
    defer c.curl_global_cleanup();

    const Worker = struct {
        pool: *http.Pool,
        url: []const u8,
        requests: [2]ExpectedRequest,
        failure: ?anyerror = null,

        fn run(self: *@This()) void {
            for (self.requests) |request| {
                var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
                const url = std.fmt.allocPrint(arena.allocator(), "{s}{s}", .{ self.url, request.path }) catch |err| {
                    arena.deinit();
                    self.failure = err;
                    return;
                };
                const response = self.pool.http(arena.allocator(), request.method, url, if (request.body.len == 0) null else request.body, request.key) catch |err| {
                    arena.deinit();
                    self.failure = err;
                    return;
                };
                if (response.status != request.status or !std.mem.eql(u8, response.body, request.response)) {
                    arena.deinit();
                    self.failure = error.UnexpectedResponse;
                    return;
                }
                arena.deinit();
            }
        }
    };

    var server = try (try std.net.Address.parseIp("127.0.0.1", 0)).listen(.{});
    defer server.deinit();
    const expected = [_]ExpectedRequest{
        .{ .method = "POST", .path = "/recipes/first", .body = "recipe-1", .key = "recipes-key", .response = "recipe-1-ok" },
        .{ .method = "PATCH", .path = "/recipes/second", .body = "recipe-2", .key = "recipes-key", .response = "recipe-2-ok" },
        .{ .method = "DELETE", .path = "/tags/first", .body = "", .key = "tags-key", .response = "tag-1-ok" },
        .{ .method = "GET", .path = "/tags/second", .body = "", .key = "tags-key", .response = "tag-2-ok" },
    };
    var overlap = PairBarrier{};
    var fixture = Http1Fixture{
        .server = &server,
        .expected = &expected,
        .connections = 2,
        .requests_per_connection = 2,
        .overlap = &overlap,
    };
    var server_thread = ThreadGuard{};
    defer server_thread.join();
    try server_thread.spawn(Http1Fixture.run, .{&fixture});

    var pool = http.Pool{};
    defer pool.deinit();
    var url_buffer: [128]u8 = undefined;
    const origin = try std.fmt.bufPrint(&url_buffer, "http://127.0.0.1:{d}", .{server.listen_address.getPort()});
    var recipes = Worker{
        .pool = &pool,
        .url = origin,
        .requests = .{ expected[0], expected[1] },
    };
    var tags = Worker{
        .pool = &pool,
        .url = origin,
        .requests = .{ expected[2], expected[3] },
    };
    var recipe_thread = ThreadGuard{};
    defer recipe_thread.join();
    try recipe_thread.spawn(Worker.run, .{&recipes});
    var tags_thread = ThreadGuard{};
    defer tags_thread.join();
    try tags_thread.spawn(Worker.run, .{&tags});
    recipe_thread.join();
    tags_thread.join();
    server_thread.join();
    if (fixture.failure) |err| return err;
    if (recipes.failure) |err| return err;
    if (tags.failure) |err| return err;
    try fixture.expectAllRequests();
}

test "pool reconnects when an idle HTTP/1 connection has been closed" {
    try initCurlForTest();
    defer c.curl_global_cleanup();

    var server = try (try std.net.Address.parseIp("127.0.0.1", 0)).listen(.{});
    defer server.deinit();
    const expected = [_]ExpectedRequest{
        .{ .method = "GET", .path = "/before-close", .body = "", .key = null, .response = "first" },
        .{ .method = "GET", .path = "/after-close", .body = "", .key = null, .response = "second" },
    };
    var fixture = Http1Fixture{
        .server = &server,
        .expected = &expected,
        .connections = 2,
        .requests_per_connection = 1,
    };
    var server_thread = ThreadGuard{};
    defer server_thread.join();
    try server_thread.spawn(Http1Fixture.run, .{&fixture});

    var pool = http.Pool{};
    defer pool.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var url: [128]u8 = undefined;
    const origin = try std.fmt.bufPrint(&url, "http://127.0.0.1:{d}", .{server.listen_address.getPort()});
    for (expected) |request| {
        const request_url = try std.fmt.allocPrint(arena.allocator(), "{s}{s}", .{ origin, request.path });
        const response = try pool.http(arena.allocator(), request.method, request_url, null, null);
        try std.testing.expectEqualStrings(request.response, response.body);
    }

    server_thread.join();
    if (fixture.failure) |err| return err;
    try fixture.expectAllRequests();
}

test "ambiguous write on a stale connection is not replayed" {
    const AmbiguousPeer = struct {
        server: *std.net.Server,
        replayed: bool = false,
        failure: ?anyerror = null,

        fn run(self: *@This()) void {
            self.serve() catch |err| {
                self.failure = err;
            };
        }

        fn serve(self: *@This()) !void {
            try waitReadable(self.server.stream.handle);
            const first = try self.server.accept();
            const request = try ParsedRequest.read(first.stream);
            try std.testing.expectEqualStrings("GET", request.methodText());
            try std.testing.expectEqualStrings("/prime", request.pathText());
            try first.stream.writeAll("HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: keep-alive\r\n\r\nok");
            const write = try ParsedRequest.read(first.stream);
            try std.testing.expectEqualStrings("POST", write.methodText());
            try std.testing.expectEqualStrings("/write", write.pathText());
            try std.testing.expectEqualStrings("write-once", write.bodyText());
            try std.testing.expectEqualStrings("write-key", write.keyText().?);
            first.stream.close();

            var listener = [_]std.posix.pollfd{.{ .fd = self.server.stream.handle, .events = std.posix.POLL.IN, .revents = 0 }};
            if (try std.posix.poll(&listener, 500) == 0) return;
            const retry = try self.server.accept();
            defer retry.stream.close();
            var readable = [_]std.posix.pollfd{.{ .fd = retry.stream.handle, .events = std.posix.POLL.IN, .revents = 0 }};
            if (try std.posix.poll(&readable, 500) == 0) return;
            const replay = ParsedRequest.read(retry.stream) catch return;
            if (std.mem.eql(u8, replay.methodText(), "POST") and std.mem.eql(u8, replay.bodyText(), "write-once")) {
                self.replayed = true;
            }
        }
    };

    try initCurlForTest();
    defer c.curl_global_cleanup();
    var server = try (try std.net.Address.parseIp("127.0.0.1", 0)).listen(.{});
    defer server.deinit();
    var fixture = AmbiguousPeer{ .server = &server };
    var server_thread = ThreadGuard{};
    defer server_thread.join();
    try server_thread.spawn(AmbiguousPeer.run, .{&fixture});

    var pool = http.Pool{};
    defer pool.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var url: [128]u8 = undefined;
    const origin = try std.fmt.bufPrint(&url, "http://127.0.0.1:{d}", .{server.listen_address.getPort()});
    const allocator = arena.allocator();
    const primed = try pool.http(allocator, "GET", try std.fmt.allocPrint(allocator, "{s}/prime", .{origin}), null, null);
    try std.testing.expectEqualStrings("ok", primed.body);
    const post_url = try std.fmt.allocPrint(allocator, "{s}/write", .{origin});
    try std.testing.expectError(error.DependencyUnavailable, pool.http(allocator, "POST", post_url, "write-once", "write-key"));

    server_thread.join();
    if (fixture.failure) |err| return err;
    try std.testing.expect(!fixture.replayed);
}

test "pool enforces the response cap and remains usable after an oversized response" {
    try initCurlForTest();
    defer c.curl_global_cleanup();

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const oversized = try arena.allocator().alloc(u8, 8 * 1024 * 1024 + 1);
    @memset(oversized, 'x');
    var server = try (try std.net.Address.parseIp("127.0.0.1", 0)).listen(.{});
    defer server.deinit();
    const expected = [_]ExpectedRequest{
        .{ .method = "GET", .path = "/large", .body = "", .key = null, .response = oversized },
        .{ .method = "GET", .path = "/small", .body = "", .key = null, .response = "available" },
    };
    var fixture = Http1Fixture{
        .server = &server,
        .expected = &expected,
        .connections = 2,
        .requests_per_connection = 1,
        .allow_response_write_error = true,
    };
    var server_thread = ThreadGuard{};
    defer server_thread.join();
    try server_thread.spawn(Http1Fixture.run, .{&fixture});

    var pool = http.Pool{};
    defer pool.deinit();
    var url: [128]u8 = undefined;
    const origin = try std.fmt.bufPrint(&url, "http://127.0.0.1:{d}", .{server.listen_address.getPort()});
    const large_url = try std.fmt.allocPrint(arena.allocator(), "{s}/large", .{origin});
    try std.testing.expectError(error.DependencyUnavailable, pool.http(arena.allocator(), "GET", large_url, null, null));
    const small_url = try std.fmt.allocPrint(arena.allocator(), "{s}/small", .{origin});
    const response = try pool.http(arena.allocator(), "GET", small_url, null, null);
    try std.testing.expectEqualStrings("available", response.body);

    server_thread.join();
    if (fixture.failure) |err| return err;
    try fixture.expectAllRequests();
}

test "pool saturates at 24 leases, wakes a waiter on release and expires a bounded wait" {
    const Waiter = struct {
        pool: *http.Pool,
        started: std.Thread.ResetEvent = .{},
        finished: std.Thread.ResetEvent = .{},
        acquired: bool = false,
        failure: ?anyerror = null,

        fn run(self: *@This()) void {
            self.started.set();
            var timer = std.time.Timer.start() catch unreachable;
            const curl = self.pool.acquire(&timer) catch |err| {
                self.failure = err;
                self.finished.set();
                return;
            };
            self.acquired = true;
            self.pool.release(curl);
            self.finished.set();
        }
    };

    try initCurlForTest();
    defer c.curl_global_cleanup();
    var pool = http.Pool{};
    defer pool.deinit();
    var leases = LeaseSet{ .pool = &pool };
    for (&leases.leases) |*lease| {
        var timer = try std.time.Timer.start();
        lease.* = try pool.acquire(&timer);
    }

    var waiter = Waiter{ .pool = &pool };
    var waiter_thread = ThreadGuard{};
    try waiter_thread.spawn(Waiter.run, .{&waiter});
    defer {
        leases.deinit();
        waiter_thread.join();
    }
    try waiter.started.timedWait(std.time.ns_per_s);
    pool.release(leases.leases[0].?);
    leases.leases[0] = null;
    try waiter.finished.timedWait(std.time.ns_per_s);
    waiter_thread.join();
    if (waiter.failure) |err| return err;
    try std.testing.expect(waiter.acquired);
    var replacement_timer = try std.time.Timer.start();
    leases.leases[0] = try pool.acquire(&replacement_timer);

    pool.budget_ns = 30 * std.time.ns_per_ms;
    var timer = try std.time.Timer.start();
    try std.testing.expectError(error.DependencyUnavailable, pool.acquire(&timer));
    try std.testing.expect(timer.read() >= 30 * std.time.ns_per_ms);
    try std.testing.expect(timer.read() < 500 * std.time.ns_per_ms);
}

test "transfer deadline includes time waiting for a connection slot" {
    const Transfer = struct {
        pool: *http.Pool,
        url: []const u8,
        started: std.Thread.ResetEvent = .{},
        finished: std.Thread.ResetEvent = .{},
        failure: ?anyerror = null,

        fn run(self: *@This()) void {
            self.started.set();
            _ = self.pool.http(std.heap.page_allocator, "GET", self.url, null, null) catch |err| {
                self.failure = err;
                self.finished.set();
                return;
            };
            self.finished.set();
        }
    };

    try initCurlForTest();
    defer c.curl_global_cleanup();
    var server = try (try std.net.Address.parseIp("127.0.0.1", 0)).listen(.{});
    defer server.deinit();
    const expected = [_]ExpectedRequest{.{ .method = "GET", .path = "/delayed", .body = "", .key = null, .response = "late" }};
    var fixture = Http1Fixture{
        .server = &server,
        .expected = &expected,
        .requests_per_connection = 1,
        .response_delay_ns = 800 * std.time.ns_per_ms,
        .allow_response_write_error = true,
    };
    var server_thread = ThreadGuard{};
    defer server_thread.join();
    try server_thread.spawn(Http1Fixture.run, .{&fixture});

    var pool = http.Pool{};
    defer pool.deinit();
    pool.budget_ns = std.time.ns_per_s;
    var leases = LeaseSet{ .pool = &pool };
    for (&leases.leases) |*lease| {
        var timer = try std.time.Timer.start();
        lease.* = try pool.acquire(&timer);
    }
    var url: [128]u8 = undefined;
    const request_url = try std.fmt.bufPrint(&url, "http://127.0.0.1:{d}/delayed", .{server.listen_address.getPort()});
    var transfer = Transfer{ .pool = &pool, .url = request_url };
    var transfer_thread = ThreadGuard{};
    defer {
        leases.deinit();
        transfer_thread.join();
    }
    try transfer_thread.spawn(Transfer.run, .{&transfer});
    try transfer.started.timedWait(std.time.ns_per_s);
    std.Thread.sleep(600 * std.time.ns_per_ms);
    pool.release(leases.leases[0].?);
    leases.leases[0] = null;
    try transfer.finished.timedWait(2 * std.time.ns_per_s);
    transfer_thread.join();
    server_thread.join();
    try std.testing.expectEqual(error.DependencyUnavailable, transfer.failure.?);
    if (fixture.failure) |err| return err;
    try fixture.expectAllRequests();
}

test "pool shutdown rejects waiters and waits for active leases" {
    const Shutdown = struct {
        pool: *http.Pool,
        finished: std.Thread.ResetEvent = .{},

        fn run(self: *@This()) void {
            self.pool.deinit();
            self.finished.set();
        }
    };
    const Waiter = struct {
        pool: *http.Pool,
        started: std.Thread.ResetEvent = .{},
        finished: std.Thread.ResetEvent = .{},
        failure: ?anyerror = null,

        fn run(self: *@This()) void {
            self.started.set();
            var timer = std.time.Timer.start() catch unreachable;
            _ = self.pool.acquire(&timer) catch |err| {
                self.failure = err;
                self.finished.set();
                return;
            };
            self.finished.set();
        }
    };

    try initCurlForTest();
    defer c.curl_global_cleanup();
    var pool = http.Pool{};
    var leases = LeaseSet{ .pool = &pool };
    var waiter_thread = ThreadGuard{};
    var shutdown_thread = ThreadGuard{};
    defer {
        leases.deinit();
        waiter_thread.join();
        shutdown_thread.join();
        pool.deinit();
    }
    for (&leases.leases) |*lease| {
        var timer = try std.time.Timer.start();
        lease.* = try pool.acquire(&timer);
    }

    var waiter = Waiter{ .pool = &pool };
    try waiter_thread.spawn(Waiter.run, .{&waiter});
    try waiter.started.timedWait(std.time.ns_per_s);
    var shutdown = Shutdown{ .pool = &pool };
    try shutdown_thread.spawn(Shutdown.run, .{&shutdown});
    try waiter.finished.timedWait(std.time.ns_per_s);
    waiter_thread.join();
    try std.testing.expectEqual(error.DependencyUnavailable, waiter.failure.?);
    try std.testing.expectError(error.Timeout, shutdown.finished.timedWait(20 * std.time.ns_per_ms));

    leases.deinit();
    try shutdown.finished.timedWait(std.time.ns_per_s);
    shutdown_thread.join();
    var closed_timer = try std.time.Timer.start();
    try std.testing.expectError(error.DependencyUnavailable, pool.acquire(&closed_timer));
}

fn waitReadable(fd: std.posix.socket_t) !void {
    var fds = [_]std.posix.pollfd{.{ .fd = fd, .events = std.posix.POLL.IN, .revents = 0 }};
    if (try std.posix.poll(&fds, 5000) == 0) return error.FixtureTimeout;
}

fn readExact(stream: std.net.Stream, bytes: []u8) !void {
    var offset: usize = 0;
    while (offset < bytes.len) {
        try waitReadable(stream.handle);
        const n = try stream.read(bytes[offset..]);
        if (n == 0) return error.EndOfStream;
        offset += n;
    }
}

fn frame(stream: std.net.Stream, kind: u8, flags: u8, id: u32, payload: []const u8) !void {
    var header: [9]u8 = undefined;
    std.mem.writeInt(u24, header[0..3], @intCast(payload.len), .big);
    header[3] = kind;
    header[4] = flags;
    std.mem.writeInt(u32, header[5..9], id, .big);
    try stream.writeAll(&header);
    try stream.writeAll(payload);
}

const Overlap = struct {
    count: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    ready: std.Thread.ResetEvent = .{},
};

const Peer = struct {
    stream: std.net.Stream,
    requests: usize,
    overlap: ?*Overlap = null,
    failure: ?anyerror = null,

    fn run(self: *Peer) void {
        defer self.stream.close();
        self.serve() catch |err| {
            self.failure = err;
        };
    }

    fn serve(self: *Peer) !void {
        var preface: [24]u8 = undefined;
        try readExact(self.stream, &preface);
        try std.testing.expectEqualStrings("PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n", &preface);
        try frame(self.stream, 4, 0, 0, "");
        var completed: usize = 0;
        var last_id: u32 = 0;
        var body = std.ArrayList(u8).init(std.testing.allocator);
        defer body.deinit();
        while (completed < self.requests) {
            var header: [9]u8 = undefined;
            try readExact(self.stream, &header);
            const len = std.mem.readInt(u24, header[0..3], .big);
            const kind = header[3];
            const flags = header[4];
            const id = std.mem.readInt(u32, header[5..9], .big);
            var payload: [16384]u8 = undefined;
            if (len > payload.len) return error.FrameTooLarge;
            try readExact(self.stream, payload[0..len]);
            if (kind == 4 and flags & 1 == 0) try frame(self.stream, 4, 1, 0, "");
            if (kind == 6 and flags & 1 == 0) try frame(self.stream, 6, 1, 0, payload[0..len]);
            if (kind == 0) try body.appendSlice(payload[0..len]);
            if ((kind == 0 or kind == 1) and flags & 1 != 0) {
                try std.testing.expect(id > last_id and id % 2 == 1);
                last_id = id;
                if (completed == 0) {
                    if (self.overlap) |overlap| {
                        if (overlap.count.fetchAdd(1, .seq_cst) == 1) overlap.ready.set();
                        try overlap.ready.timedWait(5 * std.time.ns_per_s);
                    }
                }
                completed += 1;
                if (completed == self.requests) {
                    // GOAWAY makes the next transfer open a new h2c connection.
                    var goaway = [_]u8{0} ** 8;
                    std.mem.writeInt(u32, goaway[0..4], id, .big);
                    try frame(self.stream, 7, 0, 0, &goaway);
                }
                // HPACK static-table :status 200, or literal :status 503.
                try frame(self.stream, 1, 4, id, if (std.mem.eql(u8, body.items, "unavailable")) "\x08\x03503" else "\x88");
                try frame(self.stream, 0, 1, id, body.items);
                body.clearRetainingCapacity();
            }
        }
        try std.posix.shutdown(self.stream.handle, .send);
        var remaining: [1024]u8 = undefined;
        while (true) {
            try waitReadable(self.stream.handle);
            if (try self.stream.read(&remaining) == 0) break;
        }
    }
};

const Fixture = struct {
    server: *std.net.Server,
    concurrent: bool = false,
    failure: ?anyerror = null,

    fn run(self: *Fixture) void {
        self.serve() catch |err| {
            self.failure = err;
        };
    }

    fn accept(self: *Fixture, requests: usize, overlap: ?*Overlap) !Peer {
        try waitReadable(self.server.stream.handle);
        return .{ .stream = (try self.server.accept()).stream, .requests = requests, .overlap = overlap };
    }

    fn serve(self: *Fixture) !void {
        if (self.concurrent) {
            var overlap = Overlap{};
            var first = try self.accept(2, &overlap);
            const thread = try std.Thread.spawn(.{}, Peer.run, .{&first});
            {
                defer thread.join();
                var second = try self.accept(2, &overlap);
                second.run();
                if (second.failure) |err| return err;
            }
            if (first.failure) |err| return err;
        } else {
            for ([_]usize{ 2, 1 }) |count| {
                var peer = try self.accept(count, null);
                peer.run();
                if (peer.failure) |err| return err;
            }
        }
    }
};

fn expectPost(client: *Client, url: []const u8, body: []const u8, status: c_long) !void {
    errdefer std.debug.print("Failed HTTP request body: {s}\n", .{body});
    // Destroy the entire request arena between transfers on the same handle.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const response = try client.post(arena.allocator(), url, try arena.allocator().dupe(u8, body));
    try std.testing.expectEqual(status, response.status);
    try std.testing.expectEqualStrings(body, response.body);
}

test "h2c protocol, connection reuse, response status and reconnect" {
    try std.testing.expect(c.curl_global_init(c.CURL_GLOBAL_DEFAULT) == c.CURLE_OK);
    defer c.curl_global_cleanup();
    var server = try (try std.net.Address.parseIp("127.0.0.1", 0)).listen(.{});
    defer server.deinit();
    var fixture = Fixture{ .server = &server };
    const thread = try std.Thread.spawn(.{}, Fixture.run, .{&fixture});
    var client = Client{};
    defer client.deinit();
    var buffer: [128]u8 = undefined;
    const url = try std.fmt.bufPrint(&buffer, "http://127.0.0.1:{d}/graphql", .{server.listen_address.getPort()});
    const result = result: {
        expectPost(&client, url, "{\"query\":\"recipe\"}", 200) catch |err| break :result err;
        expectPost(&client, url, "unavailable", 503) catch |err| break :result err;
        break :result expectPost(&client, url, "{\"query\":\"tags\"}", 200);
    };
    thread.join();
    if (fixture.failure) |err| return err;
    try result;
}

test "two worker clients overlap without sharing connections or responses" {
    const Worker = struct {
        url: []const u8,
        body: []const u8,
        failure: ?anyerror = null,

        fn run(self: *@This()) void {
            var client = Client{};
            defer client.deinit();
            for (0..2) |_| {
                expectPost(&client, self.url, self.body, 200) catch |err| {
                    self.failure = err;
                    return;
                };
            }
        }
    };
    try std.testing.expect(c.curl_global_init(c.CURL_GLOBAL_DEFAULT) == c.CURLE_OK);
    defer c.curl_global_cleanup();
    var server = try (try std.net.Address.parseIp("127.0.0.1", 0)).listen(.{});
    defer server.deinit();
    var fixture = Fixture{ .server = &server, .concurrent = true };
    const peer = try std.Thread.spawn(.{}, Fixture.run, .{&fixture});
    var buffer: [128]u8 = undefined;
    const url = try std.fmt.bufPrint(&buffer, "http://127.0.0.1:{d}/graphql", .{server.listen_address.getPort()});
    var recipes = Worker{ .url = url, .body = "{\"query\":\"recipes\"}" };
    var tags = Worker{ .url = url, .body = "{\"query\":\"tags\"}" };
    const recipe_thread = try std.Thread.spawn(.{}, Worker.run, .{&recipes});
    const tag_thread = try std.Thread.spawn(.{}, Worker.run, .{&tags});
    recipe_thread.join();
    tag_thread.join();
    peer.join();
    if (fixture.failure) |err| return err;
    if (recipes.failure) |err| return err;
    if (tags.failure) |err| return err;
}

test "HTTP1-only peer fails explicitly without fallback" {
    const Http1Peer = struct {
        server: *std.net.Server,
        failure: ?anyerror = null,

        fn run(self: *@This()) void {
            self.serve() catch |err| {
                self.failure = err;
            };
        }

        fn serve(self: *@This()) !void {
            try waitReadable(self.server.stream.handle);
            const connection = try self.server.accept();
            defer connection.stream.close();
            var preface: [24]u8 = undefined;
            try readExact(connection.stream, &preface);
            try std.testing.expectEqualStrings("PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n", &preface);
            try connection.stream.writeAll("HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{}");
        }
    };
    try std.testing.expect(c.curl_global_init(c.CURL_GLOBAL_DEFAULT) == c.CURLE_OK);
    defer c.curl_global_cleanup();
    var server = try (try std.net.Address.parseIp("127.0.0.1", 0)).listen(.{});
    defer server.deinit();
    var fixture = Http1Peer{ .server = &server };
    const thread = try std.Thread.spawn(.{}, Http1Peer.run, .{&fixture});
    var client = Client{};
    defer client.deinit();
    var buffer: [128]u8 = undefined;
    const url = try std.fmt.bufPrint(&buffer, "http://127.0.0.1:{d}/graphql", .{server.listen_address.getPort()});
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = client.post(arena.allocator(), url, "{}");
    thread.join();
    if (fixture.failure) |err| return err;
    try std.testing.expectError(error.DependencyUnavailable, result);
}
