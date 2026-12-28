//! Two texts beside each other, by lines: the longest common ones kept, each line
//! with its number on the sides it is on, three lines around every change.
const std = @import("std");
const Allocator = std.mem.Allocator;
const expect = @import("../expect.zig");

/// The lines shown before and after a change.
const context = 3;
/// The most cells of the alignment's table: past them the lines that differ are
/// shown as one block for another.
const most_cells = 1 << 22;

const Side = enum { both, before, after };
/// A line of the difference, by its index on the sides it is on.
const Line = struct { side: Side, before: usize, after: usize };

/// Writes what changed from `before` to `after`: a line only in `before` after
/// `-`, one only in `after` after `+`. Control characters are written as escapes.
/// Nothing is written for equal texts.
pub fn write(gpa: Allocator, w: *std.Io.Writer, before: []const u8, after: []const u8) (Allocator.Error || std.Io.Writer.Error)!void {
    const a = try split(gpa, before);
    defer gpa.free(a);
    const b = try split(gpa, after);
    defer gpa.free(b);
    const lines = try align_(gpa, a, b);
    defer gpa.free(lines);
    var shown_to: usize = 0;
    var i: usize = 0;
    while (i < lines.len) : (i += 1) {
        if (lines[i].side == .both) continue;
        const from = @max(shown_to, i -| context);
        if (from > shown_to) try w.writeAll("  ...\n");
        // The change and those less than two contexts after it are one piece.
        var last = i;
        var next = i + 1;
        while (next < lines.len and next - last <= 2 * context) : (next += 1) {
            if (lines[next].side != .both) last = next;
        }
        const to = @min(lines.len, last + context + 1);
        for (lines[from..to]) |line| try writeLine(w, line, a, b);
        shown_to = to;
        i = to - 1;
    }
    if (shown_to > 0 and shown_to < lines.len) try w.writeAll("  ...\n");
}

fn writeLine(w: *std.Io.Writer, line: Line, a: []const []const u8, b: []const []const u8) std.Io.Writer.Error!void {
    switch (line.side) {
        .both => try w.print("{d:>5} {d:>5}   ", .{ line.before + 1, line.after + 1 }),
        .before => try w.print("{d:>5}       - ", .{line.before + 1}),
        .after => try w.print("      {d:>5} + ", .{line.after + 1}),
    }
    try writeEscaped(w, if (line.side == .after) b[line.after] else a[line.before]);
    try w.writeByte('\n');
}

/// `text` with its control characters, and what is no UTF-8, as escapes.
fn writeEscaped(w: *std.Io.Writer, text: []const u8) std.Io.Writer.Error!void {
    const whole = std.unicode.utf8ValidateSlice(text);
    for (text) |byte| switch (byte) {
        '\t' => try w.writeAll("\\t"),
        '\r' => try w.writeAll("\\r"),
        0...8, 10...12, 14...31, 127 => try w.print("\\x{x:0>2}", .{byte}),
        128...255 => if (whole) try w.writeByte(byte) else try w.print("\\x{x:0>2}", .{byte}),
        else => try w.writeByte(byte),
    };
}

fn split(gpa: Allocator, text: []const u8) Allocator.Error![]const []const u8 {
    var lines: std.ArrayList([]const u8) = .empty;
    errdefer lines.deinit(gpa);
    var each = std.mem.splitScalar(u8, text, '\n');
    while (each.next()) |line| try lines.append(gpa, line);
    return lines.toOwnedSlice(gpa);
}

/// Every line of both sides, in order.
fn align_(gpa: Allocator, a: []const []const u8, b: []const []const u8) Allocator.Error![]Line {
    var lines: std.ArrayList(Line) = .empty;
    errdefer lines.deinit(gpa);
    // A line is of one side at least, and both were allocated.
    try lines.ensureTotalCapacityPrecise(gpa, a.len + b.len);
    var head: usize = 0;
    while (head < a.len and head < b.len and std.mem.eql(u8, a[head], b[head])) : (head += 1) {
        lines.appendAssumeCapacity(.{ .side = .both, .before = head, .after = head });
    }
    var tail: usize = 0;
    while (tail < a.len - head and tail < b.len - head and std.mem.eql(u8, a[a.len - 1 - tail], b[b.len - 1 - tail])) tail += 1;
    try alignMiddle(gpa, &lines, a[0 .. a.len - tail], b[0 .. b.len - tail], head);
    for (0..tail) |i| {
        lines.appendAssumeCapacity(.{ .side = .both, .before = a.len - tail + i, .after = b.len - tail + i });
    }
    return lines.toOwnedSlice(gpa);
}

