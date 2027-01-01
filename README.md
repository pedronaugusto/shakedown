# shakedown

shakedown tests Zig code written against `std.Io`. A `Sim` is a simulated `Io`
that runs the code's tasks one at a time and owns their time, so one seed
reproduces a whole run, schedule included. `check` runs a property over many
generated cases and shrinks a failure to its smallest form, schedules included,
and `explore` runs one through every schedule within a bound.
The rest are test doubles: a `Clock` moves time only when the test moves it,
a `FaultIo` counts, traces and fails any `Io` call by plan, `everyFault`
injects every single fault at every step of an operation, `expectGrowth` holds
what a function costs to how it may grow with its input, `expectReader`
holds an `Io.Reader` to what std counts on, a `CountingWriter` counts the drains
output reaches it in, a `Layer` overrides some `Io` slots and forwards the rest,
and seven allocators count memory, quarantine it, refuse to resize it, see a free
of memory that still holds a secret or was not erased, see a call made while a
lock is held, or check for leaks without a stack trace per allocation.

## Install

Requires Zig 0.17.1. shakedown is a test dependency: production code never imports it.
With [bay](https://github.com/pedronaugusto/bay), it is a dev dependency, which a
project that depends on yours never sees:
`bay add --dev git+https://github.com/pedronaugusto/shakedown`, then add the
`shakedown` module to the test modules your `dev` builds. Without bay, fetch it with
`zig fetch --save "git+https://github.com/pedronaugusto/shakedown#v0.11.1"`, mark the
dependency `.lazy = true`, and add the module only to your test modules' imports.

shakedown's API carries aegis's types (task ids, byte counts, limits), so a build
links one aegis. bay gives a graph one version of each package, so a project
with aegis in its own graph and shakedown share it. Without bay, pin the aegis
release shakedown pins, so Zig fetches it once, and ask for shakedown and aegis
with the same target and mode: Zig keys a package instance by its options too.

## Stability

shakedown is 0.x and tracks Zig 0.17.x. A breaking change comes only in a minor release
(0.6 to 0.7), with a CHANGELOG entry saying what changed and what to write instead; a
patch release never breaks.

## Usage

<!-- BEGIN GENERATED zig build docs -- quickstart -->
```zig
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
```
<!-- END GENERATED -->

[examples/usage.zig](examples/usage.zig) is a whole program, on shakedown and std alone.
It tests a retry loop that backs off one second, then two.
The task sleeps on the clock, and the test lets exactly each backoff pass. A
`FaultIo` then fails the first sync of a file, and lets the second through. The
same retry then runs on a simulation, where time jumps to each timer with no
one moving it, and `check` runs a property, that a number printed and parsed
back is the same number, over a hundred cases.

<!-- BEGIN GENERATED zig build docs -- usage -->
```zig
const std = @import("std");
const Io = std.Io;
const shakedown = @import("shakedown");

/// The code under test: tries until the attempt numbered `succeeds`, sleeping
/// one second, then two, then four between tries.
fn retry(io: Io, succeeds: u32, attempts: *u32) Io.Cancelable!void {
    var seconds: i64 = 1;
    while (true) : (seconds *= 2) {
        attempts.* += 1;
        if (attempts.* == succeeds) return;
        try io.sleep(.fromSeconds(seconds), .awake);
    }
}

/// The property: a number printed and parsed back is the same number.
fn roundTrip(_: void, c: *shakedown.Case) !void {
    const x = shakedown.gen.int(c.source, u64);
    var buffer: [20]u8 = undefined;
    const text = try std.mem.print(&buffer, "{d}", .{x});
    if (try std.fmt.parseUnsigned(u64, text, 10) != x) return error.RoundTrip;
}

pub fn main(init: std.process.Init) !void {
    var clock: shakedown.Clock = .init(init.io, .{});
    const io = clock.io();
    const start = Io.Timestamp.now(io, .awake);

    var attempts: u32 = 0;
    var task = try io.concurrent(retry, .{ io, 3, &attempts });

    // Wait until the task sleeps, then let exactly its backoff pass. Both
    // waits share one deadline in real time, on the base.
    const patience: Io.Timeout = .{ .deadline = .fromNow(init.io, .{ .raw = .fromSeconds(10), .clock = .awake }) };
    try clock.awaitArmed(1, patience);
    clock.advance(.fromSeconds(1));
    try clock.awaitArmed(1, patience);
    std.debug.assert(clock.advanceToNext().?.nanoseconds == Io.Duration.fromSeconds(2).nanoseconds);
    try task.await(io);

    std.debug.assert(attempts == 3);
    std.debug.assert(start.durationTo(.now(io, .awake)).nanoseconds == Io.Duration.fromSeconds(3).nanoseconds);

    // An allocator that counts, for a test that bounds what code allocates.
    var counting: shakedown.alloc.Counting = .init(std.heap.page_allocator);
    const gpa = counting.allocator();
    const bytes = try gpa.alloc(u8, 100);
    gpa.free(bytes);
    std.debug.assert(counting.peak_bytes == 100);
    std.debug.assert(counting.live_bytes == 0);

    // Fail the first sync of a file, and count every call on the way.
    const dir = try Io.Dir.cwd().createDirPathOpen(init.io, ".zig-cache/shakedown-example", .{});
    defer dir.close(init.io);
    const fio = try shakedown.FaultIo.init(init.gpa, init.io, .{ .plan = &.{
        .{ .at = .{ .nth = .{ .call = .fileSync, .n = 1 } }, .fault = .{ .fail = error.InputOutput } },
    } });
    defer fio.deinit();
    const head = try dir.createFile(fio.io(), "HEAD", .{});
    defer head.close(fio.io());
    try head.writePositionalAll(fio.io(), "ref", 0);
    if (head.sync(fio.io())) |_| unreachable else |err| std.debug.assert(err == error.InputOutput);
    try head.sync(fio.io());
    std.debug.assert(fio.count(.fileSync) == 2);

    // The retry on a simulation: its tasks, its sleeps and its every
    // choice are the simulation's, so no test thread moves time.
    const sim = try shakedown.Sim.init(init.gpa, .{ .seed = 1 });
    defer sim.deinit();
    var tries: u32 = 0;
    const began = sim.now(.awake);
    std.debug.assert(sim.run(retry, .{ sim.io(), 3, &tries }) == .finished);
    std.debug.assert(began.durationTo(sim.now(.awake)).nanoseconds == Io.Duration.fromSeconds(3).nanoseconds);

    // A property over a hundred cases. It holds, so `check` returns; one
    // that failed would be shrunk, and printed with the tape that replays it.
    try shakedown.check(init.gpa, {}, roundTrip, .{ .cases = 100 });
}
```
<!-- END GENERATED -->

## Design

`Clock`, and a double a test writes for itself, is an `Io` built with
`Layer(State, overrides)`. A layer's userdata is its own `state`, and every slot
it does not override is forwarded to its base `Io` with the base's own userdata.
`FaultIo`, which wraps every slot, and `Sim`, which answers them, are tables of
their own. All of them keep their state in a value instead of a global, and they
stack: a `Clock` over `std.testing.io`, a counting layer over the clock, or the
other way round. A layer's
override set is computed from `Io.VTable`, so a slot a later Zig adds is
forwarded with no change here. `io.vtable == &L.vtable` tells whether an `Io`
is a layer of exactly type `L`, and `L.of(userdata)` recovers it inside an
override.

`Clock` owns `now`, `clockResolution` and `sleep`, the timed forms of
`futexWait` and `batchAwaitConcurrent`, and the timeout of `netConnectIp`.
Everything that waits on a timeout goes through those slots: `Io.sleep`,
`Event.waitTimeout`, `Condition` and `Semaphore` timeouts, `Batch` waits and
`operateTimeout`. The awake, boot and real clocks are kept apart. `advance`
moves all three, `suspendFor` moves boot and real but not awake, as a machine
that sleeps does, and `stepReal` moves real time alone, backwards too. The CPU
clocks stay frozen unless `Options.cpu` hands them to the base. Timers fire in
the order the clocks reach them, ties in the order they were armed.

With `advance = .{ .auto = .{ .late = d } }` time moves by itself instead: each
timer fires as it is armed, the clocks moving to its deadline and `d` past it, as
a sleeper that resumes late. That suits code whose own waits move its time, with
no test thread to move it: a retry loop sleeps through its backoff at once, and a
loop that measures its intervals sees each one end late.

A waiter blocks on the base until its timer fires or its wait is woken, so the
base must keep real time: `std.testing.io` or a `Threaded` of the test's own.
A timer lives on the waiter's stack and the clock allocates nothing. A sleep
waits on its own futex word, which only a firing sets, and so does a timed
futex wait, which the clock's `futexWake` also ends: the advance that reaches a
deadline wakes its waiter, and nobody polls. Wake a timed wait through the
clock's `Io` or a layer over it; a wake sent to the base does not reach it. A
timed batch wait blocks in the base on its files, which the clock cannot end, so
it alone looks at its timer again every `Options.recheck` of real time, 1 ms by
default, and its timeout may reach it that late.
`awaitArmed(n, timeout)` blocks until `n` timers are armed. It is the barrier a
test takes before `advance` when the waiter runs on another task. Its
`Io.Timeout` is read on the base, so one deadline can bound several waits.

`alloc.Counting` counts allocations, frees, resizes, remaps and refusals, and
the bytes live, at their peak and in total. Its counts are plain fields, so it
serves one thread. `alloc.Quarantine` maps every allocation on its own pages and
never hands an address out twice. A free returns the pages to the system and
leaves the range reserved with no access, so a use after free faults at once.
With `guard = .after` the block ends at an inaccessible page, so a one-byte
overflow faults too. Resizes are refused unless the length stays the same, so a
growth moves the block and the old range is quarantined. Each call is a system
call: it is for soak runs and test suites, not for timing. `alloc.NoResize`
refuses every resize and remap, so each growth is an allocation in every run.
`std.testing.checkAllAllocationFailures` counts a first run's allocations and
then fails each in turn; over `std.testing.allocator` alone, a growth is a resize
in place in one run and an allocation in another, and the count moves.
`Quarantine.Options.reuse_after` is a byte count (`aegis.units.Bytes(usize)`), not
a page count.

`alloc.Untraced` checks for leaks, double frees and corrupted blocks as
`std.testing.allocator` does, without its stack trace per allocation. In a Debug
build that unwinding can be most of a test's time, and a test that allocates
often then runs close to its runner's time bound. `alloc.Untraced.run(gpa, ctx,
body)` hands `body` one and, if the body leaks, runs it again on a traced
allocator whose report names each leaked block, and returns `error.Leaked`.
`everyCrash` and `corpus.rows` hand their runs these allocators.

`alloc.Unwiped` is given the bytes that must not outlive their owner (a key, a
token, a password) and scans every block as it is freed, counting the blocks that
still held one and keeping the first with the frames of its free. It refuses
resizes, so a block that shrinks or moves is freed with the contents it had.
`alloc.Erased` checks the stronger promise, every byte of every block zero by
its free, those never written too. Both see a free as the allocator receives
it, and `Allocator.free` fills a block with `undefined` first wherever runtime
safety is on: in Debug and ReleaseSafe the bytes of such a free never reach
them, whatever the program did. They count such a block as `unseen`, and their
`expectNone` and `expectErased` skip the test rather than pass it. A free
through `rawFree`, as code that wipes its secrets itself makes it, is seen in
every build. `alloc.LockProbe(Lock)` is made for its lock's type (an aegis
`Guarded`, `BlockingGuarded` or `Order.Ordered`, a `std.atomic.Value(bool)` flag,
`std.Io.Mutex` or `std.atomic.Mutex`), is given the lock, and counts the allocator
calls made while it is held, keeping the first with its frames. It reads the lock
and never takes it, and a lock does not say who holds it: it reports a call made
while anyone held the lock, which is the question for a lock the code takes itself
on a test's one thread, and for a lock inside which nothing may allocate. Both are
thread-safe, and `expectNone` or `expectErased` prints the first offender.

`FaultIo` wraps every `Io` slot and every `operate` operation, by code generated
from `Io.VTable` and `Io.Operation`, and forwards each call to its base. Each
call takes a step from the run's `Steps` and is counted. A plan is a list of
entries, each a trigger and a fault: the n-th call matching a call and a path
(`Match`: exact, prefix, suffix or contains), the call at a given step, or each
matching call with a seeded chance. A fault returns an error from the call's own
error set in place of the call (`fail`), or makes the call and loses its answer,
returning the error after it took effect (`fail_after`, as a write that reached
the disk and then reported `InputOutput`); cuts a read or write short (0 bytes is
no progress, except on a network read, where it is the peer's close and std's
reader ends the stream; it is refused on a positional read, where it would be the
end of the file); lands a cancel; wakes a futex wait with no
one waking it (`spurious_wake`); stalls the call until a cancel ends it, as a read
of a silent terminal does; sleeps on the base first; or runs test code at that
point, and then makes the call or injects the fault its `then` names. A plan that
asks for an error a call cannot return, a cancel where none can land, or a lost
answer from a call that starts a task or hands back something to release (a file,
a socket, a lock) is refused when it is set.

A cancel lands as std delivers one: at a cancelation point of a task whose cancel
protection is unblocked, which `FaultIo` asks the base. Under blocked protection
no cancel lands and the call is made, and the trace records it unfaulted. A task
that takes the cancel and re-arms it with `recancel`, as std's `Queue` does when it
reports progress first, meets it again at its next cancelation point. A task is
the thread it runs on, as on std's `Threaded`; under a `Sim` it is the
simulation's task.

The operations of a `Batch` are calls too. Each is counted, stepped, decided and
traced once, by the first await that sees it, so a pump that waits on a read is
seen to submit one read however often it waits. A failure or a short read of
nothing completes a batched operation at once; a stalled one is kept from the
base until the batch is canceled, and an await with nothing else to wait on waits
out its timeout on the base, which a `Clock` makes virtual. A cancel planned on a
batched operation lands on the await. An operation submitted again is another
call, in the same batch or in one made where the last was, as each try of a
receive with a timeout makes. `count` reports calls by kind. The trace keeps
every record or the newest n, and hashes each, kept or not, so two runs can be
compared; off, the default, it does neither. With `track_paths`, the default,
opened directories and files are named by the paths they were opened with, joined
across `openDir`,
so a plan can fail the sync of `repo/objects/pack.idx` and not another file.
With an empty plan and the trace off a call costs a step, a count and one bit
test. `random_seed` makes `io.random` reproducible. `allocator(child)` puts
allocations through the same plan, counts and trace, as `.alloc`, `.resize` and
`.remap`; a resize or remap is always refused, without asking the child (whether
one fits in place depends on what the child held before the run), so a growth is
an allocation and a copy in every run. It makes one shim per child, on the first call for that child, and
returns `error.OutOfMemory` when it cannot.

`Plan(Call, Fault)`, `Trace(Event)` and `Steps` are generic, so a package with
raw calls of its own (a seam around system calls `Io` cannot express) plans and
traces them with its own call type on `FaultIo`'s steps. `beginForeign` and
`endForeign` put such a call into `FaultIo`'s plan and trace as `.foreign`, and a
`Layer` over the `FaultIo` routes the seam's hook while every other slot reaches
the `FaultIo` unchanged.

`everyFault(gpa, base, ctx, options)` makes one clean run of the operation `ctx`
describes, then one run per step and per fault that applies there: each error
in `options.errors` the call can return, a cancel, short reads and writes, and a
refused allocation. Each run is `ctx.setUp`, `ctx.run`, `ctx.check`, then
`ctx.tearDown`: `check` judges what the run left behind before `tearDown`
releases it, and `tearDown` follows every run whose `setUp` succeeded, a failing
one too. Every faulted run must make the same calls as the clean run up to its
fault, or `everyFault` fails as `Nondeterministic` and names the first record
that differed. It therefore never reports a pass for a run that tested
something else. A call still waiting when the fault came, and one that never
returned because its process was killed, is excused how it ended and counted in
`EveryFaultReport.excused`. No fault is tried at a call that never returned in the clean
run: `EveryFaultReport.untried` counts them. A cancel cancels the task `run` is called
on: tried at a call of a helper `run` started, it lands at that task's own next
cancelation point. A cancel that cannot land, under blocked protection or because `run`
returned first, leaves its run clean, and `check` is told no fault was injected. `options.lost_answers`
tries each of its errors after the call, at every step that can lose its answer.
Every run's `io.random` draws from `options.random_seed`, so a temp name drawn
from it is the same name in every run.

A context that also declares `writeState(ctx, io, writer)` has its object held to
more. `setUp` makes the object, `run` is one call on it, and only the steps `run`
makes are faulted. `writeState` writes what a failed call must leave alone, in any
form in which equal states are equal bytes. After each fault that failed the call,
what it writes must equal what it wrote before the call, or the sweep fails, its
report's error `StateChanged` and its trace ending with where the two part; then `run` is made again on the
same object, with no fault, and must succeed and pass `check` as a clean run does
(`Failure.retry` marks a failure there). `EveryFaultReport.retried` counts the
calls that passed both. A call failed by a lost answer is held to the same,
though its step was made, so an operation that cannot undo one is swept for
those by a context without `writeState`.

```zig
pub fn writeState(ctx: *Ctx, io: Io, w: *Io.Writer) !void {
    _ = io;
    try w.print("version {d}, {any}", .{ ctx.log.version, ctx.log.items() });
}
```

`options.silent_peer` also tries a network peer that falls silent, which returns no
error: only a timeout of the code's own ends a wait on it. At each read the clean run
made, one run gives nothing and one gives half of what came (one byte for a read in a
`Batch`), and every later read of that connection waits; at each accept no one
connects. The value is how much virtual time `run` may take, so it needs
`options.sim`. A run that waits for ever fails as `Deadlock` and one past the bound as
`TimeLimit`, neither of them a test that hangs. `check` judges a run that ended, with
`Injected.silent` set.

```zig
test "a request ends within ten seconds, whenever its server falls silent" {
    var request: Request = .{};
    _ = try shakedown.everyFault(testing.allocator, testing.io, &request, .{
        .sim = .{},
        .silent_peer = .fromSeconds(10),
    });
}
```

### Properties

Every random decision draws from a `Source`, as an integer below a bound, and a
recording source keeps each one on its tape. A choice of 0 is always the
simplest: 0, `false`, the first enum field, the end of a list, no fault, the
first task. The generators in `gen` are laid out so that smaller choices make
simpler values: integers shrink toward 0 with the positive side first, ranges
toward the end nearest 0, lists toward empty, and `any(T)` draws any value of a
type by reflection: single pointers and what they point to, sentinels written,
slices as aligned as their types say. A number is one choice. When drawing, about one number in
five is an edge (0, ±1, the type's extremes, powers of two and their
neighbours; ±0, infinities, NaN and the subnormals for floats), and the rest
spread over magnitudes, small as often as large. Only the drawing leans: the
choice recorded is the value, so an edge shrinks toward its neighbours like
any other.

A generator of parts takes functions of your own, `fn (*Source) T`, or
`fn (*Source, Allocator) !T` for a part that allocates. Lists are `slice` and
`sliceAlloc`, `distinct` and `map` keep their values and keys apart, `shuffle`
puts items in any order, `subset` leaves some out, `floatRange` draws within two
ends, `stringOf` writes in an alphabet, and `anyWith` is `any` with some fields
drawn your way:

```zig
fn age(s: *Source) u8 {
    return gen.intRange(s, u8, 18, 99);
}
fn login(s: *Source, gpa: Allocator) ![]const u8 {
    return gen.stringOf(s, "abcxyz", gpa, .{ .min_len = 1, .max_len = 12 });
}
fn accounts(_: void, case: *shakedown.Case) !void {
    const user = try gen.anyWith(case.source, User, case.gpa, .{ .age = age, .login = login });
    const ages = try gen.map(case.source, login, age, case.gpa, .{ .max_len = 20 });
    // ...
}
```

`pattern` draws text of a shape, a small part of the usual regular expressions
that `Pattern` lists: `gen.pattern(s, gpa, "[a-z]{1,8}@[a-z]+\\.(com|org)")`.
`*` and `+` stand for at most 64, and a pattern that is none does not compile.

However a tape is edited while it shrinks, a map's keys stay distinct and a
shuffle loses nothing. What the parts allocate goes with the allocator you give,
the case's arena here.

`check(gpa, ctx, body, options)` runs the committed regressions, then
`options.cases` fresh cases, each from its own seed mixed from the run's.
Collections grow over the first half of the cases, so the first failure found is
a small one when a small one exists. A failing case's tape is shrunk: whole
spans (one generator call each) deleted, runs of choices deleted, spans zeroed,
each choice binary-searched down, spans replaced by the spans inside them, equal
siblings sorted, two choices lowered together, value moved from one choice to a
later one, and a deletion paired with a neighbour pushed to compensate. An edit
is kept only when its replay fails the same way and draws a tape shorter, or as
long and smaller choice by choice. The minimal tape is replayed once more for
its notes (`Case.note`) and its error return trace, and printed with the line
that replays it: `SHAKEDOWN_TAPE=<tape>`, or the tape added to
`options.regressions`. `SHAKEDOWN_SEED` and `SHAKEDOWN_CASES` override the seed
and the count. Under `zig build test --fuzz` the same property runs on the
fuzzer's input instead, with the regressions as its corpus, and a failure it
finds prints as a tape. A test that asserts how `check` ran (its cases, its
seed, the error it returned) sets `.fuzz = false`, and the fuzzer leaves it
alone. A case's `std.testing.io` is its own there too: made as each input
begins and ended, its threads joined, before the input returns (the fuzzer
keeps one `std.testing.io` for all its inputs while each input has a new
`std.testing.allocator`, and a group's task, freed by its worker after the
await, would free into the next input's). `corpus.fromTape` turns any tape into
a fuzzer's input.
`SHAKEDOWN_TAPE` shrinks the tape it replays when the property fails, so a
long tape the fuzzer found comes back minimal.

### Failures kept, and cases that panic or hang

Give `check` the test's place and a failure is tried first on the next run:

```zig
test "any document round-trips" {
    try shakedown.check(testing.allocator, {}, roundTrips, .{
        .src = @src(),
        .isolate = .{ .limit = .fromSeconds(2) },
    });
}
```

With `.src`, a failure's minimal tape is written to
`.zig-cache/shakedown/failing`, sixteen a property, and every run tries those
tapes before `.regressions` and the fresh cases. They are this machine's, and a
line of the file goes into `.regressions` as it stands, for everyone.

A case that panics ends the process that would shrink it, and one that never
returns keeps it. With `.isolate` the cases run in a process of their own: the
test program starts itself again, runs this test there up to this `check`, and
does so once more for each replay that ends the process. A panic, a fault or a
case that runs past `limit` is then shrunk as an error is, and reported as
`error.Crashed` or `error.Hung` with the minimal tape, the case's notes and what
the process wrote. Choose a `limit` no slow machine takes for a case that is
well; the other cases cost what they did. Put nothing slow before the check in its test,
and do not read from the test what the body wrote: it was written in the other
process. A process that hangs is killed with those it started (on Windows, itself
alone), and none outlives the test.

Where a test program cannot start itself, the cases run in the test's process as
without the option: WASI, a build without threads, the compiler back ends
whose tests have no server mode (the self-hosted aarch64, riscv64, loongarch and
powerpc ones), and under the fuzzer. A process that starts and does not come to
the property fails the run as `error.Unisolated`.

### Snapshots

`snapshot` compares what a test printed with what it printed when someone last
looked. Start with an empty value:

```zig
test "the tree of an empty file" {
    try shakedown.snapshot.value(testing.allocator, @src(), "", tree, .{});
    try shakedown.snapshot.text(testing.allocator, @src(), "", rendered, .{});
}
```

`value` prints any value as ZON, `text` takes text. The test fails, shows the
difference by lines, and writes what it got under `.zig-cache/shakedown/snapshots`.
`shakedown-snapshots`, an artifact of the package, lists what waits;
`shakedown-snapshots --accept` puts each value in the source, in place of the
argument after `@src()`, and `--reject` drops it. `--only <text>` picks by file
or test, `--package <dir>` names another package. For a long text give
`@embedFile("tree.txt")` as the argument, and the file is written instead.

A test never changes what it expects, and with `CI` set nothing is written down
or accepted. A call whose source changed since the test ran is left alone.

State what may vary from run to run; it is compared and kept as `[name]`:

```zig
try shakedown.snapshot.text(gpa, @src(), "wrote [dir]/log in [n] ms", got, .{
    .paths = true,
    .vary = &.{
        .{ .name = "dir", .what = .{ .text = dir_path } },
        .{ .name = "n", .what = .{ .pattern = comptime shakedown.Pattern.compile("[0-9]{1,6}") } },
    },
});
```

CRLF and LF are one line end unless `.exact` is set, and `.paths` reads `\` as
`/`, so one snapshot serves every system.

### Sample types

`sample` has types for testing code that takes any type apart: a serializer, a
layout, a clone, a hash. Their fields are the kinds such code has a case for,
each in the shape a wrong case gets wrong: integers of odd widths (`u1` to
`i63`, and past 64 bits), an enum and a tagged union whose values are not their
fields' positions, an enum with values below 0, arrays and slices with a
sentinel that is 0 and one that is not, slices of bytes, structs and slices that
may each be empty, optionals of what has an empty value of its own, single
pointers nested and recursive, a slice aligned to more than its elements, and
slices of elements aligned to 8 and to 16 that end the value they are in.
`sample.types` lists the types, for code to take those it has cases for, and
`sample.All` has a field of each. Draw values with `gen.any`, and compare what
comes back with `expect.equalDeep`, and with `expect.wellFormed` for the
sentinels and alignments that an equality of elements does not see.

```zig
fn cloned(_: void, case: *shakedown.Case) !void {
    const value = try shakedown.gen.any(case.source, shakedown.sample.All, case.gpa);
    const copy = try clone(case.gpa, value);
    try shakedown.expect.wellFormed(copy);
    try shakedown.expect.equalDeep(value, copy);
}
```

### Targeted search

Some failures need a value, a length or a timing far from anything random
drawing reaches in a test's budget. `case.target(score, label)` says how close a
case came: how many items a queue held, how long a list grew, how near a number
is to a boundary. Once half of the cases have run, `check` climbs the passing
case that scored highest on each label. Each pass first writes each list's
elements twice (any span's children, in one replay). Then from the last choice
back, each choice jumps to its bound and to 0, then steps up and down by the
largest step that raises the score (doubling, then halving the gap). A jump is kept when the score
does not fall and the tape grows no longer, so a yes-or-no draw flips in one
replay. Draws past the edited tape's end are fresh. The climb edits the tape,
so it steers a simulation as it steers inputs: the schedule, the faults, the
latencies and `random` all come from the same choices. In the package's own
test, a producer and a consumer whose item times the simulation draws fill
their queue to 22 under steering, a depth no seed reaches in 2,000 random
cases.

A climb's replays count toward `cases`. A failure it finds is shrunk like any
other, and the report adds the highest score each label reached. A label
reported more than once in a case keeps its highest score, so a body can report
the most a quantity reached over a run. Scores compare as `f64`: integers are
exact up to 2^53. A score that only says whether a state was reached has no
slope to climb, so give it a measure of distance. `explore`, `SHAKEDOWN_TAPE`
and the fuzzer ignore targets.

### Points to reach

A property can pass without reaching the state it was written to test: a
retry that never ran, a timeout that never fired. `.reach = &.{"a retry"}`
names a point the run must reach, and `case.reached("a retry")` marks it, in
the body or in a task of its simulation. Once every case has passed, a point
no passing case reached fails the run, and the report names it. `explore`
takes `.reach` too: a point counts in any run of the search. Marking draws
nothing, so tapes and shrinking are what they were, and a label the options do
not name is not kept. `SHAKEDOWN_TAPE` and the fuzzer ignore points. A point
that must never be reached is an error the body returns.

`.shares` asks how often instead of whether: each is a label and the least
percentage of the passing cases that must reach it, so a generator that gives
empty lists nine times in ten is found out.

```zig
try shakedown.check(testing.allocator, {}, sorts, .{
    .shares = &.{ .{ .label = "more than one element", .at_least = 50 }, .{ .label = "sorted already" } },
});
```

A share is compared as counted, with no allowance for luck, so ask for well less
than the generator gives. 0, the default, only counts. `SHAKEDOWN_SHARES=1` prints
the shares of a run that passes.

A run ends at its first failure. `.max_failures = 5` lets it go on until it has
five, each shrunk and reported once: a case that fails with the same error,
returned from the same place, is one it has. In `diagnostics` the others are the
first one's `more`.

### Continuous fuzzing

`shakedown-fuzz` (an artifact of the package, as `shakedown-bench-compare` is)
fuzzes a package's `check` properties off the landing path, for as long as it
is given: `shakedown-fuzz --package ../relic --store ~/fuzz --limit 50M
--sessions 4` runs `zig build test --fuzz=<limit>`, or `bay dev test
--fuzz=<limit>` with `--bay <path>` for a package developed with bay (or
`--step <name>`, a step whose every test binary has a property, since the
fuzzer refuses one with none) in the package with `<store>/<package>/cache` as
its cache, so the fuzzer's corpora live outside the package and grow from
session to session. Each property the fuzzer fails is replayed on its tape
(`SHAKEDOWN_TAPE`, which `check` shrinks) and written to
`<store>/<package>/findings/<test>.txt` with the minimal tape, for the
property's `.regressions`. A property that panics ends its process before
`check` can print a tape: the input the fuzzer saved for it (`f/crash` in the
cache) is the finding, written to the same file with the panic's message, the
input as hex and as the tape that replays it, and whether that replay crashes
again outside the fuzzer; a crash is shrunk when its property is checked with
`.isolate`. The tape is the case's own: a `check` case that ends its process
prints the tape it drew on the way out (`shakedown: a case ended the process;
SHAKEDOWN_TAPE=<tape> replays it`, from a SIGABRT handler in test builds on
POSIX hosts), since the input Zig's fuzzer saves need not hold the case's
draws; the finding keeps the panic's stack. It exits 1 when it found
something, and when a session failed otherwise or ran no input, which it reads
from the cache, as Zig exits 0 from a bounded session either way; a test
binary built without the fuzzer's instrumentation (the self-hosted x86_64
backend's) is named as such.

### Growth

`expectGrowth(gpa, io, ctx, options)` fails when what a function costs grows
faster with the size of its input than its bound. It compares two sizes, `n` and
`multiple` times that (16 by default), and two costs, each with a bound of its own
(`.constant`, `.linear`, `.quadratic`, `.cubic`, or null to hold it to none): the
calling thread's CPU time, and the most bytes held at once on the allocator `run`
is given. `ctx.setUp(gpa, n)` makes an input, `ctx.run(gpa)` is the function on
it, alone measured, and `ctx.tearDown(gpa)` frees what both left.

```zig
const Openers = struct {
    text: []u8 = &.{},

    pub fn setUp(o: *Openers, gpa: Allocator, n: usize) !void {
        o.text = try gpa.alloc(u8, n);
        @memset(o.text, '['); // never closed
    }
    pub fn run(o: *Openers, gpa: Allocator) !void {
        var tree = parse(gpa, o.text) catch |err| switch (err) {
            error.Unclosed => return, // refused, after the work measured
            else => return err,
        };
        tree.deinit(gpa);
    }
    pub fn tearDown(o: *Openers, gpa: Allocator) void {
        gpa.free(o.text);
    }
};

