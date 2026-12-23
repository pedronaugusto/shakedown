//! Which simulation is beneath an `Io`, asked through the `Io` itself: a wake
//! of a word nobody waits on, which a simulation knows by its address and
//! answers before it counts, traces or schedules anything. Whatever wraps the
//! simulation passes it on as it passes on any wake, a `Layer`, a `Clock` or a
//! vtable copied by hand; an `Io` with no simulation beneath wakes nobody. A
//! wrapper whose own `futexWake` does not pass on a wake hides what it wraps.
const std = @import("std");
const Io = std.Io;

/// Never written, and no wait is on it; a variable, so that its address is
/// no other's.
var word: u32 = 0;
/// What a simulation says of itself: its context, and of the task that calls,
/// which number it has among the simulation's and whether its cancel
/// protection is blocked.
pub const Simulation = struct {
    context: *anyopaque,
    task: *const fn (context: *anyopaque) u64,
    blocked: *const fn (context: *anyopaque) bool,
};

/// The simulation that answered this thread's question.
threadlocal var answered: ?Simulation = null;

/// The simulation beneath `io`, as it answered.
pub fn ask(io: Io) ?Simulation {
    answered = null;
    defer answered = null;
    io.vtable.futexWake(io.userdata, &word, 1);
    return answered;
}

/// Whether a wake of `ptr` is the question.
pub fn asked(ptr: *const u32) bool {
    return ptr == &word;
}

/// Answers a wake that is the question, for `simulation`: false for any other.
pub fn answer(ptr: *const u32, simulation: Simulation) bool {
    if (!asked(ptr)) return false;
    answered = simulation;
    return true;
}
