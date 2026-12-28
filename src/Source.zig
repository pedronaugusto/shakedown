//! The one source of random decisions in a test.
//!
//! Everything shakedown decides at random draws from a `Source`, so one
//! seed reproduces a whole run. `below` is the primitive; every other draw
//! is made of it, so every decision is a sequence of integer choices, and
//! a choice of 0 is always the simplest one: no fault, no spurious wake,
//! the first task, the end of a list.
//!
//! A source draws from a seeded generator, from the choices of a recorded
//! tape, or from `std.testing.Smith`, so the same property runs as seeded
//! cases and under `zig build test --fuzz`. A recording source keeps every
//! draw on its tape, grouped into the spans that `begin` and `end` mark:
//! the shrinker reduces a failing run by editing that tape and replaying it.
//!
//! The draws are the same on every target and every optimisation mode: the
//! generator is xoshiro256** seeded through SplitMix64, and a bounded draw
//! is Lemire's multiply-and-reject, written out here rather than borrowed
//! from `std.Random`. Replayed and fuzzed draws read a choice the way Smith
//! reads an integer, so a tape written as Smith input (`corpus.fromTape`)
//! replays the same draws.
const std = @import("std");
const expect = @import("expect.zig");
const Allocator = std.mem.Allocator;

const Source = @This();

/// Private: the allocator the source was made with.
gpa: Allocator,
/// Private: where the choices come from.
from: From,
/// Private: the choices drawn so far, when recording. Its capacity is the
/// most a run may draw.
choices: std.ArrayList(u64) = .empty,
/// Private: the bound each recorded choice was drawn under.
bounds: std.ArrayList(u64) = .empty,
/// Private: the spans begun so far, when recording.
spans: std.ArrayList(Tape.Span) = .empty,
/// Private: how many spans are open.
depth: u16 = 0,
/// Private: whether this source keeps a tape.
recording: bool = false,
/// Private: the tape's storage is the caller's, and `deinit` leaves it as it is.
borrowed: bool = false,
/// Private: a recording ran past its limit; every later draw was 0.
overran: bool = false,
/// Private: see `setGrowth`.
growth: u16 = 1000,
/// Private: the actor numbers handed out (`actorSpace`).
actor_spaces: u32 = 0,

/// Where the choices come from.
pub const Backend = union(enum) {
    /// A pseudo-random generator from this seed.
    prng: u64,
    /// The choices of a tape, in order. Past its end, and wherever a choice
    /// is larger than the draw allows, the draw is 0.
    replay: []const u64,
    /// The choices of a tape, then, past its end, a generator from this seed:
    /// a tape edited near its end, its remaining draws fresh (targeted
    /// search's).
    extend: struct { choices: []const u64, seed: u64 },
    /// The fuzzer's input. `Smith` reads each draw as an integer.
    smith: *std.testing.Smith,
    /// A search that makes every choice itself: `explore`'s.
    chooser: Chooser,
};

/// What makes the choices of a source that searches them (`explore`): it
/// answers every draw, and hears which actor each schedule choice is
/// between and what each actor's steps touch, so it can tell orders that
/// differ from orders that only look different.
pub const Chooser = struct {
    ctx: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        /// A choice in `[0, max]`.
        choose: *const fn (ctx: *anyopaque, max: u64) u64,
        /// Which of `actors` runs next: an index into it. With `preemptive`,
        /// `actors[0]` is the one running, which may go on.
        pick: *const fn (ctx: *anyopaque, actors: []const u32, preemptive: bool) u64,
        /// `actor` begins a step: it runs from here to its next call, or
        /// to its next wait.
        step: *const fn (ctx: *anyopaque, actor: u32) void,
        /// The running `actor`'s step touched `object`.
        touch: *const fn (ctx: *anyopaque, actor: u32, object: u64, write: bool) void,
        /// `parent` started `child`: what `child` does happens after what
        /// `parent` did so far.
        spawned: *const fn (ctx: *anyopaque, parent: u32, child: u32) void,
    };
};

pub const From = union(enum) {
    prng: std.Random.Xoshiro256,
    replay: struct { choices: []const u64, at: usize = 0, past: ?std.Random.Xoshiro256 = null },
    smith: *std.testing.Smith,
    chooser: Chooser,
};

