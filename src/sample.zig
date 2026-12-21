//! Sample types for code that takes any type apart: a serializer, a layout,
//! a clone, a hash, an equality. Between them their fields are of every kind
//! such code has a case for, each in the shape a wrong case gets wrong:
//! widths that are not whole bytes, tags that are not their positions,
//! sentinels that are not 0, elements aligned to more than what stands
//! before them, null beside empty.
//!
//! A test draws values with `gen.any`, puts them through the code and
//! compares. `types` lists the types, each on its own, so that each is the
//! last thing in its value once, and `All` has a field of each:
//!
//!     fn copies(comptime T: type) fn (void, *Case) anyerror!void {
//!         return struct {
//!             fn body(_: void, c: *Case) !void {
//!                 const value = try gen.any(c.source, T, c.gpa);
//!                 const copy = try clone(T, c.gpa, value);
//!                 try expect.wellFormed(copy);
//!                 try expect.equalDeep(value, copy);
//!             }
//!         }.body;
//!     }
//!
//!     test "a clone equals its original, whatever its type" {
//!         inline for (sample.types) |T| try check(testing.allocator, {}, copies(T), .{ .fuzz = false });
//!     }
//!
//! (The fuzzer takes one property a test: give it `copies(sample.All)` in a
//! test of its own.) `expect.wellFormed` is for the sentinels and the
//! alignments, which an equality of elements does not see. Code that has no
//! case for a kind (a layout with no single pointers, a format with no null)
//! takes the types it does have cases for.
//!
//! There are no floats: a NaN is not equal to itself, so a float's round
//! trip is compared bit by bit, by a test of its own (`gen.float` draws one).

/// Each type `All` has a field of, then `All`.
pub const types = [_]type{ Integers, WideIntegers, Enums, Choice, Terminated, Slices, Optionals, Pointers, Overaligned, Sixteens, Eights, All };

/// Integers of widths that fill no whole number of bytes, or a number of
/// bytes no machine integer has, up to 64 bits.
pub const Integers = struct {
    bit: u1,
    three: i3,
    seven: u7,
    nine: i9,
    twelve: u12,
    seventeen: i17,
    twenty_four: u24,
    thirty_three: i33,
    forty: u40,
    sixty_three: i63,
};

/// Integers past 64 bits, which many formats have no room for.
pub const WideIntegers = struct {
    sixty_five: u65,
    hundred: i100,
    whole: u128,
};

/// No value is its field's position. Three are another field's, so code that
/// takes one for the other goes on with the wrong field, and the last is
/// past every position.
pub const Shuffled = enum(u8) { first = 2, second = 0, third = 1, far = 200 };

/// Values on both sides of 0, at the ends of a tag of an odd width.
pub const Signed = enum(i5) { rest = 0, low = -16, high = 15 };

pub const Enums = struct {
    shuffled: Shuffled,
    signed: Signed,
};

/// A tagged union whose payloads differ in size and kind from the one at the
/// position its tag's value names.
pub const Choice = union(Shuffled) {
    first: []const u8,
    second: u64,
    third: void,
    far: [3]u8,
};

/// Arrays and slices with a sentinel, 0 and not.
pub const Terminated = struct {
    name: [7:0]u8,
    marks: [2:0xffff]u16,
    text: [:0]const u8,
    words: [:0xffff]const u16,
};

/// A struct of one optional: a row that is all null is still a row.
pub const Row = struct { only: ?[]const u8 };

/// Slices, each of which may be empty, of elements that are bytes, integers
/// wider in memory than their bits, slices and structs.
pub const Slices = struct {
    bytes: []const u8,
    numbers: []const u24,
    lists: []const []const u16,
    rows: []const Row,
};

/// Optionals of what has an empty or a zero value of its own, to be told
/// apart from null.
pub const Optionals = struct {
    flag: ?bool,
    number: ?u24,
    text: ?[]const u8,
    choice: ?Choice,
    row: ?Row,
};

/// Single pointers: to a value, to a slice, to a pointer, to an array that
/// has a sentinel, and to more of the same type.
pub const Pointers = struct {
    number: *const u24,
    text: *const []const u8,
    twice: *const *const Shuffled,
    name: *const [3:0]u8,
    next: ?*const Pointers,
};

/// A slice aligned to more than its elements are.
pub const Overaligned = struct {
    odd: u8,
    bytes: []align(16) const u8,
};

/// Aligned to 8 on every target, with bytes of padding, which hold nothing
/// to be compared, hashed or written out.
pub const Eight = struct {
    value: u64 align(8),
    small: u8,
};

/// As `Eight`, aligned to 16.
pub const Sixteen = struct {
    value: u64 align(16),
    small: u8,
};

/// A slice of elements aligned to 16, the last thing in the value: where it
/// is empty, nothing follows the room its elements' alignment asks for.
pub const Sixteens = struct {
    odd: u8,
    items: []const Sixteen,
};

/// As `Sixteens`, its elements aligned to 8.
pub const Eights = struct {
    odd: u8,
    items: []const Eight,
};

/// One of each of the others, the slice of aligned elements last.
pub const All = struct {
    integers: Integers,
    wide_integers: WideIntegers,
    enums: Enums,
    choice: Choice,
    terminated: Terminated,
    slices: Slices,
    optionals: Optionals,
    pointers: Pointers,
    overaligned: Overaligned,
    sixteens: Sixteens,
    eights: Eights,
};
