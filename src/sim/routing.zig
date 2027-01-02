//! Select a node before entering the one shared outer fault layer.
const std = @import("std");
const Io = std.Io;
const Core = @import("Core.zig");
const layer = @import("../layer.zig");
const asking = @import("../asking.zig");
const State = struct { context: *Core.Context };
const overrides_by_slot = blk: {
    var overrides: layer.Overrides = .{};
    for (@typeInfo(Io.VTable).@"struct".field_names) |name| @field(overrides, name) = forwarder(name);
    break :blk overrides;
};
pub const Routing = layer.Layer(State, overrides_by_slot);
const Beneath = struct {
    pub inline fn of(u: ?*anyopaque) Io {
        const l = Routing.of(u);
        _ = Core.of(l.state.context);
        return l.base;
    }
};
fn forwarder(comptime name: []const u8) @FieldType(Io.VTable, name) {
    // The question which simulation is beneath (`asking.zig`) is answered for
    // the node routed to: the fault layer beneath is shared, and would answer
    // for the first.
    if (comptime std.mem.eql(u8, name, "futexWake")) return &struct {
        fn f(u: ?*anyopaque, ptr: *const u32, max_waiters: u32) void {
            if (asking.answer(ptr, Core.simulation(Routing.of(u).state.context))) return;
            const b = Beneath.of(u);
            b.vtable.futexWake(b.userdata, ptr, max_waiters);
        }
    }.f;
    return layer.forwarder(Beneath, name);
}
