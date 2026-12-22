//! `expectReader` from outside: std's own readers keep the contract, and a
//! reader with one mistake planted in it is refused, naming the call that
//! shows it.
const std = @import("std");
const expect = @import("expect.zig");
const Io = std.Io;
const testing = std.testing;
const Allocator = std.mem.Allocator;
const shakedown = @import("shakedown.zig");
const Report = shakedown.ReaderReport;

/// Lines shorter and longer than most buffers tried, and a last one with no
/// end.
const text = "a\n\nshort line\na line that is longer than sixteen bytes, and than sixty-four with this\nlast!";

/// One of std's readers over `text`.
const Std = struct {
    which: enum { source, limited, indirect, fixed },
    calls: [3]testing.Reader.Call = undefined,
    source: testing.Reader = undefined,
    limited: Io.Reader.Limited = undefined,
    indirect: testing.ReaderIndirect = undefined,
    fixed: Io.Reader = undefined,

    pub fn setUp(s: *Std, gpa: Allocator, buffer: []u8, pace: Io.Limit) !*Io.Reader {
        _ = gpa;
        // The source gives its bytes in three parts, the last one past the
        // end the limited reader has.
        s.calls = .{ .{ .buffer = text[0..20] }, .{ .buffer = text[20..] }, .{ .buffer = "more" } };
        s.source = .init(if (s.which == .source) buffer else &.{}, if (s.which == .limited) &s.calls else s.calls[0..2]);
        s.source.artificial_limit = pace;
        switch (s.which) {
            .source => return &s.source.interface,
            .limited => {
                s.limited = .init(&s.source.interface, .limited(text.len), buffer);
                return &s.limited.interface;
            },
            .indirect => {
                s.indirect = .init(&s.source.interface, buffer);
                return &s.indirect.interface;
            },
            .fixed => {
                s.fixed = .fixed(text);
                return &s.fixed;
            },
        }
    }

    pub fn tearDown(s: *Std, gpa: Allocator) void {
        _ = .{ s, gpa };
    }
};

test "std's readers keep the contract over every buffer, from a source at any pace" {
    var source: Std = .{ .which = .source };
    try shakedown.expectReader(testing.allocator, &source, text, .{});
    var limited: Std = .{ .which = .limited };
    try shakedown.expectReader(testing.allocator, &limited, text, .{});
    var fixed: Std = .{ .which = .fixed };
    try shakedown.expectReader(testing.allocator, &fixed, text, .{ .buffers = &.{0} });
}

test "a reader that only fills its own buffer is held to what it can say, and is found where it cannot" {
    // Asked for one byte past a full buffer, it gives nothing for ever, and
    // `takeDelimiterInclusive` never returns.
    const buffers: []const usize = &.{ 2, 16, 64 };
    var indirect: Std = .{ .which = .indirect };
    try shakedown.expectReader(testing.allocator, &indirect, text, .{ .buffers = buffers, .reserved = 1 });
    var report: Report = .{};
    try expect.failure(error.ContractBroken, shakedown.expectReader(testing.allocator, &indirect, text, .{ .buffers = buffers, .diagnostics = &report }));
    try expect.equal(Report.Operation.takeDelimiterInclusive, report.operation);
    try testing.expect(report.wrong == .idle);
}

/// std's decompressor over one stored block of `text`.
const Inflate = struct {
    /// The last block, stored: its length, and that length's complement.
    const block = &[_]u8{ 1, text.len, 0, 255 - text.len, 255 } ++ text;

    calls: [1]testing.Reader.Call = undefined,
    input: [16]u8 = undefined,
    source: testing.Reader = undefined,
    decompress: std.compress.flate.Decompress = undefined,

    pub fn setUp(i: *Inflate, gpa: Allocator, buffer: []u8, pace: Io.Limit) !*Io.Reader {
        _ = gpa;
        i.calls = .{.{ .buffer = block }};
        i.source = .init(&i.input, &i.calls);
        i.source.artificial_limit = pace;
        i.decompress = .init(&i.source.interface, .raw, buffer);
        return &i.decompress.reader;
    }

    pub fn tearDown(i: *Inflate, gpa: Allocator) void {
        _ = .{ i, gpa };
    }
};

test "a decompressor that keeps a window of its buffer is asked for no more than the rest" {
    const flate = std.compress.flate;
    var inflate: Inflate = .{};
    try shakedown.expectReader(testing.allocator, &inflate, text, .{ .buffers = &.{flate.max_window_len}, .reserved = flate.history_len });
}

