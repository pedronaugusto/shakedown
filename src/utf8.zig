//! Characters of UTF-8, one at a time: written, counted and found.
const std = @import("std");
const aegis = @import("aegis");
const expect = @import("expect.zig");

/// `c` as UTF-8, in `buffer`. `c` is a scalar value, as the generators draw
/// one: no surrogate, nothing past U+10FFFF, which leaves `std.unicode`'s
/// encoder nothing to refuse.
pub fn encode(c: u21, buffer: *[4]u8) []const u8 {
    aegis.assert.invariant(c <= 0x10ffff and (c < 0xd800 or c > 0xdfff), "a scalar value");
    if (c < 0x80) {
        buffer[0] = @intCast(c);
        return buffer[0..1];
    }
    if (c < 0x800) {
        buffer[0] = 0xc0 | @as(u8, @intCast(c >> 6));
        buffer[1] = continuation(c, 0);
        return buffer[0..2];
    }
    if (c < 0x10000) {
        buffer[0] = 0xe0 | @as(u8, @intCast(c >> 12));
        buffer[1] = continuation(c, 6);
        buffer[2] = continuation(c, 0);
        return buffer[0..3];
    }
    buffer[0] = 0xf0 | @as(u8, @intCast(c >> 18));
    buffer[1] = continuation(c, 12);
    buffer[2] = continuation(c, 6);
    buffer[3] = continuation(c, 0);
    return buffer[0..4];
}

/// The UTF-8 continuation byte of `c`'s six bits from `shift` up.
fn continuation(c: u21, comptime shift: u5) u8 {
    return 0x80 | @as(u8, @truncate((c >> shift) & 0x3f));
}

/// Whether `byte` goes on with a character of UTF-8 begun before it.
pub fn continues(byte: u8) bool {
    return (byte & 0xc0) == 0x80;
}

/// The `index`th character of `text`, valid UTF-8 with more than `index` of them.
pub fn character(text: []const u8, index: usize) []const u8 {
    var start: usize = 0;
    for (0..index) |_| {
        start += 1;
        while (continues(text[start])) start += 1;
    }
    var end = start + 1;
    while (end < text.len and continues(text[end])) end += 1;
    return text[start..end];
}

/// The character `text` begins with, and its length in bytes; null where it
/// begins with none: an empty text, or bytes that are no UTF-8.
pub fn first(text: []const u8) ?struct { scalar: u21, len: usize } {
    if (text.len == 0) return null;
    const len = std.unicode.utf8ByteSequenceLength(text[0]) catch return null;
    if (len > text.len) return null;
    const scalar: u21 = switch (len) {
        1 => text[0],
        2 => std.unicode.utf8Decode2(text[0..2].*) catch return null,
        3 => std.unicode.utf8Decode3(text[0..3].*) catch return null,
        4 => std.unicode.utf8Decode4(text[0..4].*) catch return null,
        else => aegis.assert.never("a character of UTF-8 has one to four bytes"),
    };
    return .{ .scalar = scalar, .len = len };
}

test "encode writes each scalar value as std.unicode does" {
    for ([_]u21{ 0, 0x7f, 0x80, 0x7ff, 0x800, 0xd7ff, 0xe000, 0xfffd, 0xffff, 0x10000, 0x10ffff }) |c| {
        var ours: [4]u8 = undefined;
        var theirs: [4]u8 = undefined;
        const n = try std.unicode.utf8Encode(c, &theirs);
        try expect.equalSlices(u8, theirs[0..n], encode(c, &ours));
    }
}

test "characters are found whole, and what is no UTF-8 is none" {
    try std.testing.expectEqualStrings("✓", character("é✓a", 1));
    try std.testing.expectEqualStrings("a", character("é✓a", 2));
    try expect.equal(0x2713, first("✓a").?.scalar);
    try expect.equal(3, first("✓a").?.len);
    for ([_][]const u8{ "", "\x80", "\xe2\x9c", "\xff", "\xed\xa0\x80", "\xc0\x80" }) |bad| try std.testing.expect(first(bad) == null);
}
