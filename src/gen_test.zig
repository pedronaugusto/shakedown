//! The generators of collections, of ranges of floats and of one field of many:
//! what they promise of every tape, a shrunk or an edited one among them.
const std = @import("std");
const expect = @import("expect.zig");
const gen = @import("gen.zig");
const Source = @import("Source.zig");
const sd = @import("shakedown.zig");
const t = std.testing;
const Allocator = std.mem.Allocator;

fn small(s: *Source) u8 {
    return gen.intRange(s, u8, 0, 5);
}

fn name(s: *Source, gpa: Allocator) error{OutOfMemory}![]u8 {
    return gen.stringOf(s, "ab", gpa, .{ .max_len = 3, .average = 2 });
}

fn zero(_: *Source) u8 {
    return 0;
}

/// A source of `choices`, then zeros.
fn replaying(choices: []const u64) !Source {
    return .init(t.allocator, .{ .replay = choices });
}

test "a list's elements may allocate, and zeros give the shortest" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    var s = try replaying(&.{});
    defer s.deinit();
    try expect.equal(0, (try gen.sliceAlloc(&s, name, arena.allocator(), .{})).len);
    const two = try gen.sliceAlloc(&s, name, arena.allocator(), .{ .min_len = 2 });
    try expect.equal(2, two.len);
    try expect.equal(0, two[0].len);
    // On, then "ba" and its end, then the list's end.
    var drawn = try replaying(&.{ 999_999, 999_999, 1, 999_999, 0, 0, 0 });
    defer drawn.deinit();
    const list = try gen.sliceAlloc(&drawn, name, arena.allocator(), .{});
    try expect.equal(1, list.len);
    try t.expectEqualStrings("ba", list[0]);
}

fn keysStayApart(_: void, c: *sd.Case) !void {
    const values = try gen.distinct(c.source, small, c.gpa, .{ .min_len = 1, .max_len = 5 });
    try t.expect(values.len >= 1 and values.len <= 5);
    for (values, 0..) |value, i| try t.expect(std.mem.findScalar(u8, values[0..i], value) == null);
    const names = try gen.distinct(c.source, name, c.gpa, .{});
    for (names, 0..) |one, i| for (names[0..i]) |other| try t.expect(!std.mem.eql(u8, one, other));
    const map = try gen.map(c.source, name, small, c.gpa, .{ .max_len = 4 });
    try t.expect(map.count() <= 4);
    for (map.keys(), 0..) |one, i| for (map.keys()[0..i]) |other| try t.expect(!std.mem.eql(u8, one, other));
}

test "distinct values and a map's keys are distinct in every case" {
    try sd.check(t.allocator, {}, keysStayApart, .{});
}

fn fewKeys(_: void, c: *sd.Case) !void {
    const map = try gen.map(c.source, small, small, c.gpa, .{});
    for (map.keys(), 0..) |one, i| for (map.keys()[0..i]) |other| if (one == other) return error.Repeated;
    if (map.count() >= 3) return error.TooMany;
}

test "a map shrinks to the fewest and smallest entries, its keys still distinct" {
    var report: sd.CheckReport = undefined;
    try expect.failure(error.PropertyFailed, sd.check(t.allocator, {}, fewKeys, .{ .seed = 5, .diagnostics = &report, .fuzz = false }));
    defer report.deinit();
    try expect.equal(error.TooMany, report.err);
    var s = try replaying(report.tape);
    defer s.deinit();
    var map = try gen.map(&s, small, small, t.allocator, .{});
    defer map.deinit(t.allocator);
    try expect.equal(3, map.count());
    var keys: u32 = 0;
    for (map.keys(), map.values()) |key, value| {
        keys += key;
        try expect.equal(0, value);
    }
    // 0, 1 and 2, in some order: any smaller three would repeat one.
    try expect.equal(3, keys);
}

