//! Generators: values drawn from a `Source`.
//!
//! Every generator is laid out so that smaller choices make simpler values:
//! a choice of 0 gives 0, `false`, the first enum field, the shrink target
//! of a range, the empty list. Shrinking a tape toward zeros and shorter
//! therefore shrinks the values drawn from it, with no shrinker per type.
//! Each call is one span on a recording source, so a whole value can be
//! deleted, zeroed or reordered at once.
//!
//! A number is one choice (two for the widest integers), drawn with
//! `Source.integer`: about one in five is an edge (0, ±1, the type's
//! extremes, powers of two and their neighbours; for floats also ±0,
//! infinities, NaN and the subnormals), the rest spread over magnitudes,
//! small as often as large. The lean is only in the drawing, so an edge
//! shrinks toward its neighbours like any value.
const std = @import("std");
const expect = @import("expect.zig");
const Allocator = std.mem.Allocator;
const Source = @import("Source.zig");
const aegis = @import("aegis");

/// Any value of `T`, shrinking toward 0, the positive side first.
/// Integers up to 128 bits.
pub fn int(s: *Source, comptime T: type) T {
    const info = @typeInfo(T).int;
    if (info.bits == 0) return 0;
    const U = Unsigned(info.bits);
    const mark = s.begin();
    defer s.end(mark);
    const raw: U = if (info.bits <= 64) @intCast(s.integer(std.math.maxInt(U))) else wide: {
        const high = s.integer(std.math.maxInt(Unsigned(info.bits - 64)));
        break :wide (@as(U, @intCast(high)) << 64) | s.integer(std.math.maxInt(u64));
    };
    if (info.signedness == .unsigned) return raw;
    return signed(T, raw);
}

fn Unsigned(comptime bits: u16) type {
    return @Int(.unsigned, bits);
}

/// 0, 1, -1, 2, -2, ...: a smaller choice is a smaller magnitude, the
/// positive one first. The one value left over, the largest, is the type's
/// minimum.
fn signed(comptime T: type, raw: Unsigned(@typeInfo(T).int.bits)) T {
    if (raw == std.math.maxInt(@TypeOf(raw))) return std.math.minInt(T);
    if (comptime @typeInfo(T).int.bits == 1) return 0; // an i1 is 0 or -1, its minimum
    if (raw % 2 == 1) return @intCast((raw >> 1) + 1);
    return -@as(T, @intCast(raw >> 1));
}

/// A value in `[min, max]`, shrinking toward 0 when the range holds it and
/// toward the end nearer 0 otherwise, alternating above and below. Both
/// ends are among its edges. Integers up to 64 bits.
pub fn intRange(s: *Source, comptime T: type, min: T, max: T) T {
    comptime aegis.assert.invariant(@typeInfo(T).int.bits <= 64, "@typeInfo(T).int.bits <= 64");
    aegis.assert.invariant(min <= max, "min <= max");
    if (min == max) return min;
    const mark = s.begin();
    defer s.end(mark);
    const towards: T = if (min <= 0 and 0 <= max) 0 else if (min > 0) min else max;
    const up: u64 = @intCast(@as(i128, max) - towards);
    const down: u64 = @intCast(@as(i128, towards) - min);
    return fromOffset(T, towards, up, down, s.integer(up + down));
}

/// The `offset`-th value from `towards`, alternating above and below while
/// both sides have room, then running out along the longer side.
fn fromOffset(comptime T: type, towards: T, up: u64, down: u64, offset: u64) T {
    const both: u128 = @min(up, down);
    const at: i128 = towards;
    if (offset <= 2 * both) {
        if (offset == 0) return towards;
        const step: i128 = @intCast((offset + 1) / 2);
        return @intCast(if (offset % 2 == 1) at + step else at - step);
    }
    const extra: i128 = @intCast(offset - 2 * both);
    return @intCast(if (up > down) at + @as(i128, @intCast(both)) + extra else at - @as(i128, @intCast(both)) - extra);
}