/// A reader over `text` with one mistake.
const Planted = struct {
    mistake: Mistake,
    pace: Io.Limit = .unlimited,
    at: usize = 0,
    interface: Io.Reader = undefined,

    const Mistake = enum {
        none,
        /// Answers nothing at the end, and never that it is the end.
        never_ends,
        /// Says the end once, then begins again.
        begins_again,
        /// Ends a byte early.
        ends_early,
        /// Gives all it has, whatever it was asked for.
        ignores_limit,
        /// Counts what it offered its writer, not what the writer took.
        loses_refused,
        /// Says its writer took what it refused.
        counts_refused,
        /// Another byte past the fortieth.
        garbles,
        /// Empties its buffer when its source ends.
        drops_buffered,
        /// Counts a discard as whole, whatever was left.
        overcounts_discard,
        /// Discards without moving on.
        discards_nothing,
    };

    pub fn setUp(p: *Planted, gpa: Allocator, buffer: []u8, pace: Io.Limit) !*Io.Reader {
        _ = gpa;
        p.pace = pace;
        p.at = 0;
        p.interface = .{
            .vtable = switch (p.mistake) {
                .drops_buffered => &.{ .stream = stream, .readVec = readVecDropping },
                .overcounts_discard, .discards_nothing => &.{ .stream = stream, .discard = discardWrongly },
                else => &.{ .stream = stream },
            },
            .buffer = buffer,
            .seek = 0,
            .end = 0,
        };
        return &p.interface;
    }

    pub fn tearDown(p: *Planted, gpa: Allocator) void {
        _ = .{ p, gpa };
    }

    fn of(r: *Io.Reader) *Planted {
        return @alignCast(@fieldParentPtr("interface", r)); // the vtables are only ever a Planted's
    }

    fn stream(r: *Io.Reader, w: *Io.Writer, limit: Io.Limit) Io.Reader.StreamError!usize {
        const p = of(r);
        const rest = text[p.at .. if (p.mistake == .ends_early) text.len - 1 else text.len];
        if (rest.len == 0) switch (p.mistake) {
            .never_ends => return 0,
            .begins_again => {
                p.at = 0;
                return error.EndOfStream;
            },
            else => return error.EndOfStream,
        };
        const asked: Io.Limit = if (p.mistake == .ignores_limit) .unlimited else limit;
        const chunk = asked.min(p.pace).sliceConst(rest);
        if (p.mistake == .loses_refused) p.at += chunk.len;
        const given: []const u8 = if (p.mistake == .garbles and p.at >= 40) "?" else chunk;
        const n = w.write(given) catch |err| if (p.mistake == .counts_refused) given.len else return err;
        if (p.mistake != .loses_refused) p.at += n;
        return n;
    }

    fn readVecDropping(r: *Io.Reader, data: [][]u8) Io.Reader.Error!usize {
        return Io.Reader.defaultReadVec(r, data) catch |err| {
            r.seek = r.end;
            return err;
        };
    }

    fn discardWrongly(r: *Io.Reader, limit: Io.Limit) Io.Reader.Error!usize {
        const p = of(r);
        const left = text.len - p.at;
        if (left == 0) return error.EndOfStream;
        const n = limit.minInt(left);
        if (p.mistake == .discards_nothing) return n;
        p.at += n;
        return limit.toInt() orelse n;
    }
};

test "a reader with no mistake is passed, and each mistake is found by the call that shows it" {
    var none: Planted = .{ .mistake = .none };
    try shakedown.expectReader(testing.allocator, &none, text, .{});

    const Tag = std.meta.Tag(Report.Wrong);
    for ([_]struct { mistake: Planted.Mistake, operation: Report.Operation, wrong: Tag }{
        .{ .mistake = .never_ends, .operation = .stream, .wrong = .idle },
        .{ .mistake = .begins_again, .operation = .stream, .wrong = .past_end },
        .{ .mistake = .ends_early, .operation = .stream, .wrong = .ended_early },
        .{ .mistake = .ignores_limit, .operation = .stream, .wrong = .over_limit },
        .{ .mistake = .garbles, .operation = .stream, .wrong = .byte },
        .{ .mistake = .loses_refused, .operation = .takeDelimiterInclusive, .wrong = .moved },
        .{ .mistake = .counts_refused, .operation = .takeDelimiterInclusive, .wrong = .counted_refused },
        .{ .mistake = .drops_buffered, .operation = .peek, .wrong = .moved },
        .{ .mistake = .overcounts_discard, .operation = .discard, .wrong = .past_end },
        .{ .mistake = .discards_nothing, .operation = .discard, .wrong = .moved },
    }) |case| {
        var planted: Planted = .{ .mistake = case.mistake };
        var report: Report = .{};
        try expect.failure(error.ContractBroken, shakedown.expectReader(testing.allocator, &planted, text, .{ .diagnostics = &report }));
        errdefer std.log.warn("{t}: {f}", .{ case.mistake, report });
        try expect.equal(case.wrong, @as(Tag, report.wrong));
        try expect.equal(case.operation, report.operation);
    }
}

test "a stream of no bytes ends at once, and no buffer to try is refused" {
    const Nothing = struct {
        reader: Io.Reader = undefined,

        pub fn setUp(n: *@This(), gpa: Allocator, buffer: []u8, pace: Io.Limit) !*Io.Reader {
            _ = .{ gpa, buffer, pace };
            n.reader = .fixed("");
            return &n.reader;
        }

        pub fn tearDown(n: *@This(), gpa: Allocator) void {
            _ = .{ n, gpa };
        }
    };
    var nothing: Nothing = .{};
    try shakedown.expectReader(testing.allocator, &nothing, "", .{});
    try expect.failure(error.InvalidOptions, shakedown.expectReader(testing.allocator, &nothing, "", .{ .buffers = &.{} }));
}
