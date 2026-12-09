const std = @import("std");
const posix = std.posix;
const Allocator = std.mem.Allocator;

pub const Handler = *const fn (*anyopaque, *std.http.Server.Request, Allocator, ?[]const u8) anyerror!void;
pub const Options = struct {
    // Longer than ordinary proxy reuse gaps; idle sockets are also immediately evictable.
    idle_ms: i32 = 30_000,
    io_ms: i32 = 5_000,
    allocator: Allocator = std.heap.page_allocator,
};

const Slot = struct {
    phase: enum { vacant, idle, busy, stopping, finished } = .vacant,
    connection: std.net.Server.Connection = undefined,
    thread: ?std.Thread = null,
};

pub const Pool = struct {
    mutex: std.Thread.Mutex = .{},
    slots: [16]Slot = .{Slot{}} ** 16,
    context: *anyopaque,
    handler: Handler,
    options: Options = .{},

    // Only the acceptor calls admit/deinit. Workers never detach, and a slot's
    // descriptor is shut down under the same lock used to close it.
    pub fn admit(self: *Pool, connection: std.net.Server.Connection) !bool {
        self.mutex.lock();
        var selected: ?*Slot = null;
        for (&self.slots) |*slot| {
            if (slot.phase == .vacant or slot.phase == .finished) {
                selected = slot;
                break;
            }
        }
        if (selected == null) {
            for (&self.slots) |*slot| {
                if (slot.phase == .idle) {
                    selected = slot;
                    slot.phase = .stopping;
                    posix.shutdown(slot.connection.stream.handle, .both) catch {};
                    break;
                }
            }
        }
        self.mutex.unlock();
        const slot = selected orelse {
            connection.stream.close();
            return false;
        };
        if (slot.thread) |thread| thread.join();
        slot.connection = connection;
        slot.phase = .idle;
        slot.thread = std.Thread.spawn(.{}, worker, .{ self, slot }) catch |err| {
            connection.stream.close();
            slot.phase = .vacant;
            slot.thread = null;
            return err;
        };
        return true;
    }

    pub fn deinit(self: *Pool) void {
        self.mutex.lock();
        for (&self.slots) |*slot| {
            if (slot.phase == .idle or slot.phase == .busy) {
                slot.phase = .stopping;
                posix.shutdown(slot.connection.stream.handle, .both) catch {};
            }
        }
        self.mutex.unlock();
        for (&self.slots) |*slot| {
            if (slot.thread) |thread| thread.join();
            slot.* = .{};
        }
    }

    fn worker(self: *Pool, slot: *Slot) void {
        defer {
            self.mutex.lock();
            slot.connection.stream.close();
            slot.phase = .finished;
            self.mutex.unlock();
        }
        connectionLoop(slot.connection, self.context, self.handler, self.options, self, slot) catch {};
    }

    fn setPhase(self: *Pool, slot: *Slot, busy: bool) !void {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (slot.phase == .stopping) return error.ConnectionEvicted;
        slot.phase = if (busy) .busy else .idle;
    }
};

pub fn handleConnection(connection: std.net.Server.Connection, context: *anyopaque, handler: Handler, options: Options) void {
    defer connection.stream.close();
    connectionLoop(connection, context, handler, options, null, null) catch {};
}

fn waitReadable(stream: std.net.Stream, timeout_ms: i32) !void {
    var fds = [_]posix.pollfd{.{ .fd = stream.handle, .events = posix.POLL.IN, .revents = 0 }};
    if (try posix.poll(&fds, timeout_ms) == 0) return error.Timeout;
}

fn remaining(deadline: i64) !i32 {
    const ms = deadline - std.time.milliTimestamp();
    if (ms <= 0) return error.Timeout;
    return @intCast(@min(ms, std.math.maxInt(i32)));
}

fn connectionLoop(connection: std.net.Server.Connection, context: *anyopaque, handler: Handler, options: Options, pool: ?*Pool, slot: ?*Slot) !void {
    const timeout = posix.timeval{ .sec = @divTrunc(options.io_ms, 1000), .usec = @mod(options.io_ms, 1000) * 1000 };
    try posix.setsockopt(connection.stream.handle, posix.SOL.SOCKET, posix.SO.RCVTIMEO, std.mem.asBytes(&timeout));
    try posix.setsockopt(connection.stream.handle, posix.SOL.SOCKET, posix.SO.SNDTIMEO, std.mem.asBytes(&timeout));
    var buffer: [32768]u8 = undefined;
    var server = std.http.Server.init(connection, &buffer);
    while (true) {
        if (pool) |p| try p.setPhase(slot.?, false);
        if (server.read_buffer_len == server.next_request_start) try waitReadable(connection.stream, options.idle_ms);
        if (pool) |p| try p.setPhase(slot.?, true);
        const deadline = std.time.milliTimestamp() + options.io_ms;
        var request = try receiveHead(&server, deadline);
        try validateHead(&request);
        var arena = std.heap.ArenaAllocator.init(options.allocator);
        defer arena.deinit();
        const body = readBody(&request, arena.allocator(), deadline) catch {
            request.head.keep_alive = false;
            try request.respond(
                "{\"type\":\"about:blank\",\"title\":\"Bad Request\",\"status\":400,\"detail\":\"Could not read a complete, bounded request body.\",\"code\":\"invalid-search-options\"}",
                .{ .status = .bad_request, .keep_alive = false, .extra_headers = &.{.{ .name = "Content-Type", .value = "application/problem+json" }} },
            );
            return;
        };
        try handler(context, &request, arena.allocator(), body);
        if (!request.head.keep_alive or server.state != .ready) return;
    }
}

