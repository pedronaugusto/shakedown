const std = @import("std");
const expect = @import("expect.zig");
const builtin = @import("builtin");
const Sim = @import("Sim.zig");
const Io = std.Io;
const t = std.testing;
const Source = @import("Source.zig");
const Model = @import("sim/net/Model.zig");
const shakedown = @import("shakedown.zig");

test "an abortive AFD disconnect on a simulated stream ends its pending receive and resets its peer, its handle left for its owner to close" {
    if (comptime builtin.target.os.tag != .windows) return error.SkipZigTest; // AFD is Windows' socket driver; no other system has its control
    const windows = std.os.windows;
    const sim = try Sim.init(t.allocator, .{ .watchdog = null });
    defer sim.deinit();
    _ = sim.net();
    const Work = struct {
        fn receive(io: Io, handle: Io.net.Socket.Handle) !usize {
            var buf: [8]u8 = undefined;
            var vectors = [_][]u8{&buf};
            return (try (try io.operate(.{ .net_read = .{ .socket_handle = handle, .data = &vectors } })).net_read).data_len;
        }
        fn run(io: Io) !void {
            const pair = try Io.net.Socket.createPair(io, .{});
            defer pair[0].close(io);
            defer pair[1].close(io);
            var pending = try io.concurrent(receive, .{ io, pair[0].handle });
            const info: windows.AFD.PARTIAL_DISCONNECT_INFO = .{ .DisconnectMode = .{ .SEND = true, .RECEIVE = true, .ABORTIVE = true }, .Timeout = -1 };
            const done = try io.operate(.{ .device_io_control = .{
                .file = .{ .handle = pair[0].handle, .flags = .{ .nonblocking = false } },
                .code = windows.IOCTL.AFD.PARTIAL_DISCONNECT,
                .in = std.mem.asBytes(&info),
            } });
            try expect.equal(windows.NTSTATUS.SUCCESS, done.device_io_control.u.Status);
            try expect.equal(@as(usize, 0), try pending.await(io));
            var buf: [1]u8 = undefined;
            var vectors = [_][]u8{&buf};
            try expect.failure(error.ConnectionResetByPeer, (try io.operate(.{ .net_read = .{ .socket_handle = pair[1].handle, .data = &vectors } })).net_read);
        }
    };
    try finished(sim.run(Work.run, .{sim.io()}));
}

test "a device control the simulation has no model of ends the run as unmodeled, naming its code" {
    const sim = try Sim.init(t.allocator, .{ .watchdog = null });
    defer sim.deinit();
    _ = sim.net();
    const Work = struct {
        fn run(io: Io) !void {
            const pair = try Io.net.Socket.createPair(io, .{});
            defer pair[0].close(io);
            defer pair[1].close(io);
            const file: Io.File = .{ .handle = pair[0].handle, .flags = .{ .nonblocking = false } };
            _ = try io.operate(.{ .device_io_control = if (builtin.target.os.tag == .windows)
                .{ .file = file, .code = std.os.windows.IOCTL.AFD.POLL }
            else
                .{ .file = file, .code = 0x5401, .arg = null } });
        }
    };
    const outcome = sim.run(Work.run, .{sim.io()});
    try t.expect(outcome == .unmodeled);
    try t.expect(outcome.unmodeled.call == .device_io_control);
    const want: u32 = if (builtin.target.os.tag == .windows) @bitCast(std.os.windows.IOCTL.AFD.POLL) else 0x5401;
    try expect.equal(want, outcome.unmodeled.code.?);
}

test "a network call in a run without a network ends the run as unmodeled, where it answered Unexpected" {
    const sim = try Sim.init(t.allocator, .{ .watchdog = null, .net = null });
    defer sim.deinit();
    const Work = struct {
        fn run(io: Io) !void {
            const address = try Io.net.IpAddress.parseIp4("127.0.0.1", 80);
            var server = try address.listen(io, .{});
            server.deinit(io);
        }
    };
    const outcome = sim.run(Work.run, .{sim.io()});
    try t.expect(outcome == .unmodeled);
    try t.expect(outcome.unmodeled.code == null);
}

test "Net local pair preserves bytes and half close" {
    const sim = try Sim.init(t.allocator, .{ .watchdog = null });
    defer sim.deinit();
    _ = sim.net();
    const Work = struct {
        fn run(io: Io) !void {
            const pair = try Io.net.Socket.createPair(io, .{});
            defer pair[0].close(io);
            defer pair[1].close(io);
            const a: Io.net.Stream = .{ .socket = pair[0] };
            const b: Io.net.Stream = .{ .socket = pair[1] };
            try expect.equal(5, try (try io.operate(.{ .net_write = .{ .socket_handle = a.socket.handle, .header = "hello", .data = &.{}, .splat = 1, .control = &.{} } })).net_write);
            try a.shutdown(io, .send);
            var buf: [8]u8 = undefined;
            var vectors = [_][]u8{&buf};
            try expect.equal(5, (try b.readWithControl(io, &vectors, &.{})).data_len);
            try t.expectEqualStrings("hello", buf[0..5]);
            try expect.equal(0, (try b.readWithControl(io, &vectors, &.{})).data_len);
        }
    };
    const result = sim.run(Work.run, .{sim.io()});
    if (result == .failed) return result.failed;
    try t.expect(result == .finished);
}

test "Net nodes own isolated disks" {
    const sim = try Sim.init(t.allocator, .{ .watchdog = null });
    defer sim.deinit();
    const a = try sim.node("a", .{});
    const b = try sim.node("b", .{});
    try a.fs().write("only-a", "a");
    try expect.failure(error.FileNotFound, b.fs().read(t.allocator, "only-a"));
}

fn finished(result: Sim.Outcome) !void {
    if (result == .failed) return result.failed;
    try t.expect(result == .finished);
}
fn write(io: Io, stream: Io.net.Stream, bytes: []const u8) !usize {
    const value = try (try io.operate(.{ .net_write = .{ .socket_handle = stream.socket.handle, .header = bytes, .data = &.{} } })).net_write;
    return value;
}
fn read(io: Io, stream: Io.net.Stream, bytes: []u8) !usize {
    var vectors = [_][]u8{bytes};
    return (try stream.readWithControl(io, &vectors, &.{})).data_len;
}
fn timeout(ns: i96) Io.Timeout {
    return .{ .duration = .{ .raw = .fromNanoseconds(ns), .clock = .awake } };
}

test "Net TCP handshake latency bandwidth ordered bytes and reset" {
    const sim = try Sim.init(t.allocator, .{ .watchdog = null, .schedule = .fifo });
    defer sim.deinit();
    const addr = try Io.net.IpAddress.parseIp4("10.0.0.3", 8080);
    const a = try sim.node("a", .{});
    const b = try sim.node("b", .{ .addresses = &.{addr} });
    try sim.net().link(a, b, .{ .latency = .{ .fixed = .fromMicroseconds(10) }, .bandwidth = 1000000, .buffer = 8 });
    const Work = struct {
        fn run(s: *Sim, left: *Sim.Node, right: *Sim.Node, address: Io.net.IpAddress) !void {
            var server = try address.listen(right.io(), .{});
            defer server.deinit(right.io());
            const start = s.now(.awake).nanoseconds;
            const client = try address.connect(left.io(), .{ .mode = .stream });
            defer client.close(left.io());
            try expect.equal(20000, s.now(.awake).nanoseconds - start);
            const peer = try server.accept(right.io());
            defer peer.close(right.io());
            try expect.equal(8, try write(left.io(), client, "123456789"));
            var buf: [8]u8 = undefined;
            try expect.equal(8, try read(right.io(), peer, &buf));
            try t.expectEqualStrings("12345678", &buf);
            try expect.equal(38000, s.now(.awake).nanoseconds - start);
            try expect.equal(1, try write(left.io(), client, "9"));
            try expect.equal(1, try read(right.io(), peer, &buf));
            s.net().resetConnections(left, right);
            try expect.failure(error.ConnectionResetByPeer, read(right.io(), peer, &buf));
        }
    };
    try finished(sim.run(Work.run, .{ sim, a, b, addr }));
}

test "Net UDP duplicate peek truncate loss timeout and canceled batches" {
    const sim = try Sim.init(t.allocator, .{ .watchdog = null, .schedule = .fifo });
    defer sim.deinit();
    const aa = try Io.net.IpAddress.parseIp4("10.1.0.1", 9000);
    const ba = try Io.net.IpAddress.parseIp4("10.1.0.2", 9001);
    const a = try sim.node("a", .{ .addresses = &.{aa} });
    const b = try sim.node("b", .{ .addresses = &.{ba} });
    try sim.net().link(a, b, .{ .duplicate_per_million = 1000000 });
    const Work = struct {
        fn run(s: *Sim, left: *Sim.Node, right: *Sim.Node, x: Io.net.IpAddress, y: Io.net.IpAddress) !void {
            const send = try x.bind(left.io(), .{ .mode = .dgram });
            defer send.close(left.io());
            const receive = try y.bind(right.io(), .{ .mode = .dgram });
            defer receive.close(right.io());
            try send.send(left.io(), &y, "abcdef");
            var buf: [3]u8 = undefined;
            var messages = [_]Io.net.IncomingMessage{.init};
            const op: Io.Operation = .{ .net_receive = .{ .socket_handle = receive.handle, .message_buffer = &messages, .data_buffer = &buf, .flags = .{} } };
            const err, const count = (try right.io().operate(op)).net_receive;
            if (err) |e| return e;
            try expect.equal(1, count);
            try t.expect(messages[0].flags.trunc);
            try t.expectEqualStrings("abc", messages[0].data);
            const second_err, const second_count = (try right.io().operate(op)).net_receive;
            if (second_err) |e| return e;
            try expect.equal(1, second_count);
            try s.net().link(left, right, .{ .loss_per_million = 1000000 });
            try send.send(left.io(), &y, "lost");
            try expect.failure(error.Timeout, right.io().operateTimeout(op, timeout(1000)));
            var storage: [1]Io.Operation.Storage = undefined;
            var batch = Io.Batch.init(&storage);
            batch.addAt(0, op);
            try expect.failure(error.Timeout, batch.awaitConcurrent(right.io(), timeout(1000)));
            batch.cancel(right.io());
            try t.expect(batch.next() == null);
            batch.addAt(0, op);
            batch.cancel(right.io());
            try t.expect(batch.next() == null);
        }
    };
    try finished(sim.run(Work.run, .{ sim, a, b, aa, ba }));
}

test "Net Unix namespace, orderly close and reset" {
    const sim = try Sim.init(t.allocator, .{ .watchdog = null });
    defer sim.deinit();
    const a = try sim.node("a", .{});
    const b = try sim.node("b", .{});
    const Work = struct {
        fn run(left: *Sim.Node, right: *Sim.Node) !void {
            const address = try Io.net.UnixAddress.init("/test.sock");
            var server = try address.listen(left.io(), .{});
            defer server.deinit(left.io());
            try expect.failure(error.FileNotFound, address.connect(right.io()));
            const client = try address.connect(left.io());
            const peer = try server.accept(left.io());
            defer peer.close(left.io());
            try expect.equal(2, try write(left.io(), client, "ok"));
            var buf: [2]u8 = undefined;
            try expect.equal(2, try read(left.io(), peer, &buf));
            // An orderly close: the peer reads the end of the stream, and
            // what it then sends draws a reset.
            client.close(left.io());
            try expect.equal(0, try read(left.io(), peer, &buf));
            try expect.failure(error.ConnectionResetByPeer, write(left.io(), peer, "late"));
            // A close that leaves bytes unread resets the peer at once.
            const second = try address.connect(left.io());
            const other = try server.accept(left.io());
            defer other.close(left.io());
            try expect.equal(2, try write(left.io(), other, "no"));
            try left.io().sleep(.fromMilliseconds(1), .awake);
            second.close(left.io());
            try expect.failure(error.ConnectionResetByPeer, read(left.io(), other, &buf));
        }
    };
    try finished(sim.run(Work.run, .{ a, b }));
}

