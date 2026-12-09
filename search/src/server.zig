const std = @import("std");
const posix = std.posix;
const Allocator = std.mem.Allocator;

// Body framing is already consumed. The target/content_type and body live until
// the handler returns; raw headers/iterateHeaders are not retained after reads.
pub const Handler = *const fn (*anyopaque, *std.http.Server.Request, Allocator, ?[]const u8) anyerror!void;
pub const Options = struct {
    // Cover ordinary bursts and multiple 10s health-probe intervals without
    // retaining sockets for Traefik's default 90s. All 16 idle slots are evictable.
    idle_ms: i32 = 30_000,
    io_ms: i32 = 5_000, // Total head/body read deadline and fallback socket timeout.
    allocator: Allocator = std.heap.page_allocator,
};

const Slot = struct {
    phase: enum { vacant, idle, busy, stopping, finished } = .vacant,
    connection: std.net.Server.Connection = undefined,
    thread: ?std.Thread = null,
};

pub const Pool = struct {
    mutex: std.Thread.Mutex = .{},
    // Admission changes must also revisit the Typesense handle budget in http.Pool.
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
                    // This peek under the mutex linearizes the idle decision:
                    // protect already queued bytes even before poll's worker
                    // claims busy; bytes arriving after this decision may close.
                    if (hasPendingInput(slot.connection.stream)) {
                        slot.phase = .busy;
                        continue;
                    }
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
        connectionLoop(slot.connection, self.context, self.handler, self.options, self, slot) catch |err| reportFailure(err);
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
    connectionLoop(connection, context, handler, options, null, null) catch |err| reportFailure(err);
}

fn hasPendingInput(stream: std.net.Stream) bool {
    var byte: [1]u8 = undefined;
    return (posix.recv(stream.handle, &byte, posix.MSG.PEEK | posix.MSG.DONTWAIT) catch |err| switch (err) {
        error.WouldBlock, error.ConnectionResetByPeer => return false,
        else => return true,
    }) != 0;
}

fn expectedDisconnect(err: anyerror) bool {
    return switch (err) {
        error.Timeout,
        error.WouldBlock,
        error.ConnectionEvicted,
        error.ConnectionClosed,
        error.ConnectionResetByPeer,
        error.BrokenPipe,
        error.HttpConnectionClosing,
        error.HttpRequestTruncated,
        error.HttpHeadersOversize,
        error.HttpHeadersInvalid,
        error.HttpHeadersUnreadable,
        error.UnknownHttpMethod,
        error.HttpHeaderContinuationsUnsupported,
        error.HttpTransferEncodingUnsupported,
        error.HttpConnectionHeaderUnsupported,
        error.CompressionUnsupported,
        error.MissingFinalNewline,
        error.InvalidHeader,
        error.InvalidContentLength,
        error.AmbiguousFraming,
        error.InvalidChunk,
        error.InvalidTrailer,
        error.TrailersTooLarge,
        error.HttpExpectationFailed,
        error.InvalidCharacter,
        error.Overflow,
        => true,
        else => false,
    };
}

fn reportFailure(err: anyerror) void {
    if (!expectedDisconnect(err)) std.log.err("HTTP connection failed: {s}", .{@errorName(err)});
}

pub const RespondOptions = struct {
    status: std.http.Status = .ok,
    keep_alive: bool = true,
    extra_headers: []const std.http.Header = &.{},
};

pub fn respond(request: *std.http.Server.Request, content: []const u8, options: RespondOptions) !void {
    const expecting = request.head.expect != null;
    const status = if (expecting) .expectation_failed else options.status;
    const body = if (expecting) "" else content;
    const keep_alive = !expecting and options.keep_alive and request.head.keep_alive and request.server.state == .ready;
    var buffer: [4096]u8 = undefined;
    var headers = std.io.fixedBufferStream(&buffer);
    try headers.writer().print("HTTP/1.1 {d} {s}\r\ncontent-length: {d}\r\n", .{ @intFromEnum(status), status.phrase() orelse "", body.len });
    if (!keep_alive) try headers.writer().writeAll("connection: close\r\n");
    if (!expecting) {
        for (options.extra_headers) |header| try headers.writer().print("{s}: {s}\r\n", .{ header.name, header.value });
    }
    try headers.writer().writeAll("\r\n");
    const deadline = try Deadline.init(5_000); // A total response deadline, including backpressure.
    const send_body = request.head.method != .HEAD and body.len != 0;
    try writeDeadline(request.server.connection.stream, headers.getWritten(), deadline, if (send_body) posix.MSG.MORE else 0);
    if (send_body) try writeDeadline(request.server.connection.stream, body, deadline, 0);
    if (!keep_alive) request.server.state = .closing;
}