test "parsing time and memory grow linearly with unclosed openers" {
    var openers: Openers = .{};
    _ = try shakedown.expectGrowth(testing.allocator, testing.io, &openers, .{});
}
```

The input decides what is found: repeat each construct the code searches the rest
of its input for, one test each. Thread CPU time leaves out what else the machine
runs (on Windows it is the thread's cycle count, since the clock there steps by
15.6 ms), each size's cost is the least of `samples` runs, and the limit is the
bound's own growth times the square root of `multiple`: with 16, linear work costs
16 times as much, quadratic 256, and the limit is 64, plus 5 ms for a coarse clock.
So a loaded machine does not fail linear work, and n log n passes as linear. `n` is
doubled, up to `max_doublings` times, until the function's time stands clear of
those 5 ms; one still too cheap is `error.Unmeasurable`, not a pass. Work given to
other threads is not seen. A `GrowthReport` holds the sizes and costs.

### Output in pieces

A `CountingWriter` is a `std.Io.Writer` that counts what reaches it: `drains`,
`bytes`, and the `smallest` and `largest` drain. A drain is what a sink pays for, a
system call or a packet, and code that hands finished output on in small pieces
writes the right bytes in many of them.

```zig
test "a row of any length is one drain" {
    var counting: shakedown.CountingWriter = .init(&.{}, .{ .keep = testing.allocator });
    defer counting.deinit();
    try writeRow(&counting.writer, &.{ "a", "b", "c" });
    try testing.expectEqualStrings("a,b,c\n", counting.written());
    try testing.expect(counting.drains == 1);
}
```

The buffer is the test's choice. With none, as here, every write the code makes is a
drain; with the one its caller would give it, the counts are what the sink sees, the
code's own flushes included. `.discard` counts the bytes and keeps none. What is still
in the buffer is not counted until it is flushed, and a drain that carries nothing
never is.

### Readers

`expectReader(gpa, ctx, expected, options)` holds an implementation of
`std.Io.Reader` to what std's functions over it count on. `ctx.setUp(gpa, buffer,
pace)` makes a fresh reader over that buffer, `expected` is every byte it must give,
and `ctx.tearDown(gpa)` frees what is left. The same bytes are read with `stream`,
`readSliceShort`, `peek`, `take`, the three `takeDelimiter` functions, `discard` and
`discardShort`, over each of `options.buffers` (0, 1, 2, 3, 16, 64 and 4096 bytes by
default), with several amounts, delimiters within the buffer, past it and absent, and
a source that gives all it has or one byte at a time. The end is reached exactly, and
asked for again.

```zig
const Upper = struct {
    calls: [1]testing.Reader.Call = .{.{ .buffer = "one line\nand the last" }},
    source: testing.Reader = undefined,
    upper: UpperReader = undefined, // the reader under test, over another

    pub fn setUp(u: *Upper, _: Allocator, buffer: []u8, pace: Io.Limit) !*Io.Reader {
        u.source = .init(&.{}, &u.calls);
        u.source.artificial_limit = pace;
        u.upper = .init(&u.source.interface, buffer);
        return &u.upper.interface;
    }
    pub fn tearDown(_: *Upper, _: Allocator) void {}
};