test "Net DNS case folding family port unknown names and queue close" {
    const sim = try Sim.init(t.allocator, .{ .watchdog = null });
    defer sim.deinit();
    const node = try sim.node("service", .{});
    try sim.net().dns("Service.Example.", node);
    const Work = struct {
        fn run(io: Io) !void {
            var storage: [16]Io.net.HostName.LookupResult = undefined;
            var queue = Io.Queue(Io.net.HostName.LookupResult).init(&storage);
            try io.vtable.netLookup(io.userdata, try .init("SERVICE.EXAMPLE."), &queue, .{ .port = 443 });
            const canonical = try queue.getOne(io);
            try t.expect(canonical == .canonical_name);
            const address = try queue.getOne(io);
            try expect.equal(443, address.address.getPort());
            try expect.failure(error.Closed, queue.getOne(io));
            var unknown = Io.Queue(Io.net.HostName.LookupResult).init(&storage);
            try expect.failure(error.UnknownHostName, io.vtable.netLookup(io.userdata, try .init("missing"), &unknown, .{ .port = 443 }));
            try expect.failure(error.Closed, unknown.getOne(io));
        }
    };
    try finished(sim.run(Work.run, .{sim.io()}));
}

test "Net DNS answers localhost and its subdomains with the loopback addresses, the asking node's own, and an address with itself" {
    const sim = try Sim.init(t.allocator, .{ .watchdog = null });
    defer sim.deinit();
    const Work = struct {
        fn addresses(io: Io, name: []const u8, family: ?Io.net.IpAddress.Family) ![2]?Io.net.IpAddress {
            var storage: [16]Io.net.HostName.LookupResult = undefined;
            var queue = Io.Queue(Io.net.HostName.LookupResult).init(&storage);
            try io.vtable.netLookup(io.userdata, try .init(name), &queue, .{ .port = 8080, .family = family });
            var found: [2]?Io.net.IpAddress = .{ null, null };
            var n: usize = 0;
            while (queue.getOne(io)) |result| switch (result) {
                .address => |a| {
                    found[n] = a;
                    n += 1;
                },
                .canonical_name => {},
            } else |err| try expect.equal(error.Closed, err);
            return found;
        }

        fn run(io: Io) !void {
            // RFC 6761 §6.3: IPv4's loopback first, then IPv6's, on the port asked.
            for ([_][]const u8{ "localhost", "LocalHost.", "api.localhost" }) |name| {
                const both = try addresses(io, name, null);
                try t.expect(both[0].?.eql(&try .parse("127.0.0.1", 8080)));
                try t.expect(both[1].?.eql(&try .parse("::1", 8080)));
            }
            const six = try addresses(io, "localhost", .ip6);
            try t.expect(six[0].?.eql(&try .parse("::1", 8080)));
            try t.expect(six[1] == null);
            // The name reaches a server on the node's own loopback.
            var listener = try (try Io.net.IpAddress.parse("127.0.0.1", 8080)).listen(io, .{});
            defer listener.deinit(io);
            const stream = try (try Io.net.HostName.init("localhost")).connect(io, 8080, .{ .mode = .stream });
            stream.close(io);
            (try listener.accept(io)).close(io);
            // An address written out is a name of its own, in its family alone.
            const literal = try addresses(io, "127.0.0.1", null);
            try t.expect(literal[0].?.eql(&try .parse("127.0.0.1", 8080)));
            try t.expect(literal[1] == null);
            try expect.failure(error.UnknownHostName, addresses(io, "127.0.0.1", .ip6));
            const dialed = try (try Io.net.HostName.init("127.0.0.1")).connect(io, 8080, .{ .mode = .stream });
            dialed.close(io);
            (try listener.accept(io)).close(io);
            // A name that only ends in the letters is no subdomain.
            var storage: [4]Io.net.HostName.LookupResult = undefined;
            var queue = Io.Queue(Io.net.HostName.LookupResult).init(&storage);
            try expect.failure(error.UnknownHostName, io.vtable.netLookup(io.userdata, try .init("notlocalhost"), &queue, .{ .port = 1 }));
        }
    };
    try finished(sim.run(Work.run, .{sim.io()}));
}

test "Net a lookup canceled before it starts closes its queue, so a canceled connect to a name ends" {
    const sim = try Sim.init(t.allocator, .{ .watchdog = null, .schedule = .fifo, .async_start = .eager });
    defer sim.deinit();
    try sim.net().dns("service.test", try sim.node("service", .{}));
    const Work = struct {
        fn dial(io: Io) !void {
            const stream = try (try Io.net.HostName.init("service.test")).connect(io, 80, .{ .mode = .stream });
            stream.close(io);
        }
        fn look(io: Io, queue: *Io.Queue(Io.net.HostName.LookupResult)) !void {
            try (try Io.net.HostName.init("service.test")).lookup(io, queue, .{ .port = 80 });
        }
        fn run(io: Io) !void {
            var dialing = try io.concurrent(dial, .{io});
            try expect.failure(error.Canceled, dialing.cancel(io));
            var storage: [16]Io.net.HostName.LookupResult = undefined;
            var queue: Io.Queue(Io.net.HostName.LookupResult) = .init(&storage);
            var looking = try io.concurrent(look, .{ io, &queue });
            try expect.failure(error.Canceled, looking.cancel(io));
            try expect.failure(error.Closed, queue.getOne(io));
        }
    };
    try finished(sim.run(Work.run, .{sim.io()}));
}

test "Net a connection to a loopback address comes from the same loopback address, as a kernel's does" {
    const sim = try Sim.init(t.allocator, .{ .watchdog = null });
    defer sim.deinit();
    const node = try sim.node("host", .{ .addresses = &.{try Io.net.IpAddress.parseIp4("10.0.0.9", 0)} });
    const Work = struct {
        fn run(io: Io) !void {
            for ([_][]const u8{ "127.0.0.1", "::1" }) |loopback| {
                var listener = try (try Io.net.IpAddress.parse(loopback, 80)).listen(io, .{});
                defer listener.deinit(io);
                const stream = try (try Io.net.IpAddress.parse(loopback, 80)).connect(io, .{ .mode = .stream });
                defer stream.close(io);
                const accepted = try listener.accept(io);
                defer accepted.close(io);
                // The server sees the client at the loopback address it dialed, not the node's own.
                var peer = accepted.socket.address;
                try t.expect(peer.getPort() != 0);
                // The client's socket is its own end, as a kernel's connect reads it back: what the server sees.
                try t.expect(stream.socket.address.eql(&peer));
                try t.expect(!stream.socket.address.eql(&listener.socket.address));
                peer.setPort(80);
                try t.expect(peer.eql(&try .parse(loopback, 80)));
            }
        }
    };
    try finished(sim.run(Work.run, .{node.io()}));
}

test "Sim.socketsOf connects from the local endpoint it binds, and the listener sees the connection come from there" {
    try t.expect(Sim.socketsOf(t.io) == null);
    const sim = try Sim.init(t.allocator, .{ .watchdog = null });
    defer sim.deinit();
    const node = try sim.node("host", .{ .addresses = &.{try Io.net.IpAddress.parseIp4("10.0.0.9", 0)} });
    const Work = struct {
        fn from(io: Io, listener: *Io.net.Server, local: Io.net.IpAddress) !Io.net.IpAddress {
            const sockets = Sim.socketsOf(io).?;
            const socket = try sockets.connect(&listener.socket.address, .{ .local = local });
            defer socket.close(io);
            const accepted = try listener.accept(io);
            defer accepted.close(io);
            // The socket is the bound end, the one the listener sees.
            try t.expect(socket.address.eql(&accepted.socket.address));
            return accepted.socket.address;
        }
        fn run(io: Io) !void {
            var listener = try (try Io.net.IpAddress.parse("127.0.0.1", 80)).listen(io, .{});
            defer listener.deinit(io);
            var other = try (try Io.net.IpAddress.parse("10.0.0.9", 81)).listen(io, .{});
            defer other.deinit(io);
            try t.expect((try from(io, &listener, try .parse("127.0.0.1", 4000))).eql(&try .parse("127.0.0.1", 4000)));
            // A wildcard takes the IP the connect goes from: the loopback for the loopback, the node's own for it.
            try t.expect((try from(io, &listener, try .parse("0.0.0.0", 4001))).eql(&try .parse("127.0.0.1", 4001)));
            try t.expect((try from(io, &other, try .parse("0.0.0.0", 4002))).eql(&try .parse("10.0.0.9", 4002)));
            // Port 0 takes an ephemeral one.
            try t.expect((try from(io, &other, try .parse("10.0.0.9", 0))).getPort() >= 49152);
            // An IP the node does not hold, and another family than the destination's, are refused before any connect.
            const sockets = Sim.socketsOf(io).?;
            try expect.failure(error.AddressUnavailable, sockets.connect(&listener.socket.address, .{ .local = try .parse("10.9.9.9", 0) }));
            try expect.failure(error.AddressFamilyUnsupported, sockets.connect(&listener.socket.address, .{ .local = try .parse("::1", 0) }));
            // Without a local endpoint it is the simulation's connect.
            const plain = try sockets.connect(&listener.socket.address, .{});
            defer plain.close(io);
            (try listener.accept(io)).close(io);
        }
    };
    try finished(sim.run(Work.run, .{node.io()}));
}

test "Sim.socketsOf shares a bound port only where both binds share it, and never between two connections to one destination" {
    const sim = try Sim.init(t.allocator, .{ .watchdog = null });
    defer sim.deinit();
    const Work = struct {
        fn run(io: Io) !void {
            const sockets = Sim.socketsOf(io).?;
            var a = try (try Io.net.IpAddress.parse("127.0.0.1", 80)).listen(io, .{});
            defer a.deinit(io);
            var b = try (try Io.net.IpAddress.parse("127.0.0.1", 81)).listen(io, .{});
            defer b.deinit(io);
            const held = try sockets.connect(&a.socket.address, .{ .local = try .parse("127.0.0.1", 4000) });
            defer held.close(io);
            (try a.accept(io)).close(io);
            // The port is held by a socket that does not share it: asking to share it is not enough.
            try expect.failure(error.AddressUnavailable, sockets.connect(&b.socket.address, .{ .local = try .parse("127.0.0.1", 4000) }));
            try expect.failure(error.AddressUnavailable, sockets.connect(&b.socket.address, .{ .local = try .parse("0.0.0.0", 4000), .reuse_address = true }));
            // Shared by both, it binds again, to another destination.
            const first = try sockets.connect(&a.socket.address, .{ .local = try .parse("127.0.0.1", 4001), .reuse_address = true });
            defer first.close(io);
            (try a.accept(io)).close(io);
            const second = try sockets.connect(&b.socket.address, .{ .local = try .parse("127.0.0.1", 4001), .reuse_address = true });
            defer second.close(io);
            const accepted = try b.accept(io);
            defer accepted.close(io);
            try t.expect(accepted.socket.address.eql(&try .parse("127.0.0.1", 4001)));
            // The same source and destination twice are one connection too many.
            try expect.failure(error.AddressUnavailable, sockets.connect(&a.socket.address, .{ .local = try .parse("127.0.0.1", 4001), .reuse_address = true }));
            // A listener's port is held as a connection's is.
            try expect.failure(error.AddressUnavailable, sockets.connect(&a.socket.address, .{ .local = try .parse("127.0.0.1", 81) }));
        }
    };
    try finished(sim.run(Work.run, .{sim.io()}));
}

