//! A property's cases in a process of their own, so that one which ends the
//! process, or never ends, is shrunk as any failure is.
//!
//! The parent, a test in `check`, starts its own executable with `--listen=-`,
//! the protocol Zig's build runner speaks with a test program: it asks for the
//! tests' names, finds its own by `@src()`, and asks for that test to be run, once
//! for each request it has. The test comes to the same `check` in the child, which
//! knows itself by `variable` in its environment and answers the request there.
//!
//! The two share a mapped file: the request, the answer, and the storage the
//! child's `Source` records into. The parent reads the tape there however the
//! child ended.
//!
//! No wait of the parent is without an end: it wakes several times within a
//! case's limit and looks at the number of cases begun. The child is the leader
//! of a process group, which is killed whole and reaped; a thread of the child
//! ends it should the parent be gone while a case hangs, and the runner ends when
//! its standard input does.
const builtin = @import("builtin");
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const aegis = @import("aegis");
const nanoseconds = @import("nanoseconds.zig");
const Source = @import("Source.zig");
const Tape = Source.Tape;
const expect = @import("expect.zig");
const cache = @import("cache.zig");
const stderr = @import("stderr.zig");

const Span = nanoseconds.Span;
const notice = std.log.scoped(.shakedown);
/// A reading of the clock that the waits of both processes are measured by.
pub const Reading = nanoseconds.Reading(Io.Clock.awake);

/// The clock's reading now.
pub fn awake(io: Io) Reading {
    return nanoseconds.reading(Io.Clock.awake, Io.Clock.awake.now(io));
}

/// The end of a wait of `span` from now.
fn after(io: Io, span: Span) Io.Timeout {
    return .{ .deadline = awake(io).saturatingAdd(span).toIoTimestamp() };
}

/// `span`, or the end it is past of the range from `least` to `most`.
fn within(span: Span, least: Span, most: Span) Span {
    if (span.compare(least) == .lt) return least;
    return if (span.compare(most) == .gt) most else span;
}

/// How `check` runs a property's cases in another process (`CheckOptions.isolate`).
pub const Isolation = struct {
    /// How long a case may run before it is a hang, and fails. Give what no slow
    /// machine takes for a case that is well.
    limit: Io.Duration,
    /// How long the shrinking of a failure may take: a case that ends its
    /// process costs a new one for each replay.
    shrink_for: Io.Duration = Span.literal("1m").toIoDuration(),
    /// How long the test may take from its start to this `check`, and from one
    /// case to the next; and how long past `limit` a panic may print its trace.
    start: Io.Duration = Span.literal("1m").toIoDuration(),

    /// Its times, each one that sums and waits can be made of: a case has a
    /// millisecond at least, and ten years are as good as no end.
    fn waits(i: Isolation) Waits {
        return .{
            .limit = within(nanoseconds.span(i.limit), shortest, longest),
            .shrink_for = within(nanoseconds.span(i.shrink_for), .fromRaw(0), longest),
            .start = within(nanoseconds.span(i.start), shortest, longest),
        };
    }

    const shortest: Span = .literal("1ms");
    const longest: Span = .literal("3650d");
};

/// An `Isolation`'s times as the parent keeps them.
const Waits = struct { limit: Span, shrink_for: Span, start: Span };

/// Whether the test runner has a server mode to be started in: the simple one,
/// which these back ends get, does not.
pub const served = switch (builtin.zig_backend) {
    .stage2_aarch64, .stage2_loongarch, .stage2_powerpc, .stage2_riscv64 => false,
    else => true,
};

/// Whether this build can start itself again.
pub const supported = builtin.is_test and served and !builtin.single_threaded and std.process.can_spawn;

const is_windows = builtin.target.os.tag == .windows;

/// The variable that names the shared file to a child.
const variable = "SHAKEDOWN_ISOLATED";
/// Where the shared files are, from the directory a test runs in.
const directory = ".zig-cache/shakedown/isolated";
/// What a shared file begins with.
const stamp: u64 = 0x5348_414b_4544_4f31;
/// What the child writes to its standard error before it answers: what the case
/// wrote is all before it.
const answered_line = "shakedown: request {d} is answered\n";
/// The most of a child's standard error a report shows.
const most_said = 64 * 1024;
/// How long a killed child's output may take to end, and an answered request's
/// to be in the log.
const drain: Span = .literal("2s");
/// The longest message a test runner may send: the names of its tests.
const most_message = 64 * 1024 * 1024;

/// What a request asks of the child.
pub const Request = enum(u32) {
    /// The run: every case until one fails.
    run,
    /// One case, from the request's choices.
    replay,
    /// As `replay`, its notes and its error's trace written to standard error.
    report,
};

/// What the child says a request came to.
pub const Outcome = enum(u32) {
    /// Nothing yet.
    none,
    passed,
    discarded,
    /// A case failed with the error given; its tape is the recorded one.
    failed,
    /// The run ended with the error given and no failing case.
    ended,
};

/// A count that goes up by one with each case begun.
const CaseNumber = enum(u32) { none, _ };
const Running = enum(u32) { no, yes, _ };
/// The number of a request, from 1.
const RequestNumber = enum(u32) { none, _ };