fn writeDeadline(stream: std.net.Stream, bytes: []const u8, deadline: Deadline, flags: u32) !void {
    var offset: usize = 0;
    while (offset != bytes.len) {
        _ = try deadline.remaining();
        const n = posix.send(stream.handle, bytes[offset..], posix.MSG.DONTWAIT | posix.MSG.NOSIGNAL | flags) catch |err| switch (err) {
            error.WouldBlock => {
                var fds = [_]posix.pollfd{.{ .fd = stream.handle, .events = posix.POLL.OUT, .revents = 0 }};
                if (try posix.poll(&fds, try deadline.remaining()) == 0) return error.Timeout;
                continue;
            },
            else => return err,
        };
        if (n == 0) return error.ConnectionClosed;
        offset += n;
    }
}

fn waitReadable(stream: std.net.Stream, timeout_ms: i32) !void {
    var fds = [_]posix.pollfd{.{ .fd = stream.handle, .events = posix.POLL.IN, .revents = 0 }};
    if (try posix.poll(&fds, timeout_ms) == 0) return error.Timeout;
}

const Deadline = struct {
    started: std.time.Instant,
    limit_ns: u64,

    fn init(milliseconds: i32) !Deadline {
        return .{ .started = try std.time.Instant.now(), .limit_ns = @as(u64, @intCast(milliseconds)) * std.time.ns_per_ms };
    }

    fn remaining(self: Deadline) !i32 {
        const elapsed = (try std.time.Instant.now()).since(self.started);
        if (elapsed >= self.limit_ns) return error.Timeout;
        return @intCast(std.math.divCeil(u64, self.limit_ns - elapsed, std.time.ns_per_ms) catch unreachable);
    }
};