test "Net what a socket bound to every address sends comes from the address its destination is reached from" {
    const sim = try Sim.init(t.allocator, .{ .watchdog = null });
    defer sim.deinit();
    const plain = try sim.node("plain", .{});
    const near = try sim.node("near", .{ .addresses = &.{ try .parse("10.8.0.1", 0), try .parse("fd00::1", 0) } });
    const far = try sim.node("far", .{ .addresses = &.{ try .parse("10.8.0.2", 0), try .parse("fd00::2", 0) } });
    const Work = struct {
        fn receive(io: Io, socket: Io.net.Socket, buf: []u8) !Io.net.IncomingMessage {
            var messages = [_]Io.net.IncomingMessage{.init};
            const err, const count = (try io.operateTimeout(.{ .net_receive = .{ .socket_handle = socket.handle, .message_buffer = &messages, .data_buffer = buf, .flags = .{} } }, timeout(std.time.ns_per_s))).net_receive;
            if (err) |e| return e;
            try expect.equal(1, count);
            return messages[0];
        }
        /// The server, bound to `on`, is asked at `to`, and answers where the
        /// question came from: an address of `client`'s.
        fn echo(asking: Io, answering: Io, on: []const u8, to: []const u8, any: []const u8, client: []const u8) !void {
            const server = try (try Io.net.IpAddress.parse(on, 9000)).bind(answering, .{ .mode = .dgram });
            defer server.close(answering);
            const asker = try (try Io.net.IpAddress.parse(any, 0)).bind(asking, .{ .mode = .dgram });
            defer asker.close(asking);
            const asked = try Io.net.IpAddress.parse(to, 9000);
            try asker.send(asking, &asked, "q");
            var buf: [1]u8 = undefined;
            const question = try receive(answering, server, &buf);
            try t.expect(question.from.eql(&try .parse(client, asker.address.getPort())));
            try server.send(answering, &question.from, "a");
            // From where it asked, as a resolver checks.
            try t.expect((try receive(asking, asker, &buf)).from.eql(&asked));
        }
        fn run(lone: Io, left: Io, right: Io) !void {
            try echo(lone, lone, "::1", "::1", "::", "::1");
            try echo(lone, lone, "0.0.0.0", "127.0.0.1", "0.0.0.0", "127.0.0.1");
            try echo(left, right, "::", "fd00::2", "::", "fd00::1");
            try echo(left, right, "0.0.0.0", "10.8.0.2", "0.0.0.0", "10.8.0.1");

            const six = try Io.net.IpAddress.parse("fd00::2", 80);
            var listener = try six.listen(right, .{});
            defer listener.deinit(right);
            for ([_]bool{ false, true }) |bound| {
                const socket = if (bound)
                    try Sim.socketsOf(left).?.connect(&six, .{ .local = try .parse("::", 5000) })
                else
                    (try six.connect(left, .{ .mode = .stream })).socket;
                defer socket.close(left);
                const accepted = try listener.accept(right);
                defer accepted.close(right);
                try t.expect(accepted.socket.address.eql(&try .parse("fd00::1", socket.address.getPort())));
            }
            // A node with no address of the family has no way there.
            try expect.failure(error.NetworkUnreachable, six.connect(lone, .{ .mode = .stream }));
        }
    };
    try finished(sim.run(Work.run, .{ plain.io(), near.io(), far.io() }));
}

test "Sim.socketsOf's bound connect ends at its timeout where the handshake does not come back" {
    const sim = try Sim.init(t.allocator, .{ .watchdog = null, .schedule = .fifo });
    defer sim.deinit();
    const address = try Io.net.IpAddress.parseIp4("10.6.0.2", 8000);
    const a = try sim.node("a", .{ .addresses = &.{try Io.net.IpAddress.parseIp4("10.6.0.1", 0)} });
    const b = try sim.node("b", .{ .addresses = &.{address} });
    const Work = struct {
        fn run(s: *Sim, left: *Sim.Node, right: *Sim.Node, addr: Io.net.IpAddress) !void {
            var server = try addr.listen(right.io(), .{});
            defer server.deinit(right.io());
            s.net().hold(left, right);
            const sockets = Sim.socketsOf(left.io()).?;
            const at = s.now(.awake).nanoseconds;
            try expect.failure(error.Timeout, sockets.connect(&addr, .{ .local = try .parse("10.6.0.1", 5000), .timeout = timeout(1000) }));
            try expect.equal(1000, s.now(.awake).nanoseconds - at);
            // The attempt given up let its port go.
            s.net().release(left, right);
            const client = try sockets.connect(&addr, .{ .local = try .parse("10.6.0.1", 5000) });
            defer client.close(left.io());
            const peer = try server.accept(right.io());
            defer peer.close(right.io());
            try t.expect(peer.socket.address.eql(&try .parse("10.6.0.1", 5000)));
        }
    };
    try finished(sim.run(Work.run, .{ sim, a, b, address }));
}

test "Sim.socketsOf's connect restricted to an interface ends the run as unmodeled" {
    const sim = try Sim.init(t.allocator, .{ .watchdog = null });
    defer sim.deinit();
    const Work = struct {
        fn run(io: Io) !void {
            var listener = try (try Io.net.IpAddress.parse("127.0.0.1", 80)).listen(io, .{});
            defer listener.deinit(io);
            const socket = try Sim.socketsOf(io).?.connect(&listener.socket.address, .{ .interface = .{ .index = 1 } });
            socket.close(io);
        }
    };
    const outcome = sim.run(Work.run, .{sim.io()});
    try t.expect(outcome == .unmodeled);
    try t.expect(outcome.unmodeled.call == .netConnectIp);
}

test "Net a client that closed before it was accepted is gone, its port free, once the connection times out or is reset" {
    const Work = struct {
        fn run(s: *Sim, left: *Sim.Node, right: *Sim.Node, addr: Io.net.IpAddress, reset: bool) !void {
            var server = try addr.listen(right.io(), .{});
            defer server.deinit(right.io());
            const sockets = Sim.socketsOf(left.io()).?;
            const local = try Io.net.IpAddress.parse("0.0.0.0", 5000);
            const client = try sockets.connect(&addr, .{ .local = local });
            if (!reset) s.net().partition(&.{left}, &.{right});
            client.close(left.io());
            if (reset) s.net().resetConnections(left, right) else {
                try s.io().sleep(.fromSeconds(61), .awake);
                s.net().heal();
            }
            try expect.equal(1, s.core.network.sockets.count());
            const again = try sockets.connect(&addr, .{ .local = local });
            again.close(left.io());
        }
    };
    const address = try Io.net.IpAddress.parseIp4("10.6.0.2", 8000);
    for ([_]bool{ false, true }) |reset| {
        const sim = try Sim.init(t.allocator, .{ .watchdog = null });
        defer sim.deinit();
        const a = try sim.node("a", .{});
        const b = try sim.node("b", .{ .addresses = &.{address} });
        try finished(sim.run(Work.run, .{ sim, a, b, address, reset }));
    }
}

test "Net partition expires streams hold releases and canceled connect frees packets" {
    const sim = try Sim.init(t.allocator, .{ .watchdog = null, .schedule = .fifo, .net = .{ .max_packets = 2 } });
    defer sim.deinit();
    const address = try Io.net.IpAddress.parseIp4("10.3.0.2", 8000);
    const a = try sim.node("a", .{});
    const b = try sim.node("b", .{ .addresses = &.{address} });
    const Work = struct {
        fn run(s: *Sim, left: *Sim.Node, right: *Sim.Node, addr: Io.net.IpAddress) !void {
            var server = try addr.listen(right.io(), .{});
            defer server.deinit(right.io());
            s.net().hold(left, right);
            for (0..8) |_| try expect.failure(error.Timeout, addr.connect(left.io(), .{ .mode = .stream, .timeout = timeout(1000) }));
            try expect.equal(0, s.core.network.queue.items.len);
            try expect.equal(1, s.core.network.sockets.count());
            s.net().release(left, right);
            const client = try addr.connect(left.io(), .{ .mode = .stream });
            defer client.close(left.io());
            const peer = try server.accept(right.io());
            defer peer.close(right.io());
            s.net().partition(&.{left}, &.{right});
            try expect.equal(1, try write(left.io(), client, "x"));
            var byte: [1]u8 = undefined;
            const at = s.now(.awake).nanoseconds;
            try expect.failure(error.ConnectionTimedOut, read(right.io(), peer, &byte));
            try expect.equal(60000000000, s.now(.awake).nanoseconds - at);
            s.net().heal();
            try expect.failure(error.ConnectionTimedOut, read(right.io(), peer, &byte));
        }
    };
    try finished(sim.run(Work.run, .{ sim, a, b, address }));
}

test "Net hold release backpressure and cancellation wake blocked writer" {
    const sim = try Sim.init(t.allocator, .{ .watchdog = null, .schedule = .fifo });
    defer sim.deinit();
    const address = try Io.net.IpAddress.parseIp4("10.4.0.2", 8000);
    const a = try sim.node("a", .{});
    const b = try sim.node("b", .{ .addresses = &.{address} });
    try sim.net().link(a, b, .{ .buffer = 1 });
    const Work = struct {
        fn blocked(io: Io, stream: Io.net.Stream) !usize {
            return write(io, stream, "b");
        }
        fn run(s: *Sim, left: *Sim.Node, right: *Sim.Node, addr: Io.net.IpAddress) !void {
            var server = try addr.listen(right.io(), .{});
            defer server.deinit(right.io());
            const client = try addr.connect(left.io(), .{ .mode = .stream });
            defer client.close(left.io());
            const peer = try server.accept(right.io());
            defer peer.close(right.io());
            s.net().hold(left, right);
            try expect.equal(1, try write(left.io(), client, "a"));
            var writer = try left.io().concurrent(blocked, .{ left.io(), client });
            try s.io().sleep(.fromNanoseconds(1000), .awake);
            try expect.failure(error.Canceled, writer.cancel(s.io()));
            s.net().release(left, right);
            var buf: [1]u8 = undefined;
            try expect.equal(1, try read(right.io(), peer, &buf));
            try t.expectEqualStrings("a", &buf);
            try expect.equal(1, try write(left.io(), client, "b"));
            try expect.equal(1, try read(right.io(), peer, &buf));
            try t.expectEqualStrings("b", &buf);
        }
    };
    try finished(sim.run(Work.run, .{ sim, a, b, address }));
}

test "Net kill cancels node tasks resets peers crash keeps durable disk restart" {
    const sim = try Sim.init(t.allocator, .{ .watchdog = null, .schedule = .fifo });
    defer sim.deinit();
    const a = try sim.node("a", .{});
    try a.fs().write("durable", "kept");
    const Work = struct {
        fn blocked(io: Io, stream: Io.net.Stream) !void {
            var b: [1]u8 = undefined;
            _ = try read(io, stream, &b);
        }
        fn restarted(io: Io, called: *bool) void {
            _ = Io.Clock.awake.now(io);
            called.* = true;
        }
        fn run(s: *Sim, node: *Sim.Node, called: *bool) !void {
            const io = node.io();
            const pair = try Io.net.Socket.createPair(io, .{});
            var task = try io.concurrent(blocked, .{ io, Io.net.Stream{ .socket = pair[0] } });
            try s.io().sleep(.fromNanoseconds(1), .awake);
            try node.crash(.lose_all);
            try expect.failure(error.Canceled, task.await(s.io()));
            try expect.equal(0, s.core.network.sockets.count());
            try node.restart(restarted, .{ io, called });
        }
    };
    var called = false;
    try finished(sim.run(Work.run, .{ sim, a, &called }));
    try t.expect(called);
    const bytes = try a.fs().read(t.allocator, "durable");
    defer t.allocator.free(bytes);
    try t.expectEqualStrings("kept", bytes);
}

