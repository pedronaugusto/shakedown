//! `sample` from outside: a clone written right brings every type back, one
//! written wrong in any of the ways the types are for is caught, and
//! `gen.any` draws each kind in each of its forms.
const std = @import("std");
const expect = @import("expect.zig");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const shakedown = @import("shakedown.zig");
const gen = shakedown.gen;
const sample = shakedown.sample;
const Case = shakedown.Case;

/// What a clone gets wrong.
const Mistake = enum {
    none,
    /// Takes a union's field at the position its tag's value names.
    tag_as_position,
    /// Copies an array's elements and not its sentinel.
    no_sentinel,
    /// Shares what a pointer points to with the original.
    shallow,
    /// Reads an empty text as null.
    empty_as_null,
};

/// A deep copy of `value`, wrong in the one way `mistake` says.
fn clone(comptime mistake: Mistake, comptime T: type, gpa: Allocator, value: T) error{ OutOfMemory, WrongField }!T {
    switch (@typeInfo(T)) {
        .@"struct" => |info| {
            var out: T = undefined;
            inline for (info.field_names, info.field_types) |name, Field| {
                @field(out, name) = try clone(mistake, Field, gpa, @field(value, name));
            }
            return out;
        },
        .@"union" => |info| switch (value) {
            inline else => |payload, tag| {
                if (mistake == .tag_as_position) {
                    const at = @backingInt(tag);
                    if (at >= info.field_names.len or !std.mem.eql(u8, info.field_names[at], @tagName(tag))) return error.WrongField;
                }
                return @unionInit(T, @tagName(tag), try clone(mistake, @TypeOf(payload), gpa, payload));
            },
        },
        .array => |array| {
            var out: T = undefined;
            // What is left where the sentinel goes, in every build.
            if (mistake == .no_sentinel) @memset(std.mem.asBytes(&out), 0xaa);
            for (&out, value) |*to, from| to.* = try clone(mistake, array.child, gpa, from);
            if (mistake != .no_sentinel) if (comptime array.sentinel()) |sentinel| {
                out[array.len] = sentinel;
            };
            return out;
        },
        .optional => |optional| {
            const payload = value orelse return null;
            if (mistake == .empty_as_null and optional.child == []const u8) if (payload.len == 0) return null;
            return try clone(mistake, optional.child, gpa, payload);
        },
        .pointer => |pointer| {
            if (mistake == .shallow) return value;
            const alignment: ?std.mem.Alignment = comptime if (pointer.attrs.@"align") |bytes| .fromByteUnits(bytes) else null;
            if (pointer.size == .one) {
                const out = try gpa.alignedCreate(pointer.child, alignment);
                out.* = try clone(mistake, pointer.child, gpa, value.*);
                return out;
            }
            const out = try gpa.allocWithOptions(pointer.child, value.len, alignment, comptime pointer.sentinel());
            for (out, value) |*to, from| to.* = try clone(mistake, pointer.child, gpa, from);
            return out;
        },
        else => return value,
    }
}

/// The property a clone of `T` keeps, for a clone that makes `mistake`.
fn copies(comptime mistake: Mistake, comptime T: type) fn (void, *Case) anyerror!void {
    return struct {
        fn body(_: void, c: *Case) !void {
            const value = try gen.any(c.source, T, c.gpa);
            const copy = try clone(mistake, T, c.gpa, value);
            try expect.wellFormed(copy);
            try expect.equalDeep(value, copy);
            if (T == sample.Pointers) try testing.expect(copy.number != value.number);
        }
    }.body;
}

test "a deep copy of each sample type is well formed and equal to its original" {
    inline for (sample.types) |T| try shakedown.check(testing.allocator, {}, copies(.none, T), .{ .cases = 64, .fuzz = false });
}

test "property: a deep copy of a value of every kind is well formed and equal to it" {
    try shakedown.check(testing.allocator, {}, copies(.none, sample.All), .{});
}

/// The property fails for a clone that makes `mistake`, on a value of `T`.
/// Not shrunk: each replay of a failure prints what differed.
fn caught(comptime mistake: Mistake, comptime T: type) !void {
    var report: shakedown.CheckReport = undefined;
    try expect.failure(error.PropertyFailed, shakedown.check(testing.allocator, {}, copies(mistake, T), .{ .seed = 1, .max_shrink_runs = 0, .diagnostics = &report, .fuzz = false }));
    report.deinit();
}

test "each mistake a copy can make is caught by the type that is for it, and by the one that has them all" {
    try caught(.tag_as_position, sample.Choice);
    try caught(.no_sentinel, sample.Terminated);
    try caught(.shallow, sample.Pointers);
    try caught(.empty_as_null, sample.Optionals);
    inline for (.{ .tag_as_position, .no_sentinel, .empty_as_null }) |mistake| try caught(mistake, sample.All);
}

/// Which forms a run's values took.
const Forms = struct {
    shuffled: std.EnumSet(sample.Shuffled) = .empty,
    signed: std.EnumSet(sample.Signed) = .empty,
    choice: std.EnumSet(sample.Shuffled) = .empty,
    /// Of `Eights.items`: seen empty, and seen with elements.
    empty: bool = false,
    filled: bool = false,
    /// Of `Optionals.text`: null, empty, and with bytes.
    absent: bool = false,
    blank: bool = false,
    written: bool = false,
    linked: bool = false,
};

test "gen.any draws every tag, every slice empty and not, and null beside empty" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var forms: Forms = .{};
    for (0..256) |seed| {
        var s: shakedown.Source = try .init(testing.allocator, .{ .prng = seed });
        defer s.deinit();
        const v = try gen.any(&s, sample.All, arena.allocator());
        forms.shuffled.insert(v.enums.shuffled);
        forms.signed.insert(v.enums.signed);
        forms.choice.insert(v.choice);
        if (v.eights.items.len == 0) forms.empty = true else forms.filled = true;
        if (v.optionals.text) |text| {
            if (text.len == 0) forms.blank = true else forms.written = true;
        } else forms.absent = true;
        if (v.pointers.next != null) forms.linked = true;
    }
    try expect.equal(@as(usize, 4), forms.shuffled.count());
    try expect.equal(@as(usize, 3), forms.signed.count());
    try expect.equal(@as(usize, 4), forms.choice.count());
    try testing.expect(forms.empty and forms.filled);
    try testing.expect(forms.absent and forms.blank and forms.written);
    try testing.expect(forms.linked);
}

test "what the sample types say of themselves holds: no tag is its position, and the aligned elements are aligned and come last" {
    const shuffled = @typeInfo(sample.Shuffled).@"enum";
    inline for (shuffled.field_values, 0..) |value, position| try testing.expect(value != position);
    try testing.expect(@alignOf(sample.Eight) == 8 and @sizeOf(sample.Eight) > 9);
    try testing.expect(@alignOf(sample.Sixteen) == 16 and @sizeOf(sample.Sixteen) > 9);
    const all = @typeInfo(sample.All).@"struct";
    try testing.expectEqualStrings("eights", all.field_names[all.field_names.len - 1]);
    // `types` holds each type `All` has a field of, and `All`.
    try expect.equal(all.field_types.len + 1, sample.types.len);
}
