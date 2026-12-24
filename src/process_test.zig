//! Simulated processes from outside: `std.process` spawning registered
//! programs, their pipes, environment, working directory, exit and kill.
const std = @import("std");
const expect = @import("expect.zig");
const builtin = @import("builtin");
const Io = std.Io;
const t = std.testing;
const Sim = @import("Sim.zig");

/// A real program's main: prints its arguments after the first, one a line.
fn echo(init: std.process.Init) !void {
    var it = try std.process.Args.Iterator.initAllocator(init.minimal.args, init.gpa);
    defer it.deinit();
    _ = it.skip();
    var buffer: [64]u8 = undefined;
    var w = Io.File.stdout().writerStreaming(init.io, &buffer);
    while (it.next()) |arg| try w.interface.print("{s}\n", .{arg});
    try w.interface.flush();
}

/// Reads all of stdin and writes it back upper-cased; then says on stderr
/// how many bytes it read, and exits with that count modulo 256.
fn upper(init: std.process.Init) !u8 {
    var buffer: [256]u8 = undefined;
    var r = Io.File.stdin().reader(init.io, &buffer);
    const all = try r.interface.allocRemaining(init.gpa, .unlimited);
    defer init.gpa.free(all);
    for (all) |*c| c.* = std.ascii.toUpper(c.*);
    try Io.File.stdout().writeStreamingAll(init.io, all);
    var line: [32]u8 = undefined;
    try Io.File.stderr().writeStreamingAll(init.io, try std.mem.print(&line, "{d}\n", .{all.len}));
    return @truncate(all.len);
}

fn failing() !void {
    return error.AccessDenied;
}

const Run = struct {
    fn echoRun(io: Io) !void {
        const result = try std.process.run(t.allocator, io, .{ .argv = &.{ "/usr/bin/echo", "one", "two words" } });
        defer t.allocator.free(result.stdout);
        defer t.allocator.free(result.stderr);
        try t.expectEqualStrings("one\ntwo words\n", result.stdout);
        try t.expectEqualStrings("", result.stderr);
        try t.expect(result.term.success());
    }
};

test "std.process.run runs a registered program and collects its output" {
    const sim = try Sim.init(t.allocator, .{ .watchdog = null });
    defer sim.deinit();
    try sim.programs().register("echo", echo, .{});
    try expect.equal(Sim.Outcome.finished, sim.run(Run.echoRun, .{sim.io()}));
}

fn pipeThrough(io: Io, input: []const u8) !void {
    var child = try std.process.spawn(io, .{ .argv = &.{"upper"}, .stdin = .pipe, .stdout = .pipe, .stderr = .pipe });
    defer child.kill(io);
    // The writer and the reader run as tasks of their own, so a pipe that
    // fills in either direction cannot stall the other.
    const Writer = struct {
        fn write(io_: Io, stdin: Io.File, bytes: []const u8) !void {
            try stdin.writeStreamingAll(io_, bytes);
        }
    };
    var writing = try io.concurrent(Writer.write, .{ io, child.stdin.?, input });
    var buffer: [256]u8 = undefined;
    var r = child.stdout.?.reader(io, &buffer);
    var got: std.ArrayList(u8) = .empty;
    defer got.deinit(t.allocator);
    // The writer closes stdin once done, so the child reads to the end.
    try writing.await(io);
    child.stdin.?.close(io);
    child.stdin = null;
    try r.interface.appendRemainingUnlimited(t.allocator, &got);
    var e_buffer: [64]u8 = undefined;
    var er = child.stderr.?.reader(io, &e_buffer);
    const said = try er.interface.allocRemaining(t.allocator, .unlimited);
    defer t.allocator.free(said);
    const term = try child.wait(io);
    try expect.equal(input.len, got.items.len);
    for (input, got.items) |a, b| try expect.equal(std.ascii.toUpper(a), b);
    var line: [32]u8 = undefined;
    try t.expectEqualStrings(try std.mem.print(&line, "{d}\n", .{input.len}), said);
    try expect.equal(Sim.Programs.Term{ .exited = @truncate(input.len) }, term);
}

test "a child's stdin and stdout are pipes that carry a megabyte through a small buffer" {
    const input = try t.allocator.alloc(u8, 1 << 20);
    defer t.allocator.free(input);
    var prng: std.Random.DefaultPrng = .init(1);
    for (input) |*c| c.* = 'a' + prng.random().uintLessThan(u8, 26);
    for (0..3) |seed| {
        const sim = try Sim.init(t.allocator, .{ .seed = seed, .watchdog = null, .programs = .{ .pipe_capacity = 4096 } });
        defer sim.deinit();
        try sim.programs().register("upper", upper, .{});
        try expect.equal(Sim.Outcome.finished, sim.run(pipeThrough, .{ sim.io(), input }));
    }
}