/// Any value of `T`, shrinking toward 0: an integer, positive first, halved
/// some number of times (so 0.5, 1.25 and the like), or, at the far end of
/// the first choice, one of the values float code most often gets wrong:
/// ±0, ±1, the largest and smallest normals, the subnormals, ±infinity,
/// NaN.
pub fn float(s: *Source, comptime T: type) T {
    const mark = s.begin();
    defer s.end(mark);
    const specials = comptime edgeFloats(T);
    // The integers end where the type's do: an f16's at 65504.
    const exponent = comptime std.math.floatExponentMax(T);
    const wholes: u64 = comptime if (exponent < 63)
        2 * ((1 << (exponent + 1)) - (1 << (exponent - std.math.floatFractionalBits(T))))
    else
        std.math.maxInt(u64) - @as(u64, specials.len);
    const top = wholes + specials.len;
    const choice = s.integer(top);
    if (choice > wholes) return specials[@intCast(top - choice)];
    const whole: T = @floatFromInt(signed(i64, choice));
    const halvings = s.integer(@min(std.math.floatMantissaBits(T), 63));
    return std.math.ldexp(whole, -@as(i32, @intCast(halvings)));
}
/// A finite value in `[min, max]`, shrinking toward 0 when the range holds it
/// and toward the end nearer 0 otherwise: whole steps from there first, then
/// halves, quarters and so on between them. A step is 1, or less in a range
/// shorter than that. Both ends, and the values just inside them, are among its
/// edges. `min` and `max` are finite.
pub fn floatRange(s: *Source, comptime T: type, min: T, max: T) T {
    aegis.assert.invariant(std.math.isFinite(min) and std.math.isFinite(max), "the range's ends are finite");
    aegis.assert.invariant(min <= max, "min <= max");
    if (min == max) return min;
    const mark = s.begin();
    defer s.end(mark);
    const towards: T = if (min <= 0 and 0 <= max) 0 else if (min > 0) min else max;
    // Each is finite: a side lies within one sign.
    const up = max - towards;
    const down = towards - min;
    const rises = down == 0 or (up > 0 and s.below(1) == 0);
    const length = if (rises) up else down;
    const far = if (rises) max else min;
    // The step is a power of two, so many of it that a u64 counts them.
    const exponent = std.math.ilogb(length);
    const step = std.math.ldexp(@as(T, 1), if (exponent < 0) exponent else @max(0, exponent - 62));
    const steps: u64 = @intFromFloat(@floor(length / step)); // safe: below 2^63 by the step's choice
    const choice = s.integer(steps + 2);
    if (choice == steps + 2) return far;
    if (choice == steps + 1) return std.math.nextAfter(T, far, towards);
    const halvings: u6 = @intCast(s.integer(@min(std.math.floatMantissaBits(T), 63))); // safe: at most 63
    const between = s.below((@as(u64, 1) << halvings) - 1);
    const whole: T = @floatFromInt(choice);
    const fraction = std.math.ldexp(@as(T, @floatFromInt(between)), -@as(i32, halvings));
    const offset = (whole + fraction) * step;
    // Rounding, or the part of a step past the last whole one, may pass the end.
    return if (rises) @min(towards + offset, max) else @max(towards - offset, min);
}

pub fn boolean(s: *Source) bool {
    return s.below(1) == 1;
}

/// One of `E`'s named values, the first one simplest.
pub fn enumValue(s: *Source, comptime E: type) E {
    const values = comptime std.enums.values(E);
    if (values.len == 1) return values[0];
    const mark = s.begin();
    defer s.end(mark);
    return values[@intCast(s.below(values.len - 1))];
}

/// One of `items`, the first one simplest. `items` must not be empty.
pub fn oneOf(s: *Source, comptime T: type, items: []const T) T {
    aegis.assert.invariant(items.len > 0, "items.len > 0");
    if (items.len == 1) return items[0];
    const mark = s.begin();
    defer s.end(mark);
    return items[@intCast(s.below(items.len - 1))];
}

/// An index into `weights`, each drawn in proportion to its weight; the
/// first one simplest. The weights must not all be 0.
pub fn weighted(s: *Source, weights: []const u32) usize {
    var total: u64 = 0;
    for (weights) |w| total += w;
    aegis.assert.invariant(total > 0, "total > 0");
    const mark = s.begin();
    defer s.end(mark);
    var at = s.below(total - 1);
    for (weights, 0..) |w, i| {
        if (at < w) return i;
        at -= w;
    }
    unreachable; // unreachable: `at` is below the total of the weights
}

/// A prefix of `out`, of any length, filled with any bytes: a parser's
/// input with no allocator, the shortest simplest.
pub fn bytesInto(s: *Source, out: []u8) []u8 {
    const mark = s.begin();
    defer s.end(mark);
    const len = intRange(s, usize, 0, out.len);
    s.bytes(out[0..len]);
    return out[0..len];
}