/// The head of the shared file. One executable writes and reads it, so its layout
/// is its own.
const Shared = struct {
    stamp: u64,
    /// The choices each of the storages after it holds.
    capacity: u32,
    /// Which of the test's isolated checks the requests are for.
    call: u32,
    /// The request's number, one more for each.
    number: u32,
    request: u32,
    choices: u32,
    /// The number of the request answered last.
    answered: aegis.Atomic(RequestNumber),
    outcome: u32,
    err: u32,
    /// Whether the line that ends what the request wrote is on its way
    /// (`answered_line`).
    is_marked: u32,
    /// How long a case may run before the child takes its parent for gone:
    /// longer than this parent lets one.
    gone_after: Span,
    begun: aegis.Atomic(CaseNumber),
    running: aegis.Atomic(Running),
    /// Where the case running came from, as the report says it.
    origin_len: u32,
    origin: [240]u8,

    fn isAnswered(s: *const Shared) bool {
        return s.answered.load(.acquire) == @as(RequestNumber, @fromBackingInt(s.number));
    }
};

/// The shared file's parts: its head, the request's choices, and what the child's
/// source records, its choices, their bounds and its spans in that order.
const View = struct {
    shared: *Shared,
    request: []u64,
    recording: []align(8) u8,

    const head = std.mem.alignForward(usize, @sizeOf(Shared), 16);
    const per_choice = 2 * @sizeOf(u64) + @sizeOf(Tape.Span);

    /// The bytes a file for `capacity` choices takes; null past what an address counts.
    fn size(capacity: u32) ?usize {
        const all = @as(u64, capacity) * (@sizeOf(u64) + per_choice) + head;
        return std.math.cast(usize, all);
    }

    /// `memory` is `size(capacity)` bytes.
    fn of(memory: []align(std.heap.page_size_min) u8, capacity: u32) View {
        const requested = head + @as(usize, capacity) * @sizeOf(u64);
        return .{
            .shared = @ptrCast(memory.ptr), // safe: the memory begins on a page, and `head` holds a Shared
            .request = @ptrCast(@as([]align(8) u8, @alignCast(memory[head..requested]))), // safe: `head` is a multiple of 16
            .recording = @alignCast(memory[requested..]), // safe: whole u64s after `head`
        };
    }

    fn recorded(v: View) struct { choices: []u64, bounds: []u64, spans: []Tape.Span } {
        const words = @as(usize, v.shared.capacity) * @sizeOf(u64);
        return .{
            .choices = @ptrCast(@as([]align(8) u8, @alignCast(v.recording[0..words]))), // safe: whole u64s from an aligned start
            .bounds = @ptrCast(@as([]align(8) u8, @alignCast(v.recording[words..][0..words]))), // safe: as the choices
            .spans = @ptrCast(@as([]align(8) u8, @alignCast(v.recording[2 * words ..]))), // safe: as the choices; a span needs less
        };
    }
};

/// The checks of the current test that were given `isolate`, counted so that the
/// child knows which of them a request is for.
var calls: struct { of: u64 = 0, request: u32 = 0, count: u32 = 0 } = .{};

/// Which of its test's isolated checks this call is, from 0. A test runs from its
/// start for each request, and begins to count again.
fn callOf(src: std.lang.SourceLocation, request: u32) u32 {
    var hash: std.hash.Wyhash = .init(0);
    for ([_][]const u8{ src.module, src.file, src.fn_name }) |part| {
        hash.update(part);
        hash.update(&.{0});
    }
    const of = hash.final();
    if (calls.of == of and calls.request == request) {
        calls.count += 1;
    } else calls = .{ .of = of, .request = request };
    return calls.count;
}

/// The child's end: what `check` reads a request from and answers it to.
pub const Hand = struct {
    view: View,

    /// Whether the request is for the check at `src` called now.
    pub fn asks(h: *const Hand, src: std.lang.SourceLocation) bool {
        const s = h.view.shared;
        return callOf(src, s.number) == s.call and !s.isAnswered();
    }

    pub fn request(h: *const Hand) Request {
        return std.enums.fromInt(Request, h.view.shared.request) orelse .run;
    }

    pub fn choices(h: *const Hand) []const u64 {
        return h.view.request[0..@min(h.view.shared.choices, h.view.request.len)];
    }

    /// The source of a run's cases, recording where the parent can read it. The
    /// tape stays there once the source is let go: the parent reads it later.
    pub fn source(h: *const Hand) Source {
        @memset(h.view.recording, 0);
        const recorded = h.view.recorded();
        return .recordingIn(.{ .prng = 0 }, recorded.choices, recorded.bounds, recorded.spans);
    }

    /// A case from `origin` begins; `last` is the source as the case before left it.
    pub fn begin(h: *Hand, last: *const Source, origin: anytype) void {
        const s = h.view.shared;
        // A choice's bound is never 0, so the bounds say how many were drawn.
        const recorded = h.view.recorded();
        @memset(recorded.bounds[0..last.tape().bounds.len], 0);
        @memset(recorded.spans[0..last.tape().spans.len], .{ .start = 0, .end = 0, .depth = 0 });
        s.origin_len = @intCast(fitted(&s.origin, origin).len); // safe: at most the room's 240
        s.begun.store(@fromBackingInt(@backingInt(s.begun.load(.monotonic)) +% 1), .release);
        s.running.store(.yes, .release);
    }

    pub fn end(h: *Hand) void {
        h.view.shared.running.store(.no, .release);
    }

    pub fn answered(h: *const Hand) bool {
        return h.view.shared.isAnswered();
    }

    /// Answers the request. What the parent is to read of this process is
    /// written before: a runner may forward it later than the answer arrives, so
    /// the parent waits for the line that ends it.
    pub fn answer(h: *Hand, outcome: Outcome, err: ?anyerror) void {
        const s = h.view.shared;
        s.outcome = @backingInt(outcome);
        s.err = if (err) |e| @intFromError(e) else 0;
        // Without its line the parent does not wait for it.
        s.is_marked = @intFromBool(if (stderr.print(answered_line, .{s.number})) true else |_| false);
        s.answered.store(@fromBackingInt(s.number), .release);
    }
};

