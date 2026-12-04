const std = @import("std");
const c = @cImport({
    @cInclude("unicode/uchar.h");
    @cInclude("unicode/unorm2.h");
    @cInclude("unicode/ustring.h");
});

// Zig cannot translate ICU's symbol-renaming macros; resolve the installed ABI.
const icu = struct {
    const fromUtf8 = symbol("u_strFromUTF8");
    const toUtf8 = symbol("u_strToUTF8");
    const whitespace = symbol("u_isUWhiteSpace");
    const nfc = symbol("unorm2_getNFCInstance");
    const normalize = symbol("unorm2_normalize");
    const lower = symbol("u_strToLower");

    fn symbol(comptime name: []const u8) @TypeOf(@field(c, std.fmt.comptimePrint("{s}_{d}", .{ name, c.U_ICU_VERSION_MAJOR_NUM }))) {
        return @field(c, std.fmt.comptimePrint("{s}_{d}", .{ name, c.U_ICU_VERSION_MAJOR_NUM }));
    }
};

fn check(status: c.UErrorCode) !void {
    if (status > c.U_ZERO_ERROR) return error.InvalidUnicode;
}

pub fn key(a: std.mem.Allocator, name: []const u8) ![]u8 {
    const input_len = std.math.cast(i32, name.len) orelse return error.InvalidUnicode;
    var status: c.UErrorCode = c.U_ZERO_ERROR;
    var utf16_len: i32 = 0;
    _ = icu.fromUtf8(null, 0, &utf16_len, name.ptr, input_len, &status);
    if (status != c.U_BUFFER_OVERFLOW_ERROR) try check(status);
    status = c.U_ZERO_ERROR;
    const utf16 = try a.alloc(c.UChar, @intCast(utf16_len));
    defer a.free(utf16);
    _ = icu.fromUtf8(utf16.ptr, utf16_len, null, name.ptr, input_len, &status);
    try check(status);

    // Unicode White_Space consists entirely of BMP code points.
    var start: usize = 0;
    var end = utf16.len;
    while (start < end and icu.whitespace(utf16[start]) != 0) : (start += 1) {}
    while (end > start and icu.whitespace(utf16[end - 1]) != 0) : (end -= 1) {}
    const trimmed = utf16[start..end];
    if (trimmed.len == 0) return a.alloc(u8, 0);

    status = c.U_ZERO_ERROR;
    const nfc = icu.nfc(&status);
    try check(status);
    const normalized_len = icu.normalize(nfc, trimmed.ptr, @intCast(trimmed.len), null, 0, &status);
    if (status != c.U_BUFFER_OVERFLOW_ERROR) try check(status);
    status = c.U_ZERO_ERROR;
    const normalized = try a.alloc(c.UChar, @intCast(normalized_len));
    defer a.free(normalized);
    _ = icu.normalize(nfc, trimmed.ptr, @intCast(trimmed.len), normalized.ptr, normalized_len, &status);
    try check(status);

    // Elixir's default downcase does not apply the contextual final-sigma rule.
    for (normalized) |*unit| if (unit.* == 0x03a3) {
        unit.* = 0x03c3;
    };
    status = c.U_ZERO_ERROR;
    const lower_len = icu.lower(null, 0, normalized.ptr, normalized_len, "", &status);
    if (status != c.U_BUFFER_OVERFLOW_ERROR) try check(status);
    status = c.U_ZERO_ERROR;
    const lower = try a.alloc(c.UChar, @intCast(lower_len));
    defer a.free(lower);
    _ = icu.lower(lower.ptr, lower_len, normalized.ptr, normalized_len, "", &status);
    try check(status);

    var result = std.ArrayList(c.UChar).init(a);
    defer result.deinit();
    for (lower) |unit| switch (unit) {
        0x00e4 => try result.append('a'),
        0x00f6 => try result.append('o'),
        0x00fc => try result.append('u'),
        0x00df => try result.appendSlice(&.{ 's', 's' }),
        else => try result.append(unit),
    };

    status = c.U_ZERO_ERROR;
    var output_len: i32 = 0;
    _ = icu.toUtf8(null, 0, &output_len, result.items.ptr, @intCast(result.items.len), &status);
    if (status != c.U_BUFFER_OVERFLOW_ERROR) try check(status);
    status = c.U_ZERO_ERROR;
    const output = try a.alloc(u8, @intCast(output_len));
    errdefer a.free(output);
    _ = icu.toUtf8(output.ptr, output_len, null, result.items.ptr, @intCast(result.items.len), &status);
    try check(status);
    return output;
}

test "matches default Elixir normalization and lowercase semantics" {
    const cases = [_]struct { []const u8, []const u8 }{
        .{ " \tÄÖÜ Straße ẞ\n", "aou strasse ss" },
        .{ "A\u{0308}pfel O\u{0308}l U\u{0308}ber", "apfel ol uber" },
        .{ "  ÉCLAIR ΩМЛЕТ ", "éclair ωмлет" },
        .{ "\u{00a0}\u{2003}ΟΣ İ 𐐀\u{202f}", "οσ i\u{0307} 𐐨" },
        .{ "  Tea  &  Cake! ", "tea  &  cake!" },
        .{ "\u{feff}A\u{feff}", "\u{feff}a\u{feff}" },
        .{ "", "" },
        .{ "\u{2003}\t", "" },
    };
    for (cases) |case| {
        const actual = try key(std.testing.allocator, case[0]);
        defer std.testing.allocator.free(actual);
        try std.testing.expectEqualStrings(case[1], actual);
    }
    try std.testing.expectError(error.InvalidUnicode, key(std.testing.allocator, "\xff"));
}