/// A run's choices, and the spans its generators grouped them into.
pub const Tape = struct {
    choices: []const u64,
    /// The largest value each choice could have taken, when recorded: the
    /// shrinker moves value only between choices of one bound.
    bounds: []const u64 = &.{},
    spans: []const Span = &.{},

    /// The choices one generator call drew: `[start, end)`, at a nesting
    /// depth, an outer span holding the spans of the calls it made.
    pub const Span = struct { start: u32, end: u32, depth: u16 };

    /// The choices as text: lowercase hex, separated by `:`. The spans are
    /// not written; a replay records them again.
    pub fn format(t: Tape, w: *std.Io.Writer) std.Io.Writer.Error!void {
        for (t.choices, 0..) |choice, i| {
            if (i > 0) try w.writeByte(':');
            try w.print("{x}", .{choice});
        }
    }

    pub const ParseError = error{ InvalidTape, OutOfMemory };

    /// The choices `text` names, as `format` writes them. Spaces and line
    /// breaks around the text are ignored; empty text is the empty tape.
    pub fn parse(gpa: Allocator, text: []const u8) ParseError![]u64 {
        const trimmed = std.mem.trim(u8, text, " \t\r\n");
        if (trimmed.len == 0) return gpa.alloc(u64, 0);
        const out = try gpa.alloc(u64, std.mem.countScalar(u8, trimmed, ':') + 1);
        errdefer gpa.free(out);
        var it = std.mem.splitScalar(u8, trimmed, ':');
        for (out) |*choice| {
            choice.* = std.fmt.parseUnsigned(u64, it.next().?, 16) catch return error.InvalidTape;
        }
        return out;
    }
};

pub const InitError = error{OutOfMemory};

/// A source that keeps nothing: its draws are all it gives.
pub fn init(gpa: Allocator, backend: Backend) InitError!Source {
    return .{ .gpa = gpa, .from = fromBackend(backend) };
}

pub const RecordOptions = struct {
    /// The most choices a run may draw. Past it every draw is 0, which ends
    /// any generator quickly, and `overran` reports it.
    max_choices: u32 = 1 << 16,
};

/// A source that keeps every draw on its tape. The tape's storage is
/// taken here, whole, so a draw never allocates.
pub fn initRecording(gpa: Allocator, backend: Backend, options: RecordOptions) InitError!Source {
    var s: Source = .{ .gpa = gpa, .from = fromBackend(backend), .recording = true };
    s.choices = try .initCapacity(gpa, options.max_choices);
    errdefer s.choices.deinit(gpa);
    s.bounds = try .initCapacity(gpa, options.max_choices);
    errdefer s.bounds.deinit(gpa);
    s.spans = try .initCapacity(gpa, options.max_choices);
    return s;
}

/// Private, for `isolate`: a recording source whose tape is kept in the caller's
/// storage, three slices of one length, for another process to read there. Only
/// a draw writes to it: an allocator fills what it gives and what it takes back
/// with undefined bytes, over what is to be read.
pub fn recordingIn(backend: Backend, choices: []u64, bounds: []u64, spans: []Tape.Span) Source {
    return .{
        .gpa = .failing,
        .from = fromBackend(backend),
        .choices = .initBuffer(choices),
        .bounds = .initBuffer(bounds),
        .spans = .initBuffer(spans),
        .recording = true,
        .borrowed = true,
    };
}

/// Draws from `backend` from here on, and forgets the tape: a recording
/// source reused for another run without allocating.
pub fn restart(s: *Source, backend: Backend) void {
    s.from = fromBackend(backend);
    s.choices.clearRetainingCapacity();
    s.bounds.clearRetainingCapacity();
    s.spans.clearRetainingCapacity();
    s.depth = 0;
    s.overran = false;
    s.actor_spaces = 0;
}

fn fromBackend(backend: Backend) From {
    return switch (backend) {
        .prng => |seed| .{ .prng = .init(seed) },
        .replay => |choices| .{ .replay = .{ .choices = choices } },
        .extend => |e| .{ .replay = .{ .choices = e.choices, .past = .init(e.seed) } },
        .smith => |smith| .{ .smith = smith },
        .chooser => |chooser| .{ .chooser = chooser },
    };
}

pub fn deinit(s: *Source) void {
    if (!s.borrowed) {
        s.choices.deinit(s.gpa);
        s.bounds.deinit(s.gpa);
        s.spans.deinit(s.gpa);
    }
    s.* = undefined;
}