test "Net a task of a killed or crashed node closes what it holds as it unwinds, and a second close is still a double close" {
    const Work = struct {
        fn holdsStream(io: Io, stream: Io.net.Stream) !void {
            defer stream.close(io);
            var b: [1]u8 = undefined;
            _ = try read(io, stream, &b);
        }
        fn holdsListener(io: Io, address: Io.net.IpAddress) !void {
            var server = try address.listen(io, .{});
            defer server.deinit(io);
            const stream = try server.accept(io);
            stream.close(io);
        }
        fn holdsFile(io: Io, twice: bool) !void {
            const dir = try Io.Dir.cwd().createDirPathOpen(io, "d", .{});
            defer dir.close(io);
            const file = try dir.createFile(io, "x", .{});
            defer file.close(io);
            defer if (twice) file.close(io);
            try io.sleep(.fromSeconds(1), .awake);
        }
        fn restarted(called: *bool) void {
            called.* = true;
        }
        fn run(s: *Sim, node: *Sim.Node, crash: bool, twice: bool, called: *bool) !void {
            const io = node.io();
            const pair = try Io.net.Socket.createPair(io, .{});
            var stream = try io.concurrent(holdsStream, .{ io, Io.net.Stream{ .socket = pair[0] } });
            var listener = try io.concurrent(holdsListener, .{ io, try Io.net.IpAddress.parseIp4("127.0.0.1", 9) });
            var file = try io.concurrent(holdsFile, .{ io, twice });
            try s.io().sleep(.fromMilliseconds(1), .awake);
            if (crash) try node.crash(.lose_all) else node.kill();
            try expect.failure(error.Canceled, stream.await(s.io()));
            try expect.failure(error.Canceled, listener.await(s.io()));
            try expect.failure(error.Canceled, file.await(s.io()));
            try node.restart(restarted, .{called});
        }
    };
    for ([_]bool{ false, true }) |crash| {
        const sim = try Sim.init(t.allocator, .{ .watchdog = null });
        defer sim.deinit();
        var called = false;
        try finished(sim.run(Work.run, .{ sim, try sim.node("a", .{}), crash, false, &called }));
        try t.expect(called);
    }
    const sim = try Sim.init(t.allocator, .{ .watchdog = null });
    defer sim.deinit();
    var called = false;
    try t.expect(sim.run(Work.run, .{ sim, try sim.node("a", .{}), true, true, &called }) == .double_close);
}

test "Net a connect whose timeout falls as its handshake arrives leaves the accepted end to its server, reset" {
    const Work = struct {
        fn serve(io: Io, server: *Io.net.Server) !void {
            const stream = try server.accept(io);
            defer stream.close(io);
            var b: [1]u8 = undefined;
            // The reset, or the end where the connect came first and closed.
            const n = read(io, stream, &b) catch |err| {
                try expect.equal(error.ConnectionResetByPeer, err);
                return;
            };
            try expect.equal(0, n);
        }
        fn run(s: *Sim, a: *Sim.Node, b: *Sim.Node, address: Io.net.IpAddress, gave_up: *u32) !void {
            var server = try address.listen(b.io(), .{});
            defer server.deinit(b.io());
            var serving = try b.io().concurrent(serve, .{ b.io(), &server });
            // The handshake of the default link takes its latency twice.
            if (address.connect(a.io(), .{ .mode = .stream, .timeout = timeout(200 * std.time.ns_per_us) })) |stream| {
                stream.close(a.io());
            } else |err| {
                try expect.equal(error.Timeout, err);
                gave_up.* += 1;
            }
            try serving.await(s.io());
        }
    };
    const address = try Io.net.IpAddress.parseIp4("10.6.0.2", 8000);
    var gave_up: u32 = 0;
    for (0..48) |seed| {
        const sim = try Sim.init(t.allocator, .{ .watchdog = null, .seed = seed });
        defer sim.deinit();
        const a = try sim.node("a", .{});
        const b = try sim.node("b", .{ .addresses = &.{address} });
        try finished(sim.run(Work.run, .{ sim, a, b, address, &gave_up }));
    }
    try t.expect(gave_up != 0);
}

const Replay = struct {
    fn run(io: Io, a: *Sim.Node, b: *Sim.Node, aa: Io.net.IpAddress, ba: Io.net.IpAddress, checksum: *u64) !void {
        _ = io;
        const send = try aa.bind(a.io(), .{ .mode = .dgram });
        defer send.close(a.io());
        const receive = try ba.bind(b.io(), .{ .mode = .dgram });
        defer receive.close(b.io());
        for (0..8) |i| {
            var byte = [_]u8{@intCast(i)};
            try send.send(a.io(), &ba, &byte);
        }
        var buf: [1]u8 = undefined;
        var messages = [_]Io.net.IncomingMessage{.init};
        const op: Io.Operation = .{ .net_receive = .{ .socket_handle = receive.handle, .message_buffer = &messages, .data_buffer = &buf, .flags = .{} } };
        while (true) {
            const result = b.io().operateTimeout(op, timeout(1000000)) catch |err| {
                if (err == error.Timeout) break;
                return err;
            };
            const err, const count = result.net_receive;
            if (err) |e| return e;
            try expect.equal(1, count);
            checksum.* = std.hash.int(checksum.* ^ (@as(u64, buf[0]) + 1));
        }
    }
    fn execute(source: *Source, executor: Sim.Executor) !struct { hash: u64, checksum: u64, time: i96 } {
        const sim = try Sim.init(t.allocator, .{ .watchdog = null, .source = source, .executor = executor });
        defer sim.deinit();
        const aa = try Io.net.IpAddress.parseIp4("10.5.0.1", 123);
        const ba = try Io.net.IpAddress.parseIp4("10.5.0.2", 456);
        const a = try sim.node("a", .{ .addresses = &.{aa} });
        const b = try sim.node("b", .{ .addresses = &.{ba} });
        try sim.net().link(a, b, .{ .latency = .{ .uniform = .{ .min = .fromNanoseconds(1), .max = .fromMicroseconds(10) } }, .loss_per_million = 250000, .duplicate_per_million = 250000, .reorder_per_million = 500000, .bandwidth = 1000000 });
        var checksum: u64 = 0;
        try finished(sim.run(run, .{ sim.io(), a, b, aa, ba, &checksum }));
        return .{ .hash = sim.trace().hash(), .checksum = checksum, .time = sim.now(.awake).nanoseconds };
    }
};
test "Net one source tape replays loss duplication reordering and bandwidth across executors" {
    for (0..12) |seed| {
        var recording = try Source.initRecording(t.allocator, .{ .prng = seed }, .{ .max_choices = 4096 });
        defer recording.deinit();
        const before = try Replay.execute(&recording, .auto);
        var replay = try Source.init(t.allocator, .{ .replay = recording.tape().choices });
        defer replay.deinit();
        try expect.equalDeep(before, try Replay.execute(&replay, .threads));
    }
}

test "Net standard HTTP Client talks to standard HTTP Server over DNS TCP" {
    const sim = try Sim.init(t.allocator, .{ .watchdog = null, .schedule = .fifo });
    defer sim.deinit();
    const address = try Io.net.IpAddress.parseIp4("10.6.0.2", 8080);
    const a = try sim.node("client", .{});
    const b = try sim.node("server", .{ .addresses = &.{address} });
    try sim.net().dns("server.test", b);
    const Work = struct {
        fn serve(io: Io, listener: *Io.net.Server, ack: *Io.Event) !void {
            const stream = try listener.accept(io);
            defer stream.close(io);
            var read_buffer: [4096]u8 = undefined;
            var write_buffer: [4096]u8 = undefined;
            var input = stream.reader(io, &read_buffer);
            var output = stream.writer(io, &write_buffer);
            var server = std.http.Server.init(&input.interface, &output.interface);
            var request = try server.receiveHead();
            try t.expectEqualStrings("/hello", request.head.target);
            try request.respond("hello from the simulated server", .{});
            try ack.wait(io);
        }
        fn run(s: *Sim, left: *Sim.Node, right: *Sim.Node, addr: Io.net.IpAddress) !void {
            var listener = try addr.listen(right.io(), .{});
            defer listener.deinit(right.io());
            var ack: Io.Event = .unset;
            var server = try right.io().concurrent(serve, .{ right.io(), &listener, &ack });
            defer server.cancel(s.io()) catch {};
            var client: std.http.Client = .{ .allocator = t.allocator, .io = left.io() };
            defer client.deinit();
            var body: Io.Writer.Allocating = .init(t.allocator);
            defer body.deinit();
            const response = try client.fetch(.{ .location = .{ .url = "http://server.test:8080/hello" }, .response_writer = &body.writer });
            try expect.equal(.ok, response.status);
            try t.expectEqualStrings("hello from the simulated server", body.written());
            ack.set(s.io());
            try server.await(s.io());
        }
    };
    try finished(sim.run(Work.run, .{ sim, a, b, address }));
}

test "Net forced UDP reordering has a hand derived arrival order" {
    var source = try Source.init(t.allocator, .{ .replay = &.{ 9, 9, 0, 0 } });
    defer source.deinit();
    const sim = try Sim.init(t.allocator, .{ .watchdog = null, .source = &source, .schedule = .fifo });
    defer sim.deinit();
    const aa = try Io.net.IpAddress.parseIp4("10.7.0.1", 123);
    const ba = try Io.net.IpAddress.parseIp4("10.7.0.2", 456);
    const a = try sim.node("a", .{ .addresses = &.{aa} });
    const b = try sim.node("b", .{ .addresses = &.{ba} });
    try sim.net().link(a, b, .{ .latency = .{ .uniform = .{ .min = .fromNanoseconds(1), .max = .fromNanoseconds(10) } }, .reorder_per_million = 1000000 });
    const Work = struct {
        fn run(s: *Sim, left: *Sim.Node, right: *Sim.Node, x: Io.net.IpAddress, y: Io.net.IpAddress) !void {
            const send = try x.bind(left.io(), .{ .mode = .dgram });
            defer send.close(left.io());
            const receive = try y.bind(right.io(), .{ .mode = .dgram });
            defer receive.close(right.io());
            try send.send(left.io(), &y, "1");
            try send.send(left.io(), &y, "2");
            var buf: [1]u8 = undefined;
            var messages = [_]Io.net.IncomingMessage{.init};
            const op: Io.Operation = .{ .net_receive = .{ .socket_handle = receive.handle, .message_buffer = &messages, .data_buffer = &buf, .flags = .{} } };
            _ = try right.io().operate(op);
            try expect.equal('2', buf[0]);
            try expect.equal(1000000002, s.now(.awake).nanoseconds);
            _ = try right.io().operate(op);
            try expect.equal('1', buf[0]);
            try expect.equal(1000000020, s.now(.awake).nanoseconds);
        }
    };
    try finished(sim.run(Work.run, .{ sim, a, b, aa, ba }));
}

test "Net TCP total loss times out instead of losing delivered bytes" {
    const sim = try Sim.init(t.allocator, .{ .watchdog = null, .schedule = .fifo });
    defer sim.deinit();
    const aa = try Io.net.IpAddress.parseIp4("10.8.0.1", 123);
    const ba = try Io.net.IpAddress.parseIp4("10.8.0.2", 456);
    const a = try sim.node("a", .{ .addresses = &.{aa} });
    const b = try sim.node("b", .{ .addresses = &.{ba} });
    try sim.net().link(a, b, .{ .latency = .{ .fixed = .fromNanoseconds(0) }, .loss_per_million = 1000000 });
    const Work = struct {
        fn run(s: *Sim, left: *Sim.Node, right: *Sim.Node, addr: Io.net.IpAddress) !void {
            var server = try addr.listen(right.io(), .{});
            defer server.deinit(right.io());
            try expect.failure(error.Timeout, addr.connect(left.io(), .{ .mode = .stream }));
            try expect.equal(61000000000, s.now(.awake).nanoseconds);
            try expect.equal(1, s.core.network.sockets.count());
        }
    };
    try finished(sim.run(Work.run, .{ sim, a, b, ba }));
}

test "Net allocation failures leave one owned resource graph" {
    const Work = struct {
        fn allocations(gpa: std.mem.Allocator) !void {
            var model = Model.init(gpa, .{});
            defer model.deinit();
            const a = try model.addNode(&.{});
            const b = try model.addNode(&.{});
            const pair = try model.pair(a, b, false);
            _ = try model.write(pair[0], "a");
            model.now = 100000;
            model.pump();
            var buf: [1]u8 = undefined;
            try expect.equal(1, (try model.read(pair[1], &buf)).?);
            model.close(pair[0].handle);
            model.close(pair[1].handle);
            const again = try model.pair(a, b, false);
            model.close(again[0].handle);
            model.close(again[1].handle);
        }
    };
    try t.checkAllAllocationFailures(t.allocator, Work.allocations, .{});
}

