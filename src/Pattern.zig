//! A text's shape, written as a small part of the usual regular expressions, to
//! draw texts of (`gen.pattern`) and to find them again (`snapshot.Vary`).
//!
//! - A character stands for itself; `\` before a mark (`\.`, `\[`, `\\`) makes it
//!   one, and `\n`, `\t` and `\r` are those characters.
//! - `[a-z_]` is one of the characters named, `[^a-z]` any other but a line's
//!   end, `.` any but a line's end. `\d`, `\w` and `\s` are digits, `[a-zA-Z0-9_]`
//!   and ASCII's spaces, in a class or outside one; `\D`, `\W` and `\S`, outside
//!   one, the others.
//! - `(ab|cd)` is a group and its alternatives; `(?:...)` is the same.
//! - `?`, `{3}` and `{2,5}` repeat what they follow so many times; `*` and `+`
//!   are `{0,64}` and `{1,64}`.
//!
//! There is nothing else: no anchor, since a pattern is a whole text; no
//! lookaround, back-reference, lazy repeat or flag; no `{2,}`, since every pattern
//! has a longest text, of 4096 bytes at most. One that says something else does
//! not compile. Texts are UTF-8 and classes are over its characters; a negated
//! class and `.` draw printable ASCII.
//!
//! Matching keeps the set of places a text can have been read to and never goes
//! back, so what it costs is bounded by the pattern and its longest text.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Source = @import("Source.zig");
const utf8 = @import("utf8.zig");
const expect = @import("expect.zig");

const Pattern = @This();

/// Private: what the pattern says.
root: Node,
/// The bytes of its longest text.
longest: usize,

/// The longest text a pattern may have, in bytes.
pub const max_longest = 4096;
/// What `*` and `+` repeat at most.
const most_repeats = 64;
/// How deep groups may nest.
const deepest = 16;

const Node = union(enum) {
    set: Set,
    sequence: []const Node,
    choice: []const Node,
    repeat: struct { of: *const Node, times: Times },

    fn longest(n: Node) usize {
        switch (n) {
            .set => |set| {
                if (set.negated) return 4;
                var most: usize = 0;
                for (set.ranges) |range| {
                    var buffer: [4]u8 = undefined;
                    most = @max(most, utf8.encode(range.last, &buffer).len);
                }
                return most;
            },
            .sequence => |parts| {
                var sum: usize = 0;
                for (parts) |part| sum +|= part.longest();
                return sum;
            },
            .choice => |options| {
                var most: usize = 0;
                for (options) |option| most = @max(most, option.longest());
                return most;
            },
            .repeat => |r| return r.of.longest() *| r.times.max,
        }
    }
};

/// How often a repeat repeats, at least and at most.
const Times = struct { min: u16, max: u16 };

const Range = struct { first: u21, last: u21 };

/// Characters: those of `ranges`, or with `negated` every other but a line's end.
const Set = struct {
    ranges: []const Range,
    negated: bool = false,
    /// What is drawn, the simplest first.
    draws: []const Range,

    fn has(set: Set, scalar: u21) bool {
        if (set.negated and (scalar == '\n' or scalar == '\r')) return false;
        const named = for (set.ranges) |range| {
            if (range.first <= scalar and scalar <= range.last) break true;
        } else false;
        return named != set.negated;
    }

    fn draw(set: Set, s: *Source) u21 {
        var count: u64 = 0;
        for (set.draws) |range| count += width(range);
        var at = s.below(count - 1);
        for (set.draws) |range| {
            if (at < width(range)) return range.first + @as(u21, @intCast(at)); // safe: below the range's width
            at -= width(range);
        }
        unreachable; // unreachable: `at` is below the sum of the widths
    }

    fn width(range: Range) u64 {
        return @as(u64, range.last - range.first) + 1;
    }
};

/// The pattern `text` says. One that is none does not compile: the error names
/// the column and what is wrong there.
pub fn compile(comptime text: []const u8) Pattern {
    return comptime blk: {
        @setEvalBranchQuota(20_000 + 2_000 * text.len);
        var parser: Parser = .{ .text = text };
        const pattern = parser.whole() catch @compileError(std.fmt.comptimePrint("the pattern \"{s}\", column {d}: {s}", .{ text, parser.at + 1, parser.why }));
        break :blk pattern;
    };
}

/// A text of the pattern. Each alternative, repeat and character is a choice,
/// and zeros give the first alternative, the fewest repeats and the first
/// character each class names.
pub fn draw(p: Pattern, s: *Source, gpa: Allocator) error{OutOfMemory}![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try write(&p.root, s, gpa, &out);
    return out.toOwnedSlice(gpa);
}