test "Windows: a child's output and errors stay apart where the test's own share a handle, as a parent may pass them" {
    if (builtin.target.os.tag != .windows) return error.SkipZigTest;
    const windows = std.os.windows;
    const process_calls = @import("sim/programs/calls.zig");
    const params = windows.peb().ProcessParameters;
    const own = params.hStdError;
    // Errors on output's handle, as a hosted runner gives its steps one pipe.
    try t.expect(process_calls.SetStdHandle(process_calls.std_error_handle, params.hStdOutput) != .FALSE);
    defer {
        const given = params.hStdError;
        _ = process_calls.SetStdHandle(process_calls.std_error_handle, own);
        if (given != own and given != params.hStdOutput) windows.CloseHandle(given);
    }
    const sim = try Sim.init(t.allocator, .{ .watchdog = null });
    defer sim.deinit();
    try t.expect(params.hStdError != params.hStdOutput);
    try sim.programs().register("upper", upper, .{});
    try expect.equal(Sim.Outcome.finished, sim.run(pipeThrough, .{ sim.io(), "some words" }));
}

const Failing = struct {
    fn run(io: Io) !void {
        const result = try std.process.run(t.allocator, io, .{ .argv = &.{"fails"} });
        defer t.allocator.free(result.stdout);
        defer t.allocator.free(result.stderr);
        try t.expectEqualStrings("error: AccessDenied\n", result.stderr);
        try expect.equal(Sim.Programs.Term{ .exited = 1 }, result.term);
        try expect.failure(error.FileNotFound, std.process.spawn(io, .{ .argv = &.{"missing"} }));
    }
};

test "a program that returns an error says so on stderr and exits with 1; an unknown one is not found" {
    const sim = try Sim.init(t.allocator, .{ .watchdog = null });
    defer sim.deinit();
    try sim.programs().register("fails", failing, .{});
    try expect.equal(Sim.Outcome.finished, sim.run(Failing.run, .{sim.io()}));
}

/// Writes the values of the variables its arguments name, or `-` for one
/// that is not set.
fn printEnv(init: std.process.Init) !void {
    var buffer: [128]u8 = undefined;
    var w = Io.File.stdout().writerStreaming(init.io, &buffer);
    for (1..argCount(init)) |i| {
        const name = argAt(init, i);
        try w.interface.print("{s}={s}\n", .{ name, init.environ_map.get(name) orelse "-" });
    }
    try w.interface.flush();
}

fn argCount(init: std.process.Init) usize {
    var it = std.process.Args.Iterator.initAllocator(init.minimal.args, init.arena.allocator()) catch return 0;
    var n: usize = 0;
    while (it.next()) |_| n += 1;
    return n;
}

fn argAt(init: std.process.Init, index: usize) []const u8 {
    var it = std.process.Args.Iterator.initAllocator(init.minimal.args, init.arena.allocator()) catch return "";
    var i: usize = 0;
    while (it.next()) |arg| : (i += 1) if (i == index) return arg;
    return "";
}

const Environment = struct {
    fn run(io: Io) !void {
        const inherited = try std.process.run(t.allocator, io, .{ .argv = &.{ "env", "HOME", "USER" } });
        defer t.allocator.free(inherited.stdout);
        defer t.allocator.free(inherited.stderr);
        try t.expectEqualStrings("HOME=/home/sim\nUSER=-\n", inherited.stdout);
        var map: std.process.Environ.Map = .init(t.allocator);
        defer map.deinit();
        try map.put("USER", "test");
        const given = try std.process.run(t.allocator, io, .{ .argv = &.{ "env", "HOME", "USER" }, .environ_map = &map });
        defer t.allocator.free(given.stdout);
        defer t.allocator.free(given.stderr);
        try t.expectEqualStrings("HOME=-\nUSER=test\n", given.stdout);
    }
};

test "a child inherits the test's environment, or gets the one it is given" {
    const sim = try Sim.init(t.allocator, .{ .watchdog = null, .programs = .{ .environ = &.{.{ .name = "HOME", .value = "/home/sim" }} } });
    defer sim.deinit();
    try sim.programs().register("env", printEnv, .{});
    try expect.equal(Sim.Outcome.finished, sim.run(Environment.run, .{sim.io()}));
}

/// Writes its working directory to a file named by its first argument, in
/// that directory, and moves into the directory its second names.
fn whereAmI(init: std.process.Init) !void {
    var path: [256]u8 = undefined;
    const n = try std.process.currentPath(init.io, &path);
    try Io.Dir.cwd().writeFile(init.io, .{ .sub_path = argAt(init, 1), .data = path[0..n] });
    try std.process.setCurrentPath(init.io, argAt(init, 2));
    try Io.Dir.cwd().writeFile(init.io, .{ .sub_path = "moved", .data = "yes" });
}

const Directories = struct {
    fn run(io: Io) !void {
        try Io.Dir.cwd().createDirPath(io, "work/inner");
        var child = try std.process.spawn(io, .{ .argv = &.{ "where", "here", "inner" }, .cwd = .{ .path = "work" } });
        try t.expect((try child.wait(io)).success());
        var path: [256]u8 = undefined;
        const n = try std.process.currentPath(io, &path);
        try t.expectEqualStrings("/", path[0..n]);
    }
};

