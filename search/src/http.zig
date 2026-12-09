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
    const curl = c.curl_easy_init() orelse return error.CurlInit;
    defer c.curl_easy_cleanup(curl);
    return request(curl, false, a, method, url, body, key);
}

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
        return request(self.curl.?, self.h2c, a, "POST", url, body, null);
    }
};

fn request(curl: *c.CURL, h2c: bool, a: Allocator, method: [:0]const u8, url: []const u8, body: ?[]const u8, key: ?[]const u8) !Response {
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
