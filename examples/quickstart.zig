//! A retry loop tested on a simulation, where no time is spent asleep.
// --- README:quickstart ---
const std = @import("std");
const shakedown = @import("shakedown");

/// The code under test: sleeps one second, then two, then four between its tries.
fn retry(io: std.Io, succeeds: u32, attempts: *u32) std.Io.Cancelable!void {
    var seconds: i64 = 1;
    while (true) : (seconds *= 2) {
        attempts.* += 1;
        if (attempts.* == succeeds) return;
        try io.sleep(.fromSeconds(seconds), .awake);
    }
}

pub fn main(init: std.process.Init) !void {
    const sim = try shakedown.Sim.init(init.gpa, .{ .seed = 1 });
    defer sim.deinit();
    const began = sim.now(.awake);
    var attempts: u32 = 0;
    // The simulation's time jumps to the end of each sleep, so this returns at once.
    if (sim.run(retry, .{ sim.io(), 3, &attempts }) != .finished) return error.NotFinished;
    const slept = began.durationTo(sim.now(.awake));
    var buffer: [64]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(init.io, &buffer);
    try stdout.interface.print("{d} attempts over {d} seconds\n", .{ attempts, slept.toSeconds() });
    try stdout.interface.flush();
}
// --- README:quickstart ---