/// `label` written in `room`; one that does not fit ends in three dots there.
fn fitted(room: []u8, label: anytype) []const u8 {
    return std.mem.print(room, "{f}", .{label}) catch {
        @memcpy(room[room.len - 3 ..], "...");
        return room;
    };
}

/// The child's hand, for the life of the process: its guard reads it.
var hand: ?Hand = null;

/// Which end this process is.
pub const Role = union(enum) {
    parent,
    /// Null when the file the parent named cannot be had: the property is then
    /// not run, and the parent hears that it was not.
    child: ?*Hand,
};

pub fn role(gpa: Allocator) Allocator.Error!Role {
    if (hand) |*h| return .{ .child = h };
    const path = std.testing.environ.getAlloc(gpa, variable) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        else => return .parent,
    };
    defer gpa.free(path);
    hand = .{ .view = openView(path) catch return .{ .child = null } };
    if (std.Thread.spawn(.{}, guard, .{hand.?.view.shared})) |thread| {
        thread.detach();
    } else |err| {
        notice.warn("a case that hangs outlives a test run that is killed: its process has no thread to end it: {t}", .{err});
    }
    return .{ .child = &hand.? };
}

/// The shared file at `path`, mapped until the process ends.
fn openView(path: []const u8) !View {
    const io = std.testing.io;
    const file = try Io.Dir.openFileAbsolute(io, path, .{ .mode = .read_write });
    const len = std.math.cast(usize, (try file.stat(io)).size) orelse return error.TooLong;
    if (len < View.head) return error.TooShort;
    const map = try Io.File.MemoryMap.create(io, file, .{ .len = len });
    if (map.section == null) return error.NotShared;
    const shared: *const Shared = @ptrCast(map.memory.ptr); // safe: a page's start, `head` bytes of it checked above
    if (shared.stamp != stamp or View.size(shared.capacity) != len) return error.NotShared;
    return .of(map.memory, shared.capacity);
}

/// Ends the process once a case has run for longer than the parent lets one:
/// the parent is gone then.
fn guard(shared: *const Shared) void {
    const io = Io.Threaded.global_single_threaded.io();
    const most = shared.gone_after;
    const quarter = most.divTrunc(4) catch aegis.assert.never("four is neither 0 nor -1");
    const wait: Io.Clock.Duration = .{ .raw = quarter.toIoDuration(), .clock = .awake };
    var before = shared.begun.load(.acquire);
    var since = awake(io);
    while (true) {
        wait.sleep(io) catch aegis.assert.never("nobody cancels a thread that is no task");
        const begun = shared.begun.load(.acquire);
        const now = awake(io);
        if (begun != before or shared.running.load(.acquire) != .yes) {
            before = begun;
            since = now;
        } else if (since.saturatingDurationTo(now).compare(most) != .lt) std.process.abort();
    }
}

/// How a case ended its process.
pub const Died = struct {
    /// Null where the system does not say.
    term: ?std.process.Child.Term,
    /// What its panic said, without what changes from case to case.
    said: u64,
};

/// What a request came to, as the parent sees it.
pub const Answer = union(enum) {
    passed,
    discarded,
    failed: anyerror,
    died: Died,
    /// A case ran past its limit.
    hung,
    /// The run ended with no failing case, and this error.
    ended: anyerror,
    /// The child did not come to the property: `Parent.why`.
    lost,

    /// Whether `a` and `b` are one failure.
    pub fn same(a: Answer, b: Answer) bool {
        return switch (a) {
            .failed => |err| b == .failed and b.failed == err,
            .died => |died| b == .died and b.died.said == died.said and std.meta.eql(b.died.term, died.term),
            .hung => b == .hung,
            .passed, .discarded, .ended, .lost => false,
        };
    }
};

const Error = Allocator.Error || error{Lost};

/// A child and what is read of it. It stays where it is made: its reader's parts
/// point to one another.
const Process = struct {
    /// Killed and reaped by `deinit`, or waited for once taken out.
    child: aegis.own.OwnedIo(std.process.Child, kill),
    streams: Io.File.MultiReader.Buffer(1),
    reader: Io.File.MultiReader,
    log: aegis.own.File,
    /// The test's place among the runner's own.
    index: u32,

    fn kill(child: *std.process.Child, io: Io) void {
        child.kill(io);
    }
};