fn write(node: *const Node, s: *Source, gpa: Allocator, out: *std.ArrayList(u8)) error{OutOfMemory}!void {
    const mark = s.begin();
    defer s.end(mark);
    switch (node.*) {
        .set => |set| {
            var buffer: [4]u8 = undefined;
            try out.appendSlice(gpa, utf8.encode(set.draw(s), &buffer));
        },
        .sequence => |parts| for (parts) |*part| try write(part, s, gpa, out),
        .choice => |options| try write(&options[s.belowIndex(options.len - 1)], s, gpa, out),
        .repeat => |r| {
            const average = @min(8, r.times.max - r.times.min);
            for (0..r.times.max) |count| {
                const item = s.begin();
                defer s.end(item);
                if (count >= r.times.min and !s.more(average)) break;
                try write(r.of, s, gpa, out);
            }
        },
    }
}

/// Whether the whole of `text` is one of the pattern's.
pub fn matches(p: Pattern, text: []const u8) bool {
    if (text.len > p.longest) return false;
    return step(&p.root, text, start()).isSet(text.len);
}

/// The length of the longest text of the pattern that `text` begins with; null
/// when it begins with none. The empty text counts, where the pattern has it.
pub fn prefix(p: Pattern, text: []const u8) ?usize {
    return step(&p.root, text[0..@min(text.len, p.longest)], start()).findLastSet();
}

/// The places of a text that have been read to.
const Places = std.bit_set.Static(max_longest + 1);

fn start() Places {
    var places: Places = .empty;
    places.set(0);
    return places;
}

/// Where `node`'s texts end when they begin at any of `from`.
fn step(node: *const Node, text: []const u8, from: Places) Places {
    switch (node.*) {
        .set => |set| {
            var to: Places = .empty;
            var it = from.iterator(.{});
            while (it.next()) |at| {
                const character = utf8.first(text[at..]) orelse continue;
                if (set.has(character.scalar)) to.set(at + character.len);
            }
            return to;
        },
        .sequence => |parts| {
            var at = from;
            for (parts) |*part| at = step(part, text, at);
            return at;
        },
        .choice => |options| {
            var to: Places = .empty;
            for (options) |*option| to.setUnion(step(option, text, from));
            return to;
        },
        .repeat => |r| {
            var to: Places = if (r.times.min == 0) from else .empty;
            var at = from;
            for (1..@as(usize, r.times.max) + 1) |count| {
                at = step(r.of, text, at);
                if (at.findFirstSet() == null) break;
                if (count >= r.times.min) to.setUnion(at);
            }
            return to;
        },
    }
}