/// A parser's input that reaches past what random bytes do: a parser that
/// wants `ESC [ ? 6 2 c` accepts nothing a run of random bytes is, so a
/// property that only runs on accepted input would check nothing. Three
/// times in four, when there are examples, it is one of them (cut to
/// `out.len`) with up to three edits: a byte changed, the tail cut off, or up
/// to eight bytes added; else `bytesInto`. The simplest is the first example
/// whole, so a failure shrinks toward input the parser accepts. Everything
/// it returns is a prefix of `out`.
pub fn mutated(s: *Source, out: []u8, examples: []const []const u8) []u8 {
    const mark = s.begin();
    defer s.end(mark);
    if (examples.len == 0 or weighted(s, &.{ 3, 1 }) == 1) return bytesInto(s, out);
    const example = oneOf(s, []const u8, examples);
    const len = @min(example.len, out.len);
    @memcpy(out[0..len], example[0..len]);
    var end = len;
    var edits = intRange(s, u8, 0, 3);
    while (edits > 0) : (edits -= 1) {
        const edit = s.begin();
        defer s.end(edit);
        switch (weighted(s, &.{ 4, 1, 1 })) {
            0 => if (end > 0) {
                out[intRange(s, usize, 0, end - 1)] = int(s, u8);
            },
            1 => end = intRange(s, usize, 0, end),
            else => {
                const add = intRange(s, usize, 0, @min(8, out.len - end));
                s.bytes(out[end..][0..add]);
                end += add;
            },
        }
    }
    return out[0..end];
}

pub const SliceOptions = struct {
    min_len: usize = 0,
    max_len: usize = std.math.maxInt(usize),
    /// The mean length above `min_len`, before `max_len` cuts it.
    average: u32 = 8,
};

/// A list of `elem` draws. Each element and the choice to draw it are one
/// span, so the shrinker deletes elements whole.
pub fn slice(
    s: *Source,
    comptime T: type,
    comptime elem: fn (*Source) T,
    gpa: Allocator,
    options: SliceOptions,
) error{OutOfMemory}![]T {
    aegis.assert.invariant(options.min_len <= options.max_len, "options.min_len <= options.max_len");
    var list: std.ArrayList(T) = .empty;
    errdefer list.deinit(gpa);
    const mark = s.begin();
    defer s.end(mark);
    while (list.items.len < options.max_len) {
        const item = s.begin();
        defer s.end(item);
        if (list.items.len >= options.min_len and !s.more(options.average)) break;
        try list.append(gpa, elem(s));
    }
    return list.toOwnedSlice(gpa);
}

pub const StringOptions = struct {
    kind: Kind = .utf8,
    /// In characters for `.ascii` and `.utf8`, in bytes for `.bytes`.
    min_len: usize = 0,
    max_len: usize = std.math.maxInt(usize),
    average: u32 = 8,

    pub const Kind = enum {
        /// Code points 0 to 127, the simplest being '0'.
        ascii,
        /// Valid UTF-8, mostly ASCII, sometimes beyond: the rest of the
        /// Basic Multilingual Plane and the planes above it, never a
        /// surrogate.
        utf8,
        /// Any bytes.
        bytes,
    };
};

/// Text of the kind asked for.
pub fn string(s: *Source, gpa: Allocator, options: StringOptions) error{OutOfMemory}![]u8 {
    aegis.assert.invariant(options.min_len <= options.max_len, "options.min_len <= options.max_len");
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    const mark = s.begin();
    defer s.end(mark);
    var len: usize = 0;
    while (len < options.max_len) : (len += 1) {
        const item = s.begin();
        defer s.end(item);
        if (len >= options.min_len and !s.more(options.average)) break;
        switch (options.kind) {
            .bytes => try out.append(gpa, @intCast(s.below(255))),
            .ascii => try out.append(gpa, ascii(s)),
            .utf8 => {
                var buffer: [4]u8 = undefined;
                try out.appendSlice(gpa, encode(codePoint(s), &buffer));
            },
        }
    }
    return out.toOwnedSlice(gpa);
}

/// A code point below 128, the simplest being '0'.
fn ascii(s: *Source) u8 {
    return @intCast((s.below(127) + '0') % 128);
}