/// The lines from `head` on, which begin and end with one that differs.
fn alignMiddle(gpa: Allocator, lines: *std.ArrayList(Line), a: []const []const u8, b: []const []const u8, head: usize) Allocator.Error!void {
    var i = head;
    var j = head;
    const wide = b.len - head + 1;
    const cells = std.math.mul(usize, a.len - head + 1, wide) catch (most_cells + 1);
    if (i < a.len and j < b.len and cells <= most_cells) {
        // `common[row * wide + column]`: the most lines the rests from there share.
        const common = try gpa.alloc(u32, cells);
        defer gpa.free(common);
        @memset(common, 0);
        var row = a.len - head;
        while (row > 0) {
            row -= 1;
            var column = b.len - head;
            while (column > 0) {
                column -= 1;
                const at = row * wide + column;
                common[at] = if (std.mem.eql(u8, a[head + row], b[head + column]))
                    common[at + wide + 1] + 1
                else
                    @max(common[at + wide], common[at + 1]);
            }
        }
        while (i < a.len and j < b.len) {
            const at = (i - head) * wide + (j - head);
            if (std.mem.eql(u8, a[i], b[j])) {
                lines.appendAssumeCapacity(.{ .side = .both, .before = i, .after = j });
                i += 1;
                j += 1;
            } else if (common[at + wide] >= common[at + 1]) {
                lines.appendAssumeCapacity(.{ .side = .before, .before = i, .after = j });
                i += 1;
            } else {
                lines.appendAssumeCapacity(.{ .side = .after, .before = i, .after = j });
                j += 1;
            }
        }
    }
    while (i < a.len) : (i += 1) lines.appendAssumeCapacity(.{ .side = .before, .before = i, .after = j });
    while (j < b.len) : (j += 1) lines.appendAssumeCapacity(.{ .side = .after, .before = i, .after = j });
}

fn expectDiff(expected: []const u8, before: []const u8, after: []const u8) !void {
    const gpa = std.testing.allocator;
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try write(gpa, &out.writer, before, after);
    try expect.equalSlices(u8, expected, out.written());
}

test "a changed line is shown on both sides with its number, and what is far from it is left out" {
    try expectDiff("", "a\nb", "a\nb");
    try expectDiff(
        \\  ...
        \\    2     2   b
        \\    3     3   c
        \\    4     4   d
        \\    5       - e
        \\          5 + E
        \\    6     6   f
        \\    7     7   g
        \\    8     8   h
        \\  ...
        \\
    , "a\nb\nc\nd\ne\nf\ng\nh\ni", "a\nb\nc\nd\nE\nf\ng\nh\ni");
}

test "the longest common lines are kept" {
    try expectDiff(
        \\    1       - a
        \\    2     1   b
        \\          2 + x
        \\    3     3   c
        \\    4       - d
        \\    5     4   e
        \\
    , "a\nb\nc\nd\ne", "b\nx\nc\ne");
    try expectDiff("    1     1   a\n          2 + \n", "a", "a\n");
}

test "a character that does not show is escaped" {
    try expectDiff("    1       - a\\r\n          1 + a\\x1b\\t\\xff\n", "a\r", "a\x1b\t\xff");
    try expectDiff("    1       - \u{e9}\n          1 + e\n", "\u{e9}", "e");
}

test "two texts too large to align are one block for another" {
    const gpa = std.testing.allocator;
    const large = 2100;
    var before: std.ArrayList(u8) = .empty;
    defer before.deinit(gpa);
    var after: std.ArrayList(u8) = .empty;
    defer after.deinit(gpa);
    for (0..large) |i| {
        try before.print(gpa, "{d}\n", .{i});
        try after.print(gpa, "{d}\n", .{i + 1});
    }
    // Without a table no line in between is found common.
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try write(gpa, &out.writer, before.items, after.items);
    try expect.equal(large, std.mem.count(u8, out.written(), " - "));
    try expect.equal(large, std.mem.count(u8, out.written(), " + "));
}

test "memory running out leaves nothing behind" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn run(gpa: Allocator) !void {
            var buffer: [256]u8 = undefined;
            var w: std.Io.Writer = .fixed(&buffer);
            try write(gpa, &w, "a\nb\nc", "a\nx\nc");
        }
    }.run, .{});
}