test "Net warmed message delivery and socket reuse allocate nothing" {
    const Counting = @import("alloc/Counting.zig");
    var counted = Counting.init(t.allocator);
    var model = Model.init(counted.allocator(), .{});
    defer model.deinit();
    const only = try model.addNode(&.{});
    const pair = try model.pair(only, only, true);
    var byte: [1]u8 = undefined;
    _ = try model.write(pair[0], "x");
    model.pump();
    _ = try model.read(pair[1], &byte);
    const allocations = counted.allocations + counted.resizes + counted.remaps;
    for (0..1000) |_| {
        _ = try model.write(pair[0], "x");
        model.pump();
        _ = try model.read(pair[1], &byte);
    }
    model.close(pair[0].handle);
    model.close(pair[1].handle);
    const reused = try model.pair(only, only, true);
    try expect.equal(allocations, counted.allocations + counted.resizes + counted.remaps);
    model.close(reused[0].handle);
    model.close(reused[1].handle);
}

test "Net node Io uses one shared outer fault counter and isolated file slots" {
    const sim = try Sim.init(t.allocator, .{ .watchdog = null, .faults = &.{.{ .at = .{ .nth = .{ .call = .dirOpenFile, .n = 2 } }, .fault = .{ .fail = error.FileNotFound } }} });
    defer sim.deinit();
    const a = try sim.node("a", .{});
    const b = try sim.node("b", .{});
    try a.fs().write("file", "a");
    try b.fs().write("file", "b");
    const Work = struct {
        fn run(left: *Sim.Node, right: *Sim.Node) !void {
            const file = try Io.Dir.cwd().openFile(left.io(), "file", .{});
            defer file.close(left.io());
            try expect.failure(error.FileNotFound, Io.Dir.cwd().openFile(right.io(), "file", .{}));
            const other = try Io.Dir.cwd().openFile(right.io(), "file", .{});
            defer other.close(right.io());
            var byte: [1]u8 = undefined;
            try expect.equal(1, try other.readPositional(right.io(), &.{&byte}, 0));
            try expect.equal('b', byte[0]);
        }
    };
    try finished(sim.run(Work.run, .{ a, b }));
    try expect.equal(3, sim.faults().?.count(.dirOpenFile));
}

test "Net trace identifies node and detects changed bytes" {
    const Work = struct {
        fn run(io: Io, byte: u8) !void {
            const pair = try Io.net.Socket.createPair(io, .{});
            defer pair[0].close(io);
            defer pair[1].close(io);
            const bytes = [_]u8{byte};
            _ = try write(io, .{ .socket = pair[0] }, &bytes);
        }
        fn digest(byte: u8) !u64 {
            const sim = try Sim.init(t.allocator, .{ .watchdog = null });
            defer sim.deinit();
            const node = try sim.node("node", .{});
            try finished(sim.run(run, .{ node.io(), byte }));
            return sim.trace().hash();
        }
    };
    try expect.equal(try Work.digest('a'), try Work.digest('a'));
    try t.expect(try Work.digest('a') != try Work.digest('b'));
}
test "Net invalid link configuration fails before running" {
    try expect.failure(error.InvalidLink, Sim.init(t.allocator, .{ .net = .{ .default_link = .{ .bandwidth = 0 } } }));
    try expect.failure(error.InvalidLink, Model.validate(.{ .loss_per_million = 1000001 }));
    try expect.failure(error.InvalidLink, Model.validate(.{ .latency = .{ .uniform = .{ .min = .fromNanoseconds(2), .max = .fromNanoseconds(1) } } }));
}

test "Net TCP retransmission delivers bytes exactly once in order" {
    // The handshake and the first byte are each lost once; the second byte and
    // the end of either side arrive at the first try.
    var source = try Source.init(t.allocator, .{ .replay = &.{ 0, 999999, 0, 999999, 999999, 999999, 999999 } });
    defer source.deinit();
    const sim = try Sim.init(t.allocator, .{ .source = &source, .schedule = .fifo, .watchdog = null });
    defer sim.deinit();
    const address = try Io.net.IpAddress.parseIp4("10.9.0.2", 80);
    const a = try sim.node("a", .{});
    const b = try sim.node("b", .{ .addresses = &.{address} });
    try sim.net().link(a, b, .{ .latency = .{ .fixed = .fromNanoseconds(0) }, .loss_per_million = 500000 });
    const Work = struct {
        fn run(s: *Sim, left: *Sim.Node, right: *Sim.Node, addr: Io.net.IpAddress) !void {
            var server = try addr.listen(right.io(), .{});
            defer server.deinit(right.io());
            const client = try addr.connect(left.io(), .{ .mode = .stream });
            defer client.close(left.io());
            const peer = try server.accept(right.io());
            defer peer.close(right.io());
            try expect.equal(1200000000, s.now(.awake).nanoseconds);
            _ = try write(left.io(), client, "a");
            _ = try write(left.io(), client, "b");
            try client.shutdown(left.io(), .send);
            var bytes: [2]u8 = undefined;
            try expect.equal(2, try read(right.io(), peer, &bytes));
            try t.expectEqualStrings("ab", &bytes);
            try expect.equal(1400000000, s.now(.awake).nanoseconds);
            try expect.equal(0, try read(right.io(), peer, &bytes));
        }
    };
    try finished(sim.run(Work.run, .{ sim, a, b, address }));
}

test "Net UDP successful send survives sender close and stale handles cannot alias reuse" {
    const sim = try Sim.init(t.allocator, .{ .watchdog = null });
    defer sim.deinit();
    const aa = try Io.net.IpAddress.parseIp4("10.10.0.1", 123);
    const ba = try Io.net.IpAddress.parseIp4("10.10.0.2", 456);
    const a = try sim.node("a", .{ .addresses = &.{aa} });
    const b = try sim.node("b", .{ .addresses = &.{ba} });
    const Work = struct {
        fn run(left: *Sim.Node, right: *Sim.Node, x: Io.net.IpAddress, y: Io.net.IpAddress) !void {
            const send = try x.bind(left.io(), .{ .mode = .dgram });
            const receive = try y.bind(right.io(), .{ .mode = .dgram });
            defer receive.close(right.io());
            try send.send(left.io(), &y, "sent");
            send.close(left.io());
            const reused = try x.bind(left.io(), .{ .mode = .dgram });
            defer reused.close(left.io());
            try t.expect(reused.handle != send.handle);
            try expect.failure(error.SocketUnconnected, send.send(left.io(), &y, "stale"));
            var bytes: [4]u8 = undefined;
            var messages = [_]Io.net.IncomingMessage{.init};
            const err, const count = (try right.io().operate(.{ .net_receive = .{ .socket_handle = receive.handle, .message_buffer = &messages, .data_buffer = &bytes, .flags = .{} } })).net_receive;
            if (err) |e| return e;
            try expect.equal(1, count);
            try t.expectEqualStrings("sent", &bytes);
        }
    };
    try finished(sim.run(Work.run, .{ a, b, aa, ba }));
}

test "Net broadcast requires permission and reaches registered receivers" {
    const sim = try Sim.init(t.allocator, .{ .watchdog = null });
    defer sim.deinit();
    const aa = try Io.net.IpAddress.parseIp4("10.11.0.1", 123);
    const ba = try Io.net.IpAddress.parseIp4("10.11.0.2", 456);
    const a = try sim.node("a", .{ .addresses = &.{aa} });
    const b = try sim.node("b", .{ .addresses = &.{ba} });
    const Work = struct {
        fn run(left: *Sim.Node, right: *Sim.Node, x: Io.net.IpAddress, y: Io.net.IpAddress) !void {
            const denied = try x.bind(left.io(), .{ .mode = .dgram });
            const broadcast = try Io.net.IpAddress.parseIp4("255.255.255.255", 456);
            try expect.failure(error.AccessDenied, denied.send(left.io(), &broadcast, "b"));
            denied.close(left.io());
            const send = try x.bind(left.io(), .{ .mode = .dgram, .allow_broadcast = true });
            defer send.close(left.io());
            const receive = try y.bind(right.io(), .{ .mode = .dgram });
            defer receive.close(right.io());
            try send.send(left.io(), &broadcast, "b");
            var buf: [1]u8 = undefined;
            var messages = [_]Io.net.IncomingMessage{.init};
            const err, const count = (try right.io().operate(.{ .net_receive = .{ .socket_handle = receive.handle, .message_buffer = &messages, .data_buffer = &buf, .flags = .{} } })).net_receive;
            if (err) |e| return e;
            try expect.equal(1, count);
            try expect.equal('b', buf[0]);
        }
    };
    try finished(sim.run(Work.run, .{ a, b, aa, ba }));
}

test "Net saturated finite delivery hits the time limit instead of deadlock" {
    const sim = try Sim.init(t.allocator, .{ .watchdog = null, .net = .{ .default_link = .{ .latency = .{ .fixed = .fromNanoseconds(std.math.maxInt(i64)) } } } });
    defer sim.deinit();
    const address = try Io.net.IpAddress.parseIp4("10.12.0.2", 80);
    const a = try sim.node("a", .{});
    const b = try sim.node("b", .{ .addresses = &.{address} });
    const Work = struct {
        fn run(left: *Sim.Node, right: *Sim.Node, addr: Io.net.IpAddress) !void {
            var server = try addr.listen(right.io(), .{});
            defer server.deinit(right.io());
            const client = try addr.connect(left.io(), .{ .mode = .stream });
            defer client.close(left.io());
        }
    };
    try t.expect(sim.run(Work.run, .{ a, b, address }) == .time_limit);
}

test "Net exponential latency agrees with independent inverse CDF landmarks" {
    const Draw = struct {
        fn half(_: *anyopaque, _: u64) u64 {
            return (1 << 31) - 1;
        }
    };
    var token: u8 = 0;
    var model = Model.init(t.allocator, .{ .default_link = .{ .latency = .{ .exponential = .{ .mean = .fromSeconds(1) } } } });
    defer model.deinit();
    model.drawn_by = &token;
    model.draw_fn = Draw.half;
    const a = try model.addNode(&.{});
    const b = try model.addNode(&.{});
    const pair = try model.pair(a, b, false);
    _ = try model.write(pair[0], "a");
    // -ln(1/2) seconds, rounded down to nanoseconds. This is independent
    // of the fixed-point series used by the production distribution.
    try expect.equal(693147180, model.nextDeadline().?);
    model.now = 693147179;
    model.pump();
    var byte: [1]u8 = undefined;
    try expect.equal(null, try model.read(pair[1], &byte));
    model.now += 1;
    model.pump();
    try expect.equal(1, (try model.read(pair[1], &byte)).?);
    try expect.equal('a', byte[0]);
    try model.configure(a, b, .{ .latency = .{ .exponential = .{ .mean = .zero } } });
    _ = try model.write(pair[0], "b");
    try expect.equal(model.now, model.nextDeadline().?);
    model.pump();
    try expect.equal(1, (try model.read(pair[1], &byte)).?);
    try expect.equal('b', byte[0]);
}

/// `read`, or `Timeout` after a second.
fn readSoon(io: Io, stream: Io.net.Stream, buf: []u8) !usize {
    var vectors = [_][]u8{buf};
    const result = try io.operateTimeout(.{ .net_read = .{ .socket_handle = stream.socket.handle, .data = &vectors } }, timeout(std.time.ns_per_s));
    return (try result.net_read).data_len;
}

/// Two nodes, a listener on the second and a connection from the first.
const Linked = struct {
    sim: *Sim,
    a: *Sim.Node,
    b: *Sim.Node,
    server: Io.net.Server,
    client: Io.net.Stream,
    peer: Io.net.Stream,

    fn on(s: *Sim, a: *Sim.Node, b: *Sim.Node, options: Io.net.IpAddress.ListenOptions) !Linked {
        const address = try Io.net.IpAddress.parseIp4("10.6.0.2", 80);
        var server = try address.listen(b.io(), options);
        const client = try address.connect(a.io(), .{ .mode = .stream });
        return .{ .sim = s, .a = a, .b = b, .server = server, .client = client, .peer = try server.accept(b.io()) };
    }

    fn run(comptime body: anytype) !void {
        const sim = try Sim.init(t.allocator, .{ .watchdog = null });
        defer sim.deinit();
        const a = try sim.node("a", .{});
        const b = try sim.node("b", .{ .addresses = &.{try Io.net.IpAddress.parseIp4("10.6.0.2", 80)} });
        try finished(sim.run(body, .{ sim, a, b }));
    }
};

