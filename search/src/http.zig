const std = @import("std");
const Allocator = std.mem.Allocator;
const c = @import("c.zig").c;

pub const Response = struct { status: c_long, body: []const u8 };
const Sink = struct {
    bytes: std.ArrayList(u8),
    fn write(ptr: [*c]u8, size: usize, count: usize, ctx: ?*anyopaque) callconv(.C) usize {
        const self: *Sink = @ptrCast(@alignCast(ctx.?));
        const len = size * count;
        if (len > 8 * 1024 * 1024 - self.bytes.items.len) return 0;
        self.bytes.appendSlice(ptr[0..len]) catch return 0;
        return len;
    }
};

pub fn http(a: Allocator, method: [:0]const u8, url: []const u8, body: ?[]const u8, key: ?[]const u8) !Response {
    return typesense_pool.http(a, method, url, body, key);
}

pub var typesense_pool = Pool{};

pub const Pool = struct {
    const Slot = struct { curl: ?*c.CURL = null, leased: bool = false };

    mutex: std.Thread.Mutex = .{},
    changed: std.Thread.Condition = .{},
    // 16 incoming connections (server.Pool), two indexing workers, six spare.
    // Revisit this bound whenever incoming admission or worker counts change.
    slots: [24]Slot = .{Slot{}} ** 24,
    stopping: bool = false,
    budget_ns: u64 = 5 * std.time.ns_per_s,

    pub fn acquire(self: *Pool, timer: *std.time.Timer) !*c.CURL {
        self.mutex.lock();
        defer self.mutex.unlock();
        while (true) {
            if (self.stopping) return error.DependencyUnavailable;
            const elapsed = timer.read();
            if (elapsed >= self.budget_ns) return expired();
            // Prefer a cached connection, even if an earlier slot is vacant.
            for (&self.slots) |*slot| {
                if (slot.curl != null and !slot.leased) {
                    slot.leased = true;
                    return slot.curl.?;
                }
            }
            for (&self.slots) |*slot| {
                if (slot.curl == null) {
                    slot.curl = c.curl_easy_init() orelse return error.CurlInit;
                    slot.leased = true;
                    return slot.curl.?;
                }
            }
            self.changed.timedWait(&self.mutex, self.budget_ns - elapsed) catch {};
        }
    }

    pub fn release(self: *Pool, curl: *c.CURL) void {
        // Clear all borrowed request pointers before another thread can lease.
        c.curl_easy_reset(curl);
        self.mutex.lock();
        defer self.mutex.unlock();
        for (&self.slots) |*slot| {
            if (slot.curl == curl) {
                std.debug.assert(slot.leased);
                slot.leased = false;
                self.changed.broadcast();
                return;
            }
        }
        unreachable;
    }

    pub fn deinit(self: *Pool) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        self.stopping = true;
        self.changed.broadcast();
        while (true) {
            var leased = false;
            for (self.slots) |slot| leased = leased or slot.leased;
            if (!leased) break;
            self.changed.wait(&self.mutex);
        }
        for (&self.slots) |*slot| {
            if (slot.curl) |curl| c.curl_easy_cleanup(curl);
            slot.* = .{};
        }
    }

    pub fn http(self: *Pool, a: Allocator, method: [:0]const u8, url: []const u8, body: ?[]const u8, key: ?[]const u8) !Response {
        var timer = try std.time.Timer.start();
        const curl = try self.acquire(&timer);
        defer self.release(curl);
        return request(curl, false, a, method, url, body, key, .{ .timer = &timer, .budget_ns = self.budget_ns });
    }
};

fn expired() error{DependencyUnavailable} {
    if (!@import("builtin").is_test) std.log.err("Typesense dependency request exceeded its deadline (including pool wait)", .{});
    return error.DependencyUnavailable;
}

const Budget = struct { timer: *std.time.Timer, budget_ns: u64 };

const Attempt = struct {
    started: bool = false,

    fn beforeRequest(ctx: ?*anyopaque, _: [*c]u8, _: [*c]u8, _: c_int, _: c_int) callconv(.C) c_int {
        const self: *Attempt = @ptrCast(@alignCast(ctx.?));
        // libcurl may retry an empty response on a reused connection, even for
        // writes. Once sending could have begun, its outcome is ambiguous.
        if (self.started) return c.CURL_PREREQFUNC_ABORT;
        self.started = true;
        return c.CURL_PREREQFUNC_OK;
    }
};

pub const Client = struct {
    curl: ?*c.CURL = null,
    h2c: bool = true,

    pub fn deinit(self: *Client) void {
        if (self.curl) |curl| c.curl_easy_cleanup(curl);
        self.curl = null;
    }

    pub fn post(self: *Client, a: Allocator, url: []const u8, body: []const u8) !Response {
        if (self.curl == null) self.curl = c.curl_easy_init() orelse return error.CurlInit;
        // Reset request pointers and options, but retain the worker's connection cache.
        defer c.curl_easy_reset(self.curl.?);
        return request(self.curl.?, self.h2c, a, "POST", url, body, null, null);
    }
};

