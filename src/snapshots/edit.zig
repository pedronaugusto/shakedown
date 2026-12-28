//! The value a snapshot expects, found in a source file by the place of its
//! `@src()` and written anew.
const std = @import("std");
const Ast = std.zig.Ast;
const Allocator = std.mem.Allocator;
const Pending = @import("shakedown").snapshot.Pending;
const expect = @import("shakedown").expect;

pub const Result = union(enum) {
    /// The source with the value in its place.
    edited: []const u8,
    /// The call embeds this file, from the source file's own directory: the
    /// value goes there.
    embeds: []const u8,
    /// Why the source is left as it is.
    refused: []const u8,
};

/// Puts `p.got` in `source`, in place of the argument after the `@src()` at `p`'s
/// place, once that argument is found to be the value the test compared.
pub fn apply(a: Allocator, source: [:0]const u8, p: Pending) Allocator.Error!Result {
    const found = switch (try find(a, source, p.line, p.column)) {
        .found => |found| found,
        .refused => |why| return .{ .refused = why },
    };
    switch (found.value) {
        .embedded => |path| return .{ .embeds = path },
        .text => |text| if (!std.mem.eql(u8, text, p.expected)) return .{ .refused = "the value there is not the one the test compared" },
    }
    const edited = try replaced(a, source, found, p.got);
    // What was written is read back before anyone relies on it.
    const again = switch (try find(a, edited, p.line, p.column)) {
        .found => |again| again.value,
        .refused => |why| return .{ .refused = why },
    };
    if (again != .text or !std.mem.eql(u8, again.text, p.got)) return .{ .refused = "the value cannot be written as a literal" };
    return .{ .edited = edited };
}

/// An argument, by its bytes in the source.
const Found = struct {
    /// Where the token before it ends, and the one after it begins.
    after: usize,
    before: usize,
    start: usize,
    end: usize,
    /// The white space its call's line begins with.
    indent: []const u8,
    value: union(enum) { text: []const u8, embedded: []const u8 },
};

const Search = union(enum) { found: Found, refused: []const u8 };

fn find(a: Allocator, source: [:0]const u8, line: u32, column: u32) Allocator.Error!Search {
    const place = placeOf(source, line, column) orelse return .{ .refused = "the file has no such line" };
    const tree = try Ast.parse(a, source, .{});
    if (tree.errors.len > 0) return .{ .refused = "the file does not parse" };
    const node = argument(&tree, place.at) orelse return .{ .refused = "no call with @src() and a value after it stands there" };
    const token = tree.nodeMainToken(node);
    var first = token;
    var last = token;
    var found: Found = undefined;
    switch (tree.nodeTag(node)) {
        .string_literal => found.value = .{ .text = (try unquoted(a, tree.tokenSlice(token))) orelse return .{ .refused = "the value there does not parse" } },
        .multiline_string_literal => {
            first, last = tree.nodeData(node).token_and_token;
            found.value = .{ .text = try joined(a, &tree, first, last) };
        },
        else => {
            var buffer: [2]Ast.Node.Index = undefined;
            const embedded: []const Ast.Node.Index = if (std.mem.eql(u8, tree.tokenSlice(token), "@embedFile")) tree.builtinCallParams(&buffer, node) orelse &.{} else &.{};
            if (embedded.len != 1 or tree.nodeTag(embedded[0]) != .string_literal) return .{ .refused = "the value there is no string literal and no @embedFile of one" };
            found.value = .{ .embedded = (try unquoted(a, tree.tokenSlice(tree.nodeMainToken(embedded[0])))) orelse return .{ .refused = "the value there does not parse" } };
            // The whole call, which is only read, is not needed here.
            return .{ .found = found };
        },
    }
    found.start = tree.tokenStart(first);
    found.end = tree.tokenStart(last) + std.mem.trimEnd(u8, tree.tokenSlice(last), "\r\n").len;
    found.after = tree.tokenStart(first - 1) + tree.tokenSlice(first - 1).len;
    found.before = tree.tokenStart(last + 1);
    found.indent = place.indent;
    for ([_][]const u8{ source[found.after..found.start], source[found.end..found.before] }) |between| {
        if (std.mem.trim(u8, between, " \t\r\n").len > 0) return .{ .refused = "a comment stands beside the value, and would be lost" };
    }
    return .{ .found = found };
}

