//! A retry loop with backoff, tested without waiting: the code under test
//! sleeps on a `shakedown.Clock`, and the test moves the clock. Then an
//! allocator that counts, a `FaultIo` that fails a file's sync, the retry
//! again on a `Sim`, where time jumps to each timer by itself, and a property
//! `check` runs over a hundred cases.
//!
//! `zig build examples` builds AND runs this; `zig build docs -- usage`
//! extracts the region between the usage markers into README.md, so the
//! program a reader copies is code CI executes.

// --- README:usage ---
const std = @import("std");
const Io = std.Io;
const shakedown = @import("shakedown");

/// The code under test: tries until the attempt numbered `succeeds`, sleeping
/// one second, then two, then four between tries.
fn retry(io: Io, succeeds: u32, attempts: *u32) Io.Cancelable!void {
    var seconds: i64 = 1;
    while (true) : (seconds *= 2) {
        attempts.* += 1;
        if (attempts.* == succeeds) return;
        try io.sleep(.fromSeconds(seconds), .awake);
    }
}

/// The property: a number printed and parsed back is the same number.
fn roundTrip(_: void, c: *shakedown.Case) !void {
    const x = shakedown.gen.int(c.source, u64);
    var buffer: [20]u8 = undefined;
    const text = try std.mem.print(&buffer, "{d}", .{x});
    if (try std.fmt.parseUnsigned(u64, text, 10) != x) return error.RoundTrip;
}

pub fn main(init: std.process.Init) !void {
    var clock: shakedown.Clock = .init(init.io, .{});
    const io = clock.io();
    const start = Io.Timestamp.now(io, .awake);

    var attempts: u32 = 0;
    var task = try io.concurrent(retry, .{ io, 3, &attempts });

    // Wait until the task sleeps, then let exactly its backoff pass. Both
    // waits share one deadline in real time, on the base.
    const patience: Io.Timeout = .{ .deadline = .fromNow(init.io, .{ .raw = .fromSeconds(10), .clock = .awake }) };
    try clock.awaitArmed(1, patience);
    clock.advance(.fromSeconds(1));
    try clock.awaitArmed(1, patience);
    std.debug.assert(clock.advanceToNext().?.nanoseconds == Io.Duration.fromSeconds(2).nanoseconds);
    try task.await(io);

    std.debug.assert(attempts == 3);
    std.debug.assert(start.durationTo(.now(io, .awake)).nanoseconds == Io.Duration.fromSeconds(3).nanoseconds);

    // An allocator that counts, for a test that bounds what code allocates.
    var counting: shakedown.alloc.Counting = .init(std.heap.page_allocator);
    const gpa = counting.allocator();
    const bytes = try gpa.alloc(u8, 100);
    gpa.free(bytes);
    std.debug.assert(counting.peak_bytes == 100);
    std.debug.assert(counting.live_bytes == 0);

    // Fail the first sync of a file, and count every call on the way.
    const dir = try Io.Dir.cwd().createDirPathOpen(init.io, ".zig-cache/shakedown-example", .{});
    defer dir.close(init.io);
    const fio = try shakedown.FaultIo.init(init.gpa, init.io, .{ .plan = &.{
        .{ .at = .{ .nth = .{ .call = .fileSync, .n = 1 } }, .fault = .{ .fail = error.InputOutput } },
    } });
    defer fio.deinit();
    const head = try dir.createFile(fio.io(), "HEAD", .{});
    defer head.close(fio.io());
    try head.writePositionalAll(fio.io(), "ref", 0);
    if (head.sync(fio.io())) |_| unreachable else |err| std.debug.assert(err == error.InputOutput);
    try head.sync(fio.io());
    std.debug.assert(fio.count(.fileSync) == 2);

    // The retry on a simulation: its tasks, its sleeps and its every
    // choice are the simulation's, so no test thread moves time.
    const sim = try shakedown.Sim.init(init.gpa, .{ .seed = 1 });
    defer sim.deinit();
    var tries: u32 = 0;
    const began = sim.now(.awake);
    std.debug.assert(sim.run(retry, .{ sim.io(), 3, &tries }) == .finished);
    std.debug.assert(began.durationTo(sim.now(.awake)).nanoseconds == Io.Duration.fromSeconds(3).nanoseconds);

    // A property over a hundred cases. It holds, so `check` returns; one
    // that failed would be shrunk, and printed with the tape that replays it.
    try shakedown.check(init.gpa, {}, roundTrip, .{ .cases = 100 });
}
// --- README:usage ---
