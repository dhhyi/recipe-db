const std = @import("std");
const c = @import("c.zig").c;
const Client = @import("http.zig").Client;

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