test "UpperReader keeps std's contract" {
    var upper: Upper = .{};
    try shakedown.expectReader(testing.allocator, &upper, "ONE LINE\nAND THE LAST", .{});
}
```

A failure is `error.ContractBroken`, and its `ReaderReport` names the call:
`takeDelimiter(0xa) at byte 40, over a buffer of 16 and a source that gives 1 at a
time: what follows is not the bytes it had to leave`. A reader that gives more than
its limit, which std asserts, or gives nothing for ever, which std waits out, is
reported too, not a panic or a hang. `reserved` is the part of its buffer a reader keeps for itself, as a
decompressor keeps its window: no `peek`, `take` or delimiter asks for more than the
rest.

### Exhaustive search

`explore(gpa, ctx, body, options)` runs the same body once for every way its
choices can go, depth first, where `check` samples them: a stateless model
checker over the property's own tape. A choice with more than `max_branch`
alternatives (16 by default: a latency, a byte of `random`, a fault's chance)
keeps its simplest value and is counted in `Exploration.held`; the search spans
the small ones, schedules first. A simulation made with `Case.sim` takes the
bounded schedule (`Sim.Schedule.bounded`): before every call a task makes while
another can run, the search chooses whether it goes on, at most `preemptions`
times a run (2 by default, CHESS's bound), and whenever a task waits, which runs
next; spurious wakes are choices too, at most `spurious_wakes`. `explore` returns
the runs it made and whether the search was complete: within `max_runs`, and
with no run cut short at `max_choices`. A search whose every run was discarded
fails with `Unsatisfiable`, as `check` does. A
failing run is shrunk and reported as `check` reports it, and
`SHAKEDOWN_TAPE` replays it under the same schedule. A body whose choices
change between runs of one tape fails with `Nondeterministic`. A body whose
small choices can always go one step further (an operation a fake may hold
back at every poll) is made finite by `max_deviations`, a delay bound: at most
that many choices other than schedules take a value other than 0.

Orders that differ only in steps that cannot affect each other are run once
(dynamic partial-order reduction, kept sound under the preemption bound).
Two steps affect each other when they touch one simulated
object (a futex, a task, a group, a disk, the network, the pipes, a process)
or one memory. Memory is invisible to the simulation, so `memory = .shared`, the
default, takes whatever code tasks run between their calls to touch the same
memory: every order of it is searched. With `.per_process`, a simulated
process and each node's own tasks are separate memories, as separate address
spaces are, and their steps are ordered only by what passes through `Io`: in the
package's own test, two workers on two nodes reporting to a third take less than
a third of the runs at one preemption. A test whose tasks on different nodes write memory of its own
(a history for `linearizable`, a fake program's recorder) shares that memory
and keeps `.shared`. Under `Case.sim` a simulation allocates from the case's
arena, so a search pays no allocator per run: 53k runs a second of four tasks
contending a mutex on an M3.

### Assertions

`shakedown.expect` holds std.testing's value assertions: `equal`,
`equalDeep`, `failure` (`expectError`) and `equalSlices`. Each compares as
std's does and fails with the same error and the same line, but prints a value
through one printer that is not generic: std prints a failure with `{any}`, a
formatter compiled for every type a test compares, failing or not, and in this
suite that was most of its formatting code. `std.testing.expect` and
`expectEqualStrings` print nothing generic and stay std's. `expect.wellFormed`
is shakedown's own: every array and slice in a value is followed by the sentinel
its type names, and every slice and single pointer is aligned as its type says,
which a value built from `undefined` or from bytes may break unseen.

### Simulation

`Sim` is one simulated `Io`. Its tasks run one at a time, on fibers of their own
([shuttle](https://github.com/pedronaugusto/shuttle)'s contexts on x86_64,
aarch64 and riscv64, Windows included) or on threads that pass a baton, and switch only at `Io` calls. When the running task
blocks, the schedule picks the next ready one: the first ready (`fifo`), any
(`random`), or by probabilistic concurrency testing (`pct`). When none is
ready, time moves to the earliest timer. Every futex-based primitive in std
(`Mutex`, `Condition`, `Event`, `Queue`, `Semaphore`, `RwLock`), `async`,
`concurrent`, groups, `Select`, cancelation with its protection and `recancel`,
sleeps and timeouts, and `random` run on it unchanged. Every call that can return
`error.Canceled` is a cancelation point, those it does not simulate yet too. Where std allows more
than one behaviour the simulation draws one: whether `async` runs the function
at once or starts a task, a spurious futex wake (1% by default), a wake and a
cancel landing together (reporting the cancel hands the wake on to the next
waiter), and, with `yield_per_million`, a switch at any call. The `bounded`
schedule makes every switch a choice (see Exhaustive search). Each draw is made
only when there is a choice, so a tape holds only decisions that could have
gone another way, and a `Case`'s simulation (`Case.sim`) shrinks its schedule
with the case's inputs.

Options are checked when the simulation is made. A `pct` schedule needs a `depth`
of 1 to 16 and a `length` of at least 1; others fail `Sim.init` with
`InvalidSchedule`. `stack_size` is a byte count (`aegis.units.Bytes(usize)`).
A trace of `.window = 0` or `.last = 0` keeps no records, as `.off` does, and
still hashes every call. A task whose context or result wants more alignment
than a task frame gives (64 bytes) cannot start: `async` then runs the function
at once, as std allows, and `concurrent` returns `error.ConcurrencyUnavailable`.
`max_steps` ends a run as `step_limit` when it would make more calls than that.

A run ends `finished`, `failed` with the root task's error, `deadlock` with a
report of every task still waiting (what it waits on, where it was started and
its stack), at a step or time limit, `double_close` where a task closed a handle a
second time, `unmodeled` at a call the simulation has no model of, or `stuck`: a watchdog thread notices a
task that runs ten seconds without an `Io` call (its thread's time on a CPU or
blocked in the kernel; time waiting for a CPU on a loaded host does not count)
and ends the run at its next call, or aborts the process with the report
printed when that call never comes. A simulation starts its watchdog's thread
on its first run, unless `Options.watched_by` hands it a `Sim.Watchdog` it
shares; `check` shares one among all its cases' simulations. `start`, `step`, `runFor` and `runUntil` drive a run a step or a
frame at a time, and `at` starts a task at an instant, for input replay.
`Options.faults` puts a `FaultIo` outermost, drawing its chances from the same
source. `allocator()` lays memory out the same way in every run of a seed, from
a region at a fixed address, so maps keyed by pointer iterate alike;
`expectDeterministic` runs a body twice from one seed and names the first call,
or the first step whose state checksum, differs; a body that fails or is ended
the same way in both is `Unfinished`. `conformance.run` checks any
`Io` against std's guarantees: the simulation, std's threaded `Io`, a `Layer`
and a `FaultIo` all pass it. `pub const panic = shakedown.panic;` in a test's
root prints the seed, the tape and the last calls of the simulation a task
panicked in.

Scheduler steps allocate nothing once a run's tasks exist: timers, futex waits
and run queue slots live in the tasks, and a task that ended is kept, with its
stack, for the next. File mutations allocate their tree versions, persistence
records and changed pages.

`sim.fs()` owns the disk used by the same `sim.io()`: files, directories,
symlinks, hard links, permissions, timestamps, advisory locks and explicit mmap
`read`/`write` calls. Setup with `fs.write` and `fs.mkdir` creates durable data.
Snapshots retain the tree in O(1); sparse images share a radix index and 4 KiB
pages. Name rules can be POSIX, Darwin case folding with canonical Unicode
normalization, or Windows case folding, separators and reserved names. The
Unicode tables use Unicode 16. Timestamp granularity and byte capacity are
configurable. Simulated handles cannot address real OS files. A `createFile`
that locks and truncates a file another holds locked empties it before it has the
lock in some seeds, as on Linux and Windows, and after in the others, as on macOS
and the BSDs.

An inode's live contents and metadata differ from its persisted state. `fileSync`
syncs that inode; on a directory handle it syncs its entry operations.
`fs.flush(handle, kind)` and `fs.flushDir(handle, kind)` let raw-call seams
express durability (`Sim.fsOf(io)` finds a simulation's disk from its `Io` or any `Layer` over it, and
a flush a task makes is a step of the run, a crash point and a record): `writeout` hands changes to the device, `barrier` orders
previous writeouts before subsequent effects, `data` persists contents and
length, and `full` persists metadata too. A device flush also persists earlier
writeouts on this disk. `writeout` includes retrieval metadata, as Darwin
`fsync` and Windows `NO_SYNC` do; Linux `sync_file_range` must not map to it.
The model represents one device. It honours a successful barrier, and a
successful sync unless `Options.fs.faults.sync_lie_per_million` makes one lie.
std's Threaded currently reports `OperationUnsupported` for both hard-link
slots on Windows; the shared conformance checks accept that contract while
checking hard-link identity wherever the operation succeeds.

`fs.crash(.lose_all)` keeps only synced effects; `.keep_all` keeps all pending
effects; `.random` draws the effects and sectors it keeps from the simulation's source.
`.os_crash` retains completed writeouts without promising power-loss durability.
Crashes invalidate handles and locks. Under `.strict`, a crash may lose any pending
sector or entry operation that no barrier puts before one it keeps; of two it
keeps that change the same sector, the same file's length and bytes, its metadata
or the same name, the later stands. `.ordered_metadata` requires a publication's
earlier data first. A rename is indivisible except a Windows rename across
directories, whose two name changes can persist separately. `crashStates(limit)`
returns distinct persisted snapshots, in increasing retained-effect count, with
all allowed subsets and sectors; the iterator's `bounded` says that the search
ended before it found them all. Release each snapshot and the iterator with
`deinit`. Crash materialization and iteration can return `OutOfMemory`.

`everyCrash(gpa, ctx, options)` calls `ctx.setUp(sim)` and `ctx.run(io)`, stops at
every call boundary and after return, then runs `ctx.recover(io, gpa)` and
`ctx.check(io, gpa)` on each allowed disk image in a fresh simulation. The prefix must
match the clean trace. Each run's simulation has memory of its own over `gpa`,
counted and without a stack trace per allocation (`alloc.Untraced`), and
`recover` and `check` are handed an allocator of the recovery's own: what they
allocate they free. A leak fails the sweep, its report's error `Leaked` at that crash
point, after the point runs again on traced allocators whose report names each
leaked block. Every point's states are recovered, those an earlier point left too,
since `check` may judge them otherwise by then: the old file is right while a write
is under way and a loss once it has returned. A context whose sweep is too slow for
that declares `promised(ctx) u64`, a number that changes whenever what `check` would
accept does, such as how many writes have returned; a state is then recovered once
for each number. A `check` that looks at the disk alone, and at nothing the run did,
returns a constant. The report's `rejudged` counts the states recovered again: without
`promised` that is every state a later point leaves too, which can be most of a sweep
whose files stay unsynced for long. Look at it where a sweep is slow, and with a
constant hold it at 0 in the test, so that the work cannot come back unseen. A constant
where `check` compares the disk with what the run did hides a missing sync, so the last
point, after `run` returned, recovers all its states whatever `promised` says, and counts
in `last` those an earlier point had recovered. That finds a loss still possible at the
end, and not one that only a point in the middle could leave.

A file that is checked before it is believed, and made again when it is refused (an
index or a cache with a checksum), can be left torn in more ways than a sweep can
recover, all of which come to the same. A context that declares
`class(ctx, path, bytes) !?u64` says so: bytes it returns one number for are one
class, and bytes it returns null for are like no others.

```zig
pub fn class(_: *const Sweep, path: []const u8, bytes: []const u8) !?u64 {
    if (!std.mem.endsWith(u8, path, ".index")) return null;
    return if (Index.parse(bytes)) |_| null else |_| 0; // refused: made again, whatever it held
}
```

A point then recovers one state for each combination of classes with the rest of the
disk. A whole older version of the file is still a state of its own beside every state of
the others, wherever the disk could bring it back. The class is a claim that `recover` and
`check` do the same whichever of its bytes they find, so test that by itself. The number
may depend on the path, the bytes and what `promised` returns, and on nothing else in the
context. A file that is written over in place, and not replaced, may need one class for
each length. An error from `class` fails the sweep. The report's `unmerged` and `classed`
count the states before the classes and after.

`max_states` bounds images per point; the returned report's
`bounded` count says how many points exceeded it. `shard` explores one of `count`
contiguous ranges of the points, so a long operation's sweep runs as several
tests; a range keeps together the points that leave the same states, so shards
seldom repeat each other's recoveries (a state two ranges reach is recovered in
each). `lying_syncs = k` also explores, at every point, the images left if
its last 1 to k `data` or `full` syncs lied: a point after `m` syncs runs
`1 + min(m, k)` times, each with up to `max_states` images. `diagnostics` records a failed recovery's crash point, error and trace. Optional `ctx.tearDown()` releases state
owned by the context. Abandoned tasks do not execute defers, including with a
root-namespace `IoFault.crash` plan, which requires its filesystem enabled.
Explicit nodes use cooperative cancellation through their crash/kill lifecycle.
Application heap state that must survive abandonment belongs to the context.
`corrupt`, `failReads` and `misdirectNextWrite` inject storage faults by path:
bit rot over a range, a range reads cannot return until a write covers it (a
file may hold several; a zero-length `failReads` clears them), and a next write
that lands elsewhere. `Options.fs.faults` draws the same faults from the
simulation's source, each a chance in a million, as the code under test reads
and writes through `Io`: `rot_per_million` and `latent_error_per_million` on
the sectors at rest a read reaches (at most one of each per read), and
`misdirect_per_million` per write, which lands at another sector of the same
file. `lost_write_per_million` makes a write the device reports done and
never stores: reads return it until a crash drops the cache, and no sync makes
it durable. `sync_lie_per_million` makes a `data` or `full` sync return success
and do only what a writeout does: an OS crash keeps what it covered, power loss
need not, and the next honest sync on the disk persists it. Each is a choice on the tape, so `check` shrinks a failure to the faults
it needs and `SHAKEDOWN_TAPE` replays them. All are off by default. `fs.setFaults(rates)`
changes the rates during a run, to aim a fault at a part of it: every write lost
between two calls, and the sync after them made to fail, is an operating system that
drops the pages it could not write and answers the next sync clean.

`corpus.entry` builds one length-prefixed entry for `std.testing.Smith`'s slice
draws, `corpus.entries` a whole fuzz corpus of them, and `corpus.encode` a whole
Smith input from a list of draws, all at compile time. `corpus.repeat("ab", n)`
is `"ab"` written n times, the array product Zig 0.17 dropped: a static,
0-terminated constant like a literal, for any n without raising the eval branch
quota. `corpus.rows(gpa, text, ctx, row)` runs `row(ctx, gpa, line)` on each line
of a vector file that is not empty, each with an `alloc.Untraced` of its own: a
row that leaks fails and runs again traced, and the first row that fails stops
the run with a warning that names its line number.

## Simulated network

`sim.node("service", .{ .addresses = &.{address} })` creates an isolated disk and
socket namespace. Addresses default to distinct `10.x.x.x` IPv4 addresses; DNS
registration is explicit with `sim.net().dns("service.test", node)`, and
`localhost` and an address written out name themselves. Hand
`node.io()` to ordinary `std.Io` clients and servers, including `std.http`.
TCP, UDP, Unix sockets and stream socket pairs use no kernel network resources.
A Unix socket's path is a file on the calling node's disk, which stays when its
listener closes: listening there again is `AddressInUse` until it is deleted.
Unix paths and loopback addresses belong to the calling node. What is sent from
no address in particular comes from the loopback address it goes to, else from
the node's first address of the destination's family; a node with none of that
family fails a connect with `NetworkUnreachable`. IPv4 and IPv6
bindings are separate; requesting a dual-stack UDP binding returns
`OptionUnsupported`. Interface queries return `InterfaceNotFound`.

`sim.net().link(a, b, options)` configures both directions. Latency can be fixed,
uniform or exponential; every random choice uses the simulation's Source and
replays on fibers and threads. TCP handshakes take two latency draws. Streams
preserve order and deliver bytes once; loss adds exponential retransmission
backoff starting at 200 ms. Each direction has bounded buffering and partial
writes; full buffers wait through the scheduler. UDP can lose, duplicate and
reorder datagrams. Bandwidth serializes bytes per directed link; `queue` bounds what
waits for it, in packets or bytes, and drops a datagram that finds no room. `congestion`
marks a datagram as having met congestion, by chance or once more than so much waits, and
drops one whose sender takes no ECN marks; `marks` clears, swaps or falsifies the marks a
link hands on. `mtu` is the largest IP packet a link carries: a longer datagram that may
not be fragmented is lost in silence, or with `too_big = .refused` its send fails with
`MessageOversize`. A receive
reports datagram truncation and supports peek; sent datagrams survive sender
close. IPv4 limited broadcast requires `allow_broadcast` and reaches registered
IPv4 receivers on the destination port; subnet-directed broadcast is not modeled.
Unsupported protocols and socket modes return their named Io errors.

Datagrams carry control data, in the form of the system the program is built for (Linux,
macOS and the BSDs; std's `Io` has none on Windows). `OutgoingMessage.control` sets one's
traffic class (`IP_TOS`, `IPV6_TCLASS`), the ECN mark in it, and the address it is sent
from (`IP_PKTINFO`, the BSDs' `IP_SENDSRCADDR`, `IPV6_PKTINFO`), and on Linux cuts one
buffer into datagrams of a size (`UDP_SEGMENT`). A receiver is told what it asked for, in
`IncomingMessage.control`. It asks where the program would call `setsockopt`, which a
simulated handle cannot take:
`Sim.socketsOf(io)` is null on any other `Io`, and on a simulation's
`Sim.socketsOf(io).?.set(socket.handle, .{ .receive_marks = true })` turns on the traffic
class, `receive_address` the local address, `receive_time` the time of arrival,
`receive_segments` datagrams of one size gathered in one buffer (Linux's `UDP_GRO`).
`traffic_class` sets the class of what the socket sends, and `dont_fragment` forbids
fragmenting it. An option the target system lacks is `OptionUnsupported`: NetBSD and
OpenBSD have no traffic class in an IPv4 datagram's control data, and FreeBSD alone of
the BSDs has `dont_fragment` for IPv4. Control data that has no room sets `ctrunc`. Other
control data ends the run as `unmodeled`, and on a system not named here any does: a
program leaves `control` empty there.

`partition` queues packets until healing or a 60-second virtual expiry, which
leaves streams timed out. `partitionOneWay(from, to)` cuts one direction: what
`from` sends is lost and what `to` sends arrives, and a connect times out from
either side. `heal` ends both. `hold` queues without expiry and `release` resumes
pending delivery. `move(node, addresses)` gives a node other addresses in the middle of a
run, and `changePorts(node)` has the router before it show its datagram sockets to other
nodes at new ports: the sockets stay open, what is on its way to the old address or port
is lost, and connections made with it are cut for good, expiring as in a partition.
`resetConnections` and `node.kill()` reset streams. A close
is TCP's: a stream that read all it was sent closes in order, its peer reading
what was sent and then the end of the stream (a write to it then resets the
writer), and one that leaves bytes unread resets its peer. `shutdown(.send)`
produces EOF after the queued bytes, and `shutdown(.recv)` tells the peer
nothing. The end of a stream and a reset cross the link as bytes do, with its
latency and through its holds and partitions, and so does the refusal of a
connect that finds no listener; between the ends of a socket pair or a Unix
connection they are there at once. Kill cooperatively
cancels the node's tasks while respecting blocked cancellation protection.
Its sockets are gone at once, and each task still closes, once, those it holds
as it unwinds; so it is with files and directories after a crash.
`node.crash(policy)` also applies that node's disk crash model and can fail with
`OutOfMemory`. `node.restart(f, args)` starts an owned task; it reports `NodeBusy`
until old live tasks have ended and `SimulationEnded` after a final outcome.

`sim.settle(.{ .within = .fromSeconds(30) })` says the faults are over: it
heals every partition and hold, empties the fault plan and stops drawn
wall-clock steps and drawn storage faults, then runs the simulation on, never past thirty seconds of
`.awake`, until every task has ended, or, with `.until = .{ .holds = &state.progress }`, until the test's own
predicate holds. The result is `live` with the time it took, `stalled` with a
report of every task still alive and where it waits (the run paused, free to
go on), or `ended` with the outcome that came first. It formats as a report, so
a `check` body notes it and returns an error: a case that is not live after its
faults heal shrinks and replays like any other. What a fault left behind (a
stalled call, a crashed node, a damaged sector) stays, and links keep their latency and loss.

Batches probe every submitted operation and retain blocked submissions. A timed
await returns `Timeout`; `batch.cancel` removes pending work. Canceling a connect
releases both endpoints and its handshake, or resets the connection where the
handshake had come. Closed handles never alias
reused sockets. Packet buffers and socket storage are pooled; warmed message
transfer and socket reuse allocate nothing. `Options.net.max_packets` bounds
shared packet storage (1024 by default); packets hold at most 65536 bytes and
UDP datagrams at most 65535. A resource limit reports `SystemResources`;
optional duplicate packets may be dropped when the pool is full. All resources
are released by `sim.deinit()`.

A node's clocks can disagree with the simulation's:
`sim.node("b", .{ .clock = .{ .set = .{ .real = .fromSeconds(-90), .drift_ppm = 100 } } })`
reads a wall clock ninety seconds slow that gains 100 µs a second, and
`.drawn` draws each offset and the drift from the source, up to the bounds
given, so a failing case shrinks to the smallest skew that fails it.
`.monotonic` offsets the awake and boot clocks, and `step_per_million` steps
the wall clock, forward or back, at a read of `.real`. `node.stepReal(t)` and
`node.suspendFor(d)` jump a node's clocks as `Clock`'s do: only the wall clock
goes back. A timer on a node waits for its reading on that node's clock, so a
jump fires the timers it passes. `Options.clock.late` makes each timer fire up
to that late, drawn per timer. Node zero, `sim.io()`'s, keeps the simulation's
time, which `sim.now` reads; `node.now` reads a node's.

`Sim.Event.node` records the call's Io namespace and `TaskReport.node` records
task ownership; task IDs remain global. Both are distinct id types
(`Sim.NodeId`, `TaskId`) and a trace records them as the numbers they are. Network traces include portable handles,
addresses and bytes. Invalid link parameters fail with `InvalidLink`, including
at `Sim.init`; topology APIs require nodes from the same Sim. Link buffer capacity
is established when a stream connects, so increasing the configured capacity
applies to new connections. `bench/` includes RPC, three-node gossip and model
message workloads, all measured with `shakedown.bench`; CI runs untimed smoke.

## Simulated processes

`sim.programs().register("git", main, .{})` makes `main` a program that
`std.process.spawn`, `run` and `replace` start as a simulated process when the
path they name is `git` or ends in it. `main` is written as `std.start` calls
one: no parameters, `std.process.Init.Minimal` or `std.process.Init`, returning
`void`, `u8` or an error union of those, so a real program's `main` registers
unchanged. Arguments before the `Init` come from the registered tuple:
`register("git", fakeGit, .{&recorder})` gives a fake program the test's state.

A process runs on the node of the one that spawned it, as a task of its own
with tasks of its own. Its `Init.io` is the simulation; its standard handles
(`File.stdin()`, `stdout()`, `stderr()`) are its own streams: pipes
(`StdIo.pipe`, 64 KiB by default, `Options.programs.pipe_capacity`), the null
device (`.ignore`), a file it was handed (`.file`), or its parent's (`.inherit`).
A pipe read waits for bytes or for the writer to close; a write waits for room
and fails with `BrokenPipe` once the reader closed. The environment is the one
given, or the parent's as it started (`Options.programs.environ` for the
test's own); the working directory is per process (`cwd`, `currentPath`,
`setCurrentDir`, `setCurrentPath`), and per node for the test.

A process ends when `main` returns: an error writes `error: <name>` to its
stderr and exits with 1, as `std.start` has it. `Child.kill` ends it at once:
every task it has ends where it stands, and what it held is given back: its
heap and arena (`Init.gpa`, `Init.arena`), its pipe ends (their readers see the
end of the stream), its files and their locks, its sockets. A node that goes
down takes its processes with it. `Child.wait` reports a deadlock with the
process it waits for. Process ids and pipe handles are values no system issues,
so a raw `kill` or `read` on one fails. `std.process.exit`, `fatal` and `abort`
end the real process, the test with it, and `std.debug.print` and `std.log`
write to the real stderr: a simulated program returns from `main`.

A handed file (`.file`, `.inherit`) is the child's own copy, as an inherited
descriptor is: a pipe's side stays open while any copy is, and the copies of a
file on the disk share its offset and its lock. A pipe write of at most 512
bytes waits until all of it fits, so writers that share a pipe never come into
the middle of one. `std.process.replace` closes everything the process had open
but its standard streams, and starts the new program with the environment
given, or the one the process started with. Whether it starts in `cwd` the seed
draws, and the call's record in the trace says `cwd taken` or `cwd not taken`:
Zig 0.17's std changes to it on macOS alone, so a program that means to run on
other systems sets its own directory before it calls `replace`. A package whose own
calls start, signal and wait for processes past `std.process` finds the
simulation from its `Io` (`Sim.programsOf`) and makes them there:
`terminal(size)` is a master and a slave, one file each over two pipes, the
slave a terminal to a program (`File.isTty`), with a window size
(`windowSize`, `setWindowSize`); `end(child, term)` ends a child as an uncaught
signal would; `poll(child)` is a wait that does not wait and `waitFor(child,
timeout)` one with a deadline on the simulation's clock. conduit's simulated
route is built on these.

## Stateful models and concurrent histories

`Machine(Model)` generates commands from a `Source`, checks preconditions, calls
a driver and checks responses against pure model transitions. Use `case.source`
inside `check` so inputs, commands and simulated schedules share replay and
shrinking. The caller creates and cleans up a fresh driver per case. The model
declares `State`, `Command`, `Response`, `GenerateError`,
`generate(gpa, source, state)`, `precondition`, `transition`
and `postcondition`; a driver declares `Error` and `run(io, command)`. One that
also declares `invariant(io, state)` has it called before the first command and
after each: what must hold of the real system at every step, whether or not a
response shows it.

`Machine.replay` validates an explicit command trace before side effects. An
invalid shrink candidate returns `InvalidTrace`; a property can translate this
into `Unsatisfiable` to discard it. Generation retries invalid commands within
`max_tries`, then returns `Unsatisfiable`. Exceeding `max_commands` returns
`LimitExceeded`, so a caller must choose whether to discard that case or report
insufficient coverage. Optional caller-owned trace storage retains executed
commands and responses, including a postcondition failure. Model state advances
only on success. Model values and retained responses borrow immutable data; the
caller owns their lifetimes. `run` and `replay` allocate nothing themselves. Generation receives an explicit
allocator and propagates its declared errors; use `case.gpa` or a caller-owned
arena for command arguments, cleaning up the arena on every outcome.

`machine.concurrently(io, gpa, source, &driver, .{})` asks the same of commands
run at once: it draws up to `max_commands`, divides them among `branches` tasks,
and fails with `NotLinearizable` when no order of them, true to which ended before
which began, gives the responses they had. The model is the one `run` uses. It
draws only commands every order allows, and it is the last thing asked of a
machine in a case. In a `Case.sim` under `check` each case is one schedule, in which
a task runs until it waits unless `Sim.Options.yield_per_million` lets another in
before that: set it for a driver that seldom waits. To look at every schedule of a
few commands, name them, under `explore`:

```zig
fn addsAndTakes(io: Io, gpa: Allocator, driver: *Driver) !void {
    var machine: shakedown.Machine(Model) = .init(0);
    try machine.replayConcurrently(io, gpa, driver, &.{ &.{ .add, .take }, &.{.add} }, .{});
}
```

`linearizable.Operation(Input, Output)` records invocation, input and optional
response timestamp/output. `linearizable.check(io, gpa, Model, initial, history,
options)` checks a pure `Model.step(state, input, output) ?State`. It returns
`linearizable` with a witness of input indices, `violation` only after complete
search, or `unknown` with a limit reason. Free the result with `deinit`.

Closed intervals allow overlap at equal timestamps; use unique event ordinals
when the observation gives exact ordering.

A model of many independent objects, a register or a queue per name, also declares
`key(input)`: each key's part is then ordered by itself, `State` being the state
of one object. The limits on operations and memory are each part's, so a history
of thousands of operations over many keys is checked where the whole would end as
`unknown`.

An operation that never answered, its client gone or its wait over, has no
`response`. A model that declares `unanswered(state, input) ?State`, what such an
operation leaves behind when it took effect, has it placed anywhere after its
invocation, or nowhere. For a model that does not, a history with one is `unknown`.

Search is iterative and deterministic, with operation, candidate-examination
and workspace byte bounds. A bounded cache remembers fully rejected prefixes;
hash matches are confirmed by the exact placed set and model equality.
`Model.equal` may define state equivalence; otherwise `std.meta.eql` is used.
Cache capacity reduces to fit the byte budget, and saturation affects speed
only. Cancellation and allocation failure are errors with full workspace
cleanup. Model callbacks must terminate and keep their snapshots immutable. A
large ambiguous history can exhaust the search budget. Which schedules are run is
`explore`'s to say, or `check`'s seed's.

## Scope

- Writes to the test's own stdout and stderr reach the real process.
  `Options.fs = null` disables the disk; `Options.net = null` disables network
  calls. Only registered programs run: there are no real executables in a
  simulation.
- Memory maps synchronize with files only at their explicit `read` and `write`
  calls. Native page faults and implicit mapped-write coherence are outside the
  model. The disk's name dialects do not model a particular volume's Unicode version.
- It does not reach code that bypasses `Io`: `std.Thread`, spin loops on atomics
  and raw system calls run for real, and a task waiting on them waits in real
  time. Switches happen only at `Io` calls, so a race between two calls is not
  seen.
- It does not detect data races. That is ThreadSanitizer's job.
- It is not a test runner and sets no per-test timeouts.

## Measuring

`shakedown.bench` measures named workloads with a unit, warmup and batches long
compared with the monotonic clock's resolution. JSONL rows retain samples in
acquisition order, best, median, nearest-rank p99 and units per second, with
commit, Zig version, target CPU model and OS. The build marks dirty commits.
`--smoke` executes each selected row once and emits an explicitly untimed row.

A row says what its batches need, all outside the measured region. A `fixture`
(`setup`, optional `teardown`) is built once for the row with `.lifetime = .row`,
and every warmup, calibration and retained batch meets it warm; with `.batch` it
is built before every batch and released after it, for a workload that consumes
or ages its fixture and must not meet its own leavings. `stage(ctx, units)` runs
before each batch, to put the fixture in the state the batch needs (restore it,
or lay out the inputs of `units` units), and `settle(ctx, units)` after it, to
take what the batch left. A workload whose every unit needs its own stage cannot
be batched: `.grow = false` makes each sample exactly `initial` units, held to
the clock's resolution alone (`Options.minimum` is what growth aims at), and a
sample too short to read is `Unmeasurable`. Compose the callbacks' declared error
sets with the workload's as `Row(Context, WorkloadError)`; the runner adds its
own finite errors. Each hook owns the failure of its own: a failed `setup` or
`stage` is not followed by its `teardown` or `settle`, every hook that succeeded
is, and releases what it made before returning an error. The first error is the
one returned.

`shakedown-bench-compare before.jsonl after.jsonl` reports median changes and a
conservative noise band: the sum of each run's largest sample deviation from
its median, with at least three samples in each run before flagging. A beyond-noise flag describes observed variation; it is not a
statistical significance claim and never makes a timing change pass or fail.
Added and removed rows are named. Malformed rows, mismatched units or platforms,
and smoke rows cannot be compared. Build tools can use the fetched package's
`shakedown-bench-compare` artifact. CI smoke-checks and compiles measuring,
with no timing thresholds.

`shakedown.leak` asks whether an operation's time depends on its secret input.
The context prepares each slot's input of a class, the fixed one or a random one,
untimed, and `call` runs the operation; the classes are drawn at random and
measured interleaved, and Welch's t-test compares them uncropped, cropped at a
hundred percentiles and in second order (dudect). `Report.leak` is |t| above the
threshold, 4.5 by default. Run it on the build that ships, since a compiler can
turn constant-time source into a branch. It finds a leak with some confidence and
never proves there is none; the hardware is part of what it measures (a
data-memory prefetcher that reads memory contents times inputs apart that the code
treats alike), and `batch` repeats a call within one measurement to rise above the
clock's resolution.

## Platforms

`Clock`, `Layer`, `FaultIo`, `everyFault`, `everyCrash`, `check`, `expectGrowth`,
`expectReader`, `Counting`, `CountingWriter`, `NoResize`, `sample` and `corpus` are portable Zig. A `Sim` runs its tasks on fibers on x86_64, aarch64
and riscv64, Windows included, and on threads elsewhere; the threads executor
runs wherever threads do, and gives the same run of a seed. Each fiber's stack
has an inaccessible guard below it. The simulation's
fixed-address allocator reserves its region with `mmap` or `NtAllocateVirtualMemory`.
`Quarantine` closes memory with `madvise` and `mprotect` on Linux, macOS, the
BSDs, illumos and Haiku, and with a decommit on Windows. Elsewhere it hands out plain pages and
quarantines nothing; `Quarantine.supported` says which.

## Built with

- [Zig](https://ziglang.org) 0.17.1 and its standard library; nothing else is
  linked into the module but aegis and shuttle.
- [shuttle](https://github.com/pedronaugusto/shuttle): the fibers a simulation
  runs its tasks on, their stacks and switch. A consumer fetches it with shakedown.
- [aegis](https://github.com/pedronaugusto/aegis), whose runtime is `std` only:
  the id, byte-count, limit and lock types the simulation and the quarantine are
  built on. A consumer fetches it with shakedown.
- [preflight](https://github.com/pedronaugusto/preflight) runs the source checks,
  the tests and CI: a dev dependency, which a project depending on shakedown never sees.

## Testing

`bay test` runs the unit suite, the death tests and the example. The
conformance checks run on std's threaded `Io`, through an empty `Layer` and an
empty `FaultIo`, and on simulations on both executors, under the `fifo`, `random`
and `pct` schedules, from eight seeds each. A thousand seeds of that workload each repeat their run, and a
digest of their trace hashes is fixed in the test, so a change to what a
simulation decides, or in what order, fails until it is made on purpose; twenty
seeds give the same run on fibers and on threads. Four planted bugs must be
found and shrunk to a few choices: Zig 0.16's condition, which loses a cancel
to a wake; an inbox that loses a wake-up between a check and a reset; a
lock-free stack with an ABA; and work started with `async` and awaited through a
queue it fills, which deadlocks when `async` runs at once. The fixed versions
pass. Ten problems of the shrinking challenge (github.com/jlink/shrinking-challenge)
must shrink, from each of nine seeds, to their canonical minimum (`bound5` to
its size, two one-element lists). A counting allocator shows a run allocates
nothing per step once its tasks exist.

A probe base checks that each slot of an empty `Layer` reaches the same slot of
its base, once and with the base's userdata. The `everyFault` tests save a file
four ways: through a temp file and a rename, which survives every single fault,
with a temp name drawn from `io.random` that is the same in every run; in
place, which one faulted run catches losing the old save; with a leak on an
error path, which an allocator check catches; and with a temp name counted
outside the `Io`, which the determinism check refuses. The death tests run in
child processes: a use after free and a one-byte overflow on a quarantine, and
a simulated task overflowing its stack, must kill them, and a simulated task
that panics under `shakedown.panic` must print its simulation's seed and last
calls first. The clock's stress test
keeps 1,000 threads in timed waits while the clock moves 10,000 times from
another thread, and checks that none hangs and none times out early;
`-Dstress-threads=N` and `-Dstress-rounds=N` resize it. The cancel tests land a
cancel on a task that holds its protection blocked and on one that does not, and
re-arm one through std's `Queue`, which takes a cancel after a partial put. The
batch tests count each operation once however often it is awaited, and wait out a
stalled read's deadline on a clock. `bay check` compiles the tests, programs
and example without running them, the suite again for 32-bit x86 Linux, and a
program with a simulation for 32-bit Windows. `bay bench` builds the benchmarks in
ReleaseFast and runs them, by hand; `bay test` runs each row once at its
smallest, and nothing times them in CI.

[CI](.github/workflows/ci.yml) runs the source checks, the documented snippet and
the Debug suite on Linux, macOS and Windows on every pull request and before a
change lands on main. Before a release the suite also runs in ReleaseSafe on all
three, in ReleaseFast on Linux, and there once more with safety on and its test
allocator over `alloc.Quarantine`; and everything `bay check` compiles is compiled
for `x86_64-linux-gnu`, `aarch64-linux-gnu`, `x86_64-linux-musl`,
`x86_64-windows-gnu`, `aarch64-windows-gnu`, `x86_64-macos` and `aarch64-macos`.
Every night the release suites run again, with others on aarch64 Linux and Windows, on
musl, on FreeBSD and on riscv64 Linux in virtual machines, under ThreadSanitizer,
with coverage, and on Zig master, which never blocks.

`crashreplay/` checks `Sim.Fs`'s crash model against real file systems, by hand
before a cut and never in CI (Linux, as root): `bay crash-replay`, then
`sudo zig-out/bin/shakedown-crash-replay --fs ext4 --fs xfs --fs btrfs`. Each
workload (an atomic replace, a synced log, a careless save, an overwrite, files
made and named) runs on a loop disk under dm-log-writes; the log is replayed onto
the disk as it was, one entry at a time, and after each one a snapshot is
mounted, recovered by the file system, and read. Every state it recovers to must
be one `everyCrash` reaches from the same workload on `Sim.Fs`, and the replay
must rebuild the disk the run left. Crash points are the log's prefixes, in
order, as xfstests replays them.

## Licence

MIT. See [LICENSE](LICENSE).