/// `c` as UTF-8, in `buffer`. `c` is a scalar value, as `codePoint` draws
/// one: no surrogate, nothing past U+10FFFF, which leaves `std.unicode`'s
/// encoder nothing to refuse.
fn encode(c: u21, buffer: *[4]u8) []const u8 {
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

test "encode writes each scalar value as std.unicode does" {
    for ([_]u21{ 0, 0x7f, 0x80, 0x7ff, 0x800, 0xd7ff, 0xe000, 0xfffd, 0xffff, 0x10000, 0x10ffff }) |c| {
        var ours: [4]u8 = undefined;
        var theirs: [4]u8 = undefined;
        const n = try std.unicode.utf8Encode(c, &theirs);
        try expect.equalSlices(u8, theirs[0..n], encode(c, &ours));
    }
}

fn codePoint(s: *Source) u21 {
    const mode = s.below(7);
    if (mode < 5) return ascii(s);
    if (mode == 5) {
        // U+0080 to U+FFFF without the surrogates.
        const c: u21 = @intCast(0x80 + s.below(0xffff - 0x80 - 0x800));
        return if (c >= 0xd800) c + 0x800 else c;
    }
    return @intCast(0x10000 + s.below(0x10ffff - 0x10000));
}

/// Any value of `T` by reflection: integers, floats, booleans, enums,
/// optionals (null simplest), arrays, vectors, structs, tagged unions, and
/// slices and single pointers, allocated from `gpa` with the alignment and
/// the sentinel their types name. Collections grow shorter as values nest
/// deeper, and an optional pointer is null once they nest deepest, so a
/// type that recurs through either ends.
pub fn any(s: *Source, comptime T: type, gpa: Allocator) error{OutOfMemory}!T {
    switch (@typeInfo(T)) {
        .void => return {},
        .bool => return boolean(s),
        .int => return int(s, T),
        .float => return float(s, T),
        .@"enum" => return enumValue(s, T),
        .optional => |o| {
            if (comptime singlePointer(o.child)) if (s.depth >= deepest) return null;
            const mark = s.begin();
            defer s.end(mark);
            if (s.below(1) == 0) return null;
            return try any(s, o.child, gpa);
        },
        .array => |a| {
            var out: T = undefined;
            const mark = s.begin();
            defer s.end(mark);
            for (&out) |*item| item.* = try any(s, a.child, gpa);
            // `undefined` writes no sentinel, and the loop stops before it.
            if (comptime a.sentinel()) |sentinel| out[a.len] = sentinel;
            return out;
        },
        .vector => |v| {
            var out: [v.len]v.child = undefined;
            const mark = s.begin();
            defer s.end(mark);
            for (&out) |*item| item.* = try any(s, v.child, gpa);
            return out;
        },
        .@"struct" => |st| {
            var out: T = undefined;
            const mark = s.begin();
            defer s.end(mark);
            inline for (st.field_names, st.field_types) |name, F| @field(out, name) = try any(s, F, gpa);
            return out;
        },
        .@"union" => |u| {
            comptime aegis.assert.invariant(u.tag_type != null, "u.tag_type != null");
            const mark = s.begin();
            defer s.end(mark);
            switch (enumValue(s, u.tag_type.?)) {
                inline else => |tag| return @unionInit(T, @tagName(tag), try any(s, @FieldType(T, @tagName(tag)), gpa)),
            }
        },
        .pointer => |p| switch (p.size) {
            .slice => return anySlice(s, T, p, gpa),
            .one => {
                const out = try gpa.alignedCreate(p.child, comptime alignmentOf(p));
                errdefer gpa.destroy(out);
                out.* = try any(s, p.child, gpa);
                return out;
            },
            .many, .c => @compileError("any draws slices and single pointers, not a pointer to a number of items its type does not give: " ++ @typeName(T)),
        },
        else => @compileError("any cannot draw " ++ @typeName(T)),
    }
}

/// How many spans deep a value may lie before its lists are empty and its
/// optional pointers null.
const deepest = 24;

fn singlePointer(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .pointer => |p| p.size == .one,
        else => false,
    };
}

/// The alignment a pointer type names, or null when it names none and its
/// element's own holds.
fn alignmentOf(comptime p: std.lang.Type.Pointer) ?std.mem.Alignment {
    return if (p.attrs.@"align") |bytes| .fromByteUnits(bytes) else null;
}

fn anySlice(s: *Source, comptime T: type, comptime p: std.lang.Type.Pointer, gpa: Allocator) error{OutOfMemory}!T {
    const Elem = p.child;
    var list: std.ArrayList(Elem) = .empty;
    defer list.deinit(gpa);
    const mark = s.begin();
    defer s.end(mark);
    // Deeper values get shorter lists: 8 on average at the top, none
    // past `deepest` open spans.
    const average: u32 = if (s.depth >= deepest) 0 else @as(u32, 8) >> @intCast(s.depth / 6);
    while (true) {
        const item = s.begin();
        defer s.end(item);
        if (!s.more(average)) break;
        try list.append(gpa, if (Elem == u8) @intCast(s.below(255)) else try any(s, Elem, gpa));
    }
    if (comptime p.sentinel() == null and p.attrs.@"align" == null) return list.toOwnedSlice(gpa);
    const out = try gpa.allocWithOptions(Elem, list.items.len, comptime alignmentOf(p), comptime p.sentinel());
    @memcpy(out, list.items);
    return out;
}