/// The parent's end. `init` fills it where it stays; `deinit` ends the child.
pub const Parent = struct {
    gpa: Allocator,
    io: Io,
    src: std.lang.SourceLocation,
    waits: Waits,
    dir: aegis.own.Dir,
    /// The shared file's name in `dir`, and the log's.
    names: [2][20]u8,
    path: [:0]u8,
    file: aegis.own.File,
    map: Io.File.MemoryMap,
    view: View,
    spans: std.ArrayList(Tape.Span) = .empty,
    process: ?*Process = null,
    /// Where the current request's part of the log begins.
    log_from: u64 = 0,
    /// What the child could not do, after `lost`, and the error it was.
    why: []const u8 = "",
    cause: ?anyerror = null,

    /// `max_choices` is the property's, whose source records in the shared file.
    pub fn init(p: *Parent, gpa: Allocator, src: std.lang.SourceLocation, given: Isolation, max_choices: u32) !void {
        const io = std.testing.io;
        const waits = given.waits();
        const size = View.size(max_choices) orelse return error.TooManyChoices;
        const dir = try Io.Dir.cwd().createDirPathOpen(io, directory, .{});
        errdefer dir.close(io);
        var random: [8]u8 = undefined;
        io.random(&random);
        const name = std.fmt.hex(std.mem.readInt(u64, &random, .little));
        const names: [2][20]u8 = .{ name ++ ".map".*, name ++ ".log".* };
        const file = try dir.createFile(io, &names[0], .{ .read = true, .exclusive = true });
        errdefer {
            file.close(io);
            cache.forget(io, dir, &names[0]);
        }
        try file.setLength(io, size);
        const path = try dir.realPathFileAlloc(io, &names[0], gpa);
        errdefer gpa.free(path);
        var map = try Io.File.MemoryMap.create(io, file, .{ .len = size, .populate = false });
        errdefer map.destroy(io);
        if (map.section == null) return error.NotShared;
        const view: View = .of(map.memory, max_choices);
        view.shared.* = .{
            .stamp = stamp,
            .capacity = max_choices,
            .call = callOf(src, 0),
            .number = 0,
            .request = 0,
            .choices = 0,
            .answered = .init(.none),
            .outcome = 0,
            .err = 0,
            .is_marked = 0,
            .gone_after = waits.limit.saturatingMul(2).saturatingAdd(waits.start),
            .begun = .init(.none),
            .running = .init(.no),
            .origin_len = 0,
            .origin = @splat(0),
        };
        p.* = .{ .gpa = gpa, .io = io, .src = src, .waits = waits, .dir = .init(dir), .names = names, .path = path, .file = .init(file), .map = map, .view = view };
    }

    pub fn deinit(p: *Parent) void {
        _ = p.end();
        p.map.destroy(p.io);
        p.file.deinit(p.io);
        for (&p.names) |*name| cache.forget(p.io, p.dir.borrow().*, name);
        p.dir.deinit(p.io);
        p.gpa.free(p.path);
        p.spans.deinit(p.gpa);
        p.* = undefined;
    }

    /// Asks the child for `request`, of `choices`, starting one where there is none.
    pub fn ask(p: *Parent, request: Request, choices: []const u64) Allocator.Error!Answer {
        return p.answerTo(request, choices) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            error.Lost => {
                _ = p.end();
                return .lost;
            },
        };
    }

    fn answerTo(p: *Parent, request: Request, choices: []const u64) Error!Answer {
        const s = p.view.shared;
        const process = p.process orelse try p.start();
        const room = @min(choices.len, p.view.request.len);
        @memcpy(p.view.request[0..room], choices[0..room]);
        s.choices = @intCast(room); // safe: at most the capacity, a u32
        s.request = @backingInt(request);
        s.number +%= 1;
        s.running.store(.no, .release);
        p.log_from = (process.log.borrow().stat(p.io) catch |err| return p.lose("its log was not measured", err)).size;
        var index: [4]u8 = undefined;
        std.mem.writeInt(u32, &index, process.index, .little);
        try p.send(process, .run_test, &index);

        var seen = s.begun.load(.acquire);
        var since = awake(p.io);
        // Whether the process, its answer given, ended or hangs in what the test
        // does after the property: the answer stands.
        const over = while (true) {
            const message = p.receive(process, p.pace()) catch |err| switch (err) {
                error.OutOfMemory, error.Lost => |e| return e,
                error.TimedOut => {
                    const now = awake(p.io);
                    const begun = s.begun.load(.acquire);
                    if (begun != seen) {
                        seen = begun;
                        since = now;
                        continue;
                    }
                    const stood = since.saturatingDurationTo(now);
                    if (s.running.load(.acquire) == .yes) {
                        if (stood.compare(p.waits.limit) == .lt) continue;
                        // A panic can take longer to print its trace than a case may run.
                        if (stood.compare(p.waits.limit.saturatingAdd(p.waits.start)) == .lt and try p.panicking()) continue;
                        // One that ended while something it started kept its
                        // output open died, and did not hang.
                        const term = p.end();
                        if (killed(term)) return .hung;
                        return .{ .died = .{ .term = term, .said = try p.saidHash() } };
                    }
                    if (stood.compare(p.waits.start) == .lt) continue;
                    if (s.isAnswered()) break true;
                    return p.lose("the test did not come to the property in time", error.Timeout);
                },
                error.Ended => {
                    const term = p.end();
                    if (s.isAnswered()) break true;
                    if (s.running.load(.acquire) != .yes) return p.lose("its process ended outside a case", null);
                    return .{ .died = .{ .term = term, .said = try p.saidHash() } };
                },
            };
            if (message.tag == @backingInt(std.zig.Server.Message.Tag.test_results)) break false;
        };
        if (!s.isAnswered()) return p.lose("the test ended and had not come to the property", null);
        if (!over) try p.heard();
        const answer: Answer = switch (std.enums.fromInt(Outcome, s.outcome) orelse .none) {
            .none => return p.lose("it gave no answer", null),
            .passed => .passed,
            .discarded => .discarded,
            .failed => .{ .failed = p.givenError() },
            .ended => .{ .ended = p.givenError() },
        };
        // What the case kept went with its allocator: nothing runs after it there.
        if (over or (answer == .failed and answer.failed == error.Leaked)) _ = p.end();
        return answer;
    }

    /// Waits until the log has what the child wrote before its answer, two
    /// seconds at most: a runner that keeps the tests in one more process has it
    /// from there, and may write it after the test's result. A cancel waits as long.
    fn heard(p: *Parent) Allocator.Error!void {
        if (p.view.shared.is_marked == 0) return;
        const before = p.io.swapCancelProtection(.blocked);
        defer _ = p.io.swapCancelProtection(before);
        const from = awake(p.io);
        const look: Io.Clock.Duration = .{ .raw = Span.literal("1ms").toIoDuration(), .clock = .awake };
        while (from.saturatingDurationTo(awake(p.io)).compare(drain) == .lt) {
            const text = try p.logged(p.gpa);
            defer p.gpa.free(text);
            if (beforeAnswer(text, p.view.shared.number) != null) return;
            look.sleep(p.io) catch aegis.assert.never("cancels are blocked");
        }
    }

    fn givenError(p: *const Parent) anyerror {
        const code = std.math.cast(@Int(.unsigned, @bitSizeOf(anyerror)), p.view.shared.err) orelse return error.Unexpected;
        return if (code == 0) error.Unexpected else @errorFromInt(code); // safe: the child, this same executable, wrote an error of its own
    }

    /// How often the parent looks at the child: eight times within a case's limit.
    fn pace(p: *const Parent) Span {
        const eighth = p.waits.limit.divTrunc(8) catch aegis.assert.never("eight is neither 0 nor -1");
        return within(eighth, .literal("1ms"), .literal("100ms"));
    }

    /// The tape of the last case the child ran, as far as it had drawn. Valid
    /// until the next request.
    pub fn tape(p: *Parent) Allocator.Error!Tape {
        const recorded = p.view.recorded();
        const drawn = std.mem.findScalar(u64, recorded.bounds, 0) orelse recorded.bounds.len;
        p.spans.clearRetainingCapacity();
        for (recorded.spans) |span| {
            // One still open when the case ended, and the room past them, end at 0.
            if (span.end <= span.start or span.end > drawn) continue;
            try p.spans.append(p.gpa, span);
        }
        return .{ .choices = recorded.choices[0..drawn], .bounds = recorded.bounds[0..drawn], .spans = p.spans.items };
    }

    /// Where the last case came from.
    pub fn origin(p: *const Parent) []const u8 {
        const s = p.view.shared;
        return s.origin[0..@min(s.origin_len, s.origin.len)];
    }

    /// What the child wrote to its standard error in the last request, up to its
    /// answer; the end of it where that is long. The caller frees it.
    pub fn said(p: *Parent, gpa: Allocator) Allocator.Error![]u8 {
        const text = try p.logged(p.gpa);
        defer p.gpa.free(text);
        return gpa.dupe(u8, beforeAnswer(text, p.view.shared.number) orelse text);
    }

    /// The log's part of the last request.
    fn logged(p: *Parent, gpa: Allocator) Allocator.Error![]u8 {
        var bytes: std.ArrayList(u8) = .empty;
        defer bytes.deinit(gpa);
        try bytes.ensureTotalCapacityPrecise(gpa, most_said);
        const len = p.readLog(bytes.allocatedSlice()) catch 0; // a log that is not read says nothing
        return gpa.dupe(u8, bytes.allocatedSlice()[0..len]);
    }

    fn readLog(p: *Parent, room: []u8) !usize {
        const log = try p.dir.borrow().openFile(p.io, &p.names[1], .{});
        defer log.close(p.io);
        const size = (try log.stat(p.io)).size;
        return log.readPositionalAll(p.io, room, @max(@min(p.log_from, size), size -| room.len));
    }

    /// Whether the child has said that it panics.
    fn panicking(p: *Parent) Allocator.Error!bool {
        const text = try p.said(p.gpa);
        defer p.gpa.free(text);
        return panicLine(text).len > 0;
    }

    /// A hash of what the panic said, with each word that has a digit left out:
    /// an address, a length or an index changes as a case shrinks.
    fn saidHash(p: *Parent) Allocator.Error!u64 {
        const text = try p.said(p.gpa);
        defer p.gpa.free(text);
        return panicHash(text);
    }

    fn lose(p: *Parent, why: []const u8, cause: ?anyerror) Error {
        if (cause) |err| if (err == error.OutOfMemory) return error.OutOfMemory;
        p.why = why;
        p.cause = cause;
        return error.Lost;
    }

    /// Starts a child and finds the test in it.
    fn start(p: *Parent) Error!*Process {
        const exe = std.process.executablePathAlloc(p.io, p.gpa) catch |err| return p.lose("the test's executable was not found", err);
        defer p.gpa.free(exe);
        var environ = std.testing.environ.createMap(p.gpa) catch |err| return p.lose("the environment was not read", err);
        defer environ.deinit();
        try environ.put(variable, p.path);
        var seed: [32]u8 = undefined;
        const seed_flag = std.mem.print(&seed, "--seed=0x{x}", .{std.testing.random_seed}) catch aegis.assert.never("the flag and a u32 in hex are 17 bytes at most");
        const log = p.dir.borrow().createFile(p.io, &p.names[1], .{ .read = true }) catch |err| return p.lose("its log was not made", err);
        const process = p.gpa.create(Process) catch |err| {
            log.close(p.io);
            return err;
        };
        process.log = .init(log);
        process.index = 0;
        process.child = .init(std.process.spawn(p.io, .{
            .argv = &.{ exe, "--listen=-", seed_flag, "--cache-dir=.zig-cache" },
            .environ_map = &environ,
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .{ .file = process.log.borrow().* },
            .pgid = if (is_windows) null else 0,
            .create_no_window = true,
        }) catch |err| {
            process.log.deinit(p.io);
            p.gpa.destroy(process);
            return p.lose("its process was not started", err);
        });
        process.reader.init(p.gpa, p.io, process.streams.toStreams(), &.{process.child.borrow().stdout.?});
        p.process = process;
        p.log_from = 0;

        try p.send(process, .query_test_metadata, &.{});
        const names = while (true) {
            const message = p.receive(process, p.waits.start) catch |err| switch (err) {
                error.OutOfMemory, error.Lost => |e| return e,
                error.TimedOut => return p.lose("the test runner did not list its tests in time", error.Timeout),
                error.Ended => return p.lose("the test runner ended before it listed its tests", null),
            };
            if (message.tag == @backingInt(std.zig.Server.Message.Tag.test_metadata)) break message.body;
        };
        process.index = indexOf(names, p.src) orelse return p.lose("no test of its runner is the one src names: give the test's own @src()", null);
        return process;
    }

    /// Ends the child, if there is one, with every process of its group, and
    /// reaps it. How it ended, where the system says. A cancel waits for it, and
    /// each wait here has an end.
    fn end(p: *Parent) ?std.process.Child.Term {
        const process = p.process orelse return null;
        p.process = null;
        const before = p.io.swapCancelProtection(.blocked);
        defer _ = p.io.swapCancelProtection(before);
        defer {
            process.log.deinit(p.io);
            p.gpa.destroy(process);
        }
        if (comptime is_windows) {
            process.reader.deinit();
            process.child.deinit(p.io);
            return null;
        }
        var child: std.process.Child = undefined;
        process.child.take(&child);
        const id = child.id orelse return null;
        endGroup(id);
        // A runner may keep the tests in one more process, which ends when it
        // does: the output ends with the last that could write to the file.
        const until = after(p.io, drain);
        const over = while (true) {
            process.reader.fill(4096, until) catch |err| break err;
            process.reader.reader(0).tossBuffered();
        };
        switch (over) {
            error.EndOfStream => {},
            error.Timeout => notice.warn("a process that a case started is left running, and may write to its output still", .{}),
            else => |err| notice.warn("the output of a case's process was not read to its end: {t}", .{err}),
        }
        process.reader.deinit();
        child.stdin.?.close(p.io);
        child.stdout.?.close(p.io);
        // Std's own wait has no end, and a process the system holds may not go.
        return reaped(p.io, id, if (p.waits.start.compare(drain) == .lt) drain else p.waits.start);
    }

    fn send(p: *Parent, process: *Process, tag: std.zig.Client.Message.Tag, body: []const u8) Error!void {
        var bytes: [12]u8 = undefined;
        std.mem.writeInt(u32, bytes[0..4], @backingInt(tag), .little);
        std.mem.writeInt(u32, bytes[4..8], @intCast(body.len), .little); // safe: a test's index or nothing
        @memcpy(bytes[8..][0..body.len], body);
        process.child.borrow().stdin.?.writeStreamingAll(p.io, bytes[0 .. 8 + body.len]) catch |err| return p.lose("its process took no request", err);
    }

    const Message = struct { tag: u32, body: []const u8 };

    /// The runner's next message, its body valid until the next; `TimedOut`
    /// after `wait`, and `Ended` when its output did.
    fn receive(p: *Parent, process: *Process, wait: Span) (Error || error{ TimedOut, Ended })!Message {
        const until = after(p.io, wait);
        const r = process.reader.reader(0);
        while (true) {
            const have = r.buffered();
            if (have.len >= 8) {
                const len = std.mem.readInt(u32, have[4..8], .little);
                if (len > most_message) return p.lose("its output is no test runner's", null);
                if (have.len - 8 >= len) {
                    r.toss(8 + @as(usize, len));
                    return .{ .tag = std.mem.readInt(u32, have[0..4], .little), .body = have[8..][0..len] };
                }
            }
            process.reader.fill(4096, until) catch |err| switch (err) {
                error.Timeout => return error.TimedOut,
                error.EndOfStream => return error.Ended,
                else => |e| return p.lose("its output was not read", e),
            };
        }
    }
};

