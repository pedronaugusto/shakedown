//! A field drawn by the test's own function that the struct does not have.
const std = @import("std");
const shakedown = @import("shakedown");
const T = struct { a: u8 };
fn drawn(s: *shakedown.Source) u8 {
    return shakedown.gen.int(s, u8);
}
export fn reject() bool {
    var source = shakedown.Source.init(std.heap.page_allocator, .{ .prng = 0 }) catch return false;
    defer source.deinit();
    return if (shakedown.gen.anyWith(&source, T, std.heap.page_allocator, .{ .b = drawn })) |_| true else |_| false;
}