/// Reads a pattern, at compile time. On `Refused`, `at` is where and `why` why.
const Parser = struct {
    text: []const u8,
    at: usize = 0,
    why: []const u8 = "",

    const Error = error{Refused};

    fn whole(p: *Parser) Error!Pattern {
        if (!std.unicode.utf8ValidateSlice(p.text)) return p.refuse("it is not UTF-8");
        const root = try p.alternatives(0);
        if (p.at < p.text.len) return p.refuse("this ) closes no group");
        const longest_text = root.longest();
        if (longest_text > max_longest) return p.refuse("its longest text is past 4096 bytes");
        return .{ .root = root, .longest = longest_text };
    }

    fn refuse(p: *Parser, why: []const u8) Error {
        p.why = why;
        return error.Refused;
    }

    fn peek(p: *const Parser) ?u8 {
        return if (p.at < p.text.len) p.text[p.at] else null;
    }

    fn take(p: *Parser, byte: u8) bool {
        if (p.peek() != byte) return false;
        p.at += 1;
        return true;
    }

    fn alternatives(p: *Parser, depth: usize) Error!Node {
        if (depth > deepest) return p.refuse("groups nest more than 16 deep");
        var options: []const Node = &.{};
        while (true) {
            const option = try p.sequence(depth);
            options = options ++ &[_]Node{option};
            if (!p.take('|')) break;
        }
        return if (options.len == 1) options[0] else .{ .choice = options };
    }

    fn sequence(p: *Parser, depth: usize) Error!Node {
        var parts: []const Node = &.{};
        while (p.peek()) |next| {
            if (next == '|' or next == ')') break;
            const part = try p.repeated(try p.atom(depth));
            parts = parts ++ &[_]Node{part};
        }
        return if (parts.len == 1) parts[0] else .{ .sequence = parts };
    }

    fn atom(p: *Parser, depth: usize) Error!Node {
        switch (p.text[p.at]) {
            '(' => {
                p.at += 1;
                if (p.take('?') and !p.take(':')) return p.refuse("a group is (...) or (?:...)");
                const group = try p.alternatives(depth + 1);
                if (!p.take(')')) return p.refuse("a group is not closed");
                return group;
            },
            '[' => return p.class(),
            '.' => {
                p.at += 1;
                return p.others(&.{});
            },
            '*', '+', '?', '{' => return p.refuse("there is nothing before it to repeat"),
            '^', '$' => return p.refuse("a pattern is a whole text and has no anchors; \\ makes it a character"),
            '\\' => {
                p.at += 1;
                const letter = p.peek() orelse return p.refuse("a \\ ends the pattern");
                switch (letter) {
                    'D', 'W', 'S' => {
                        p.at += 1;
                        return p.others(shorthand(letter + ('a' - 'A')).?);
                    },
                    else => return p.set(try p.escaped()),
                }
            },
            else => return p.set(&.{p.literal()}),
        }
    }

    fn set(_: *Parser, ranges: []const Range) Node {
        return .{ .set = .{ .ranges = ranges, .draws = ranges } };
    }

    /// Every character but `ranges` and a line's end, drawn from printable ASCII.
    fn others(p: *Parser, ranges: []const Range) Error!Node {
        const printable = [_]Range{ .{ .first = 'a', .last = 'z' }, .{ .first = '0', .last = '9' }, .{ .first = 'A', .last = 'Z' }, .{ .first = ' ', .last = '/' }, .{ .first = ':', .last = '@' }, .{ .first = '[', .last = '`' }, .{ .first = '{', .last = '~' } };
        const all: Set = .{ .ranges = ranges, .negated = true, .draws = &.{} };
        var draws: []const Range = &.{};
        for (printable) |range| {
            for (range.first..range.last + 1) |at| {
                const scalar: u21 = @intCast(at); // safe: a character of `printable`
                if (!all.has(scalar)) continue;
                if (draws.len > 0 and draws[draws.len - 1].last + 1 == scalar) {
                    const last = draws[draws.len - 1];
                    draws = draws[0 .. draws.len - 1] ++ &[_]Range{.{ .first = last.first, .last = scalar }};
                } else draws = draws ++ &[_]Range{.{ .first = scalar, .last = scalar }};
            }
        }
        if (draws.len == 0) return p.refuse("the class leaves no printable character to draw");
        return .{ .set = .{ .ranges = ranges, .negated = true, .draws = draws } };
    }

    /// The character at `at`, passed.
    fn literal(p: *Parser) Range {
        const character = utf8.first(p.text[p.at..]).?; // the text is UTF-8, and read a character at a time
        p.at += character.len;
        return .{ .first = character.scalar, .last = character.scalar };
    }

    fn shorthand(letter: u8) ?[]const Range {
        return switch (letter) {
            'd' => &.{.{ .first = '0', .last = '9' }},
            'w' => &.{ .{ .first = 'a', .last = 'z' }, .{ .first = 'A', .last = 'Z' }, .{ .first = '0', .last = '9' }, .{ .first = '_', .last = '_' } },
            's' => &.{ .{ .first = ' ', .last = ' ' }, .{ .first = '\t', .last = '\r' } },
            else => null,
        };
    }

    /// What the escape whose letter is at `at` stands for.
    fn escaped(p: *Parser) Error![]const Range {
        const letter = p.peek() orelse return p.refuse("a \\ ends the pattern");
        if (shorthand(letter)) |ranges| {
            p.at += 1;
            return ranges;
        }
        const scalar: u21 = switch (letter) {
            'n' => '\n',
            't' => '\t',
            'r' => '\r',
            'a'...'m', 'o'...'q', 's', 'u'...'z', 'A'...'Z', '0'...'9' => return p.refuse("this escape is none of a pattern's"),
            else => return comptime &.{p.literal()},
        };
        p.at += 1;
        return comptime &.{.{ .first = scalar, .last = scalar }};
    }

    fn class(p: *Parser) Error!Node {
        p.at += 1;
        const negated = p.take('^');
        var ranges: []const Range = &.{};
        while (true) {
            const next = p.peek() orelse return p.refuse("a class is not closed");
            if (next == ']') break;
            const one = try p.member();
            const spans = one.len == 1 and one[0].first == one[0].last and p.peek() == '-' and p.at + 1 < p.text.len and p.text[p.at + 1] != ']';
            if (!spans) {
                ranges = ranges ++ one;
                continue;
            }
            p.at += 1;
            const to = try p.member();
            if (to.len != 1 or to[0].first != to[0].last or to[0].last < one[0].first) return p.refuse("a range runs from a character to one no smaller");
            ranges = ranges ++ scalars(one[0].first, to[0].last);
        }
        p.at += 1;
        if (negated) return p.others(ranges);
        if (ranges.len == 0) return p.refuse("a class names no character");
        return p.set(ranges);
    }

    /// The characters from one to another. Between U+D7FF and U+E000 there are
    /// none: what lies there is UTF-16's.
    fn scalars(from: u21, to: u21) []const Range {
        if (from > 0xd7ff or to < 0xe000) return comptime &.{.{ .first = from, .last = to }};
        return comptime &.{ .{ .first = from, .last = 0xd7ff }, .{ .first = 0xe000, .last = to } };
    }

    fn member(p: *Parser) Error![]const Range {
        if (p.take('\\')) return p.escaped();
        return comptime &.{p.literal()};
    }

    /// `node`, repeated as what follows it says.
    fn repeated(p: *Parser, node: Node) Error!Node {
        const times: Times = switch (p.peek() orelse return node) {
            '?' => .{ .min = 0, .max = 1 },
            '*' => .{ .min = 0, .max = most_repeats },
            '+' => .{ .min = 1, .max = most_repeats },
            '{' => try p.counts(),
            else => return node,
        };
        p.at += 1;
        if (p.peek()) |next| switch (next) {
            '?', '*', '+', '{' => return p.refuse("a repeat follows a repeat"),
            else => {},
        };
        if (times.max == 0) return p.refuse("it repeats nothing at most");
        if (node.longest() == 0) return p.refuse("it repeats an empty text");
        const of = node;
        return comptime .{ .repeat = .{ .of = &of, .times = times } };
    }

    /// The least and the most of `{m}` or `{m,n}`, `at` left on the `}`.
    fn counts(p: *Parser) Error!Times {
        p.at += 1;
        const min = try p.number();
        if (!p.take(',')) return if (p.peek() == '}') Times{ .min = min, .max = min } else p.refuse("a repeat is {m} or {m,n}");
        if (p.peek() == '}') return p.refuse("a repeat has its most: {m,n}");
        const max = try p.number();
        if (p.peek() != '}') return p.refuse("a repeat is {m} or {m,n}");
        if (max < min) return p.refuse("a repeat's most is under its least");
        return .{ .min = min, .max = max };
    }

    fn number(p: *Parser) Error!u16 {
        const from = p.at;
        var value: u16 = 0;
        while (p.peek()) |digit| : (p.at += 1) {
            if (digit < '0' or digit > '9') break;
            value = value * 10 + (digit - '0');
            if (value > max_longest) return p.refuse("a repeat is of 4096 at most");
        }
        if (p.at == from) return p.refuse("a repeat is {m} or {m,n}");
        return value;
    }
};