test "a repeated value is left out, and too few to draw is unsatisfiable" {
    // On, 2; on, 2 again; on, 1 (the range's second choice); the end.
    var s = try replaying(&.{ 999_999, 2, 999_999, 2, 999_999, 1, 0 });
    defer s.deinit();
    const values = try gen.distinct(&s, small, t.allocator, .{});
    defer t.allocator.free(values);
    try expect.equalSlices(u8, &.{ 2, 1 }, values);
    try expect.failure(error.Unsatisfiable, gen.distinct(&s, zero, t.allocator, .{ .min_len = 2 }));
    const one = try gen.distinct(&s, zero, t.allocator, .{ .min_len = 1 });
    defer t.allocator.free(one);
    try expect.equalSlices(u8, &.{0}, one);
}

fn stillAPermutation(_: void, c: *sd.Case) !void {
    var items: [9]u8 = .{ 0, 1, 2, 3, 4, 5, 6, 7, 8 };
    const n = gen.intRange(c.source, usize, 0, items.len);
    gen.shuffle(c.source, u8, items[0..n]);
    var seen: u16 = 0;
    for (items[0..n]) |item| seen |= @as(u16, 1) << @intCast(item);
    try expect.equal((@as(u16, 1) << @intCast(n)) - 1, seen);
}

test "a shuffle is a permutation from every tape, and zeros leave the order" {
    try sd.check(t.allocator, {}, stillAPermutation, .{});
    var items: [4]u8 = .{ 1, 2, 3, 4 };
    var s = try replaying(&.{});
    defer s.deinit();
    gen.shuffle(&s, u8, &items);
    try expect.equalSlices(u8, &.{ 1, 2, 3, 4 }, &items);
    // Each place's reach: 3 swaps the first with the last, 1 the second with the third.
    var reach = try replaying(&.{ 3, 1 });
    defer reach.deinit();
    gen.shuffle(&reach, u8, &items);
    try expect.equalSlices(u8, &.{ 4, 3, 2, 1 }, &items);
}

test "every order of three comes from one tape" {
    var seen: [6]bool = @splat(false);
    for (0..3) |first| for (0..2) |second| {
        var items: [3]u8 = .{ 0, 1, 2 };
        var s = try replaying(&.{ first, second });
        defer s.deinit();
        gen.shuffle(&s, u8, &items);
        const rank = @as(usize, items[0]) * 2 + @intFromBool(items[1] > items[2]);
        try t.expect(!seen[rank]);
        seen[rank] = true;
    };
    try t.expect(std.mem.allEqual(bool, &seen, true));
}

test "a subset keeps the order, one choice an item" {
    var s = try replaying(&.{ 1, 0, 1 });
    defer s.deinit();
    const some = try gen.subset(&s, u8, "abcd", t.allocator);
    defer t.allocator.free(some);
    try t.expectEqualStrings("ac", some);
}

fn within(comptime T: type) type {
    return struct {
        fn body(_: void, c: *sd.Case) !void {
            const finite = struct {
                fn draw(s: *Source) T {
                    const value = gen.float(s, T);
                    return if (std.math.isFinite(value)) value else 1;
                }
            };
            const a = finite.draw(c.source);
            const b = finite.draw(c.source);
            const value = gen.floatRange(c.source, T, @min(a, b), @max(a, b));
            try t.expect(@min(a, b) <= value and value <= @max(a, b));
        }
    };
}

test "a float of a range lies in it, whatever the range" {
    inline for (.{ f16, f32, f64, f80, f128 }) |T| try sd.check(t.allocator, {}, within(T).body, .{});
}

test "a float of a range shrinks to 0 or to the end nearest it, and its ends are drawn" {
    var s = try replaying(&.{});
    defer s.deinit();
    try expect.equal(0, gen.floatRange(&s, f64, -3, 8));
    try expect.equal(2.5, gen.floatRange(&s, f64, 2.5, 8));
    try expect.equal(-2.5, gen.floatRange(&s, f64, -8, -2.5));
    try expect.equal(7, gen.floatRange(&s, f64, 7, 7));
    // Above 0, two steps of the eight, and one half more.
    var half = try replaying(&.{ 0, 2, 1, 1 });
    defer half.deinit();
    try expect.equal(2.5, gen.floatRange(&half, f64, -3, 8));
    // Eight steps lie above 0; the choices past them are the end and the value inside it.
    var end = try replaying(&.{ 0, 10, 0, 9 });
    defer end.deinit();
    try expect.equal(8, gen.floatRange(&end, f64, -3, 8));
    try expect.equal(std.math.nextAfter(f64, 8, 0), gen.floatRange(&end, f64, -3, 8));
}