/// The byte at a line and a column, both from 1, and what its line begins with.
fn placeOf(source: []const u8, line: u32, column: u32) ?struct { at: usize, indent: []const u8 } {
    if (line == 0 or column == 0) return null;
    var lines = std.mem.splitScalar(u8, source, '\n');
    for (1..line) |_| _ = lines.next() orelse return null;
    const start = lines.index orelse return null;
    const text = lines.next() orelse return null;
    if (column > text.len) return null;
    const indent = text.len - std.mem.trimStart(u8, text, " \t").len;
    return .{ .at = start + column - 1, .indent = text[0..indent] };
}

/// The argument after the `@src()` that begins at byte `at`.
fn argument(tree: *const Ast, at: usize) ?Ast.Node.Index {
    for (0..tree.nodes.len) |i| {
        const node: Ast.Node.Index = @fromBackingInt(@as(u32, @intCast(i))); // safe: a tree numbers its nodes with a u32
        var buffer: [1]Ast.Node.Index = undefined;
        const call = tree.fullCall(&buffer, node) orelse continue;
        for (call.ast.params, 1..) |param, next| {
            const token = tree.nodeMainToken(param);
            if (tree.tokenStart(token) != at or !std.mem.eql(u8, tree.tokenSlice(token), "@src")) continue;
            return if (next < call.ast.params.len) call.ast.params[next] else null;
        }
    }
    return null;
}

/// The text of a quoted literal; null when it is none.
fn unquoted(a: Allocator, literal: []const u8) Allocator.Error!?[]const u8 {
    return std.zig.string_literal.parseAlloc(a, literal) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        error.InvalidLiteral => null,
    };
}

/// The text of a literal of `\\` lines.
fn joined(a: Allocator, tree: *const Ast, first: Ast.TokenIndex, last: Ast.TokenIndex) Allocator.Error![]const u8 {
    var text: std.ArrayList(u8) = .empty;
    for (first..last + 1) |token| {
        if (token > first) try text.append(a, '\n');
        const line = tree.tokenSlice(@intCast(token)); // safe: between two tokens of the tree
        try text.appendSlice(a, std.mem.trimEnd(u8, line, "\r\n")[2..]);
    }
    return text.items;
}

fn replaced(a: Allocator, source: []const u8, found: Found, got: []const u8) Allocator.Error![:0]const u8 {
    var out: std.ArrayList(u8) = .empty;
    if (inLines(got)) {
        const line_end = if (std.mem.find(u8, source, "\r\n") != null) "\r\n" else "\n";
        try out.appendSlice(a, source[0..found.after]);
        try out.appendSlice(a, line_end);
        var lines = std.mem.splitScalar(u8, got, '\n');
        while (lines.next()) |line| try out.print(a, "{s}    \\\\{s}{s}", .{ found.indent, line, line_end });
        try out.appendSlice(a, found.indent);
        try out.appendSlice(a, source[found.before..]);
    } else {
        const was_lines = std.mem.startsWith(u8, source[found.start..], "\\\\");
        try out.appendSlice(a, source[0..if (was_lines) found.after else found.start]);
        if (was_lines) try out.append(a, ' ');
        try out.print(a, "\"{f}\"", .{std.zig.fmtString(got)});
        try out.appendSlice(a, source[if (was_lines) found.before else found.end..]);
    }
    return out.toOwnedSliceSentinel(a, 0);
}

/// Whether `text` is better written as `\\` lines, and can be: they hold no
/// escape, so nothing that a source file may not. A character past ASCII is one
/// that quotes would escape.
fn inLines(text: []const u8) bool {
    var escaped = false;
    for (text) |byte| switch (byte) {
        '\n', '"', '\\', 0x80...0xff => escaped = true,
        0...9, 11...31, 0x7f => return false,
        else => {},
    };
    if (!escaped) return false;
    for ([_][]const u8{ "\u{85}", "\u{2028}", "\u{2029}", "\u{feff}" }) |hidden| {
        if (std.mem.find(u8, text, hidden) != null) return false;
    }
    return std.unicode.utf8ValidateSlice(text);
}