test "Net the end of a stream crosses the link as its bytes do" {
    try Linked.run(struct {
        fn run(s: *Sim, a: *Sim.Node, b: *Sim.Node) !void {
            const l = try Linked.on(s, a, b, .{});
            var buf: [4]u8 = undefined;
            s.net().partition(&.{a}, &.{b});
            l.client.close(a.io());
            try expect.failure(error.Timeout, readSoon(b.io(), l.peer, &buf));
            s.net().heal();
            try expect.equal(0, try readSoon(b.io(), l.peer, &buf));
            // What is sent then is sent, and draws a reset a round trip later.
            const at = s.now(.awake).nanoseconds;
            try expect.equal(4, try write(b.io(), l.peer, "late"));
            try s.io().sleep(.fromMicroseconds(201), .awake);
            try expect.failure(error.ConnectionResetByPeer, write(b.io(), l.peer, "late"));
            try expect.equal(201_000, s.now(.awake).nanoseconds - at);
            l.peer.close(b.io());
            try expect.equal(1, s.core.network.sockets.count());
        }
    }.run);
}

test "Net a partition in one direction loses what goes that way and brings what comes back" {
    try Linked.run(struct {
        fn run(s: *Sim, a: *Sim.Node, b: *Sim.Node) !void {
            const l = try Linked.on(s, a, b, .{});
            var buf: [4]u8 = undefined;
            s.net().partitionOneWay(&.{a}, &.{b});
            try expect.equal(4, try write(a.io(), l.client, "lost"));
            try expect.equal(4, try write(b.io(), l.peer, "back"));
            try expect.equal(4, try readSoon(a.io(), l.client, &buf));
            try t.expectEqualStrings("back", &buf);
            try expect.failure(error.Timeout, readSoon(b.io(), l.peer, &buf));
            // Healed before it expired, what was sent arrives.
            s.net().heal();
            try expect.equal(4, try readSoon(b.io(), l.peer, &buf));
            try t.expectEqualStrings("lost", &buf);
            // Left cut, the stream runs out of time a minute after the write, on both sides.
            s.net().partitionOneWay(&.{a}, &.{b});
            const at = s.now(.awake).nanoseconds;
            try expect.equal(1, try write(a.io(), l.client, "x"));
            try expect.failure(error.ConnectionTimedOut, read(b.io(), l.peer, &buf));
            try expect.equal(60_000_000_000, s.now(.awake).nanoseconds - at);
            try expect.failure(error.ConnectionTimedOut, read(a.io(), l.client, &buf));
        }
    }.run);
}

test "Net a connect times out across a cut in either direction" {
    try Linked.run(struct {
        fn run(s: *Sim, a: *Sim.Node, b: *Sim.Node) !void {
            const address = try Io.net.IpAddress.parseIp4("10.6.0.2", 80);
            var server = try address.listen(b.io(), .{});
            defer server.deinit(b.io());
            for ([_][2]*Sim.Node{ .{ a, b }, .{ b, a } }) |cut| {
                s.net().partitionOneWay(&.{cut[0]}, &.{cut[1]});
                try expect.failure(error.Timeout, address.connect(a.io(), .{ .mode = .stream, .timeout = timeout(std.time.ns_per_s) }));
                s.net().heal();
                const client = try address.connect(a.io(), .{ .mode = .stream });
                client.close(a.io());
                (try server.accept(b.io())).close(b.io());
            }
        }
    }.run);
}

test "Net a reset and a killed node's word cross the link too" {
    try Linked.run(struct {
        fn run(s: *Sim, a: *Sim.Node, b: *Sim.Node) !void {
            const l = try Linked.on(s, a, b, .{});
            var buf: [4]u8 = undefined;
            s.net().hold(a, b);
            a.kill();
            try expect.failure(error.Timeout, readSoon(b.io(), l.peer, &buf));
            s.net().release(a, b);
            try expect.failure(error.ConnectionResetByPeer, readSoon(b.io(), l.peer, &buf));
        }
    }.run);
}

test "Net a connect learns there is no listener from the other side" {
    try Linked.run(struct {
        fn run(s: *Sim, a: *Sim.Node, b: *Sim.Node) !void {
            const address = try Io.net.IpAddress.parseIp4("10.6.0.2", 81);
            const at = s.now(.awake).nanoseconds;
            try expect.failure(error.ConnectionRefused, address.connect(a.io(), .{ .mode = .stream }));
            try expect.equal(200_000, s.now(.awake).nanoseconds - at);
            s.net().partition(&.{a}, &.{b});
            try expect.failure(error.Timeout, address.connect(a.io(), .{ .mode = .stream }));
            try expect.equal(0, s.core.network.sockets.count());
        }
    }.run);
}

test "Net only a partition or lost packets run a stream out of time" {
    try Linked.run(struct {
        fn run(s: *Sim, a: *Sim.Node, b: *Sim.Node) !void {
            const l = try Linked.on(s, a, b, .{});
            var buf: [4096]u8 = undefined;
            s.net().hold(a, b);
            try expect.equal(1, try write(a.io(), l.client, "x"));
            try s.io().sleep(.fromSeconds(61), .awake);
            s.net().release(a, b);
            try expect.equal(1, try readSoon(b.io(), l.peer, &buf));
            // Slow is not lost: 64 KiB take more than a minute here.
            try s.net().link(a, b, .{ .bandwidth = 1000 });
            const bytes: [65536]u8 = @splat('y');
            try expect.equal(bytes.len, try write(a.io(), l.client, &bytes));
            try expect.equal(buf.len, try read(b.io(), l.peer, &buf));
        }
    }.run);
}

test "Net a receiver that reads no more leaves the sender's writes alone" {
    try Linked.run(struct {
        fn run(s: *Sim, a: *Sim.Node, b: *Sim.Node) !void {
            const l = try Linked.on(s, a, b, .{});
            try l.peer.shutdown(b.io(), .recv);
            const bytes: [65536]u8 = @splat('y');
            // More than its buffer holds: nothing of it is kept.
            for (0..8) |_| {
                try expect.equal(bytes.len, try write(a.io(), l.client, &bytes));
                try s.io().sleep(.fromMilliseconds(1), .awake);
            }
            var buf: [1]u8 = undefined;
            try expect.equal(0, try readSoon(b.io(), l.peer, &buf));
        }
    }.run);
}

test "Net a repeated pattern is a few packets, and a pool with none left is waited for" {
    const sim = try Sim.init(t.allocator, .{ .watchdog = null, .net = .{ .max_packets = 1 } });
    defer sim.deinit();
    _ = sim.net();
    const Work = struct {
        fn drain(io: Io, stream: Io.net.Stream, total: *usize) !void {
            var buf: [512]u8 = undefined;
            while (true) {
                const n = try read(io, stream, &buf);
                if (n == 0) return;
                try t.expect(std.mem.allEqual(u8, buf[0..n], 'x'));
                total.* += n;
            }
        }
        fn run(s: *Sim) !void {
            const io = s.io();
            const pair = try Io.net.Socket.createPair(io, .{});
            defer pair[1].close(io);
            var total: usize = 0;
            var reader = try io.concurrent(drain, .{ io, Io.net.Stream{ .socket = pair[1] }, &total });
            var buffer: [16]u8 = undefined;
            var writer = (Io.net.Stream{ .socket = pair[0] }).writer(io, &buffer);
            try writer.interface.splatByteAll('x', 4096);
            try writer.interface.flush();
            pair[0].close(io);
            try reader.await(io);
            try expect.equal(4096, total);
        }
    };
    try finished(sim.run(Work.run, .{sim}));
}

test "Net connections that die before they are accepted leave the backlog" {
    try Linked.run(struct {
        fn run(s: *Sim, a: *Sim.Node, b: *Sim.Node) !void {
            const address = try Io.net.IpAddress.parseIp4("10.6.0.2", 80);
            var server = try address.listen(b.io(), .{ .kernel_backlog = 1 });
            defer server.deinit(b.io());
            _ = try address.connect(a.io(), .{ .mode = .stream });
            a.kill();
            try s.io().sleep(.fromMilliseconds(1), .awake);
            const client = try address.connect(b.io(), .{ .mode = .stream });
            defer client.close(b.io());
            try expect.failure(error.ConnectionRefused, address.connect(b.io(), .{ .mode = .stream }));
            const peer = try server.accept(b.io());
            peer.close(b.io());
        }
    }.run);
}

test "Net listeners that share a port listen together, and a connection from it shares it too" {
    const sim = try Sim.init(t.allocator, .{ .watchdog = null });
    defer sim.deinit();
    const Work = struct {
        fn run(io: Io) !void {
            const at = try Io.net.IpAddress.parse("127.0.0.1", 80);
            var first = try at.listen(io, .{ .reuse_address = true });
            defer first.deinit(io);
            var second = try at.listen(io, .{ .reuse_address = true });
            defer second.deinit(io);
            try expect.failure(error.AddressInUse, at.listen(io, .{}));
            const client = try at.connect(io, .{ .mode = .stream });
            defer client.close(io);
            const peer = try first.accept(io);
            defer peer.close(io);
            var other = try (try Io.net.IpAddress.parse("127.0.0.1", 81)).listen(io, .{});
            defer other.deinit(io);
            const out = try Sim.socketsOf(io).?.connect(&other.socket.address, .{ .local = at, .reuse_address = true });
            out.close(io);
        }
    };
    try finished(sim.run(Work.run, .{sim.io()}));
}

test "Net a port a connection holds is listened on again only where both share it" {
    const Work = struct {
        fn run(io: Io, reuse: bool) !void {
            const at = try Io.net.IpAddress.parse("127.0.0.1", 80);
            var first = try at.listen(io, .{ .reuse_address = reuse });
            const client = try at.connect(io, .{ .mode = .stream });
            defer client.close(io);
            const peer = try first.accept(io);
            first.deinit(io);
            if (reuse) {
                var second = try at.listen(io, .{ .reuse_address = true });
                second.deinit(io);
            }
            try expect.failure(error.AddressInUse, at.listen(io, .{}));
            // The connecting end holds its port as well.
            try expect.failure(error.AddressInUse, client.socket.address.listen(io, .{}));
            peer.close(io);
        }
    };
    for ([_]bool{ false, true }) |reuse| {
        const sim = try Sim.init(t.allocator, .{ .watchdog = null });
        defer sim.deinit();
        try finished(sim.run(Work.run, .{ sim.io(), reuse }));
    }
}

/// Which end of a connection is reset, and holds its socket still.
const ResetEnd = enum { accepted, client, named_client };

/// Listens on the port of a connection's `end` while it is open, and again once
/// the other end has reset it, before it is closed: what the second gives.
fn listenAfterReset(io: Io, end: ResetEnd) !void {
    var server = try (try Io.net.IpAddress.parse("127.0.0.1", 0)).listen(io, .{});
    const to = server.socket.address;
    const client: Io.net.Stream = if (end == .named_client)
        .{ .socket = try Sim.socketsOf(io).?.connect(&to, .{ .local = try .parse("127.0.0.1", 5000) }) }
    else
        try to.connect(io, .{ .mode = .stream });
    const peer = try server.accept(io);
    server.deinit(io);
    const kept, const closed = if (end == .accepted) .{ peer, client } else .{ client, peer };
    defer kept.close(io);
    const at = if (end == .accepted) to else client.socket.address;
    {
        defer closed.close(io);
        try expect.failure(error.AddressInUse, at.listen(io, .{}));
        // Closed with a byte unread, a socket sends a reset.
        var writer = kept.writer(io, &.{});
        try writer.interface.writeAll("ab");
        var one: [1]u8 = undefined;
        var reader = closed.reader(io, &one);
        try expect.equal('a', try reader.interface.takeByte());
    }
    var buffer: [1]u8 = undefined;
    var reader = kept.reader(io, &buffer);
    try expect.failure(error.ReadFailed, reader.interface.takeByte());
    try expect.equal(error.ConnectionResetByPeer, reader.err.?);
    var again = try at.listen(io, .{});
    again.deinit(io);
}

fn simListenAfterReset(end: ResetEnd) !void {
    const sim = try Sim.init(t.allocator, .{ .watchdog = null });
    defer sim.deinit();
    try finished(sim.run(listenAfterReset, .{ sim.io(), end }));
}