/// The part of a request's log that was written before its answer; null where
/// `text` has no answer to it.
fn beforeAnswer(text: []const u8, number: u32) ?[]const u8 {
    var buffer: [64]u8 = undefined;
    const line = std.mem.print(&buffer, answered_line, .{number}) catch aegis.assert.never("the line and a u32 are 42 bytes at most");
    return text[0 .. std.mem.find(u8, text, line) orelse return null];
}

/// Kills every process of the group `leader` leads.
fn endGroup(leader: std.posix.pid_t) void {
    std.posix.kill(-leader, .KILL) catch |err| switch (err) {
        // Each of its processes has ended.
        error.ProcessNotFound => {},
        else => |e| {
            // What Darwin says of a group of which only the ended leader is left.
            if (comptime builtin.target.os.tag.isDarwin()) if (e == error.PermissionDenied) return;
            notice.warn("the processes a case started were not ended with it: {t}", .{e});
        },
    };
}

/// How the child `id` ended, its entry with the system let go; null when it has not
/// within `most`. The task's cancels are blocked.
fn reaped(io: Io, id: std.posix.pid_t, most: Span) ?std.process.Child.Term {
    const from = awake(io);
    const look: Io.Clock.Duration = .{ .raw = Span.literal("1ms").toIoDuration(), .clock = .awake };
    while (true) {
        var status: if (builtin.link_libc) c_int else i32 = 0;
        const answer = std.posix.system.waitpid(id, &status, std.posix.W.NOHANG);
        switch (std.posix.errno(answer)) {
            .SUCCESS => if (answer != 0) return Io.Threaded.statusToTerm(@bitCast(status)),
            .INTR => {},
            else => |e| {
                notice.warn("how a case's process ended is not known: {t}", .{e});
                return null;
            },
        }
        if (from.saturatingDurationTo(awake(io)).compare(most) != .lt) {
            notice.warn("a case's process was killed and has not ended in {f}: it is left", .{most});
            return null;
        }
        look.sleep(io) catch aegis.assert.never("cancels are blocked");
    }
}