fn request(curl: *c.CURL, h2c: bool, a: Allocator, method: [:0]const u8, url: []const u8, body: ?[]const u8, key: ?[]const u8, budget: ?Budget) !Response {
    var sink = Sink{ .bytes = std.ArrayList(u8).init(a) };
    errdefer sink.bytes.deinit();
    var headers: ?*c.curl_slist = c.curl_slist_append(null, "Content-Type: application/json");
    if (headers == null) return error.OutOfMemory;
    defer c.curl_slist_free_all(headers);
    if (key) |k| {
        const header = try std.fmt.allocPrintZ(a, "X-TYPESENSE-API-KEY: {s}", .{k});
        defer a.free(header);
        const next = c.curl_slist_append(headers, header);
        if (next == null) return error.OutOfMemory;
        headers = next;
    }
    const url_z = try a.dupeZ(u8, url);
    defer a.free(url_z);
    if (h2c and c.curl_easy_setopt(curl, c.CURLOPT_HTTP_VERSION, @as(c_long, c.CURL_HTTP_VERSION_2_PRIOR_KNOWLEDGE)) != c.CURLE_OK) return error.CurlConfig;
    if (c.curl_easy_setopt(curl, c.CURLOPT_URL, url_z.ptr) != c.CURLE_OK or
        c.curl_easy_setopt(curl, c.CURLOPT_CUSTOMREQUEST, method.ptr) != c.CURLE_OK or
        c.curl_easy_setopt(curl, c.CURLOPT_HTTPHEADER, headers) != c.CURLE_OK or
        c.curl_easy_setopt(curl, c.CURLOPT_WRITEFUNCTION, &Sink.write) != c.CURLE_OK or
        c.curl_easy_setopt(curl, c.CURLOPT_WRITEDATA, &sink) != c.CURLE_OK or
        c.curl_easy_setopt(curl, c.CURLOPT_TIMEOUT_MS, @as(c_long, 5000)) != c.CURLE_OK or
        c.curl_easy_setopt(curl, c.CURLOPT_CONNECTTIMEOUT_MS, @as(c_long, 1000)) != c.CURLE_OK or
        c.curl_easy_setopt(curl, c.CURLOPT_NOSIGNAL, @as(c_long, 1)) != c.CURLE_OK) return error.CurlConfig;
    if (body) |b| {
        if (c.curl_easy_setopt(curl, c.CURLOPT_POSTFIELDS, b.ptr) != c.CURLE_OK or
            c.curl_easy_setopt(curl, c.CURLOPT_POSTFIELDSIZE, @as(c_long, @intCast(b.len))) != c.CURLE_OK) return error.CurlConfig;
    }
    var attempt = Attempt{};
    if (budget) |b| {
        if (!std.mem.eql(u8, method, "GET") and !std.mem.eql(u8, method, "HEAD")) {
            if (c.curl_easy_setopt(curl, c.CURLOPT_PREREQFUNCTION, &Attempt.beforeRequest) != c.CURLE_OK or
                c.curl_easy_setopt(curl, c.CURLOPT_PREREQDATA, &attempt) != c.CURLE_OK) return error.CurlConfig;
        }
        const elapsed = b.timer.read();
        if (elapsed >= b.budget_ns) return expired();
        // libcurl interprets zero as unlimited; round a sub-ms remainder up.
        const remaining_ms = std.math.divCeil(u64, b.budget_ns - elapsed, std.time.ns_per_ms) catch unreachable;
        if (c.curl_easy_setopt(curl, c.CURLOPT_TIMEOUT_MS, @as(c_long, @intCast(remaining_ms))) != c.CURLE_OK) return error.CurlConfig;
    }
    const performed = c.curl_easy_perform(curl);
    if (performed != c.CURLE_OK) {
        if (!@import("builtin").is_test) std.log.err("HTTP dependency request failed: {s}", .{c.curl_easy_strerror(performed)});
        return error.DependencyUnavailable;
    }
    if (h2c) {
        var version: c_long = 0;
        if (c.curl_easy_getinfo(curl, c.CURLINFO_HTTP_VERSION, &version) != c.CURLE_OK) return error.CurlResponse;
        if (version != c.CURL_HTTP_VERSION_2_0) return error.Http2Required;
    }
    var status: c_long = 0;
    if (c.curl_easy_getinfo(curl, c.CURLINFO_RESPONSE_CODE, &status) != c.CURLE_OK) return error.CurlResponse;
    return .{ .status = status, .body = sink.bytes.items };
}