/// `any` for a struct, the fields `with` names drawn by the test's own
/// functions, each `fn (*Source) F` or `fn (*Source, Allocator) !F`, and the rest
/// as `any` draws them:
///
///     const user = try gen.anyWith(s, User, gpa, .{ .age = age });
///
/// A field of a field is reached by a function that calls `anyWith` again.
pub fn anyWith(s: *Source, comptime T: type, gpa: Allocator, comptime with: anytype) WithErrors(with)!T {
    const With = @TypeOf(with);
    comptime for (@typeInfo(With).@"struct".field_names) |name| {
        if (!@hasField(T, name)) @compileError("anyWith: " ++ @typeName(T) ++ " has no field " ++ name);
    };
    const st = @typeInfo(T).@"struct";
    var out: T = undefined;
    const mark = s.begin();
    defer s.end(mark);
    inline for (st.field_names, st.field_types) |name, F| {
        @field(out, name) = if (comptime @hasField(With, name)) try part(s, @field(with, name), gpa) else try any(s, F, gpa);
    }
    return out;
}

fn WithErrors(comptime with: anytype) type {
    var Errors = error{OutOfMemory};
    for (@typeInfo(@TypeOf(with)).@"struct".field_names) |name| Errors = Errors || Part(@field(with, name)).Error;
    return Errors;
}

/// What a function that draws a part of a value gives: `Value`, or one of
/// `Error`. The function is `fn (*Source) T` or `fn (*Source, Allocator) !T`.
fn Part(comptime draw: anytype) type {
    const Return = @typeInfo(@TypeOf(draw)).@"fn".return_type.?;
    return switch (@typeInfo(Return)) {
        .error_union => |e| struct {
            const Value = e.payload;
            const Error = e.error_set;
        },
        else => struct {
            const Value = Return;
            const Error = error{};
        },
    };
}

fn part(s: *Source, comptime draw: anytype, gpa: Allocator) Part(draw).Error!Part(draw).Value {
    return if (comptime @typeInfo(@TypeOf(draw)).@"fn".param_types.len == 2) draw(s, gpa) else draw(s);
}

/// `slice` for elements that allocate: a list of lists, or of strings. `elem`
/// is `fn (*Source, Allocator) !T`. What an element allocated is let go with
/// `gpa`, an arena as `Case.gpa` is: a list that fails part way frees only itself.
pub fn sliceAlloc(
    s: *Source,
    comptime elem: anytype,
    gpa: Allocator,
    options: SliceOptions,
) (error{OutOfMemory} || Part(elem).Error)![]Part(elem).Value {
    aegis.assert.invariant(options.min_len <= options.max_len, "options.min_len <= options.max_len");
    var list: std.ArrayList(Part(elem).Value) = .empty;
    errdefer list.deinit(gpa);
    const mark = s.begin();
    defer s.end(mark);
    while (list.items.len < options.max_len) {
        const item = s.begin();
        defer s.end(item);
        if (list.items.len >= options.min_len and !s.more(options.average)) break;
        try list.append(gpa, try part(s, elem, gpa));
    }
    return list.toOwnedSlice(gpa);
}

/// The map `map` gives: std's, in the order its keys were drawn.
pub fn Map(comptime K: type, comptime V: type) type {
    return if (K == []const u8 or K == []u8) std.array_hash_map.String(V) else std.array_hash_map.Auto(K, V);
}

/// Why a collection of distinct values was not drawn, besides an error of its
/// parts' own: its draws repeated until it could not be `min_len` long.
pub const DistinctError = error{ OutOfMemory, Unsatisfiable };

/// How many draws in a row may repeat a value the collection holds before it
/// is taken to hold all it can.
const most_repeats = 100;

/// A list of distinct values, in the order they were drawn. `elem` is
/// `fn (*Source) T` or `fn (*Source, Allocator) !T`, and `T` a string or a type
/// `std.array_hash_map.Auto` takes as a key. A draw that repeats one is left
/// out, so the values stay distinct however the tape is edited.
pub fn distinct(
    s: *Source,
    comptime elem: anytype,
    gpa: Allocator,
    options: SliceOptions,
) (DistinctError || Part(elem).Error)![]Part(elem).Value {
    var held = try map(s, elem, nothing, gpa, options);
    defer held.deinit(gpa);
    const out = try gpa.alloc(Part(elem).Value, held.count());
    // safe: a key of the type `[]u8` was put in the map as one; the map alone calls its bytes constant.
    for (out, held.keys()) |*value, key| value.* = if (comptime Part(elem).Value == []u8) @constCast(key) else key;
    return out;
}