test "Net an accepted connection that was reset no longer holds its listener's port" {
    try simListenAfterReset(.accepted);
}

test "Net a client that was reset no longer holds the port it was given" {
    try simListenAfterReset(.client);
}

test "Net a client that was reset holds the port it named until it is closed" {
    const Work = struct {
        fn run(io: Io) !void {
            try expect.failure(error.AddressInUse, listenAfterReset(io, .named_client));
            // It is closed now.
            var again = try (try Io.net.IpAddress.parse("127.0.0.1", 5000)).listen(io, .{});
            again.deinit(io);
        }
    };
    const sim = try Sim.init(t.allocator, .{ .watchdog = null });
    defer sim.deinit();
    try finished(sim.run(Work.run, .{sim.io()}));
}

test "a system's own connection that was reset no longer holds its port" {
    switch (builtin.target.os.tag) {
        .linux, .macos => {},
        else => return error.SkipZigTest,
    }
    // The port is one the system gives out, and anybody's from the reset on: another program or test may
    // have it before the second listen. A connection that still held it would hold it every time.
    const tries = 5;
    for ([_]ResetEnd{ .accepted, .client }) |end| for (1..tries + 1) |attempt| {
        listenAfterReset(t.io, end) catch |err| {
            if (err == error.AddressInUse and attempt < tries) continue;
            std.debug.print("the {t} end, attempt {d}: {t}\n", .{ end, attempt, err });
            return err;
        };
        break;
    };
}

test "Net a listener takes a port that a connect is still on its way to" {
    var model = Model.init(t.allocator, .{});
    defer model.deinit();
    const only = try model.addNode(&.{});
    var at = model.address(only);
    at.setPort(80);
    const client = try model.connect(only, at);
    const listener = try model.bind(only, at, .listener, false);
    model.now = 200000;
    model.pump();
    try expect.equal(client.peer.?, model.accept(listener).?.handle);
}

test "Net a connect takes a port no other of its node's connections has" {
    const sim = try Sim.init(t.allocator, .{ .watchdog = null });
    defer sim.deinit();
    const Work = struct {
        fn run(io: Io) !void {
            var server = try (try Io.net.IpAddress.parse("127.0.0.1", 80)).listen(io, .{});
            defer server.deinit(io);
            const to = server.socket.address;
            // The first of the ephemeral ports, which a connect would take next.
            const held = try Sim.socketsOf(io).?.connect(&to, .{ .local = try .parse("127.0.0.1", 49152) });
            defer held.close(io);
            const plain = try to.connect(io, .{ .mode = .stream });
            defer plain.close(io);
            const one = try server.accept(io);
            defer one.close(io);
            const other = try server.accept(io);
            defer other.close(io);
            try t.expect(!one.socket.address.eql(&other.socket.address));
        }
    };
    try finished(sim.run(Work.run, .{sim.io()}));
}

test "Net a node's default address is one no other node was given" {
    const sim = try Sim.init(t.allocator, .{ .watchdog = null });
    defer sim.deinit();
    const given = try Io.net.IpAddress.parse("10.0.0.3", 0);
    const server = try sim.node("server", .{ .addresses = &.{given} });
    // The third node, the test's own counted, whose address would be the same.
    const client = try sim.node("client", .{});
    const m = &sim.core.network;
    try t.expect(m.address(server.context.node).eql(&given));
    try t.expect(!m.address(client.context.node).eql(&given));
}

test "Net a Unix socket's path is a file that outlives its listener, and holds no port" {
    const sim = try Sim.init(t.allocator, .{ .watchdog = null });
    defer sim.deinit();
    const Work = struct {
        fn run(io: Io) !void {
            const cwd = Io.Dir.cwd();
            const address = try Io.net.UnixAddress.init("app.sock");
            var server = try address.listen(io, .{});
            try expect.equal(Io.File.Kind.unix_domain_socket, (try cwd.statFile(io, "app.sock", .{})).kind);
            const tcp = try Io.net.IpAddress.parse("127.0.0.1", 49152);
            try expect.failure(error.ConnectionRefused, tcp.connect(io, .{ .mode = .stream }));
            server.deinit(io);
            try expect.failure(error.ConnectionRefused, address.connect(io));
            try expect.failure(error.AddressInUse, address.listen(io, .{}));
            // It is connected to, never opened: not to be read, nor written over.
            try expect.failure(error.NoDevice, cwd.openFile(io, "app.sock", .{}));
            try expect.failure(error.NoDevice, cwd.createFile(io, "app.sock", .{}));
            try cwd.deleteFile(io, "app.sock");
            try expect.failure(error.FileNotFound, address.connect(io));
            var again = try address.listen(io, .{});
            defer again.deinit(io);
            const client = try address.connect(io);
            client.close(io);
        }
    };
    try finished(sim.run(Work.run, .{sim.io()}));
}

test "Net a connect to a killed node's Unix socket leaves the sockets opened since alone" {
    const sim = try Sim.init(t.allocator, .{ .watchdog = null, .schedule = .fifo });
    defer sim.deinit();
    const a = try sim.node("a", .{});
    const b = try sim.node("b", .{});
    const Work = struct {
        fn dial(io: Io) !void {
            const address = try Io.net.UnixAddress.init("/s");
            (try address.connect(io)).close(io);
        }
        fn run(s: *Sim, x: *Sim.Node, y: *Sim.Node) !void {
            const address = try Io.net.UnixAddress.init("/s");
            _ = try address.listen(x.io(), .{});
            var dialing = try s.io().concurrent(dial, .{x.io()});
            for (0..64) |_| {
                if (s.core.network.sockets.count() > 1) break;
                try s.io().sleep(.zero, .awake);
            }
            x.kill();
            const pair = try Io.net.Socket.createPair(y.io(), .{});
            defer for (pair) |end| end.close(y.io());
            const more = try Io.net.Socket.createPair(y.io(), .{});
            defer for (more) |end| end.close(y.io());
            dialing.await(s.io()) catch {}; // the node it dials on is gone, whatever it says of that
            var byte: [1]u8 = undefined;
            for ([_][2]Io.net.Socket{ pair, more }) |ends| {
                try expect.equal(1, try write(y.io(), .{ .socket = ends[0] }, "x"));
                try expect.equal(1, try read(y.io(), .{ .socket = ends[1] }, &byte));
            }
        }
    };
    try finished(sim.run(Work.run, .{ sim, a, b }));
}

test "Net a lookup that waits for its queue goes on when nodes were added meanwhile" {
    const sim = try Sim.init(t.allocator, .{ .watchdog = null });
    defer sim.deinit();
    const first = try sim.node("first", .{ .addresses = &.{ try Io.net.IpAddress.parseIp4("10.7.0.1", 0), try Io.net.IpAddress.parseIp4("10.7.0.2", 0) } });
    try sim.net().dns("many.test", first);
    const Work = struct {
        fn look(io: Io, queue: *Io.Queue(Io.net.HostName.LookupResult)) !void {
            try (try Io.net.HostName.init("many.test")).lookup(io, queue, .{ .port = 80 });
        }
        fn run(s: *Sim) !void {
            const io = s.io();
            var slot: [1]Io.net.HostName.LookupResult = undefined;
            var queue: Io.Queue(Io.net.HostName.LookupResult) = .init(&slot);
            var looking = try io.concurrent(look, .{ io, &queue });
            var addresses: u8 = 0;
            var added: usize = 0;
            while (true) {
                try io.sleep(.fromNanoseconds(1), .awake);
                for (0..16) |_| {
                    var name: [16]u8 = undefined;
                    _ = try s.node(try std.mem.print(&name, "n{d}", .{added}), .{});
                    added += 1;
                }
                const result = queue.getOne(io) catch |err| if (err == error.Closed) break else return err;
                if (result != .address) continue;
                addresses += 1;
                try expect.equal(addresses, result.address.ip4.bytes[3]);
            }
            try looking.await(io);
            try expect.equal(@as(u8, 2), addresses);
        }
    };
    try finished(sim.run(Work.run, .{sim}));
}

test "Net accept returns queued connections in virtual handle order" {
    var model = Model.init(t.allocator, .{});
    defer model.deinit();
    const only = try model.addNode(&.{});
    const listener = try model.bind(only, model.address(only), .listener, false);
    const first = try model.connect(only, listener.address);
    const second = try model.connect(only, listener.address);
    model.now = 200000;
    model.pump();
    try expect.equal(first.peer.?, model.accept(listener).?.handle);
    try expect.equal(second.peer.?, model.accept(listener).?.handle);
    try expect.equal(null, model.accept(listener));
}

test "Net what a stream had on its way goes with it whole, whatever else is on its way" {
    var model = Model.init(t.allocator, .{});
    defer model.deinit();
    const a = try model.addNode(&.{});
    const b = try model.addNode(&.{});
    const c = try model.addNode(&.{});
    const stream = try model.pair(a, b, false);
    const gone = stream[0].handle;
    const from = try model.bind(c, model.address(c), .datagram, false);
    const to = try model.bind(b, model.address(b), .datagram, false);
    // Each arrives as late as its link is slow when it is sent: in an order
    // that has the third stream packet's place in the queue filled by the
    // second one.
    for ([_]struct { bool, i96 }{
        .{ false, 10 }, .{ true, 20 },  .{ false, 40 },
        .{ true, 30 },  .{ false, 80 }, .{ true, 50 },
        .{ false, 90 }, .{ false, 25 }, .{ false, 28 },
    }) |sent| {
        const own, const late = sent;
        try model.configure(if (own) a else c, b, .{ .latency = .{ .fixed = .fromNanoseconds(late) } });
        if (own) try expect.equal(1, (try model.write(stream[0], "s")).?) else try model.send(from, to.address, "d", .{});
    }
    try model.configure(a, b, .{ .latency = .{ .fixed = .fromNanoseconds(1000) } });
    model.abort(gone);
    model.now = 30;
    model.pump();
    var buf: [4]u8 = undefined;
    try expect.equal(null, try model.read(stream[1], &buf));
    var others: usize = 0;
    while (model.receive(to, &buf, false)) |_| others += 1;
    try expect.equal(3, others);
    model.now = 1000;
    model.pump();
    try expect.failure(error.ConnectionResetByPeer, model.get(stream[1].handle, b));
    while (model.receive(to, &buf, false)) |_| others += 1;
    try expect.equal(6, others);
}

test "Net a close after an abortive disconnect sends no end that could come before the reset" {
    var model = Model.init(t.allocator, .{ .default_link = .{ .latency = .{ .fixed = .fromNanoseconds(1) } } });
    defer model.deinit();
    const a = try model.addNode(&.{});
    const b = try model.addNode(&.{});
    const ends = try model.pair(a, b, false);
    try expect.equal(4, (try model.write(ends[0], "body")).?);
    try model.configure(a, b, .{ .latency = .{ .fixed = .fromNanoseconds(100) } });
    model.disconnect(ends[0].handle, .{ .send = true, .receive = true, .abortive = true });
    try model.configure(a, b, .{ .latency = .{ .fixed = .fromNanoseconds(1) } });
    model.close(ends[0].handle);
    model.now = 1;
    model.pump();
    var buf: [4]u8 = undefined;
    try expect.equal(null, try model.read(ends[1], &buf));
    model.now = 100;
    model.pump();
    try expect.failure(error.ConnectionResetByPeer, model.get(ends[1].handle, b));
    try expect.equal(1, model.sockets.count());
}

test "Net a file whose reader has no buffer is sent through the stream writer's" {
    const sim = try Sim.init(t.allocator, .{ .watchdog = null });
    defer sim.deinit();
    try sim.fs().write("payload", "abcdefgh");
    const Work = struct {
        fn run(io: Io) !void {
            const file = try Io.Dir.cwd().openFile(io, "payload", .{});
            defer file.close(io);
            var reader = file.reader(io, &.{});
            const pair = try Io.net.Socket.createPair(io, .{});
            defer for (pair) |end| end.close(io);
            var buffer: [3]u8 = undefined;
            const outgoing: Io.net.Stream = .{ .socket = pair[0] };
            var writer = outgoing.writer(io, &buffer);
            try writer.interface.writeAll("<");
            try expect.equal(8, try writer.interface.sendFileAll(&reader, .unlimited));
            try writer.interface.flush();
            try outgoing.shutdown(io, .send);
            var bytes: [16]u8 = undefined;
            var got: usize = 0;
            while (true) {
                const n = try read(io, .{ .socket = pair[1] }, bytes[got..]);
                if (n == 0) break;
                got += n;
            }
            try t.expectEqualStrings("<abcdefgh", bytes[0..got]);
        }
    };
    try finished(sim.run(Work.run, .{sim.io()}));
}

