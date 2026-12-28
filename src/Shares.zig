//! How many of a run's passing cases reached each label, against the share asked.
const Shares = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;
const aegis = @import("aegis");
const expect = @import("expect.zig");

/// A label of `Case.reached`, and the least of a run's cases it must be reached in.
pub const Share = struct {
    label: []const u8,
    /// Of a hundred passing cases. 0 only counts.
    at_least: u8 = 0,
};

gpa: Allocator,
wanted: []const Share,
/// Per share: reached by the current case.
case: []bool,
/// Per share: the passing cases that reached it.
counts: []u64,
cases: u64 = 0,

pub fn init(gpa: Allocator, wanted: []const Share) Allocator.Error!Shares {
    for (wanted) |share| aegis.assert.invariant(share.at_least <= 100, "a share is a percentage");
    const case = try gpa.alloc(bool, wanted.len);
    errdefer gpa.free(case);
    const counts = try gpa.alloc(u64, wanted.len);
    @memset(case, false);
    @memset(counts, 0);
    return .{ .gpa = gpa, .wanted = wanted, .case = case, .counts = counts };
}

pub fn deinit(s: *Shares) void {
    s.gpa.free(s.case);
    s.gpa.free(s.counts);
    s.* = undefined;
}

pub fn startCase(s: *Shares) void {
    @memset(s.case, false);
}

pub fn mark(s: *Shares, label: []const u8) void {
    for (s.wanted, s.case) |share, *reached| if (std.mem.eql(u8, share.label, label)) {
        reached.* = true;
    };
}

/// The current case passed: what it reached counts.
pub fn passed(s: *Shares) void {
    for (s.case, s.counts) |reached, *count| count.* += @intFromBool(reached);
    s.cases += 1;
}

/// The shares smaller than asked; none where no case ran.
pub fn missed(s: *const Shares) usize {
    var count_missed: usize = 0;
    for (s.wanted, s.counts) |share, count| count_missed += @intFromBool(s.small(share, count));
    return count_missed;
}

/// Compared as counted: a u32 of cases at most, so neither product overflows.
fn small(s: *const Shares, share: Share, count: u64) bool {
    return count * 100 < s.cases * share.at_least;
}

/// A line for each share: how large it was, and what was asked where it was less.
pub fn print(s: *const Shares, w: *std.Io.Writer) std.Io.Writer.Error!void {
    try w.print("  shares of {d} passing cases:\n", .{s.cases});
    for (s.wanted, s.counts) |share, count| {
        const tenths = if (s.cases == 0) 0 else count * 1000 / s.cases;
        try w.print("    {d:>3}.{d}% {s}", .{ tenths / 10, tenths % 10, share.label });
        if (s.small(share, count)) try w.print(", less than {d}%", .{share.at_least});
        try w.writeByte('\n');
    }
}

test "a share is compared as counted, and printed with what was asked" {
    var s: Shares = try .init(std.testing.allocator, &.{ .{ .label = "empty", .at_least = 34 }, .{ .label = "full", .at_least = 33 }, .{ .label = "odd" } });
    defer s.deinit();
    try expect.equal(0, s.missed());
    for (0..3) |i| {
        s.startCase();
        if (i == 0) s.mark("empty");
        if (i == 1) s.mark("full");
        s.mark("no share's");
        s.passed();
    }
    try expect.equal(1, s.missed());
    var buffer: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buffer);
    try s.print(&w);
    try std.testing.expectEqualStrings(
        \\  shares of 3 passing cases:
        \\     33.3% empty, less than 34%
        \\     33.3% full
        \\      0.0% odd
        \\
    , w.buffered());
}