fn connectionLoop(connection: std.net.Server.Connection, context: *anyopaque, handler: Handler, options: Options, pool: ?*Pool, slot: ?*Slot) !void {
    const timeout = posix.timeval{ .sec = @divTrunc(options.io_ms, 1000), .usec = @mod(options.io_ms, 1000) * 1000 };
    try posix.setsockopt(connection.stream.handle, posix.SOL.SOCKET, posix.SO.RCVTIMEO, std.mem.asBytes(&timeout));
    try posix.setsockopt(connection.stream.handle, posix.SOL.SOCKET, posix.SO.SNDTIMEO, std.mem.asBytes(&timeout));
    var buffer: [32768]u8 = undefined;
    var server = std.http.Server.init(connection, &buffer);
    while (true) {
        if (server.read_buffer_len == server.next_request_start) {
            if (pool) |p| try p.setPhase(slot.?, false);
            try waitReadable(connection.stream, options.idle_ms);
        }
        if (pool) |p| try p.setPhase(slot.?, true);
        const deadline = try Deadline.init(options.io_ms);
        var request = try receiveHead(&server, deadline);
        try validateHead(&request);
        var arena = std.heap.ArenaAllocator.init(options.allocator);
        defer arena.deinit();
        const body = readBody(&request, arena.allocator(), deadline) catch |err| body: {
            request.head.keep_alive = false;
            if (err == error.BodyTooLarge) {
                server.state = .closing;
                break :body null;
            }
            if (!expectedDisconnect(err)) return err;
            try respond(
                &request,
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
fn receiveHead(server: *std.http.Server, deadline: Deadline) !std.http.Server.Request {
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
        try waitReadable(server.connection.stream, try deadline.remaining());
        const n = try server.connection.stream.read(server.read_buffer[server.read_buffer_len..]);
        if (n == 0) return error.HttpRequestTruncated;
        server.read_buffer_len += n;
    }
}

fn validateHead(request: *std.http.Server.Request) !void {
    // Zig 0.14 accepts ambiguous TE+CL and only recognizes a bare "close".
    if (request.head.transfer_encoding != .none and request.head.content_length != null) return error.AmbiguousFraming;
    var lines = std.mem.splitSequence(u8, request.server.read_buffer[0..request.head_end], "\r\n");
    _ = lines.next();
    var close = false;
    var keep_alive = request.head.version == .@"HTTP/1.1";
    while (lines.next()) |line| {
        if (line.len == 0) break;
        const colon = try validateField(line);
        const name = line[0..colon];
        const value = std.mem.trim(u8, line[colon + 1 ..], " \t");
        if (std.ascii.eqlIgnoreCase(name, "connection")) {
            var tokens = std.mem.splitScalar(u8, value, ',');
            while (tokens.next()) |token| {
                const trimmed = std.mem.trim(u8, token, " \t");
                if (std.ascii.eqlIgnoreCase(trimmed, "close")) close = true;
                if (std.ascii.eqlIgnoreCase(trimmed, "keep-alive")) keep_alive = true;
            }
        }
        if (std.ascii.eqlIgnoreCase(name, "content-length")) {
            if (value.len == 0) return error.InvalidContentLength;
            for (value) |ch| if (!std.ascii.isDigit(ch)) return error.InvalidContentLength;
        }
        if (std.ascii.eqlIgnoreCase(name, "transfer-encoding") and
            (!std.ascii.eqlIgnoreCase(value, "chunked") or request.head.content_length != null)) return error.AmbiguousFraming;
    }
    request.head.keep_alive = keep_alive and !close;
}

fn validateField(line: []const u8) !usize {
    const colon = std.mem.indexOfScalar(u8, line, ':') orelse return error.InvalidHeader;
    if (colon == 0) return error.InvalidHeader;
    for (line[0..colon]) |ch| {
        if (!std.ascii.isAlphanumeric(ch) and std.mem.indexOfScalar(u8, "!#$%&'*+-.^_`|~", ch) == null) return error.InvalidHeader;
    }
    for (line[colon + 1 ..]) |ch| if ((ch < 32 and ch != '\t') or ch == 127) return error.InvalidHeader;
    return colon;
}

const Input = struct {
    server: *std.http.Server,
    deadline: Deadline,

    fn take(self: *Input, maximum: usize) ![]const u8 {
        const s = self.server;
        _ = try self.deadline.remaining();
        if (s.next_request_start == s.read_buffer_len) {
            try waitReadable(s.connection.stream, try self.deadline.remaining());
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
fn readBody(request: *std.http.Server.Request, allocator: Allocator, deadline: Deadline) !?[]const u8 {
    const s = request.server;
    request.head.target = try allocator.dupe(u8, request.head.target);
    if (request.head.content_type) |value| request.head.content_type = try allocator.dupe(u8, value);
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
                const colon = validateField(line) catch return error.InvalidTrailer;
                if (std.ascii.eqlIgnoreCase(line[0..colon], "content-length") or
                    std.ascii.eqlIgnoreCase(line[0..colon], "transfer-encoding")) return error.InvalidTrailer;
            }
            break;
        }
        if (try input.byte() != '\r' or try input.byte() != '\n') return error.InvalidChunk;
    }
    s.state = .ready;
    return if (total > 16384) null else body.items;
}

const TestContext = struct {
    calls: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
    started: std.Thread.Semaphore = .{},
    release: std.Thread.Semaphore = .{},
    memory: ?*std.heap.DebugAllocator(.{ .enable_memory_limit = true }) = null,
    previous_bytes: usize = 0,
    expected_error: ?anyerror = null,
    failure: ?anyerror = null,

    fn handle(context: *anyopaque, request: *std.http.Server.Request, a: Allocator, body: ?[]const u8) !void {
        const self: *@This() = @ptrCast(@alignCast(context));
        if (request.head.content_type) |value| try std.testing.expectEqualStrings("application/json", value);
        if (self.memory) |memory| {
            // Each request deliberately allocates 64 KiB. No previous request's
            // arena may still be live when the next handler starts.
            const current = memory.total_requested_bytes;
            if (self.previous_bytes != 0) try std.testing.expect(current < self.previous_bytes);
            _ = try a.alloc(u8, 65536);
            self.previous_bytes = memory.total_requested_bytes;
        }
        _ = self.calls.fetchAdd(1, .seq_cst);
        if (std.mem.eql(u8, request.head.target, "/block")) {
            self.started.post();
            try self.release.timedWait(2 * std.time.ns_per_s);
        }
        const output = try std.fmt.allocPrint(a, "{s}:{s}", .{ request.head.target, body orelse "too-large" });
        try respond(request, output, .{});
    }
};

const TestConnection = struct {
    stream: std.net.Stream,
    thread: std.Thread,

    fn start(context: *TestContext, options: Options) !TestConnection {
        var listener = try (try std.net.Address.parseIp("127.0.0.1", 0)).listen(.{});
        defer listener.deinit();
        const client = try testConnect(listener.listen_address);
        errdefer client.close();
        const accepted = try listener.accept();
        return .{ .stream = client, .thread = try std.Thread.spawn(.{}, run, .{ accepted, context, options }) };
    }

    fn run(connection: std.net.Server.Connection, context: *TestContext, options: Options) void {
        defer connection.stream.close();
        connectionLoop(connection, context, TestContext.handle, options, null, null) catch |err| {
            context.failure = err;
            if (context.expected_error == null or context.expected_error.? != err) reportFailure(err);
        };
    }

    fn deinit(self: *TestConnection) void {
        posix.shutdown(self.stream.handle, .both) catch {};
        self.stream.close();
        self.thread.join();
    }
};

fn testConnect(address: std.net.Address) !std.net.Stream {
    const stream = try std.net.tcpConnectToAddress(address);
    errdefer stream.close();
    const timeout = posix.timeval{ .sec = 2, .usec = 0 };
    try posix.setsockopt(stream.handle, posix.SOL.SOCKET, posix.SO.RCVTIMEO, std.mem.asBytes(&timeout));
    try posix.setsockopt(stream.handle, posix.SOL.SOCKET, posix.SO.SNDTIMEO, std.mem.asBytes(&timeout));
    return stream;
}

fn testResponse(stream: std.net.Stream) ![]u8 {
    var response = try testResponseHead(stream);
    errdefer response.deinit();
    const start = (std.mem.indexOf(u8, response.items, "content-length: ") orelse return error.MissingLength) + "content-length: ".len;
    const end = std.mem.indexOfPos(u8, response.items, start, "\r\n").?;
    const length = try std.fmt.parseInt(usize, response.items[start..end], 10);
    const head_length = response.items.len;
    try response.resize(head_length + length);
    try stream.reader().readNoEof(response.items[head_length..]);
    return response.toOwnedSlice();
}

fn testResponseHead(stream: std.net.Stream) !std.ArrayList(u8) {
    var response = std.ArrayList(u8).init(std.testing.allocator);
    errdefer response.deinit();
    while (!std.mem.endsWith(u8, response.items, "\r\n\r\n")) {
        try response.append(try stream.reader().readByte());
        if (response.items.len > 8192) return error.ResponseTooLarge;
    }
    return response;
}

fn testClosed(stream: std.net.Stream) !void {
    var bytes: [1024]u8 = undefined;
    while (true) {
        const n = stream.read(&bytes) catch |err| switch (err) {
            error.ConnectionResetByPeer => return,
            else => return err,
        };
        if (n == 0) return;
    }
}

test "inbound sequential reuse frees every request arena and preserves request data" {
    var memory = std.heap.DebugAllocator(.{ .enable_memory_limit = true }){};
    defer std.testing.expect(memory.deinit() == .ok) catch @panic("request memory leaked");
    var context = TestContext{ .memory = &memory };
    var client = try TestConnection.start(&context, .{ .allocator = memory.allocator() });
    defer client.deinit();
    for (0..256) |i| {
        const raw = try std.fmt.allocPrint(std.testing.allocator, "POST /request-{d} HTTP/1.1\r\nHost: localhost\r\nContent-Length: 4\r\n\r\ndata", .{i});
        defer std.testing.allocator.free(raw);
        try client.stream.writeAll(raw);
        const response = try testResponse(client.stream);
        defer std.testing.allocator.free(response);
        const expected = try std.fmt.allocPrint(std.testing.allocator, "/request-{d}:data", .{i});
        defer std.testing.allocator.free(expected);
        try std.testing.expect(std.mem.endsWith(u8, response, expected));
        try std.testing.expect(std.mem.indexOf(u8, response, "connection: close") == null);
    }
    try std.testing.expectEqual(@as(usize, 256), context.calls.load(.seq_cst));
}

test "inbound pipelines content length and chunked bodies with extensions and trailers" {
    var context = TestContext{};
    var client = try TestConnection.start(&context, .{ .allocator = std.testing.allocator });
    defer client.deinit();
    try client.stream.writeAll("POST /one HTTP/1.1\r\nHost: localhost\r\nContent-Length: 3\r\n\r\none" ++
        "POST /two HTTP/1.1\r\nHost: localhost\r\nTransfer-Encoding: chunked\r\n\r\n2;name=value\r\ntw\r\n1\r\no\r\n0\r\nX-Trace: yes\r\n\r\n" ++
        "GET /three HTTP/1.1\r\nHost: localhost\r\nConnection: keep-alive, Close\r\n\r\n");
    for ([_][]const u8{ "/one:one", "/two:two", "/three:" }) |expected| {
        const response = try testResponse(client.stream);
        defer std.testing.allocator.free(response);
        try std.testing.expect(std.mem.endsWith(u8, response, expected));
    }
    try testClosed(client.stream);
    try std.testing.expectEqual(@as(usize, 3), context.calls.load(.seq_cst));
}

test "inbound malformed ambiguous and incomplete bodies never execute a following request" {
    for ([_][]const u8{
        "Content-Length: 0\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n",
        "Content-Length: 1\r\nContent-Length: 2\r\n\r\nx",
        "Content-Length: +1\r\n\r\nx",
        "Content-Length: 9\r\n\r\nshort",
        "Transfer-Encoding: chunked\r\n\r\nZ\r\nx\r\n0\r\n\r\n",
        "Transfer-Encoding: chunked\r\n\r\n1\r\nxBAD\r\n0\r\n\r\n",
        "Transfer-Encoding: chunked\r\n\r\n1\r\nx\r\n",
        "Transfer-Encoding: chunked\r\n\r\n0\r\nX-Trailer: truncated",
        "Transfer-Encoding: chunked\r\n\r\n0\r\nContent-Length: 1\r\n\r\n",
        "Transfer-Encoding: chunked\r\n\r\n",
    }) |framing| {
        var context = TestContext{};
        var client = try TestConnection.start(&context, .{ .allocator = std.testing.allocator, .io_ms = 100 });
        defer client.deinit();
        try client.stream.writeAll("POST /bad HTTP/1.1\r\nHost: localhost\r\n");
        try client.stream.writeAll(framing);
        try posix.shutdown(client.stream.handle, .send);
        try testClosed(client.stream);
        try std.testing.expectEqual(@as(usize, 0), context.calls.load(.seq_cst));
    }
}

test "inbound oversized retained body is drained before the next request" {
    var context = TestContext{};
    var client = try TestConnection.start(&context, .{ .allocator = std.testing.allocator });
    defer client.deinit();
    try client.stream.writeAll("POST /large HTTP/1.1\r\nContent-Type: application/json\r\nContent-Length: 40000\r\n\r\n");
    const body = [_]u8{'a'} ** 40000;
    try client.stream.writeAll(&body);
    try client.stream.writeAll("GET /next HTTP/1.1\r\nConnection: close\r\n\r\n");
    for ([_][]const u8{ "/large:too-large", "/next:" }) |expected| {
        const response = try testResponse(client.stream);
        defer std.testing.allocator.free(response);
        try std.testing.expect(std.mem.endsWith(u8, response, expected));
    }
    try testClosed(client.stream);
}

test "inbound idle partial headers and partial bodies time out and reclaim connection" {
    for ([_][]const u8{
        "",
        "GET /partial HTTP/1.1\r\nHost:",
        "POST /partial HTTP/1.1\r\nContent-Length: 100\r\n\r\nx",
    }) |raw| {
        var context = TestContext{};
        var client = try TestConnection.start(&context, .{ .allocator = std.testing.allocator, .idle_ms = 50, .io_ms = 50 });
        defer client.deinit();
        if (raw.len != 0) try client.stream.writeAll(raw);
        const started = std.time.milliTimestamp();
        try testClosed(client.stream);
        try std.testing.expect(std.time.milliTimestamp() - started < 1500);
        try std.testing.expectEqual(@as(usize, 0), context.calls.load(.seq_cst));
    }
}

test "inbound allocation failure closes without retaining partial request memory" {
    var empty: [0]u8 = .{};
    var allocator = std.heap.FixedBufferAllocator.init(&empty);
    var context = TestContext{ .expected_error = error.OutOfMemory };
    {
        var client = try TestConnection.start(&context, .{ .allocator = allocator.allocator() });
        defer client.deinit();
        try client.stream.writeAll("GET /oom HTTP/1.1\r\n\r\n");
        try testClosed(client.stream);
    }
    try std.testing.expectEqual(error.OutOfMemory, context.failure.?);
    try std.testing.expectEqual(@as(usize, 0), context.calls.load(.seq_cst));
}

test "inbound malformed headers cannot frame a pipelined request" {
    for ([_][]const u8{
        "Content-Length: 0\r\nTransfer-Encoding: chunked",
        "Content-Length: 0\r\nContent-Length: 0",
        "Content-Length : 0",
        "Transfer-Encoding: identity\r\nContent-Length: 0",
        "Missing-Colon",
        "Bad Header: value",
    }) |headers| {
        var context = TestContext{};
        var client = try TestConnection.start(&context, .{ .allocator = std.testing.allocator });
        defer client.deinit();
        const raw = try std.fmt.allocPrint(std.testing.allocator, "POST /bad HTTP/1.1\r\n{s}\r\n\r\nGET /following HTTP/1.1\r\nConnection: close\r\n\r\n", .{headers});
        defer std.testing.allocator.free(raw);
        try client.stream.writeAll(raw);
        try testClosed(client.stream);
        try std.testing.expectEqual(@as(usize, 0), context.calls.load(.seq_cst));
    }
}

test "inbound malformed chunks cannot execute a valid pipelined request" {
    for ([_][]const u8{
        "Z\r\nx\r\n0\r\n\r\n",
        "1\r\nxBAD\r\n0\r\n\r\n",
        "0\r\nContent-Length: 1\r\n\r\n",
        "0\r\nBad Header: value\r\n\r\n",
        "0\r\nX-Trace: bad\x01value\r\n\r\n",
        "0\r\nX-Trace: bad\x7fvalue\r\n\r\n",
    }) |body| {
        var context = TestContext{};
        var client = try TestConnection.start(&context, .{ .allocator = std.testing.allocator });
        defer client.deinit();
        const raw = try std.fmt.allocPrint(std.testing.allocator, "POST /bad HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n{s}GET /following HTTP/1.1\r\nConnection: close\r\n\r\n", .{body});
        defer std.testing.allocator.free(raw);
        try client.stream.writeAll(raw);
        try testClosed(client.stream);
        try std.testing.expectEqual(@as(usize, 0), context.calls.load(.seq_cst));
    }
}

test "inbound unexpected failures remain distinguishable from ordinary disconnects" {
    try std.testing.expect(!expectedDisconnect(error.OutOfMemory));
    try std.testing.expect(!expectedDisconnect(error.Unexpected));
    try std.testing.expect(expectedDisconnect(error.HttpRequestTruncated));
    try std.testing.expect(expectedDisconnect(error.Timeout));
}

test "inbound blocked response writes have a total deadline" {
    var listener = try (try std.net.Address.parseIp("127.0.0.1", 0)).listen(.{});
    defer listener.deinit();
    const client = try testConnect(listener.listen_address);
    defer client.close();
    const accepted = try listener.accept();
    defer accepted.stream.close();
    const small: c_int = 4096;
    try posix.setsockopt(accepted.stream.handle, posix.SOL.SOCKET, posix.SO.SNDBUF, std.mem.asBytes(&small));
    const bytes = try std.testing.allocator.alloc(u8, 8 * 1024 * 1024);
    defer std.testing.allocator.free(bytes);
    @memset(bytes, 'x');
    const started = std.time.milliTimestamp();
    try std.testing.expectError(error.Timeout, writeDeadline(accepted.stream, bytes, try Deadline.init(75), 0));
    try std.testing.expect(std.time.milliTimestamp() - started < 1500);
}

test "inbound HEAD and Expect preserve HTTP response framing" {
    var context = TestContext{};
    var client = try TestConnection.start(&context, .{ .allocator = std.testing.allocator });
    defer client.deinit();
    try client.stream.writeAll("HEAD /head HTTP/1.1\r\nContent-Length: 4\r\n\r\ndata");
    var head = try testResponseHead(client.stream);
    defer head.deinit();
    try std.testing.expect(std.mem.indexOf(u8, head.items, "content-length: 10\r\n") != null);
    try client.stream.writeAll("POST /expect HTTP/1.1\r\nExpect: 100-continue\r\nContent-Length: 4\r\n\r\n");
    var interim: ["HTTP/1.1 100 Continue\r\n\r\n".len]u8 = undefined;
    try client.stream.reader().readNoEof(&interim);
    try std.testing.expectEqualStrings("HTTP/1.1 100 Continue\r\n\r\n", &interim);
    try client.stream.writeAll("data");
    const response = try testResponse(client.stream);
    defer std.testing.allocator.free(response);
    try std.testing.expect(std.mem.endsWith(u8, response, "/expect:data"));
    try client.stream.writeAll("POST /unsupported HTTP/1.1\r\nExpect: unsupported\r\nContent-Length: 4\r\n\r\n");
    const rejected = try testResponse(client.stream);
    defer std.testing.allocator.free(rejected);
    try std.testing.expect(std.mem.indexOf(u8, rejected, "417 Expectation Failed") != null);
    try std.testing.expect(std.mem.indexOf(u8, rejected, "content-length: 0") != null);
    try std.testing.expect(std.mem.indexOf(u8, rejected, "Content-Type") == null);
    try testClosed(client.stream);
    try std.testing.expectEqual(@as(usize, 2), context.calls.load(.seq_cst));
}

test "inbound sixteen busy workers reject promptly and idle eviction admits fresh work" {
    var listener = try (try std.net.Address.parseIp("127.0.0.1", 0)).listen(.{});
    defer listener.deinit();
    var context = TestContext{};
    var pool = Pool{ .context = &context, .handler = TestContext.handle, .options = .{ .allocator = std.testing.allocator } };
    defer pool.deinit();
    var clients: [16]std.net.Stream = undefined;
    var count: usize = 0;
    defer for (clients[0..count]) |client| client.close();
    // Release barriers on assertion failures too, before pool.deinit joins.
    defer for (0..16) |_| context.release.post();
    for (&clients) |*client| {
        client.* = try testConnect(listener.listen_address);
        count += 1;
        try std.testing.expect(try pool.admit(try listener.accept()));
        try client.writeAll("GET /block HTTP/1.1\r\n\r\n");
        try context.started.timedWait(2 * std.time.ns_per_s);
    }
    const excess = try testConnect(listener.listen_address);
    defer excess.close();
    const started = std.time.milliTimestamp();
    try std.testing.expect(!try pool.admit(try listener.accept()));
    try testClosed(excess);
    try std.testing.expect(std.time.milliTimestamp() - started < 500);
    // Freeze a worker in the exact phase visible between poll readability and
    // claiming the mutex. Its handler barrier prevents scheduling from hiding
    // the queued bytes before the seventeenth arrival inspects the slot.
    {
        pool.mutex.lock();
        defer pool.mutex.unlock();
        pool.slots[0].phase = .idle;
        try clients[0].writeAll("GET /queued HTTP/1.1\r\n\r\n");
        try waitReadable(pool.slots[0].connection.stream, 1000);
    }
    const queued_excess = try testConnect(listener.listen_address);
    defer queued_excess.close();
    try std.testing.expect(!try pool.admit(try listener.accept()));
    try testClosed(queued_excess);
    for (0..clients.len) |_| context.release.post();
    for (clients) |client| {
        const response = try testResponse(client);
        std.testing.allocator.free(response);
    }
    const queued_response = try testResponse(clients[0]);
    defer std.testing.allocator.free(queued_response);
    try std.testing.expect(std.mem.endsWith(u8, queued_response, "/queued:"));
    // Synchronize with the workers returning to idle, without a timing sleep.
    const deadline = std.time.milliTimestamp() + 2000;
    while (true) {
        pool.mutex.lock();
        var idle: usize = 0;
        for (pool.slots) |slot| if (slot.phase == .idle) {
            idle += 1;
        };
        pool.mutex.unlock();
        if (idle == 16) break;
        if (std.time.milliTimestamp() > deadline) return error.WorkersNotIdle;
        std.Thread.yield() catch {};
    }
    const fresh = try testConnect(listener.listen_address);
    defer fresh.close();
    try std.testing.expect(try pool.admit(try listener.accept()));
    try fresh.writeAll("GET /health HTTP/1.1\r\nConnection: close\r\n\r\n");
    const response = try testResponse(fresh);
    defer std.testing.allocator.free(response);
    try std.testing.expect(std.mem.endsWith(u8, response, "/health:"));
    try testClosed(clients[0]);
    try std.testing.expectEqual(@as(usize, 18), context.calls.load(.seq_cst));
}
