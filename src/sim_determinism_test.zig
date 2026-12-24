//! One seed, one run: the conformance workload's trace hash repeats for
//! every seed, is the same on fibers and on threads, and is fixed for each
//! Zig release, so a change to what a simulation decides, or in what order,
//! fails here and is made on purpose.
const std = @import("std");
const expect = @import("expect.zig");
const builtin = @import("builtin");
const testing = std.testing;
const shakedown = @import("shakedown.zig");
const Sim = shakedown.Sim;

fn workload(io: std.Io) !void {
    try shakedown.conformance.run(testing.allocator, io, .{});
}

fn traceHash(seed: u64, executor: Sim.Executor) !u64 {
    const sim = try Sim.init(testing.allocator, .{ .seed = seed, .executor = executor, .yield_per_million = 50_000 });
    defer sim.deinit();
    try expect.equal(Sim.Outcome.finished, sim.run(workload, .{sim.io()}));
    return sim.trace().hash();
}

/// The digest of the first thousand seeds' trace hashes, in order, on each Zig
/// release shakedown is built with. A digest changes when a simulation's
/// decisions or their order change, and then on every release; a release's std
/// may make other calls for the same workload, which is a line of its own here,
/// with what std changed. A release shakedown no longer builds with has none.
///
/// At a new Zig release, run this test on the old one first, with the new
/// release's changes in place (`ZIG=<the old zig> bay dev test
/// "-Dtest-filter=a thousand seeds"`). Where the old digest still holds, std
/// alone moved the runs: add the new release's line, the test naming its
/// digest, with what std changed, then drop the old release's line once
/// shakedown requires the new one. Where it does not hold, shakedown's own
/// runs changed, and that is explained before any digest is written.
// B4 extends the fixture with files, hard links and mmap, including input digests.
// B5 adds the node namespace to each record; scheduler choices are unchanged.
// A listing resumes by cookie, so one that removes what it listed skips nothing.
// The files check reads its file back with aegis's whole-file read: a stat, then reads to the end.
// The files check makes its scratch directory under .zig-cache/tmp.
// The cancel-protection check's task waits for its cancel at a sleep once the protection is
// lifted, where one check missed a cancel asked for after the lift.
// An operation on a file and a written memory map leave a digest of their bytes and what came of them.
const goldens = [_]struct { zig: []const u8, digest: u64 }{
    // Event.waitTimeout reads the clock for its deadline before it waits, where 0.17.0's did not.
    .{ .zig = "0.17.1", .digest = 0x45b37d42d2de13ae },
};

test "a thousand seeds of the conformance workload repeat their runs, and the runs are fixed" {
    var digest: u64 = 0;
    for (0..1000) |seed| {
        const hash = try traceHash(seed, .auto);
        try expect.equal(hash, try traceHash(seed, .auto));
        digest = std.hash.int(digest ^ hash);
    }
    // Zig master's std moves from build to build: its runs repeat, and are fixed at no digest.
    if (builtin.zig_version.pre != null) return;
    const zig = builtin.zig_version_string;
    for (goldens) |golden| if (std.mem.eql(u8, golden.zig, zig)) {
        if (golden.digest == digest) return;
        std.debug.print("the runs changed on Zig {s}: their digest is 0x{x:0>16}, fixed at 0x{x:0>16}\n", .{ zig, digest, golden.digest });
        return error.RunsChanged;
    };
    std.debug.print("no digest is fixed for Zig {s}, whose runs have 0x{x:0>16}: a release shakedown is built with has a line in `goldens`\n", .{ zig, digest });
    return error.NoGoldenForThisZig;
}

test "fibers and threads make the same run of a seed" {
    for (0..20) |seed| try expect.equal(try traceHash(seed, .auto), try traceHash(seed, .threads));
}
