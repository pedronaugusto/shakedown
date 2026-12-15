//! Allocators for tests: one that counts, one that never reuses an address,
//! one that never resizes in place, one that sees frees of unwiped memory,
//! one that sees frees of memory not erased, one that sees calls made
//! under a lock, and one that checks for leaks without a stack trace per
//! allocation.

/// Counts calls, failures and bytes live, at their peak and in total.
pub const Counting = @import("alloc/Counting.zig");
/// Never hands out an address twice, so a use after free faults.
pub const Quarantine = @import("alloc/Quarantine.zig");
/// Refuses every resize and remap, so allocation counts repeat run to run.
pub const NoResize = @import("alloc/NoResize.zig");
/// Notes blocks freed while they still hold bytes that must not outlive
/// their owner: a key, a token, a password.
pub const Unwiped = @import("alloc/Unwiped.zig");
/// Checks every block is erased, every byte zero, by the time it is freed.
pub const Erased = @import("alloc/Erased.zig");
/// Counts the calls made while a lock is held: `LockProbe(Lock)` for the
/// lock's type.
pub const LockProbe = @import("alloc/lock_probe.zig").LockProbe;
/// Checks for leaks as `std.testing.allocator` does, without its stack
/// trace per allocation; `Untraced.run` names a leak by running again traced.
pub const Untraced = @import("alloc/Untraced.zig");