const User = struct { name: []const u8, age: u8, tags: []const u16, admin: bool };

test "any with some fields drawn by the test's own functions" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const Draw = struct {
        fn age(s: *Source) u8 {
            return gen.intRange(s, u8, 18, 99);
        }
        fn login(s: *Source, gpa: Allocator) error{OutOfMemory}![]const u8 {
            return gen.stringOf(s, "xyz", gpa, .{ .min_len = 1, .max_len = 4 });
        }
    };
    var tags = false;
    for (0..64) |seed| {
        var s: Source = try .init(t.allocator, .{ .prng = seed });
        defer s.deinit();
        const user = try gen.anyWith(&s, User, arena.allocator(), .{ .age = Draw.age, .name = Draw.login });
        try t.expect(user.age >= 18 and user.age <= 99);
        try t.expect(user.name.len >= 1 and user.name.len <= 4);
        for (user.name) |byte| try t.expect(byte >= 'x' and byte <= 'z');
        tags = tags or user.tags.len > 0;
    }
    try t.expect(tags);
}

test "text from an alphabet holds its characters whole, the first simplest" {
    var s = try replaying(&.{});
    defer s.deinit();
    const simplest = try gen.stringOf(&s, "é✓a", t.allocator, .{ .min_len = 2 });
    defer t.allocator.free(simplest);
    try t.expectEqualStrings("éé", simplest);
    // Each is a choice of the character once the least length is behind.
    var drawn = try replaying(&.{ 1, 2, 0, 0 });
    defer drawn.deinit();
    const text = try gen.stringOf(&drawn, "é✓a", t.allocator, .{ .min_len = 3 });
    defer t.allocator.free(text);
    try t.expectEqualStrings("✓aé", text);
}

fn versions(_: void, c: *sd.Case) !void {
    const text = try gen.pattern(c.source, c.gpa, "[0-9]{1,3}(\\.[0-9]{1,3}){2}(-rc)?");
    try t.expect(sd.Pattern.compile("[0-9]{1,3}(\\.[0-9]{1,3}){2}(-rc)?").matches(text));
    if (std.mem.endsWith(u8, text, "-rc") and text[0] >= '5') return error.Late;
}

test "text of a pattern shrinks within it" {
    var report: sd.CheckReport = undefined;
    try expect.failure(error.PropertyFailed, sd.check(t.allocator, {}, versions, .{ .seed = 2, .diagnostics = &report, .fuzz = false }));
    defer report.deinit();
    try expect.equal(error.Late, report.err);
    var s = try replaying(report.tape);
    defer s.deinit();
    const text = try gen.pattern(&s, t.allocator, "[0-9]{1,3}(\\.[0-9]{1,3}){2}(-rc)?");
    defer t.allocator.free(text);
    try t.expectEqualStrings("5.0.0-rc", text);
}

fn drawsAll(gpa: Allocator) !void {
    var s: Source = try .init(gpa, .{ .prng = 3 });
    defer s.deinit();
    const values = try gen.distinct(&s, small, gpa, .{ .min_len = 3 });
    defer gpa.free(values);
    var map = try gen.map(&s, small, small, gpa, .{ .min_len = 3 });
    defer map.deinit(gpa);
    const some = try gen.subset(&s, u8, "abcdefgh", gpa);
    defer gpa.free(some);
    const text = try gen.stringOf(&s, "abc", gpa, .{ .min_len = 9 });
    defer gpa.free(text);
    const shaped = try gen.pattern(&s, gpa, "[a-z]{20,40}");
    defer gpa.free(shaped);
}

test "collections leave nothing behind when memory runs out" {
    try t.checkAllAllocationFailures(t.allocator, drawsAll, .{});
}