fn nothing(_: *Source) void {}

/// A map with distinct keys, `options` its size. `key` and `value` are
/// `fn (*Source) T` or `fn (*Source, Allocator) !T`; a key is a string or a type
/// `std.array_hash_map.Auto` takes. An entry whose key repeats one is left out,
/// its value not drawn, so the keys stay distinct however the tape is edited.
pub fn map(
    s: *Source,
    comptime key: anytype,
    comptime value: anytype,
    gpa: Allocator,
    options: SliceOptions,
) (DistinctError || Part(key).Error || Part(value).Error)!Map(Part(key).Value, Part(value).Value) {
    aegis.assert.invariant(options.min_len <= options.max_len, "options.min_len <= options.max_len");
    var out: Map(Part(key).Value, Part(value).Value) = .empty;
    errdefer out.deinit(gpa);
    const mark = s.begin();
    defer s.end(mark);
    var repeats: u32 = 0;
    while (out.count() < options.max_len) {
        const item = s.begin();
        defer s.end(item);
        if (out.count() >= options.min_len and !s.more(options.average)) break;
        const k = try part(s, key, gpa);
        if (out.contains(k)) {
            repeats += 1;
            if (repeats < most_repeats) continue;
            if (out.count() < options.min_len) return error.Unsatisfiable;
            break;
        }
        repeats = 0;
        try out.put(gpa, k, try part(s, value, gpa));
    }
    return out;
}

/// Puts `items` in any order, in place, the order they came in simplest.
/// Every tape gives a permutation: no item is lost or repeated by shrinking.
pub fn shuffle(s: *Source, comptime T: type, items: []T) void {
    if (items.len < 2) return;
    const mark = s.begin();
    defer s.end(mark);
    for (0..items.len - 1) |i| std.mem.swap(T, &items[i], &items[i + s.belowIndex(items.len - 1 - i)]);
}

/// Some of `items`, in the order they came in, each in or out by a choice of
/// its own; none of them simplest.
pub fn subset(s: *Source, comptime T: type, items: []const T, gpa: Allocator) error{OutOfMemory}![]T {
    var out: std.ArrayList(T) = .empty;
    errdefer out.deinit(gpa);
    const mark = s.begin();
    defer s.end(mark);
    for (items) |item| if (boolean(s)) try out.append(gpa, item);
    return out.toOwnedSlice(gpa);
}

/// A string of characters of `alphabet`, which is UTF-8 and not empty; its first
/// character is the simplest. The lengths of `options` are in characters.
pub fn stringOf(s: *Source, alphabet: []const u8, gpa: Allocator, options: SliceOptions) error{OutOfMemory}![]u8 {
    aegis.assert.invariant(options.min_len <= options.max_len, "options.min_len <= options.max_len");
    aegis.assert.invariant(alphabet.len > 0 and std.unicode.utf8ValidateSlice(alphabet), "the alphabet is UTF-8 and not empty");
    var count: usize = 0;
    for (alphabet) |byte| count += @intFromBool(!continues(byte));
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    const mark = s.begin();
    defer s.end(mark);
    var len: usize = 0;
    while (len < options.max_len) : (len += 1) {
        const item = s.begin();
        defer s.end(item);
        if (len >= options.min_len and !s.more(options.average)) break;
        try out.appendSlice(gpa, character(alphabet, s.belowIndex(count - 1)));
    }
    return out.toOwnedSlice(gpa);
}

/// Whether `byte` goes on with a character of UTF-8 begun before it.
fn continues(byte: u8) bool {
    return (byte & 0xc0) == 0x80;
}

/// The `index`th character of `text`, valid UTF-8 with more than `index` of them.
fn character(text: []const u8, index: usize) []const u8 {
    var start: usize = 0;
    for (0..index) |_| {
        start += 1;
        while (continues(text[start])) start += 1;
    }
    var end = start + 1;
    while (end < text.len and continues(text[end])) end += 1;
    return text[start..end];
}

/// A `draw` that `keep` accepts, trying `tries` times; each rejected try
/// stays on the tape as a span the shrinker may delete.
pub fn filter(
    s: *Source,
    comptime T: type,
    comptime draw: fn (*Source) T,
    comptime keep: fn (T) bool,
    tries: u32,
) error{Unsatisfiable}!T {
    for (0..tries) |_| {
        const mark = s.begin();
        const value = draw(s);
        s.end(mark);
        if (keep(value)) return value;
    }
    return error.Unsatisfiable;
}