/// An integer in `[0, max]`, uniformly from a generator; 0 is the simplest.
/// `below(0)` has no choice to make: it draws nothing and is not recorded.
pub fn below(s: *Source, max: u64) u64 {
    if (max == 0) return 0;
    // The generator's own path, kept short: `FaultIo` fills `io.random`
    // through it.
    if (!s.recording) switch (s.from) {
        .prng => |*prng| return lemire(prng, max),
        .replay, .smith, .chooser => {},
    };
    return s.draw(max, @returnAddress());
}

/// As `below`, for an index into something in memory: an integer in
/// `[0, max]` as a `usize`, on every target. It draws as `below` does, from
/// its own caller's site.
pub fn belowIndex(s: *Source, max: usize) usize {
    if (max == 0) return 0;
    const choice = if (s.recording) s.draw(max, @returnAddress()) else switch (s.from) {
        .prng => |*prng| lemire(prng, max),
        .replay, .smith, .chooser => s.draw(max, @returnAddress()),
    };
    return @intCast(choice); // safe: every draw is at most `max`, a usize
}

fn draw(s: *Source, max: u64, site: usize) u64 {
    if (s.full()) return 0;
    const choice = switch (s.from) {
        .prng => |*prng| lemire(prng, max),
        .replay => |*replay| choice: {
            if (replay.at == replay.choices.len) break :choice if (replay.past) |*past| lemire(past, max) else 0;
            const c = replay.choices[replay.at];
            replay.at += 1;
            break :choice if (c <= max) c else 0;
        },
        .smith => |smith| smith.valueRangeAtMostWithHash(u64, 0, max, @truncate(std.hash.int(@as(u64, site)))),
        .chooser => |c| @min(c.vtable.choose(c.ctx, max), max),
    };
    return s.keep(choice, max);
}

/// Which of `actors` runs next, as an index into them: a choice like any
/// other, which a searching source makes knowing what it chooses between.
/// With `preemptive`, `actors[0]` is the actor running, and 0 lets it go on.
pub fn pick(s: *Source, actors: []const u32, preemptive: bool) u64 {
    if (actors.len < 2) return 0;
    switch (s.from) {
        .chooser => |c| {
            if (s.full()) return 0;
            return s.keep(@min(c.vtable.pick(c.ctx, actors, preemptive), actors.len - 1), actors.len - 1);
        },
        else => return s.below(actors.len - 1),
    }
}

/// Whether a search makes this source's choices, and hears `touch`.
pub fn searched(s: *const Source) bool {
    return s.from == .chooser;
}

/// The running `actor`'s step touched `object`, for a search; nothing
/// otherwise.
pub fn touch(s: *Source, actor: u32, object: u64, write: bool) void {
    switch (s.from) {
        .chooser => |c| c.vtable.touch(c.ctx, actor, object, write),
        else => {},
    }
}

/// `actor` begins a step, for a search; nothing otherwise.
pub fn step(s: *Source, actor: u32) void {
    switch (s.from) {
        .chooser => |c| c.vtable.step(c.ctx, actor),
        else => {},
    }
}

/// `parent` started `child`, for a search; nothing otherwise.
pub fn spawned(s: *Source, parent: u32, child: u32) void {
    switch (s.from) {
        .chooser => |c| c.vtable.spawned(c.ctx, parent, child),
        else => {},
    }
}

/// How many actor numbers `actorSpace` gives a simulation.
pub const actor_space_size: u32 = 1 << 24;

/// A range of actor numbers of its own for one simulation drawing from this
/// source: the next `actor_space_size` numbers, the first of which is
/// returned. A search tells actors apart by them.
pub fn actorSpace(s: *Source) u32 {
    const base = s.actor_spaces *% actor_space_size;
    s.actor_spaces +%= 1;
    return base;
}

/// Whether a recording has no room for another choice; it then says so.
fn full(s: *Source) bool {
    if (!s.recording or s.choices.items.len < s.choices.capacity) return false;
    s.overran = true;
    return true;
}

/// Records `choice`, drawn under `max`, when recording, and returns it.
fn keep(s: *Source, choice: u64, max: u64) u64 {
    if (s.recording) {
        s.choices.appendAssumeCapacity(choice);
        s.bounds.appendAssumeCapacity(max);
    }
    return choice;
}