test "a child runs in its own working directory, and changing it changes only its own" {
    const sim = try Sim.init(t.allocator, .{ .watchdog = null });
    defer sim.deinit();
    try sim.programs().register("where", whereAmI, .{});
    try expect.equal(Sim.Outcome.finished, sim.run(Directories.run, .{sim.io()}));
    const here = try sim.fs().read(t.allocator, "work/here");
    defer t.allocator.free(here);
    try t.expectEqualStrings("/work", here);
    const moved = try sim.fs().read(t.allocator, "work/inner/moved");
    defer t.allocator.free(moved);
    try t.expectEqualStrings("yes", moved);
}

const Recorder = struct {
    calls: u32 = 0,
    last: [32]u8 = undefined,
    last_len: usize = 0,
};

/// A fake program: it counts its runs in the test's recorder and keeps its
/// first argument.
fn fake(r: *Recorder, init: std.process.Init) u8 {
    r.calls += 1;
    const arg = argAt(init, 1);
    @memcpy(r.last[0..arg.len], arg);
    r.last_len = arg.len;
    return 3;
}

const Faked = struct {
    fn run(io: Io) !void {
        for (0..3) |_| {
            var child = try std.process.spawn(io, .{ .argv = &.{ "git", "status" }, .stdout = .ignore, .stderr = .close });
            try expect.equal(Sim.Programs.Term{ .exited = 3 }, try child.wait(io));
        }
    }
};

test "a fake program reaches the test's state through its registered context" {
    const sim = try Sim.init(t.allocator, .{ .watchdog = null });
    defer sim.deinit();
    var recorder: Recorder = .{};
    try sim.programs().register("git", fake, .{&recorder});
    try expect.equal(Sim.Outcome.finished, sim.run(Faked.run, .{sim.io()}));
    try expect.equal(@as(u32, 3), recorder.calls);
    try t.expectEqualStrings("status", recorder.last[0..recorder.last_len]);
}

/// Holds a lock on `lock` and a helper task, then sleeps for ever.
fn stubborn(init: std.process.Init) !void {
    const io = init.io;
    const file = try Io.Dir.cwd().createFile(io, "lock", .{ .lock = .exclusive });
    _ = file;
    const leaked = try init.gpa.alloc(u8, 4096);
    _ = leaked;
    const Helper = struct {
        fn forever(io_: Io) Io.Cancelable!void {
            try io_.sleep(.fromSeconds(1 << 30), .awake);
        }
    };
    var helper = try io.concurrent(Helper.forever, .{io});
    _ = &helper;
    try Io.File.stdout().writeStreamingAll(io, "locked\n");
    try io.sleep(.fromSeconds(1 << 30), .awake);
}

const Killing = struct {
    fn run(io: Io) !void {
        var child = try std.process.spawn(io, .{ .argv = &.{"stubborn"}, .stdout = .pipe });
        var buffer: [16]u8 = undefined;
        var r = child.stdout.?.reader(io, &buffer);
        try t.expectEqualStrings("locked", try r.interface.takeDelimiterExclusive('\n'));
        child.kill(io);
        try t.expect(child.id == null and child.stdout == null);
        // Its lock went with it.
        const file = try Io.Dir.cwd().openFile(io, "lock", .{ .lock = .exclusive, .lock_nonblocking = true });
        file.close(io);
    }
};

test "a killed child ends at once with its tasks, and gives back its locks and memory" {
    const sim = try Sim.init(t.allocator, .{ .watchdog = null });
    defer sim.deinit();
    try sim.programs().register("stubborn", stubborn, .{});
    try expect.equal(Sim.Outcome.finished, sim.run(Killing.run, .{sim.io()}));
}

/// Replaces itself with `echo`, its arguments passed on.
fn exec(init: std.process.Init) !void {
    var args: [8][]const u8 = undefined;
    var n: usize = 0;
    var it = try std.process.Args.Iterator.initAllocator(init.minimal.args, init.arena.allocator());
    _ = it.skip();
    args[0] = "echo";
    n = 1;
    while (it.next()) |arg| : (n += 1) args[n] = arg;
    return std.process.replace(init.io, .{ .argv = args[0..n] });
}

const Replacing = struct {
    fn run(io: Io) !void {
        const result = try std.process.run(t.allocator, io, .{ .argv = &.{ "exec", "replaced", "image" } });
        defer t.allocator.free(result.stdout);
        defer t.allocator.free(result.stderr);
        try t.expectEqualStrings("replaced\nimage\n", result.stdout);
        try t.expect(result.term.success());
        try expect.equal(error.OperationUnsupported, std.process.replace(io, .{ .argv = &.{"echo"} }));
    }
};

