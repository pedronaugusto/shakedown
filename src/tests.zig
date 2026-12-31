//! The test root: every unit test, and the tests that drive the package
//! from outside.

/// preflight's test runner backs `std.testing.allocator` with shakedown's
/// quarantine in the hardened run, and finds it as `@import("shakedown")`: in
/// shakedown's own tests, this module, which is shakedown's sources.
pub const alloc = @import("alloc.zig");
/// shakedown's assertions, as `@import("shakedown").expect` finds them from a
/// file the suite shares with another module (the fuzzing runner's).
pub const expect = @import("expect.zig");

test {
    _ = @import("b6_test.zig");
    _ = @import("fs_test.zig");
    _ = @import("net_test.zig");
    _ = @import("net_datagram_test.zig");
    _ = @import("process_test.zig");
    _ = @import("sim/programs/Pipes.zig");
    _ = @import("sim/programs/Heap.zig");
    _ = @import("sim/programs/Model.zig");
    _ = @import("sim/fs/Model.zig");
    _ = @import("sim/fs/names.zig");
    _ = @import("sim/fs/classes.zig");
    _ = @import("classes_test.zig");
    _ = @import("shakedown.zig");
    _ = @import("layer.zig");
    _ = @import("asking.zig");
    _ = @import("tasks.zig");
    _ = @import("Clock.zig");
    _ = @import("nanoseconds.zig");
    _ = @import("alloc/Counting.zig");
    _ = @import("alloc/Quarantine.zig");
    _ = @import("alloc/NoResize.zig");
    _ = @import("alloc/Unwiped.zig");
    _ = @import("alloc/Erased.zig");
    _ = @import("alloc/lock_probe.zig");
    _ = @import("alloc/Untraced.zig");
    _ = @import("CountingWriter.zig");
    _ = @import("corpus.zig");
    _ = @import("Source.zig");
    _ = @import("Steps.zig");
    _ = @import("match.zig");
    _ = @import("plan.zig");
    _ = @import("trace.zig");
    _ = @import("io_call.zig");
    _ = @import("FaultIo.zig");
    _ = @import("every/fault.zig");
    _ = @import("every.zig");
    _ = @import("every/crash.zig");
    _ = @import("gen.zig");
    _ = @import("gen_test.zig");
    _ = @import("Pattern.zig");
    _ = @import("utf8.zig");
    _ = @import("shrink.zig");
    _ = @import("check.zig");
    _ = @import("kept.zig");
    _ = @import("cache.zig");
    _ = @import("stderr.zig");
    _ = @import("at_once_test.zig");
    _ = @import("linearizable_test.zig");
    _ = @import("Shares.zig");
    _ = @import("snapshot.zig");
    _ = @import("snapshot/Pending.zig");
    _ = @import("snapshot/diff.zig");
    _ = @import("isolate.zig");
    _ = @import("isolate_test.zig");
    _ = @import("target.zig");
    _ = @import("Sim.zig");
    _ = @import("sim/Core.zig");
    _ = @import("sim/Watchdog.zig");
    _ = @import("sim/os_thread.zig");
    _ = @import("sim/Region.zig");
    _ = @import("sim/executor.zig");
    _ = @import("conformance.zig");
    _ = @import("determinism.zig");
    _ = @import("layer_test.zig");
    _ = @import("swarm_test.zig");
    _ = @import("points_test.zig");
    _ = @import("clock_test.zig");
    _ = @import("alloc/Quarantine.zig");
    _ = @import("quarantine_test.zig");
    _ = @import("no_resize_test.zig");
    _ = @import("unwiped_test.zig");
    _ = @import("erased_test.zig");
    _ = @import("lock_probe_test.zig");
    _ = @import("fault_test.zig");
    _ = @import("every_fault_test.zig");
    _ = @import("check_test.zig");
    _ = @import("sample_test.zig");
    _ = @import("growth.zig");
    _ = @import("growth_test.zig");
    _ = @import("reader.zig");
    _ = @import("reader_test.zig");
    _ = @import("target_test.zig");
    _ = @import("fuzz.zig");
    _ = @import("crash.zig");
    _ = @import("wide.zig");
    _ = @import("parsers_test.zig");
    _ = @import("explore.zig");
    _ = @import("linearizable.zig");
    _ = @import("explore_test.zig");
    _ = @import("shrink_challenge_test.zig");
    _ = @import("sim_test.zig");
    _ = @import("sim_tasks_test.zig");
    _ = @import("sim_bugs_test.zig");
    _ = @import("sim_determinism_test.zig");
    _ = @import("sim_options_test.zig");
    _ = @import("reference_test.zig");
    _ = @import("conformance_test.zig");
}

test {
    _ = @import("bench_test.zig");
    _ = @import("leak_test.zig");
}