fn edgeFloats(comptime T: type) []const T {
    const inf = std.math.inf(T);
    const max = std.math.floatMax(T);
    const normal = std.math.floatMin(T);
    const tiny = std.math.floatTrueMin(T);
    const out = [_]T{ std.math.nan(T), inf, -inf, max, -max, -0.0, normal, -normal, tiny, -tiny, std.math.floatEps(T), normal / 2 };
    return &out;
}

test "signed values come positive first, and every value comes from one choice" {
    var got: [5]i8 = undefined;
    for (&got, 0..) |*g, raw| g.* = signed(i8, @intCast(raw));
    try expect.equalSlices(i8, &.{ 0, 1, -1, 2, -2 }, &got);
    var seen: [256]bool = @splat(false);
    for (0..256) |raw| {
        const v = signed(i8, @intCast(raw));
        seen[@as(u8, @bitCast(v))] = true;
    }
    for (seen) |s| try std.testing.expect(s);
}

test "every type of integer and float is drawn, its largest and its edges among the choices" {
    try expect.equal(@as(i1, 0), signed(i1, 0));
    try expect.equal(@as(i1, -1), signed(i1, 1));
    inline for (.{ f16, f32, f64, f80, f128, c_longdouble }) |T| {
        // The third integer, -1, halved twice; then NaN, the last choice.
        const edges = comptime edgeFloats(T);
        const last: u64 = if (T == f16) 2 * 65504 + edges.len else std.math.maxInt(u64);
        var s: Source = try .init(std.testing.allocator, .{ .replay = &.{ 2, 2, last } });
        defer s.deinit();
        try std.testing.expect(float(&s, T) == -0.25);
        try std.testing.expect(std.math.isNan(float(&s, T)));
        try expect.equal(@as(i1, 0), int(&s, i1));
    }
    var s: Source = try .init(std.testing.allocator, .{ .replay = &.{ 2 * 65504 - 1, 0 } });
    defer s.deinit();
    try std.testing.expect(float(&s, f16) == std.math.floatMax(f16));
}

test "a zero tape draws the simplest value of every kind" {
    var s: Source = try .init(std.testing.allocator, .{ .replay = &.{} });
    defer s.deinit();
    try expect.equal(@as(u32, 0), int(&s, u32));
    try expect.equal(@as(i64, 0), int(&s, i64));
    try expect.equal(@as(i8, 0), intRange(&s, i8, -5, 5));
    try expect.equal(@as(i8, 3), intRange(&s, i8, 3, 9));
    try expect.equal(@as(i8, -3), intRange(&s, i8, -9, -3));
    try expect.equal(@as(f64, 0), float(&s, f64));
    try std.testing.expect(!boolean(&s));
    try expect.equal(Color.red, enumValue(&s, Color));
    const list = try slice(&s, u8, struct {
        fn f(src: *Source) u8 {
            return int(src, u8);
        }
    }.f, std.testing.allocator, .{});
    defer std.testing.allocator.free(list);
    try expect.equal(@as(usize, 0), list.len);
    const text = try string(&s, std.testing.allocator, .{ .min_len = 2 });
    defer std.testing.allocator.free(text);
    try std.testing.expectEqualStrings("00", text);
    const Value = struct { a: u8, b: ?u16, c: [2]bool, d: union(enum) { x: u8, y: void } };
    const v = try any(&s, Value, std.testing.allocator);
    try expect.equal(Value{ .a = 0, .b = null, .c = .{ false, false }, .d = .{ .x = 0 } }, v);
}

test "any draws slices of every element type, lists shorter the deeper they lie" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const Row = struct { id: u8, tags: []const u8 };
    const Value = struct { names: []const []const u8, rows: []const Row, nested: []const []const []const u16 };
    var longest: usize = 0;
    var seed: u64 = 0;
    while (seed < 64) : (seed += 1) {
        var s: Source = try .init(std.testing.allocator, .{ .prng = seed });
        defer s.deinit();
        const v = try any(&s, Value, arena.allocator());
        longest = @max(longest, v.names.len, v.rows.len, v.nested.len);
    }
    try std.testing.expect(longest > 0);
}