// Buffer the complete head before invoking Zig's parser, so a trickled header
// cannot restart a per-read timeout indefinitely.
fn receiveHead(server: *std.http.Server, deadline: i64) !std.http.Server.Request {
    const unconsumed = server.read_buffer_len - server.next_request_start;
    std.mem.copyForwards(u8, server.read_buffer[0..unconsumed], server.read_buffer[server.next_request_start..server.read_buffer_len]);
    server.read_buffer_len = unconsumed;
    server.next_request_start = 0;
    var parser = std.http.HeadParser{};
    var parsed: usize = 0;
    while (true) {
        parsed += parser.feed(server.read_buffer[parsed..server.read_buffer_len]);
        if (parser.state == .finished) return server.receiveHead();
        if (server.read_buffer_len == server.read_buffer.len) return error.HttpHeadersOversize;
        try waitReadable(server.connection.stream, try remaining(deadline));
        const n = try server.connection.stream.read(server.read_buffer[server.read_buffer_len..]);
        if (n == 0) return error.HttpRequestTruncated;
        server.read_buffer_len += n;
    }
}

fn validateHead(request: *std.http.Server.Request) !void {
    // Zig 0.14 accepts ambiguous TE+CL and only recognizes a bare "close".
    if (request.head.transfer_encoding != .none and request.head.content_length != null) return error.AmbiguousFraming;
    var headers = request.iterateHeaders();
    while (headers.next()) |header| {
        if (std.ascii.eqlIgnoreCase(header.name, "connection")) {
            var tokens = std.mem.splitScalar(u8, header.value, ',');
            while (tokens.next()) |token| {
                if (std.ascii.eqlIgnoreCase(std.mem.trim(u8, token, " \t"), "close")) request.head.keep_alive = false;
            }
        }
        if (std.ascii.eqlIgnoreCase(header.name, "content-length")) {
            if (header.value.len == 0) return error.InvalidContentLength;
            for (header.value) |ch| if (!std.ascii.isDigit(ch)) return error.InvalidContentLength;
        }
    }
}

const Input = struct {
    server: *std.http.Server,
    deadline: i64,

    fn take(self: *Input, maximum: usize) ![]const u8 {
        const s = self.server;
        if (s.next_request_start == s.read_buffer_len) {
            try waitReadable(s.connection.stream, try remaining(self.deadline));
            const n = try s.connection.stream.read(s.read_buffer);
            if (n == 0) return error.HttpRequestTruncated;
            s.next_request_start = 0;
            s.read_buffer_len = n;
        }
        const end = s.next_request_start + @min(maximum, s.read_buffer_len - s.next_request_start);
        const bytes = s.read_buffer[s.next_request_start..end];
        s.next_request_start = end;
        return bytes;
    }

    fn byte(self: *Input) !u8 {
        return (try self.take(1))[0];
    }

    fn line(self: *Input, buffer: []u8) ![]const u8 {
        var n: usize = 0;
        while (n < buffer.len) : (n += 1) {
            const ch = try self.byte();
            if (ch == '\r') {
                if (try self.byte() != '\n') return error.InvalidChunk;
                return buffer[0..n];
            }
            if (ch == '\n') return error.InvalidChunk;
            buffer[n] = ch;
        }
        return error.InvalidChunk;
    }
};

// Drain even bodies ignored by route/mode checks. Retain at most the API's 16 KiB
// input limit, and cap discarded bytes at 1 MiB; oversized inputs close instead
// of allowing unbounded work. Do not use Zig 0.14's chunk reader: truncated
// trailers can spin on EOF and incomplete Content-Length can appear complete.
fn readBody(request: *std.http.Server.Request, allocator: Allocator, deadline: i64) !?[]const u8 {
    const s = request.server;
    request.head.target = try allocator.dupe(u8, request.head.target);
    s.next_request_start = request.head_end;
    if (request.head.expect) |expect| {
        if (!std.ascii.eqlIgnoreCase(expect, "100-continue")) return error.HttpExpectationFailed;
        try s.connection.stream.writeAll("HTTP/1.1 100 Continue\r\n\r\n");
        request.head.expect = null;
    }
    var input = Input{ .server = s, .deadline = deadline };
    var body = std.ArrayList(u8).init(allocator);
    var total: u64 = 0;
    var chunk_line: [4096]u8 = undefined;
    while (true) {
        const length = if (request.head.transfer_encoding == .chunked) blk: {
            const line = try input.line(&chunk_line);
            const end = std.mem.indexOfScalar(u8, line, ';') orelse line.len;
            if (end == 0) return error.InvalidChunk;
            for (line[0..end]) |ch| if (!std.ascii.isHex(ch)) return error.InvalidChunk;
            break :blk try std.fmt.parseInt(u64, line[0..end], 16);
        } else request.head.content_length orelse 0;
        if (length > 1024 * 1024 - total) return error.BodyTooLarge;
        total += length;
        var left = length;
        while (left != 0) {
            const bytes = try input.take(@intCast(left));
            left -= bytes.len;
            if (total <= 16384) try body.appendSlice(bytes);
        }
        if (request.head.transfer_encoding != .chunked) break;
        if (length == 0) {
            var trailer_bytes: usize = 0;
            while (true) {
                const line = try input.line(&chunk_line);
                trailer_bytes += line.len + 2;
                if (trailer_bytes > 16384) return error.TrailersTooLarge;
                if (line.len == 0) break;
                const colon = std.mem.indexOfScalar(u8, line, ':') orelse return error.InvalidTrailer;
                if (colon == 0 or line[0] == ' ' or line[0] == '\t') return error.InvalidTrailer;
            }
            break;
        }
        if (try input.byte() != '\r' or try input.byte() != '\n') return error.InvalidChunk;
    }
    s.state = .ready;
    return if (total > 16384) null else body.items;
}