/// An integer in `[0, max]`, drawn the way tests find bugs: about one in
/// five is an edge (0, 1, 2, the largest values, powers of two and their
/// neighbours), and the rest spread over magnitudes, small as often as
/// large. Only the drawing leans: the value is recorded as one choice and
/// replays, fuzzes and shrinks like any other, so an edge shrinks toward
/// its neighbours as smoothly as any value.
pub fn integer(s: *Source, max: u64) u64 {
    if (max == 0) return 0;
    switch (s.from) {
        .prng => |*prng| return if (s.full()) 0 else s.keep(leaning(prng, max), max),
        .replay, .smith, .chooser => return s.draw(max, @returnAddress()),
    }
}

/// Of every 16 draws, how many are edges.
const edge_share = 3;

fn leaning(prng: *std.Random.Xoshiro256, max: u64) u64 {
    const r = prng.next();
    if (r % 16 < edge_share) {
        var edges: [32]u64 = undefined;
        const n = edgesOf(max, &edges);
        return edges[@intCast((r >> 4) % n)];
    }
    // A width of 8, 16, 32 or 64 bits, as far as `max` reaches, then a
    // value below it: a small value as likely as a large one.
    const reach = 64 - @clz(max);
    const widths = [_]u7{ 8, 16, 32, 64 };
    var count: usize = 1;
    while (count < widths.len and widths[count - 1] < reach) count += 1;
    const width = widths[@intCast((r >> 8) % count)];
    const cap = if (width >= 64) max else @min(max, (@as(u64, 1) << @intCast(width)) - 1);
    return lemire(prng, cap);
}

/// The edges of `[0, max]`, distinct, into `out`; returns how many.
fn edgesOf(max: u64, out: *[32]u64) usize {
    var n: usize = 0;
    const candidates = [_]u64{ 0, 1, 2, 3, max, max -| 1, max -| 2, max -| 3, max / 2, max / 2 + 1 };
    for (candidates) |c| n = addEdge(out, n, c, max);
    for ([_]u6{ 7, 8, 15, 16, 31, 32, 63 }) |k| {
        const p = @as(u64, 1) << k;
        for ([_]u64{ p - 1, p, p +% 1 }) |c| n = addEdge(out, n, c, max);
    }
    return n;
}

fn addEdge(out: *[32]u64, n: usize, value: u64, max: u64) usize {
    if (value > max or n == out.len) return n;
    for (out[0..n]) |have| if (have == value) return n;
    out[n] = value;
    return n + 1;
}

fn lemire(prng: *std.Random.Xoshiro256, max: u64) u64 {
    if (max == std.math.maxInt(u64)) return prng.next();
    const range = max + 1;
    // Lemire: the high half of x * range is uniform once the low half
    // clears the bias threshold.
    var product = @as(u128, prng.next()) * range;
    if (@as(u64, @truncate(product)) < range) {
        const threshold = (0 -% range) % range;
        while (@as(u64, @truncate(product)) < threshold) product = @as(u128, prng.next()) * range;
    }
    return @intCast(product >> 64);
}

/// True with probability `per_million` in a million. A choice of 0 is
/// false, so a shrunk run keeps only the chances it needs.
pub fn chance(s: *Source, per_million: u32) bool {
    if (per_million == 0) return false;
    if (per_million >= 1_000_000) return true;
    return s.below(999_999) >= 1_000_000 - per_million;
}

/// Fills `out`, one choice per byte.
pub fn bytes(s: *Source, out: []u8) void {
    for (out) |*b| b.* = @intCast(s.below(255));
}

/// One more element of a collection? Lists drawn this way are `average`
/// long on average, and a choice of 0 ends the list.
pub fn more(s: *Source, average: u32) bool {
    if (average == 0) return false;
    // Continue with probability average / (average + 1): a geometric
    // length whose mean is `average`.
    // At least 1, so that a choice of 0 ends a list of any average.
    const stop = @max(1, 1_000_000 / (@as(u64, average) + 1));
    switch (s.from) {
        .prng => |*prng| if (s.growth < 1000) {
            // Smaller lists while the run is young: the decision leans,
            // and the choice recorded is one that reads as that decision.
            if (s.full()) return false;
            const young = @max(1, 1_000_000_000 / (@as(u64, average) * s.growth + 1000));
            const going = lemire(prng, 999_999) >= young;
            const choice = if (going) stop + lemire(prng, 999_999 - stop) else lemire(prng, stop - 1);
            return s.keep(choice, 999_999) >= stop;
        },
        .replay, .smith, .chooser => {},
    }
    return s.below(999_999) >= stop;
}