test "Net file transfer honors headers limits partial writes EOF and cancellation" {
    const sim = try Sim.init(t.allocator, .{ .watchdog = null, .schedule = .fifo, .net = .{ .default_link = .{ .buffer = 2 } } });
    defer sim.deinit();
    try sim.fs().write("payload", "abcd");
    const Work = struct {
        fn send(io: Io, stream: Io.net.Stream, reader: *Io.File.Reader) !usize {
            return io.vtable.netWriteFile(io.userdata, stream.socket.handle, &.{}, reader, .unlimited);
        }
        fn run(io: Io) !void {
            const file = try Io.Dir.cwd().openFile(io, "payload", .{});
            defer file.close(io);
            var file_buffer: [4]u8 = undefined;
            var reader = file.reader(io, &file_buffer);
            const pair = try Io.net.Socket.createPair(io, .{});
            defer pair[0].close(io);
            defer pair[1].close(io);
            const outgoing: Io.net.Stream = .{ .socket = pair[0] };
            const incoming: Io.net.Stream = .{ .socket = pair[1] };
            try expect.equal(1, try io.vtable.netWriteFile(io.userdata, pair[0].handle, "H", &reader, .nothing));
            try expect.equal(0, reader.logicalPos());
            try expect.equal(1, try send(io, outgoing, &reader));
            try expect.equal(1, reader.logicalPos());
            var bytes: [2]u8 = undefined;
            try expect.equal(2, try read(io, incoming, &bytes));
            try t.expectEqualStrings("Ha", &bytes);
            try expect.equal(1, try io.vtable.netWriteFile(io.userdata, pair[0].handle, &.{}, &reader, .limited(1)));
            try expect.equal(1, try send(io, outgoing, &reader));
            try expect.equal(3, reader.logicalPos());
            try expect.equal(2, try read(io, incoming, &bytes));
            try t.expectEqualStrings("bc", &bytes);
            try expect.equal(1, try send(io, outgoing, &reader));
            try expect.equal(4, reader.logicalPos());
            try expect.equal(1, try read(io, incoming, &bytes));
            try expect.equal('d', bytes[0]);
            try expect.failure(error.EndOfStream, send(io, outgoing, &reader));
            try expect.equal(0, try io.vtable.netWriteFile(io.userdata, pair[0].handle, &.{}, &reader, .nothing));
            try reader.seekTo(0);
            try expect.equal(2, try write(io, outgoing, "zz"));
            var blocked = try io.concurrent(send, .{ io, outgoing, &reader });
            try io.sleep(.fromNanoseconds(1), .awake);
            try expect.failure(error.Canceled, blocked.cancel(io));
            try expect.equal(0, reader.logicalPos());
            try expect.equal(2, try read(io, incoming, &bytes));
            try t.expectEqualStrings("zz", &bytes);
            try expect.equal(2, try send(io, outgoing, &reader));
            try expect.equal(2, reader.logicalPos());
            try expect.equal(2, try read(io, incoming, &bytes));
            try t.expectEqualStrings("ab", &bytes);
        }
    };
    try finished(sim.run(Work.run, .{sim.io()}));
}

/// A client that connects through a partition, retrying every second, and
/// a server that answers one byte. With `give_up_after`, the client has a
/// bug: after that many tries it waits for a reply to a request it never
/// sent, for ever.
const Retry = struct {
    done: bool = false,
    tries: u32 = 0,
    give_up_after: ?u32 = null,
    progress: Sim.Progress = .{ .holds = holds },

    fn holds(p: *Sim.Progress) bool {
        const r: *Retry = @fieldParentPtr("progress", p);
        return r.done;
    }

    fn client(r: *Retry, io: Io, addr: Io.net.IpAddress) !void {
        while (true) {
            r.tries += 1;
            if (addr.connect(io, .{ .mode = .stream, .timeout = timeout(std.time.ns_per_s) })) |stream| {
                defer stream.close(io);
                _ = try write(io, stream, "x");
                var byte: [1]u8 = undefined;
                _ = try read(io, stream, &byte);
                r.done = true;
                return;
            } else |err| switch (err) {
                error.Timeout, error.ConnectionRefused => {},
                else => |e| return e,
            }
            if (r.give_up_after) |n| if (r.tries >= n) {
                var reply: Io.Event = .unset;
                try reply.wait(io);
            };
            try io.sleep(.fromSeconds(1), .awake);
        }
    }

    fn serve(io: Io, server: *Io.net.Server) !void {
        const peer = try server.accept(io);
        defer peer.close(io);
        var byte: [1]u8 = undefined;
        _ = try read(io, peer, &byte);
        _ = try write(io, peer, &byte);
    }

    fn main(r: *Retry, left: Io, right: Io, addr: Io.net.IpAddress) !void {
        var server = try addr.listen(right, .{});
        defer server.deinit(right);
        var answering = try right.concurrent(serve, .{ right, &server });
        try r.client(left, addr);
        try answering.await(right);
    }

    /// Two nodes, partitioned for `partitioned`, then the faults end.
    fn run(r: *Retry, sim: *Sim, partitioned: Io.Duration, within: Io.Duration, until: Sim.Settle.Until) !Sim.Settled {
        const address = try Io.net.IpAddress.parseIp4("10.9.0.2", 8000);
        const a = try sim.node("a", .{});
        const b = try sim.node("b", .{ .addresses = &.{address} });
        sim.net().partition(&.{a}, &.{b});
        try sim.start(main, .{ r, a.io(), b.io(), address });
        try expect.equal(null, sim.runFor(partitioned));
        return sim.settle(.{ .within = within, .until = until });
    }
};

test "settle heals a partition, and a client that retries finishes within the bound" {
    const sim = try Sim.init(t.allocator, .{ .watchdog = null, .seed = 1 });
    defer sim.deinit();
    var r: Retry = .{};
    const settled = try r.run(sim, .fromSeconds(10), .fromSeconds(30), .finished);
    try t.expect(!r.done or r.tries > 1);
    try t.expect(settled == .live);
    // A connect timeout and a backoff at most after the heal.
    try t.expect(settled.live.nanoseconds <= 2 * std.time.ns_per_s);
    try t.expect(r.done);
    try t.expect(r.tries > 5);
}

test "settle reports a client that gave up as stalled, where it waits, at exactly the bound" {
    const sim = try Sim.init(t.allocator, .{ .watchdog = null, .seed = 1 });
    defer sim.deinit();
    var r: Retry = .{ .give_up_after = 3 };
    const before = sim.now(.awake).nanoseconds;
    const settled = try r.run(sim, .fromSeconds(10), .fromSeconds(30), .{ .holds = &r.progress });
    try t.expect(settled == .stalled);
    try expect.equal(@as(i96, 40 * std.time.ns_per_s), sim.now(.awake).nanoseconds - before);
    // The client waits on its reply, the server's task on the network.
    try expect.equal(@as(usize, 2), settled.stalled.len);
    for (settled.stalled) |report| {
        try t.expect(report.waiting == .futex);
        try t.expect(report.len > 0);
    }
    var text: std.Io.Writer.Allocating = .init(t.allocator);
    defer text.deinit();
    try text.writer.print("{f}", .{settled});
    try t.expect(std.mem.find(u8, text.written(), "not live: the bound passed with 2 tasks alive") != null);
    try t.expect(std.mem.find(u8, text.written(), "waiting on the futex") != null);
}

test "settle empties the fault plan, so a connect refused by plan goes through" {
    const sim = try Sim.init(t.allocator, .{ .watchdog = null, .seed = 2, .faults = &.{.{
        .at = .{ .chance = .{ .call = .netConnectIp, .per_million = 1_000_000 } },
        .fault = .{ .fail = error.ConnectionRefused },
        .times = 0,
    }} });
    defer sim.deinit();
    var r: Retry = .{};
    const settled = try r.run(sim, .fromSeconds(5), .fromSeconds(30), .finished);
    try t.expect(settled == .live);
    try t.expect(r.done);
}

/// Counts to ten, a second a count.
const Ticks = struct {
    count: u32 = 0,
    goal: u32 = 10,
    progress: Sim.Progress = .{ .holds = holds },

    fn holds(p: *Sim.Progress) bool {
        const self: *Ticks = @fieldParentPtr("progress", p);
        return self.count >= self.goal;
    }

    fn run(self: *Ticks, io: Io) !void {
        for (0..10) |_| {
            try io.sleep(.fromSeconds(1), .awake);
            self.count += 1;
        }
    }
};

test "settle stops at its bound with the run alive, and goes on from there when asked again" {
    const sim = try Sim.init(t.allocator, .{ .watchdog = null });
    defer sim.deinit();
    var ticks: Ticks = .{};
    try sim.start(Ticks.run, .{ &ticks, sim.io() });
    const short = try sim.settle(.{ .within = .fromSeconds(5), .until = .{ .holds = &ticks.progress } });
    try t.expect(short == .stalled);
    try expect.equal(@as(usize, 1), short.stalled.len);
    try t.expect(short.stalled[0].waiting == .sleep);
    try expect.equal(@as(u32, 5), ticks.count);
    const long = try sim.settle(.{ .within = .fromSeconds(20), .until = .{ .holds = &ticks.progress } });
    try expect.equal(@as(i96, 5 * std.time.ns_per_s), long.live.nanoseconds);
    const ended = try sim.settle(.{ .within = .fromSeconds(1), .until = .finished });
    try expect.equal(@as(i96, 0), ended.live.nanoseconds);
}

test "settle reports a run that ended without its predicate holding" {
    const sim = try Sim.init(t.allocator, .{ .watchdog = null });
    defer sim.deinit();
    var ticks: Ticks = .{ .goal = 11 };
    try sim.start(Ticks.run, .{ &ticks, sim.io() });
    const settled = try sim.settle(.{ .within = .fromSeconds(60), .until = .{ .holds = &ticks.progress } });
    try t.expect(settled == .ended);
    try t.expect(settled.ended == .finished);
}

/// The client that gives up after four tries, partitioned for a drawn
/// number of seconds: past about seven it gives up before the heal.
fn settlesAfterPartition(_: void, c: *shakedown.Case) !void {
    const seconds = c.source.below(9);
    const sim = try c.sim(.{});
    var r: Retry = .{ .give_up_after = 4 };
    const settled = try r.run(sim, .fromSeconds(@intCast(seconds)), .fromSeconds(30), .{ .holds = &r.progress });
    if (settled != .live) {
        c.note("partitioned {d} s: {f}", .{ seconds, settled });
        return error.NotLive;
    }
}

test "a case that is not live after faults heal is found, shrinks, and replays to the same failure" {
    var report: shakedown.CheckReport = undefined;
    try expect.failure(error.PropertyFailed, shakedown.check(t.allocator, {}, settlesAfterPartition, .{ .cases = 100, .seed = 5, .diagnostics = &report, .fuzz = false }));
    defer report.deinit();
    try expect.equal(error.NotLive, report.err);
    try t.expect(std.mem.find(u8, report.text, "not live") != null);
    var text: std.Io.Writer.Allocating = .init(t.allocator);
    defer text.deinit();
    try text.writer.print("{f}", .{shakedown.Tape{ .choices = report.tape }});
    var replayed: shakedown.CheckReport = undefined;
    try expect.failure(error.PropertyFailed, shakedown.check(t.allocator, {}, settlesAfterPartition, .{ .regressions = &.{text.written()}, .cases = 0, .diagnostics = &replayed, .fuzz = false }));
    defer replayed.deinit();
    try expect.equal(error.NotLive, replayed.err);
    try expect.equalSlices(u64, report.tape, replayed.tape);
}