test "any draws arrays and slices with their sentinels written, slices as aligned as their types say, and what single pointers point to" {
    const Node = struct { value: u16, next: ?*const @This() };
    const Value = struct {
        name: [7:0]u8,
        marks: [2:0xffff]u16,
        text: [:0]const u8,
        words: [:9]const u32,
        block: []align(16) const u8,
        padded: [:0]align(32) const u8,
        one: *const u24,
        two: *const *const Color,
        wide: *align(64) const u8,
        chain: ?*const Node,
    };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var zero: Source = try .init(std.testing.allocator, .{ .replay = &.{} });
    defer zero.deinit();
    const simplest = try any(&zero, Value, arena.allocator());
    try expect.wellFormed(simplest);
    try expect.equal(@as(u24, 0), simplest.one.*);
    try expect.equal(Color.red, simplest.two.*.*);
    try std.testing.expect(simplest.chain == null);
    var longest: usize = 0;
    var linked: usize = 0;
    for (0..64) |seed| {
        var s: Source = try .init(std.testing.allocator, .{ .prng = seed });
        defer s.deinit();
        const v = try any(&s, Value, arena.allocator());
        try expect.wellFormed(v);
        longest = @max(longest, v.block.len);
        var length: usize = 0;
        var at = v.chain;
        while (at) |node| : (at = node.next) length += 1;
        linked = @max(linked, length);
    }
    try std.testing.expect(longest > 0);
    try std.testing.expect(linked > 1);
    // A type that recurs through a slice ends too, from a source that keeps
    // no tape as from one that does.
    const Tree = struct { children: []const @This() };
    for (0..4) |seed| {
        var s: Source = try .init(std.testing.allocator, .{ .prng = seed });
        defer s.deinit();
        var trees: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer trees.deinit();
        _ = try any(&s, Tree, trees.allocator());
        try expect.equal(@as(u16, 0), s.depth);
    }
}

test "an optional pointer ends a recursive type however the choices fall" {
    const Node = struct { next: ?*const @This() };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    // Every choice says to go on, far past where the values must end.
    const onward: [256]u64 = @splat(1);
    var s: Source = try .initRecording(std.testing.allocator, .{ .replay = &onward }, .{ .max_choices = onward.len });
    defer s.deinit();
    var at: ?*const Node = (try any(&s, Node, arena.allocator())).next;
    var length: usize = 0;
    while (at) |node| : (at = node.next) length += 1;
    try std.testing.expect(length > 1 and length < deepest);
}

test "a range's values alternate around its target, then run along the longer side" {
    var got: [9]i8 = undefined;
    for (&got, 0..) |*g, i| g.* = fromOffset(i8, 0, 2, 6, i);
    try expect.equalSlices(i8, &.{ 0, 1, -1, 2, -2, -3, -4, -5, -6 }, &got);
    try expect.equal(@as(u8, 250), fromOffset(u8, 0, 255, 0, 250));
}

test "floats: halves of integers, and the specials at the far end" {
    var s: Source = try .init(std.testing.allocator, .{ .replay = &.{ 3, 1, std.math.maxInt(u64), std.math.maxInt(u64) - 1 } });
    defer s.deinit();
    try expect.equal(@as(f64, 1.0), float(&s, f64));
    try std.testing.expect(std.math.isNan(float(&s, f64)));
    try std.testing.expect(std.math.isPositiveInf(float(&s, f64)));
}

test "a 128-bit integer is two choices and covers its range" {
    var s: Source = try .init(std.testing.allocator, .{ .replay = &.{ std.math.maxInt(u64), std.math.maxInt(u64) } });
    defer s.deinit();
    try expect.equal(@as(u128, std.math.maxInt(u128)), int(&s, u128));
}

const Color = enum { red, green, blue };

test "bytes into a buffer and mutated examples are prefixes of it, the simplest empty and the first example" {
    var buffer: [16]u8 = undefined;
    const examples: []const []const u8 = &.{ "\x1b[?62c", "\x1b[0n" };
    var zero: Source = try .init(std.testing.allocator, .{ .replay = &.{} });
    defer zero.deinit();
    try expect.equal(@as(usize, 0), bytesInto(&zero, &buffer).len);
    try std.testing.expectEqualStrings(examples[0], mutated(&zero, &buffer, examples));
    var short: [3]u8 = undefined;
    try std.testing.expectEqualStrings(examples[0][0..3], mutated(&zero, &short, examples));
    var seeded: Source = try .init(std.testing.allocator, .{ .prng = 7 });
    defer seeded.deinit();
    var changed = false;
    for (0..512) |_| {
        const got = mutated(&seeded, &buffer, examples);
        try std.testing.expect(got.ptr == &buffer and got.len <= buffer.len);
        if (!std.mem.eql(u8, got, examples[0]) and !std.mem.eql(u8, got, examples[1])) changed = true;
        try std.testing.expect(bytesInto(&seeded, &short).len <= short.len);
    }
    try std.testing.expect(changed);
}