test "a process replaces its image with another program under the same streams" {
    const sim = try Sim.init(t.allocator, .{ .watchdog = null });
    defer sim.deinit();
    try sim.programs().register("echo", echo, .{});
    try sim.programs().register("exec", exec, .{});
    try expect.equal(Sim.Outcome.finished, sim.run(Replacing.run, .{sim.io()}));
}

/// An allocator that refuses one allocation, and what a program that replaced
/// itself under it came to.
const Refusing = struct {
    child: std.mem.Allocator,
    /// The allocations made before the refused one; null refuses none.
    left: ?usize = null,
    refused: bool = false,
    replaced: bool = false,
    kept: bool = false,

    fn allocator(r: *Refusing) std.mem.Allocator {
        return .{ .ptr = r, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }
    fn alloc(ptr: *anyopaque, len: usize, alignment: std.mem.Alignment, ret: usize) ?[*]u8 {
        const r: *Refusing = @ptrCast(@alignCast(ptr));
        if (r.left) |*left| {
            if (left.* == 0) {
                r.left = null;
                r.refused = true;
                return null;
            }
            left.* -= 1;
        }
        return r.child.rawAlloc(len, alignment, ret);
    }
    fn resize(ptr: *anyopaque, memory: []u8, alignment: std.mem.Alignment, len: usize, ret: usize) bool {
        const r: *Refusing = @ptrCast(@alignCast(ptr));
        return r.child.rawResize(memory, alignment, len, ret);
    }
    fn remap(ptr: *anyopaque, memory: []u8, alignment: std.mem.Alignment, len: usize, ret: usize) ?[*]u8 {
        const r: *Refusing = @ptrCast(@alignCast(ptr));
        return r.child.rawRemap(memory, alignment, len, ret);
    }
    fn free(ptr: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret: usize) void {
        const r: *Refusing = @ptrCast(@alignCast(ptr));
        r.child.rawFree(memory, alignment, ret);
    }

    fn first(r: *Refusing, nth: usize, init: std.process.Init) !void {
        r.left = nth;
        const err = std.process.replace(init.io, .{ .argv = &.{"second"} });
        r.left = null;
        return err;
    }
    fn second(r: *Refusing, init: std.process.Init) !void {
        r.left = null;
        r.replaced = true;
        const result = try std.process.run(init.gpa, init.io, .{ .argv = &.{ "env", "HOME" } });
        defer init.gpa.free(result.stdout);
        defer init.gpa.free(result.stderr);
        r.kept = std.mem.eql(u8, result.stdout, "HOME=/home/sim\n");
    }
    fn run(io: Io) !void {
        // The refusal is reported on its stderr, which is not the test's to show.
        var child = try std.process.spawn(io, .{ .argv = &.{"first"}, .stderr = .ignore });
        _ = try child.wait(io);
    }
};

test "a program that replaced itself hands its environment on, whichever allocation was refused" {
    var nth: usize = 0;
    while (true) : (nth += 1) {
        var r: Refusing = .{ .child = t.allocator };
        const sim = try Sim.init(r.allocator(), .{ .watchdog = null, .programs = .{ .environ = &.{.{ .name = "HOME", .value = "/home/sim" }} } });
        defer sim.deinit();
        try sim.programs().register("env", printEnv, .{});
        try sim.programs().register("first", Refusing.first, .{ &r, nth });
        try sim.programs().register("second", Refusing.second, .{&r});
        const outcome = sim.run(Refusing.run, .{sim.io()});
        if (r.replaced) try t.expect(r.kept);
        if (!r.refused) {
            try expect.equal(Sim.Outcome.finished, outcome);
            try t.expect(r.replaced);
            return;
        }
    }
}

/// Opens a lock, a pipe's write end and a socket, then replaces itself with
/// `replacement`, in `work`: it goes there first, as it must.
fn holds(sim: *Sim, init: std.process.Init) !void {
    const io = init.io;
    _ = try Io.Dir.cwd().createFile(io, "/lock", .{ .lock = .exclusive });
    _ = try sim.programs().pipe();
    const address: Io.net.IpAddress = .{ .ip4 = .loopback(80) };
    _ = try address.listen(io, .{});
    try init.environ_map.put("NAME", "changed");
    try std.process.setCurrentPath(io, "work");
    return std.process.replace(io, .{ .argv = &.{"replacement"} });
}

/// Leaves the change of directory to `replace`, which not every system does.
fn trusting(init: std.process.Init) !void {
    return std.process.replace(init.io, .{ .argv = &.{"replacement"}, .cwd = .{ .path = "work" } });
}

/// Says where it is and what `NAME` is, once it has the lock and the port.
fn replacement(init: std.process.Init) !void {
    const io = init.io;
    const lock = try Io.Dir.cwd().openFile(io, "/lock", .{ .lock = .exclusive, .lock_nonblocking = true });
    defer lock.close(io);
    const address: Io.net.IpAddress = .{ .ip4 = .loopback(80) };
    var server = try address.listen(io, .{});
    defer server.deinit(io);
    var path: [64]u8 = undefined;
    const n = try std.process.currentPath(io, &path);
    var line: [128]u8 = undefined;
    try Io.File.stdout().writeStreamingAll(io, try std.mem.print(&line, "{s} {s}", .{ path[0..n], init.environ_map.get("NAME") orelse "-" }));
}

fn astray(init: std.process.Init) !void {
    if (std.process.replace(init.io, .{ .argv = &.{"replacement"}, .cwd = .{ .path = "missing" } }) != error.FileNotFound) return error.Unreported;
}

const Trusting = struct {
    fn run(io: Io, in_work: *bool) !void {
        const result = try std.process.run(t.allocator, io, .{ .argv = &.{"trusting"} });
        defer t.allocator.free(result.stdout);
        defer t.allocator.free(result.stderr);
        try t.expectEqualStrings("", result.stderr);
        in_work.* = std.mem.eql(u8, result.stdout, "/work -");
        if (!in_work.*) try t.expectEqualStrings("/ -", result.stdout);
    }
};

test "a replaced process starts in the directory asked for under some seeds alone, and the trace says which" {
    var seen: [2]u32 = @splat(0);
    for (0..32) |seed| {
        const sim = try Sim.init(t.allocator, .{ .seed = seed, .watchdog = null, .trace = .all });
        defer sim.deinit();
        try sim.fs().mkdir("work");
        try sim.fs().write("lock", "");
        try sim.programs().register("trusting", trusting, .{});
        try sim.programs().register("replacement", replacement, .{});
        var in_work: bool = undefined;
        try expect.equal(Sim.Outcome.finished, sim.run(Trusting.run, .{ sim.io(), &in_work }));
        seen[@intFromBool(in_work)] += 1;
        var line: [128]u8 = undefined;
        const said = for (sim.trace().records()) |record| {
            if (record.event.call == .processReplace) break try std.mem.print(&line, "{f}", .{record.event});
        } else return error.TestUnexpectedResult;
        try t.expect(std.mem.endsWith(u8, said, if (in_work) "[cwd taken]" else "[cwd not taken]"));
    }
    try t.expect(seen[0] > 0 and seen[1] > 0);
}

const Holding = struct {
    fn run(io: Io) !void {
        var environ: std.process.Environ.Map = .init(t.allocator);
        defer environ.deinit();
        try environ.put("NAME", "first");
        const result = try std.process.run(t.allocator, io, .{ .argv = &.{"holds"}, .environ_map = &environ });
        defer t.allocator.free(result.stdout);
        defer t.allocator.free(result.stderr);
        try t.expectEqualStrings("", result.stderr);
        try t.expectEqualStrings("/work first", result.stdout);
        var child = try std.process.spawn(io, .{ .argv = &.{"astray"}, .stdout = .ignore, .stderr = .ignore });
        try expect.equal(Sim.Programs.Term{ .exited = 0 }, try child.wait(io));
    }
};

test "a replaced process keeps its streams alone, starts where it was, with the environment it started with" {
    // Under every seed: it leaves nothing to what `replace` does with `cwd`.
    for (0..32) |seed| {
        const sim = try Sim.init(t.allocator, .{ .seed = seed, .watchdog = null });
        defer sim.deinit();
        try sim.fs().mkdir("work");
        try sim.programs().register("holds", holds, .{sim});
        try sim.programs().register("replacement", replacement, .{});
        try sim.programs().register("astray", astray, .{});
        try expect.equal(Sim.Outcome.finished, sim.run(Holding.run, .{sim.io()}));
    }
}

const Dialing = struct {
    const address: Io.net.IpAddress = .{ .ip4 = .loopback(90) };

    fn dial(init: std.process.Init) !void {
        _ = try address.connect(init.io, .{ .mode = .stream });
    }

    fn run(io: Io) !void {
        var server = try address.listen(io, .{});
        defer server.deinit(io);
        var child = try std.process.spawn(io, .{ .argv = &.{"dial"} });
        try io.sleep(.fromMicroseconds(50), .awake);
        child.kill(io);
        const Accepting = struct {
            fn accept(io_: Io, s: *Io.net.Server) !void {
                (try s.accept(io_)).close(io_);
            }
        };
        var accepting = try io.concurrent(Accepting.accept, .{ io, &server });
        try io.sleep(.fromSeconds(1), .awake);
        try expect.failure(error.Canceled, accepting.cancel(io));
    }
};

test "a process killed as it connects takes its connection with it" {
    const sim = try Sim.init(t.allocator, .{ .watchdog = null });
    defer sim.deinit();
    try sim.programs().register("dial", Dialing.dial, .{});
    try expect.equal(Sim.Outcome.finished, sim.run(Dialing.run, .{sim.io()}));
}

const Logging = struct {
    fn run(io: Io) !void {
        const log = try Io.Dir.cwd().createFile(io, "log", .{});
        try log.writeStreamingAll(io, "log: ");
        var child = try std.process.spawn(io, .{ .argv = &.{ "echo", "hello" }, .stdout = .{ .file = log } });
        log.close(io);
        try expect.equal(Sim.Programs.Term{ .exited = 0 }, try child.wait(io));
    }

    /// Two children in turn write to a log that stays open here.
    fn appends(io: Io) !void {
        const log = try Io.Dir.cwd().createFile(io, "log", .{});
        defer log.close(io);
        for ([_][]const u8{ "one", "two" }) |word| {
            var child = try std.process.spawn(io, .{ .argv = &.{ "echo", word }, .stdout = .{ .file = log } });
            try expect.equal(Sim.Programs.Term{ .exited = 0 }, try child.wait(io));
        }
        try log.writeStreamingAll(io, "end\n");
    }

    fn twice(io: Io) !void {
        var child = try std.process.spawn(io, .{ .argv = &.{"upper"}, .stdin = .pipe, .stdout = .ignore, .stderr = .ignore });
        child.stdin.?.close(io);
        _ = try child.wait(io);
    }
};

test "a file handed to a child stays open there when the parent closes its own, at the offset they share" {
    const sim = try Sim.init(t.allocator, .{ .watchdog = null });
    defer sim.deinit();
    try sim.programs().register("echo", echo, .{});
    try expect.equal(Sim.Outcome.finished, sim.run(Logging.run, .{sim.io()}));
    const log = try sim.fs().read(t.allocator, "log");
    defer t.allocator.free(log);
    try t.expectEqualStrings("log: hello\n", log);
}

test "what a child writes to a file moves the offset its parent and the next child go on from" {
    const sim = try Sim.init(t.allocator, .{ .watchdog = null });
    defer sim.deinit();
    try sim.programs().register("echo", echo, .{});
    try expect.equal(Sim.Outcome.finished, sim.run(Logging.appends, .{sim.io()}));
    const log = try sim.fs().read(t.allocator, "log");
    defer t.allocator.free(log);
    try t.expectEqualStrings("one\ntwo\nend\n", log);
}

test "a wait for a child whose pipe was closed by hand is a double close" {
    const sim = try Sim.init(t.allocator, .{ .watchdog = null });
    defer sim.deinit();
    try sim.programs().register("upper", upper, .{});
    try t.expect(sim.run(Logging.twice, .{sim.io()}) == .double_close);
}

const Registering = struct {
    fn run(io: Io, sim: *Sim) !void {
        var child = try std.process.spawn(io, .{ .argv = &.{ "echo", "still" }, .stdout = .pipe });
        defer child.kill(io);
        var name: [2]u8 = "p0".*;
        for (0..8) |i| {
            name[1] = '0' + @as(u8, @intCast(i));
            try sim.programs().register(&name, failing, .{});
        }
        try sim.programs().register("echo", failing, .{});
        var buffer: [16]u8 = undefined;
        var r = child.stdout.?.reader(io, &buffer);
        try t.expectEqualStrings("still", try r.interface.takeDelimiterExclusive('\n'));
        try expect.equal(Sim.Programs.Term{ .exited = 0 }, try child.wait(io));
    }
};

test "a process runs the program it was spawned from, whatever is registered since" {
    const sim = try Sim.init(t.allocator, .{ .watchdog = null });
    defer sim.deinit();
    try sim.programs().register("echo", echo, .{});
    try expect.equal(Sim.Outcome.finished, sim.run(Registering.run, .{ sim.io(), sim }));
}

/// Spawns `echo` itself and passes on what it printed.
fn nest(init: std.process.Init) !void {
    const result = try std.process.run(init.gpa, init.io, .{ .argv = &.{ "echo", "nested" } });
    defer init.gpa.free(result.stdout);
    defer init.gpa.free(result.stderr);
    try Io.File.stdout().writeStreamingAll(init.io, result.stdout);
}

const Nesting = struct {
    fn run(io: Io) !void {
        const result = try std.process.run(t.allocator, io, .{ .argv = &.{"nest"} });
        defer t.allocator.free(result.stdout);
        defer t.allocator.free(result.stderr);
        try t.expectEqualStrings("nested\n", result.stdout);
    }
};

test "a process spawns processes of its own" {
    const sim = try Sim.init(t.allocator, .{ .watchdog = null });
    defer sim.deinit();
    try sim.programs().register("echo", echo, .{});
    try sim.programs().register("nest", nest, .{});
    try expect.equal(Sim.Outcome.finished, sim.run(Nesting.run, .{sim.io()}));
}

const Waiting = struct {
    fn run(io: Io) !void {
        // stdin stays open, so `upper` waits for it for ever, and so does
        // the test for `upper`.
        var child = try std.process.spawn(io, .{ .argv = &.{"upper"}, .stdin = .pipe, .stdout = .ignore, .stderr = .ignore });
        _ = try child.wait(io);
    }
};

test "a wait for a child that waits for its parent is a deadlock that names both" {
    const sim = try Sim.init(t.allocator, .{ .watchdog = null });
    defer sim.deinit();
    try sim.programs().register("upper", upper, .{});
    const reports = switch (sim.run(Waiting.run, .{sim.io()})) {
        .deadlock => |r| r,
        else => return error.TestUnexpectedResult,
    };
    var process_waits: usize = 0;
    for (reports) |r| process_waits += @intFromBool(r.waiting == .process);
    try expect.equal(@as(usize, 1), process_waits);
    try expect.equal(@as(usize, 2), reports.len);
}

fn leavesAWokenTask(event: *Io.Event, init: std.process.Init) !void {
    const Waiter = struct {
        fn wait(io: Io, e: *Io.Event) void {
            e.waitTimeout(io, .{ .duration = .{ .raw = .fromSeconds(60), .clock = .awake } }) catch {}; // the process ends first
        }
    };
    _ = try init.io.concurrent(Waiter.wait, .{ init.io, event });
    try init.io.sleep(.fromMilliseconds(1), .awake);
    event.set(init.io);
}

const AfterLeaving = struct {
    fn run(io: Io, never: *Io.Event) !void {
        var child = try std.process.spawn(io, .{ .argv = &.{"leaves"} });
        _ = try child.wait(io);
        try never.wait(io);
    }
};

test "a task a process leaves woken but not yet run takes its timeout with it" {
    const sim = try Sim.init(t.allocator, .{ .watchdog = null, .schedule = .fifo, .max_time = .fromSeconds(10) });
    defer sim.deinit();
    var event: Io.Event = .unset;
    var never: Io.Event = .unset;
    try sim.programs().register("leaves", leavesAWokenTask, .{&event});
    // Its timeout lies past `max_time`: were it still kept, the run would go on to it.
    try t.expect(sim.run(AfterLeaving.run, .{ sim.io(), &never }) == .deadlock);
}

fn writeAfterClose(init: std.process.Init) !void {
    // Waits until the reader has gone, then writes into the broken pipe.
    try init.io.sleep(.fromSeconds(1), .awake);
    try Io.File.stdout().writeStreamingAll(init.io, "anyone?");
}

const Broken = struct {
    fn run(io: Io) !void {
        var child = try std.process.spawn(io, .{ .argv = &.{"late"}, .stdout = .pipe, .stderr = .pipe });
        child.stdout.?.close(io);
        child.stdout = null;
        var buffer: [64]u8 = undefined;
        var r = child.stderr.?.reader(io, &buffer);
        try t.expectEqualStrings("error: BrokenPipe", try r.interface.takeDelimiterExclusive('\n'));
        try expect.equal(Sim.Programs.Term{ .exited = 1 }, try child.wait(io));
    }
};

test "a write into a pipe whose reader closed fails" {
    const sim = try Sim.init(t.allocator, .{ .watchdog = null });
    defer sim.deinit();
    try sim.programs().register("late", writeAfterClose, .{});
    try expect.equal(Sim.Outcome.finished, sim.run(Broken.run, .{sim.io()}));
}

fn traceOf(seed: u64, input: []const u8) !u64 {
    const sim = try Sim.init(t.allocator, .{ .seed = seed, .watchdog = null, .programs = .{ .pipe_capacity = 512 }, .trace = .off });
    defer sim.deinit();
    try sim.programs().register("upper", upper, .{});
    try expect.equal(Sim.Outcome.finished, sim.run(pipeThrough, .{ sim.io(), input }));
    return sim.trace().hash();
}

test "a run with processes repeats from its seed" {
    var input: [5000]u8 = undefined;
    for (&input, 0..) |*c, i| c.* = 'a' + @as(u8, @intCast(i % 26));
    var hashes: [4]u64 = undefined;
    for (&hashes, 0..) |*h, seed| {
        h.* = try traceOf(seed, &input);
        try expect.equal(h.*, try traceOf(seed, &input));
    }
    try t.expect(hashes[0] != hashes[1] or hashes[1] != hashes[2]);
}

const Faulted = struct {
    fn run(io: Io) !void {
        try expect.failure(error.SystemResources, std.process.spawn(io, .{ .argv = &.{"echo"} }));
        const result = try std.process.run(t.allocator, io, .{ .argv = &.{ "echo", "after" } });
        defer t.allocator.free(result.stdout);
        defer t.allocator.free(result.stderr);
        try t.expectEqualStrings("after\n", result.stdout);
    }
};

test "a fault plan reaches spawns" {
    const sim = try Sim.init(t.allocator, .{ .watchdog = null, .faults = &.{.{ .at = .{ .nth = .{ .call = .processSpawn, .n = 1 } }, .fault = .{ .fail = error.SystemResources } }} });
    defer sim.deinit();
    try sim.programs().register("echo", echo, .{});
    try expect.equal(Sim.Outcome.finished, sim.run(Faulted.run, .{sim.io()}));
}

fn sleeper(woke: *u32, init: std.process.Init) !void {
    try init.io.sleep(.fromSeconds(10), .awake);
    woke.* += 1;
}

const OnNode = struct {
    fn spawnThere(io: Io) !void {
        var child = try std.process.spawn(io, .{ .argv = &.{"sleeper"} });
        _ = try child.wait(io);
    }

    fn run(io: Io, node: *Sim.Node) !void {
        try io.sleep(.fromSeconds(1), .awake);
        node.kill();
        try io.sleep(.fromSeconds(60), .awake);
    }
};

test "a node that goes down takes its processes with it" {
    const sim = try Sim.init(t.allocator, .{ .watchdog = null });
    defer sim.deinit();
    var woke: u32 = 0;
    try sim.programs().register("sleeper", sleeper, .{&woke});
    const node = try sim.node("b", .{});
    try node.restart(OnNode.spawnThere, .{node.io()});
    try expect.equal(Sim.Outcome.finished, sim.run(OnNode.run, .{ sim.io(), node }));
    try expect.equal(@as(u32, 0), woke);
}

test "processes need no disk" {
    const sim = try Sim.init(t.allocator, .{ .watchdog = null, .fs = null });
    defer sim.deinit();
    try sim.programs().register("echo", echo, .{});
    try expect.equal(Sim.Outcome.finished, sim.run(Run.echoRun, .{sim.io()}));
}

/// Says whether its streams are a terminal, then echoes a line it reads.
fn termEcho(init: std.process.Init) !void {
    const out = Io.File.stdout();
    var line: [64]u8 = undefined;
    const tty = try out.isTty(init.io);
    try out.writeStreamingAll(init.io, if (tty) "tty\n" else "pipe\n");
    var buffer: [64]u8 = undefined;
    var r = Io.File.stdin().reader(init.io, &buffer);
    const got = try r.interface.takeDelimiterInclusive('\n');
    try out.writeStreamingAll(init.io, try std.mem.print(&line, "echo {s}", .{got}));
}

/// Never ends on its own.
fn forever(init: std.process.Init) !void {
    while (true) try init.io.sleep(.fromSeconds(1), .awake);
}

const Seams = struct {
    fn onTerminal(io: Io, programs: Sim.Programs) !void {
        const term = try programs.terminal(.{ .rows = 24, .cols = 80 });
        defer term.master.close(io);
        var child = try std.process.spawn(io, .{ .argv = &.{"term-echo"}, .stdin = .{ .file = term.slave }, .stdout = .{ .file = term.slave }, .stderr = .{ .file = term.slave } });
        // The child holds copies of the slave: the test's can go, and the
        // master reads to the end once the child ends.
        term.slave.close(io);
        try term.master.writeStreamingAll(io, "hi\n");
        try programs.setWindowSize(term.master, .{ .rows = 50, .cols = 132 });
        try expect.equal(@as(u16, 132), (try programs.windowSize(term.master)).cols);
        var buffer: [64]u8 = undefined;
        var r = term.master.reader(io, &buffer);
        const all = try r.interface.allocRemaining(t.allocator, .unlimited);
        defer t.allocator.free(all);
        try t.expectEqualStrings("tty\necho hi\n", all);
        try t.expect((try child.wait(io)).success());
    }

    fn endAndWait(io: Io, programs: Sim.Programs) !void {
        var child = try std.process.spawn(io, .{ .argv = &.{"forever"}, .stdin = .ignore, .stdout = .ignore, .stderr = .ignore });
        try expect.equal(@as(?Sim.Programs.Term, null), try programs.poll(&child));
        const before = io.vtable.now(io.userdata, .awake);
        try expect.equal(@as(?Sim.Programs.Term, null), try programs.waitFor(&child, .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } }));
        const after = io.vtable.now(io.userdata, .awake);
        try expect.equal(@as(i96, std.time.ns_per_s * 5), after.nanoseconds - before.nanoseconds);
        programs.end(&child, .{ .exited = 3 });
        const ended = try programs.waitFor(&child, .none);
        try expect.equal(Sim.Programs.Term{ .exited = 3 }, ended.?);
    }
};

test "a seam's terminal: a child on it sees a terminal, and the master reads it to the end" {
    const sim = try Sim.init(t.allocator, .{ .watchdog = null });
    defer sim.deinit();
    try sim.programs().register("term-echo", termEcho, .{});
    try expect.equal(Sim.Outcome.finished, sim.run(Seams.onTerminal, .{ sim.io(), Sim.programsOf(sim.io()).? }));
}

test "a seam's end and timed wait: a child polled, waited for past a deadline, ended and reaped" {
    const sim = try Sim.init(t.allocator, .{ .watchdog = null });
    defer sim.deinit();
    try sim.programs().register("forever", forever, .{});
    try expect.equal(Sim.Outcome.finished, sim.run(Seams.endAndWait, .{ sim.io(), sim.programs().* }));
    try expect.equal(@as(?Sim.Programs, null), Sim.programsOf(t.io));
}