/// How far collections drawn with `more` grow, in thousandths of their
/// average: `check` grows it over a run's first cases, so the first
/// failure found tends to be small. It changes only what a generator
/// draws, never what a recorded choice replays as.
pub fn setGrowth(s: *Source, per_mille: u16) void {
    s.growth = @min(per_mille, 1000);
}

/// Where a span begins, from `begin` to its `end`.
pub const Mark = enum(u32) {
    /// Of a span that is not recorded: only its nesting counts.
    none = std.math.maxInt(u32),
    _,
};

/// Starts a span: the draws until its `end` are one generator call's, which
/// the shrinker may delete, zero or reorder as a whole.
pub fn begin(s: *Source) Mark {
    defer s.depth +|= 1;
    if (!s.recording or s.spans.items.len == s.spans.capacity) return .none;
    const index = s.spans.items.len;
    s.spans.appendAssumeCapacity(.{ .start = @intCast(s.choices.items.len), .end = 0, .depth = s.depth });
    return @fromBackingInt(@intCast(index));
}

pub fn end(s: *Source, mark: Mark) void {
    s.depth -|= 1;
    if (mark == .none) return;
    s.spans.items[@backingInt(mark)].end = @intCast(s.choices.items.len);
}

/// The draws recorded so far, and their spans. Empty when not recording.
/// Valid until the next draw.
pub fn tape(s: *const Source) Tape {
    return .{ .choices = s.choices.items, .bounds = s.bounds.items, .spans = s.spans.items };
}

/// Whether a recording ran past `RecordOptions.max_choices`.
pub fn overrun(s: *const Source) bool {
    return s.overran;
}

test "a choice of 0 ends a list of any average, and a young run's list ends too" {
    for ([_]u32{ 1, 999_999, 1_000_000, std.math.maxInt(u32) }) |average| {
        var held: Source = try .init(std.testing.allocator, .{ .replay = &.{} });
        defer held.deinit();
        try std.testing.expect(!held.more(average));
        var young: Source = try .init(std.testing.allocator, .{ .prng = 7 });
        defer young.deinit();
        young.setGrowth(1);
        for (0..1000) |_| _ = young.more(average);
    }
}

test "the same seed gives the same draws, and another seed others" {
    var a: Source = try .init(std.testing.allocator, .{ .prng = 42 });
    defer a.deinit();
    var b: Source = try .init(std.testing.allocator, .{ .prng = 42 });
    defer b.deinit();
    var c: Source = try .init(std.testing.allocator, .{ .prng = 43 });
    defer c.deinit();
    var differs = false;
    for (0..1000) |i| {
        const max: u64 = i * 7919;
        const x = a.below(max);
        try expect.equal(x, b.below(max));
        try std.testing.expect(x <= max);
        differs = differs or x != c.below(max);
    }
    try std.testing.expect(differs);
}

test "draws are fixed for a seed: a change here breaks every recorded seed" {
    var s: Source = try .init(std.testing.allocator, .{ .prng = 0 });
    defer s.deinit();
    var got: [6]u64 = undefined;
    for (&got) |*g| g.* = s.below(1_000_000);
    try expect.equalSlices(u64, &golden, &got);
}

/// The first six draws below a million from seed 0.
const golden = [_]u64{ 324575, 382239, 359617, 11455, 495270, 20565 };

test "bounds hold at the edges" {
    var s: Source = try .init(std.testing.allocator, .{ .prng = 7 });
    defer s.deinit();
    for (0..100) |_| try expect.equal(@as(u64, 0), s.below(0));
    var seen = [_]bool{ false, false };
    for (0..100) |_| seen[s.belowIndex(1)] = true;
    try std.testing.expect(seen[0] and seen[1]);
    _ = s.below(std.math.maxInt(u64));
    try std.testing.expect(!s.chance(0));
    try std.testing.expect(s.chance(1_000_000));
}

test "a bounded draw is uniform" {
    var s: Source = try .init(std.testing.allocator, .{ .prng = 1 });
    defer s.deinit();
    var counts: [6]u32 = @splat(0);
    const n = 60_000;
    for (0..n) |_| counts[s.belowIndex(5)] += 1;
    // Each bucket expects 10,000; six standard deviations is about 550.
    for (counts) |count| try std.testing.expect(count > 9_450 and count < 10_550);
    var hits: u32 = 0;
    for (0..n) |_| hits += @intFromBool(s.chance(250_000));
    try std.testing.expect(hits > 14_400 and hits < 15_600);
}