/// Accepts `got` for `source`'s one `@src()`, whose value is `expected`.
fn expectEdit(after: []const u8, source: [:0]const u8, expected: []const u8, got: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const result = try applyTo(arena.allocator(), source, expected, got);
    if (result == .refused) {
        std.log.warn("{s}", .{result.refused});
        return error.Refused;
    }
    try std.testing.expectEqualStrings(after, result.edited);
}

fn applyTo(a: Allocator, source: [:0]const u8, expected: []const u8, got: []const u8) !Result {
    const at = std.mem.find(u8, source, "@src()").?;
    const line = std.mem.count(u8, source[0..at], "\n");
    const start = if (std.mem.findScalarLast(u8, source[0..at], '\n')) |newline| newline + 1 else 0;
    return apply(a, source, .{ .module = "root", .file = "x.zig", .fn_name = "test.x", .line = @intCast(line + 1), .column = @intCast(at - start + 1), .expected = expected, .got = got });
}

fn expectRefused(source: [:0]const u8, expected: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    try expect.equal(.refused, std.meta.activeTag(try applyTo(arena.allocator(), source, expected, "new")));
}

test "a short value stays in its quotes" {
    try expectEdit(
        \\test "x" {
        \\    try snapshot.text(gpa, @src(), "new \x07 one", got, .{});
        \\}
    ,
        \\test "x" {
        \\    try snapshot.text(gpa, @src(), "old\n", got, .{});
        \\}
    , "old\n", "new \x07 one");
}

test "a value of several lines is written as lines, and one that no longer is goes back into quotes" {
    const quoted =
        \\test "x" {
        \\    try snapshot.text(gpa, @src(), "", got, .{});
        \\}
    ;
    const lines =
        \\test "x" {
        \\    try snapshot.text(gpa, @src(),
        \\        \\a "b"
        \\        \\
        \\        \\é\
        \\    , got, .{});
        \\}
    ;
    try expectEdit(lines, quoted, "", "a \"b\"\n\né\\");
    try expectEdit(quoted, lines, "a \"b\"\n\né\\", "");
}

test "a value past ASCII is written as it reads" {
    try expectEdit("test {\n    f(@src(),\n        \\\\é\n    );\n}\n", "test {\n    f(@src(), \"\");\n}\n", "", "é");
}

test "a file with CRLF keeps it, and the value has none" {
    try expectEdit(
        "test {\r\n    f(@src(),\r\n        \\\\a\r\n        \\\\b\r\n    );\r\n}\r\n",
        "test {\r\n    f(@src(),\r\n        \\\\a\r\n        \\\\c\r\n    );\r\n}\r\n",
        "a\nc",
        "a\nb",
    );
}

test "a value lines cannot hold is escaped" {
    try expectEdit("test { f(@src(), \"a\\n\\x1b\\r\"); }", "test { f(@src(), \"\"); }", "", "a\n\x1b\r");
    try expectEdit("test { f(@src(), \"\\n\\xff\"); }", "test { f(@src(), \"\"); }", "", "\n\xff");
}

test "a source that is not the one tested is left alone" {
    try expectRefused("test { f(@src(), \"other\"); }", "old");
    try expectRefused("test { f(@src(), name); }", "old");
    try expectRefused("test { f(@src()); }", "old");
    try expectRefused("test { const s = @src(); }", "old");
    try expectRefused("test { f(@src(), \"old\" }", "old");
    try expectRefused("test { f(@src(), // why\n    \"old\"); }", "old");
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    for ([_][2]u32{ .{ 0, 1 }, .{ 1, 0 }, .{ 9, 1 }, .{ 1, 900 }, .{ 1, 1 } }) |place| {
        const result = try apply(arena.allocator(), "test { f(@src(), \"old\"); }", .{ .module = "", .file = "", .fn_name = "", .line = place[0], .column = place[1], .expected = "old", .got = "new" });
        try expect.equal(.refused, std.meta.activeTag(result));
    }
}

test "a file that is embedded is named" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const result = try applyTo(arena.allocator(), "test { f(@src(), @embedFile(\"a/b.txt\"), got); }", "old", "new");
    try std.testing.expectEqualStrings("a/b.txt", result.embeds);
}
