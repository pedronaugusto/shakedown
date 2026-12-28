//! A repeat without its most: how long would the longest text be?
const std = @import("std");
const shakedown = @import("shakedown");
export fn reject() bool {
    var source = shakedown.Source.init(std.heap.page_allocator, .{ .prng = 0 }) catch return false;
    defer source.deinit();
    return if (shakedown.gen.pattern(&source, std.heap.page_allocator, "a{2,}")) |_| true else |_| false;
}