/// Where `text` is refused and why; null when it is a pattern.
fn refusal(comptime text: []const u8) ?struct { at: usize, why: []const u8 } {
    return comptime blk: {
        @setEvalBranchQuota(100_000);
        var parser: Parser = .{ .text = text };
        _ = parser.whole() catch break :blk .{ .at = parser.at, .why = parser.why };
        break :blk null;
    };
}

test "what is no pattern is refused where it goes wrong" {
    inline for (.{
        .{ "a)", 1, "this ) closes no group" },
        .{ "(ab", 3, "a group is not closed" },
        .{ "(?=a)", 2, "a group is (...) or (?:...)" },
        .{ "[ab", 3, "a class is not closed" },
        .{ "[]", 2, "a class names no character" },
        .{ "[z-a]", 4, "a range runs from a character to one no smaller" },
        .{ "[a-\\d]", 5, "a range runs from a character to one no smaller" },
        .{ "[^ -~]", 6, "the class leaves no printable character to draw" },
        .{ "*a", 0, "there is nothing before it to repeat" },
        .{ "a|+", 2, "there is nothing before it to repeat" },
        .{ "a+?", 2, "a repeat follows a repeat" },
        .{ "a{2,}", 4, "a repeat has its most: {m,n}" },
        .{ "a{,2}", 2, "a repeat is {m} or {m,n}" },
        .{ "a{3,2}", 5, "a repeat's most is under its least" },
        .{ "a{0}", 4, "it repeats nothing at most" },
        .{ "a{9999}", 5, "a repeat is of 4096 at most" },
        .{ "(){2}", 5, "it repeats an empty text" },
        .{ "^a", 0, "a pattern is a whole text and has no anchors; \\ makes it a character" },
        .{ "\\b", 1, "this escape is none of a pattern's" },
        .{ "a\\", 2, "a \\ ends the pattern" },
        .{ "(a{64}){65}", 11, "its longest text is past 4096 bytes" },
        .{ "\xff", 0, "it is not UTF-8" },
    }) |case| {
        const got = refusal(case[0]) orelse {
            std.log.scoped(.shakedown).warn("\"{s}\" is a pattern", .{case[0]});
            return error.TestUnexpectedResult;
        };
        try std.testing.expectEqualStrings(case[2], got.why);
        try expect.equal(@as(usize, case[1]), got.at);
    }
}