/// Whether the parent's own signal ended the child, or nothing says what did.
fn killed(term: ?std.process.Child.Term) bool {
    if (comptime is_windows) return true; // which has no such signal, and says nothing
    const t = term orelse return true;
    return t == .signal and t.signal == .KILL;
}

/// The index of the test `src` lies in among the names of a `test_metadata`
/// message; null when none is it, or the message is no such one. A test's name
/// is its file's path with dots, the containers it lies in, and its own.
fn indexOf(body: []const u8, src: std.lang.SourceLocation) ?u32 {
    if (body.len < 8) return null;
    const text_len = std.mem.readInt(u32, body[0..4], .little);
    const count = std.mem.readInt(u32, body[4..8], .little);
    if (@as(u64, count) * 8 + text_len != body.len - 8) return null;
    const offsets = body[8..][0 .. @as(usize, count) * 4];
    const text = body[body.len - text_len ..];
    var by_name: ?u32 = null;
    var several = false;
    for (0..count) |i| {
        const offset = std.mem.readInt(u32, offsets[i * 4 ..][0..4], .little);
        if (offset >= text.len) return null;
        const rest = text[offset..];
        const name = rest[0 .. std.mem.findScalar(u8, rest, 0) orelse return null];
        if (!std.mem.endsWith(u8, name, src.fn_name)) continue;
        const before = name[0 .. name.len - src.fn_name.len];
        if (before.len > 0 and before[before.len - 1] != '.') continue;
        if (inFile(before, src.file)) return @intCast(i); // safe: below the count, a u32
        if (by_name != null) several = true;
        by_name = @intCast(i); // safe: as above
    }
    return if (several) null else by_name;
}