test "a recording keeps every draw, and its replay draws them again" {
    var s: Source = try .initRecording(std.testing.allocator, .{ .prng = 5 }, .{});
    defer s.deinit();
    const outer = s.begin();
    const a = s.below(100);
    const inner = s.begin();
    const b = s.below(1 << 40);
    s.end(inner);
    const c = s.chance(500_000);
    s.end(outer);
    const t = s.tape();
    try expect.equal(@as(usize, 3), t.choices.len);
    try expect.equalSlices(Tape.Span, &.{
        .{ .start = 0, .end = 3, .depth = 0 },
        .{ .start = 1, .end = 2, .depth = 1 },
    }, t.spans);

    var replay: Source = try .init(std.testing.allocator, .{ .replay = t.choices });
    defer replay.deinit();
    try expect.equal(a, replay.below(100));
    try expect.equal(b, replay.below(1 << 40));
    try expect.equal(c, replay.chance(500_000));
    // Past the tape every draw is the simplest.
    try expect.equal(@as(u64, 0), replay.below(9));
    try std.testing.expect(!replay.chance(999_999));
    try std.testing.expect(!replay.more(1000));
}

test "a replayed choice too large for its draw is 0, as Smith reads it" {
    var s: Source = try .init(std.testing.allocator, .{ .replay = &.{ 7, 3 } });
    defer s.deinit();
    try expect.equal(@as(u64, 0), s.below(5));
    try expect.equal(@as(u64, 3), s.below(5));
}

test "a recording past its limit draws zeros and says so" {
    var s: Source = try .initRecording(std.testing.allocator, .{ .prng = 1 }, .{ .max_choices = 4 });
    defer s.deinit();
    for (0..4) |_| _ = s.below(1 << 50);
    try std.testing.expect(!s.overrun());
    try expect.equal(@as(u64, 0), s.below(1 << 50));
    try std.testing.expect(s.overrun());
    try expect.equal(@as(usize, 4), s.tape().choices.len);
    s.restart(.{ .prng = 2 });
    try std.testing.expect(!s.overrun());
    try expect.equal(@as(usize, 0), s.tape().choices.len);
}

test "a tape round-trips through its text" {
    const choices = [_]u64{ 0, 0xa03, 2, std.math.maxInt(u64) };
    var buffer: [128]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buffer);
    try w.print("{f}", .{Tape{ .choices = &choices }});
    try std.testing.expectEqualStrings("0:a03:2:ffffffffffffffff", w.buffered());
    const parsed = try Tape.parse(std.testing.allocator, w.buffered());
    defer std.testing.allocator.free(parsed);
    try expect.equalSlices(u64, &choices, parsed);
    const empty = try Tape.parse(std.testing.allocator, " \n");
    defer std.testing.allocator.free(empty);
    try expect.equal(@as(usize, 0), empty.len);
    try expect.failure(error.InvalidTape, Tape.parse(std.testing.allocator, "1:x"));
    try expect.failure(error.InvalidTape, Tape.parse(std.testing.allocator, "1::2"));
}

test "a list drawn with more is about its average long" {
    var s: Source = try .init(std.testing.allocator, .{ .prng = 3 });
    defer s.deinit();
    var total: u64 = 0;
    const lists = 4000;
    for (0..lists) |_| {
        while (s.more(8)) total += 1;
    }
    // The mean of a geometric length with mean 8 over 4,000 lists lies
    // within 0.6 of it with overwhelming probability.
    const mean = @as(f64, @floatFromInt(total)) / lists;
    try std.testing.expect(mean > 7.4 and mean < 8.6);
}

test "an extended tape replays its choices, then draws from its seed past them" {
    var a: Source = try .init(std.testing.allocator, .{ .extend = .{ .choices = &.{ 3, 9 }, .seed = 11 } });
    defer a.deinit();
    var b: Source = try .init(std.testing.allocator, .{ .extend = .{ .choices = &.{ 3, 9 }, .seed = 11 } });
    defer b.deinit();
    var fresh: Source = try .init(std.testing.allocator, .{ .prng = 11 });
    defer fresh.deinit();
    try expect.equal(@as(u64, 3), a.below(5));
    // A choice too large for its draw is 0, as in a replay.
    try expect.equal(@as(u64, 0), a.below(5));
    _ = b.below(5);
    _ = b.below(5);
    for (0..8) |_| {
        const x = a.below(1 << 40);
        try expect.equal(x, b.below(1 << 40));
        try expect.equal(fresh.below(1 << 40), x);
    }
}
