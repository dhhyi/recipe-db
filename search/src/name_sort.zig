const std = @import("std");
const c = @cImport({
    @cInclude("unicode/uchar.h");
    @cInclude("unicode/unorm2.h");
    @cInclude("unicode/ustring.h");
});

fn check(status: c.UErrorCode) !void {
    if (status > c.U_ZERO_ERROR) return error.InvalidUnicode;
}

pub fn key(a: std.mem.Allocator, name: []const u8) ![]u8 {
    const input_len = std.math.cast(i32, name.len) orelse return error.InvalidUnicode;
    var status: c.UErrorCode = c.U_ZERO_ERROR;
    var utf16_len: i32 = 0;
    _ = c.u_strFromUTF8(null, 0, &utf16_len, name.ptr, input_len, &status);
    if (status != c.U_BUFFER_OVERFLOW_ERROR) try check(status);
    status = c.U_ZERO_ERROR;
    const utf16 = try a.alloc(c.UChar, @intCast(utf16_len));
    defer a.free(utf16);
    _ = c.u_strFromUTF8(utf16.ptr, utf16_len, null, name.ptr, input_len, &status);
    try check(status);

    // Unicode White_Space consists entirely of BMP code points.
    var start: usize = 0;
    var end = utf16.len;
    while (start < end and c.u_isUWhiteSpace(utf16[start]) != 0) : (start += 1) {}
    while (end > start and c.u_isUWhiteSpace(utf16[end - 1]) != 0) : (end -= 1) {}
    const trimmed = utf16[start..end];

    status = c.U_ZERO_ERROR;
    const nfc = c.unorm2_getNFCInstance(&status);
    try check(status);
    const normalized_len = c.unorm2_normalize(nfc, trimmed.ptr, @intCast(trimmed.len), null, 0, &status);
    if (status != c.U_BUFFER_OVERFLOW_ERROR) try check(status);
    status = c.U_ZERO_ERROR;
    const normalized = try a.alloc(c.UChar, @intCast(normalized_len));
    defer a.free(normalized);
    _ = c.unorm2_normalize(nfc, trimmed.ptr, @intCast(trimmed.len), normalized.ptr, normalized_len, &status);
    try check(status);

    // Elixir's default downcase does not apply the contextual final-sigma rule.
    for (normalized) |*unit| if (unit.* == 0x03a3) {
        unit.* = 0x03c3;
    };
    status = c.U_ZERO_ERROR;
    const lower_len = c.u_strToLower(null, 0, normalized.ptr, normalized_len, "", &status);
    if (status != c.U_BUFFER_OVERFLOW_ERROR) try check(status);
    status = c.U_ZERO_ERROR;
    const lower = try a.alloc(c.UChar, @intCast(lower_len));
    defer a.free(lower);
    _ = c.u_strToLower(lower.ptr, lower_len, normalized.ptr, normalized_len, "", &status);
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
    _ = c.u_strToUTF8(null, 0, &output_len, result.items.ptr, @intCast(result.items.len), &status);
    if (status != c.U_BUFFER_OVERFLOW_ERROR) try check(status);
    status = c.U_ZERO_ERROR;
    const output = try a.alloc(u8, @intCast(output_len));
    errdefer a.free(output);
    _ = c.u_strToUTF8(output.ptr, output_len, null, result.items.ptr, @intCast(result.items.len), &status);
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