/// Whether a test's name up to its own part begins with `file`'s path, dotted.
fn inFile(before: []const u8, file: []const u8) bool {
    const stem = file[0 .. std.mem.findScalarLast(u8, file, '.') orelse file.len];
    if (before.len <= stem.len or before[stem.len] != '.') return false;
    for (before[0..stem.len], stem) |have, want| {
        const dotted = if (want == '/' or want == '\\') '.' else want;
        if (have != dotted) return false;
    }
    return true;
}

/// What the first line of a panic or a fault says; empty where `text` has none.
fn panicLine(text: []const u8) []const u8 {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (std.mem.find(u8, line, "panic: ")) |at| return line[at..];
        if (std.mem.find(u8, line, " at address ")) |at| return line[0..at];
    }
    return "";
}

fn panicHash(text: []const u8) u64 {
    var hash: std.hash.Wyhash = .init(0);
    const line = panicLine(text);
    var at: usize = 0;
    while (at < line.len) {
        var end = at;
        var digits = false;
        while (end < line.len and std.ascii.isAlphanumeric(line[end])) : (end += 1) digits = digits or std.ascii.isDigit(line[end]);
        if (end == at) end += 1;
        if (!digits) hash.update(line[at..end]);
        at = end;
    }
    return hash.final();
}

test "a test is found by its own name in its file, and a message that is none finds nothing" {
    const src: std.lang.SourceLocation = .{ .module = "root", .file = "net/tcp.zig", .fn_name = "test.connects", .line = 1, .column = 1 };
    const names = [_][]const u8{ "net.udp.test.connects", "net.tcp.test.reconnects", "net.tcp.Server.test.connects" };
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(std.testing.allocator);
    const gpa = std.testing.allocator;
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(gpa);
    try body.appendNTimes(gpa, 0, 8 + names.len * 8);
    for (names, 0..) |name, i| {
        std.mem.writeInt(u32, body.items[8 + i * 4 ..][0..4], @intCast(text.items.len), .little);
        try text.appendSlice(gpa, name);
        try text.append(gpa, 0);
    }
    std.mem.writeInt(u32, body.items[0..4], @intCast(text.items.len), .little);
    std.mem.writeInt(u32, body.items[4..8], names.len, .little);
    try body.appendSlice(gpa, text.items);
    try expect.equal(2, indexOf(body.items, src).?);
    var elsewhere = src;
    elsewhere.file = "tcp.zig";
    // Two tests have the name, and neither lies in the file.
    try expect.equal(null, indexOf(body.items, elsewhere));
    elsewhere.fn_name = "test.reconnects";
    try expect.equal(1, indexOf(body.items, elsewhere).?);
    for (0..body.items.len) |len| try expect.equal(null, indexOf(body.items[0..len], src));
    std.mem.writeInt(u32, body.items[4..8], std.math.maxInt(u32), .little);
    try expect.equal(null, indexOf(body.items, src));
}