test "a text is matched whole, and its longest beginning found" {
    inline for (.{
        .{ "ab?c", &[_][]const u8{ "ac", "abc" }, &[_][]const u8{ "", "a", "abbc", "acx" } },
        .{ "(ab|cd){2}", &[_][]const u8{ "abab", "abcd", "cdab" }, &[_][]const u8{ "ab", "abc", "ababab" } },
        .{ "[a-c_]+", &[_][]const u8{ "a", "abc_" }, &[_][]const u8{ "", "abd", "-" } },
        .{ "\\d{2,3}\\.\\d", &[_][]const u8{ "12.3", "123.4" }, &[_][]const u8{ "1.2", "1234.5", "12x3" } },
        .{ "[^a\\d]", &[_][]const u8{ "b", "é", "✓", " " }, &[_][]const u8{ "a", "7", "\n", "\r", "\xff", "bb" } },
        .{ ".é[à-ü]", &[_][]const u8{ "xéé", "✓éà" }, &[_][]const u8{ "éa", "\néé" } },
        .{ "\\S\\s\\W", &[_][]const u8{"a\t-"}, &[_][]const u8{ "  -", "a-a" } },
        .{ "(|a)[-+]", &[_][]const u8{ "-", "a+" }, &[_][]const u8{"a"} },
        .{ "(a|ab)(c|bcd)", &[_][]const u8{ "ac", "abc", "abcd", "abbcd" }, &[_][]const u8{ "ab", "abb" } },
    }) |case| {
        const p = Pattern.compile(case[0]);
        for (case[1]) |text| try std.testing.expect(p.matches(text));
        for (case[2]) |text| try std.testing.expect(!p.matches(text));
    }
    const number = Pattern.compile("\\d+(\\.\\d+)?");
    try expect.equal(4, number.prefix("3.14, 2").?);
    try expect.equal(1, number.prefix("3.x").?);
    try expect.equal(null, number.prefix("x3"));
    try expect.equal(0, Pattern.compile("a*").prefix("b").?);
    try expect.equal(64, Pattern.compile("a+").prefix(&many(100)).?);
}

test "a range past the surrogates draws none of them" {
    const p = Pattern.compile("[\u{d7ff}-\u{e000}]");
    for (0..64) |seed| {
        var s: Source = try .init(std.testing.allocator, .{ .prng = seed });
        defer s.deinit();
        const drawn = try p.draw(&s, std.testing.allocator);
        defer std.testing.allocator.free(drawn);
        try std.testing.expect(std.mem.eql(u8, drawn, "\u{d7ff}") or std.mem.eql(u8, drawn, "\u{e000}"));
    }
}

fn many(comptime count: usize) [count]u8 {
    return @splat('a');
}

test "nested repeats that a backtracking matcher takes for ever cost what the pattern is long" {
    const p = Pattern.compile("((a|a)?(a|a)?){32}");
    try expect.equal(64, p.longest);
    try std.testing.expect(!p.matches(&(many(63) ++ "b".*)));
    try std.testing.expect(p.matches(&many(64)));
}

test "every text drawn is one of the pattern's, and zeros draw the simplest" {
    inline for (.{ "", "[a-z]+@[a-z]{2,8}\\.(com|org)", "(\\w|-){0,9}", "[^x]*", "(é|✓){3}", ".{5}\\s\\D" }, .{ "", "a@aa.com", "", "", "ééé", "aaaaa a" }) |text, simplest| {
        const p = Pattern.compile(text);
        var zero: Source = try .init(std.testing.allocator, .{ .replay = &.{} });
        defer zero.deinit();
        const least = try p.draw(&zero, std.testing.allocator);
        defer std.testing.allocator.free(least);
        try std.testing.expectEqualStrings(simplest, least);
        for (0..200) |seed| {
            var s: Source = try .init(std.testing.allocator, .{ .prng = seed });
            defer s.deinit();
            const drawn = try p.draw(&s, std.testing.allocator);
            defer std.testing.allocator.free(drawn);
            try std.testing.expect(drawn.len <= p.longest);
            try std.testing.expect(p.matches(drawn));
        }
    }
}
