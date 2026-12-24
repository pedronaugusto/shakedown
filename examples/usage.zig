//! A retry loop with backoff, tested without waiting: the code under test
//! sleeps on a `shakedown.Clock`, and the test moves the clock. Then an
//! allocator that counts, a `FaultIo` that fails the sync of a file made
//! durable through airlock, the retry again on a `Sim`, where time jumps to
//! each timer by itself, and a property `check` runs over a hundred cases.
//!
//! `zig build examples` builds AND runs this; `zig build docs -- usage`
//! extracts the region between the usage markers into README.md, so the
//! snippet a reader copies is code CI executes.

const std = @import("std");
const Io = std.Io;
const aegis = @import("aegis");
const shakedown = @import("shakedown");
const airlock = @import("airlock");
const airlock_testing = @import("airlock.testing");

/// How often the code under test tried.
const Attempts = aegis.units.Count(struct {}, u32);
/// The attempts so far, counted by the code's task and read by the test's.
const Tried = aegis.Atomic(Attempts);

/// The code under test: tries until the attempt numbered `succeeds`, sleeping
/// one second, then two, then four between tries.
fn retry(io: Io, succeeds: Attempts, attempts: *Tried) Io.Cancelable!void {
    var backoff: aegis.units.Duration(.second, u32) = .fromRaw(1);
    while (true) {
        _ = attempts.fetchAddWrapping(.fromRaw(1), .acq_rel);
        if (attempts.load(.acquire).eql(succeeds)) return;
        try io.sleep(backoff.toIoDuration(), .awake);
        backoff = backoff.saturatingMul(2);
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
    // --- README:usage ---

    var clock: shakedown.Clock = .init(init.io, .{});
    const io = clock.io();
    const start = Io.Timestamp.now(io, .awake);

    var attempts: Tried = .init(.fromRaw(0));
    var task = try io.concurrent(retry, .{ io, Attempts.fromRaw(3), &attempts });

    // Wait until the task sleeps, then let exactly its backoff pass. Both
    // waits share one deadline in real time, on the base.
    const patience: Io.Timeout = .{ .deadline = .fromNow(init.io, .{ .raw = .fromSeconds(10), .clock = .awake }) };
    try clock.awaitArmed(1, patience);
    clock.advance(.fromSeconds(1));
    try clock.awaitArmed(1, patience);
    std.debug.assert(clock.advanceToNext().?.nanoseconds == Io.Duration.fromSeconds(2).nanoseconds);
    try task.await(io);

    std.debug.assert(attempts.load(.acquire).eql(.fromRaw(3)));
    std.debug.assert(start.durationTo(.now(io, .awake)).nanoseconds == Io.Duration.fromSeconds(3).nanoseconds);

    // An allocator that counts, for a test that bounds what code allocates.
    var counting: shakedown.alloc.Counting = .init(std.heap.page_allocator);
    const gpa = counting.allocator();
    const bytes = try gpa.alloc(u8, 100);
    gpa.free(bytes);
    std.debug.assert(counting.peak_bytes == 100);
    std.debug.assert(counting.live_bytes == 0);

    // Fail the first sync of a file made durable through airlock, and count
    // every call on the way. airlock's syncs go past the Io they are given;
    // its seam over a FaultIo makes each one a step a plan can fail.
    const dir = try Io.Dir.cwd().createDirPathOpen(init.io, ".zig-cache/shakedown-example", .{});
    defer dir.close(init.io);
    const fio = try shakedown.FaultIo.init(init.gpa, init.io, .{ .trace = .all });
    defer fio.deinit();
    const seam = try airlock_testing.Seam.over(init.gpa, fio, .{ .plan = &.{
        airlock_testing.fail(airlock_testing.data_sync, 1, airlock_testing.io_error),
    } });
    defer seam.destroy();
    const head = try dir.createFile(seam.io(), "HEAD", .{});
    defer head.close(seam.io());
    try head.writePositionalAll(seam.io(), "ref", 0);
    if (airlock.syncFile(seam.io(), head, .{})) |_| unreachable else |err| std.debug.assert(err == error.InputOutput);
    std.debug.assert(seam.syncs() == 1);
    std.debug.assert(fio.count(.dirCreateFile) == 1);

    // The retry on a simulation: its tasks, its sleeps and its every
    // choice are the simulation's, so no test thread moves time.
    const sim = try shakedown.Sim.init(init.gpa, .{ .seed = 1 });
    defer sim.deinit();
    var tries: Tried = .init(.fromRaw(0));
    const began = sim.now(.awake);
    std.debug.assert(sim.run(retry, .{ sim.io(), Attempts.fromRaw(3), &tries }) == .finished);
    std.debug.assert(began.durationTo(sim.now(.awake)).nanoseconds == Io.Duration.fromSeconds(3).nanoseconds);

    // A property over a hundred cases. It holds, so `check` returns; one
    // that failed would be shrunk, and printed with the tape that replays it.
    try shakedown.check(init.gpa, {}, roundTrip, .{ .cases = 100 });

    // --- README:usage ---
}