test "two panics are one when only their numbers differ" {
    const a = "thread 71 panic: index out of bounds: index 12, len 8\nsrc/a.zig:3:1: 0x1f in f\n";
    try expect.equal(panicHash(a), panicHash("note\nthread 9 panic: index out of bounds: index 900, len 1\n"));
    try std.testing.expect(panicHash(a) != panicHash("thread 71 panic: integer overflow\n"));
    try expect.equal(panicHash("Segmentation fault at address 0x7fab\n"), panicHash("Segmentation fault at address 0x0\n"));
    try expect.equal(panicHash(""), panicHash("nothing of the kind\n"));
}

test "a label that does not fit ends in dots" {
    const Label = struct {
        text: []const u8,

        pub fn format(l: @This(), w: *Io.Writer) Io.Writer.Error!void {
            try w.writeAll(l.text);
        }
    };
    var room: [8]u8 = undefined;
    try std.testing.expectEqualStrings("12345678", fitted(&room, Label{ .text = "12345678" }));
    try std.testing.expectEqualStrings("12345...", fitted(&room, Label{ .text = "123456789" }));
}

test "the parent does not wait for a line its child could not write" {
    if (!supported) return error.SkipZigTest;
    var p: Parent = undefined;
    try p.init(std.testing.allocator, @src(), .{ .limit = .fromSeconds(1) }, 16);
    defer p.deinit();
    const from = awake(p.io);
    try p.heard();
    try std.testing.expect(from.saturatingDurationTo(awake(p.io)).compare(drain) == .lt);
}

test "a process that does not end is waited for no longer than said, and one that ends says how" {
    if (is_windows or !std.process.can_spawn) return error.SkipZigTest;
    const io = std.testing.io;
    const protection = io.swapCancelProtection(.blocked);
    defer _ = io.swapCancelProtection(protection);
    // It ends with its input.
    var child = try std.process.spawn(io, .{ .argv = &.{"/bin/cat"}, .stdin = .pipe, .stdout = .ignore, .stderr = .ignore });
    try expect.equal(null, reaped(io, child.id.?, .literal("5ms")));
    child.stdin.?.close(io);
    try expect.equal(std.process.Child.Term{ .exited = 0 }, reaped(io, child.id.?, .literal("1m")).?);
}

test "what a request's process wrote ends where it answered that request" {
    const log = "a note\nshakedown: request 12 is answered\nthe test goes on\n";
    try std.testing.expectEqualStrings("a note\n", beforeAnswer(log, 12).?);
    try std.testing.expect(beforeAnswer(log, 1) == null);
    try std.testing.expect(beforeAnswer("a note\nshakedown: request 12", 12) == null);
}

test "a child waits for its own parent's limit, whatever its test's other checks have" {
    if (!supported) return error.SkipZigTest;
    for ([_]i64{ 1, 100 }) |seconds| {
        var p: Parent = undefined;
        try p.init(std.testing.allocator, @src(), .{ .limit = .fromSeconds(seconds), .start = .fromSeconds(5) }, 16);
        defer p.deinit();
        try expect.equal(nanoseconds.span(.fromSeconds(2 * seconds + 5)), p.view.shared.gone_after);
    }
}

test "the shared file's parts lie apart, each as large as it must be" {
    const gpa = std.testing.allocator;
    const size = View.size(100).?;
    const memory = try gpa.alignedAlloc(u8, .fromByteUnits(std.heap.page_size_min), size);
    defer gpa.free(memory);
    @memset(memory, 0);
    const view: View = .of(memory, 100);
    view.shared.capacity = 100;
    const recorded = view.recorded();
    try expect.equal(100, view.request.len);
    try expect.equal(100, recorded.choices.len);
    try expect.equal(100, recorded.bounds.len);
    try expect.equal(100, recorded.spans.len);
    try std.testing.expect(@intFromPtr(view.request.ptr) >= @intFromPtr(memory.ptr) + @sizeOf(Shared));
    try expect.equal(@intFromPtr(memory.ptr) + size, @intFromPtr(recorded.spans.ptr + 100));
    // A source records where the parent looks for it.
    const h: Hand = .{ .view = view };
    @memset(view.recording, 0xaa);
    var source = h.source();
    const mark = source.begin();
    _ = source.below(9);
    source.end(mark);
    // The tape is there, and ends where the draws did, after the source too.
    for (0..2) |i| {
        try expect.equal(9, recorded.bounds[0]);
        try expect.equal(1, recorded.spans[0].end);
        try std.testing.expect(std.mem.allEqual(u64, recorded.bounds[1..], 0));
        for (recorded.spans[1..]) |span| try expect.equal(0, span.end);
        if (i == 0) source.deinit();
    }
}
