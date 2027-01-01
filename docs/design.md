# shakedown design

## Simulation ownership

`Sim` owns its scheduler, filesystem and network models. Model state sits below
its `std.Io` slots; public `Net` and `Node` facades control topology and node
lifecycle. `Layer` routes each node through the shared `FaultIo`, preserving
outer fault counters. Node disks, Unix paths and loopback sockets have isolated
namespaces, while task IDs remain global. Trace events record node identity,
portable handles, addresses and bytes so a seed replays across fibers and threads.

Virtual socket handles encode monotonic IDs in the platform's handle
representation, including opaque Windows handles. Those pointers are never
dereferenced. IDs order queued accepts and are hashed as portable little-endian
u64 values; stale closed handles cannot alias new sockets.

TCP preserves byte order and exactly-once delivery, with bounded buffering,
partial writes and loss-driven retransmission. UDP models loss, duplication,
reordering, truncation and peek. Sent datagrams survive sender close. Random
latency and delivery choices use the simulation's `Source`, without host network
resources. Cancellation releases a connect's endpoints and handshake, and
resets a connection whose handshake had come;
batch cancellation removes pending submissions without consuming unsent bytes.

The shared packet pool is bounded and warmed message/socket reuse allocates
nothing. Link capacity is established at connect time; later increases apply to
new connections. Invalid configuration and resource exhaustion return named
errors. Partitioned or permanently lost stream traffic has bounded virtual
expiry; explicit holds wait for release. Kill and crash cancel node tasks
cooperatively, and restart waits for the previous live tasks to end. Crash also
applies the node's disk model and can fail with allocation failure.

The README specifies resource limits and unsupported network modes. IPv4 and
IPv6 bindings remain separate; dual-stack UDP and interface discovery are
unsupported. The model supports limited IPv4 broadcast, not subnet-directed
broadcast. Reader and HTTP adapters use the supported Io surfaces directly.

## Storage faults

The disk model holds two images per file: what reads return (the page cache)
and what storage holds durably, with the pending effects between them that a
crash may keep. Device faults are one model with two ways to drive it. A test
names a file and a range (`corrupt`, `failReads`, `misdirectNextWrite`), or
`Fs.Options.faults` sets a chance in a million for each kind, and the calls
the code under test makes through the simulation's `Io` draw them from the
run's source. `Fs.setFaults` changes those chances during a run. Either way they go through the same three operations: invert a
range in both images, mark a range unreadable, land a write elsewhere. A drawn
fault is a choice on the tape. A failing case therefore shrinks to the faults it
needs and replays them, and a choice of 0 is always no fault. Setup and the
test's own `read` draw nothing, so a test's fixtures are what it wrote.

Faults on reads fall on sectors at rest: those of the file that no write or
length change waits over for writeout. A sector the cache holds dirty is read
from the cache, and a device fault beneath it cannot reach the read. A
read draws at most one new fault of each kind. Its chance is the rate times
the sectors at rest it reaches, and a second choice picks the sector. So a
megabyte read costs two choices, not two thousand, and a tape stays within
`max_choices`. Bit rot inverts every bit of the sector in both images, which
is what `corrupt` does to a range, and in the writes and length changes that
still wait for a sync, so none of them brings the sector back whole. A latent sector error adds the sector to
the file's bad ranges, as `failReads` does. Bad ranges are part of storage:
they survive a crash, a snapshot holds them, and a digest tells two trees
apart by them. A write that covers bad bytes makes them readable again, as
a drive remaps a sector when it is written, and a truncation drops what the
file no longer holds. A file's ranges are kept disjoint and in order, so a
write splits at most one.

A misdirected write lands whole at another sector of the same file, at the
same offset within its sector, inside the size the file has after the write.
It is drawn once per write the file system makes, and only when the file has
another such sector, so a write to a one-sector file draws nothing. The
bytes it should have replaced keep what they held. The file's size is what
the write asked for: a misdirected append leaves zeros where its bytes
should be, and a crash may keep the growth without the bytes. The model holds
no other file's blocks, so a write never lands in another file.

A lost write is one the device reports done and never stores. The model
writes it to the cache image and keeps a third image per file: what the
device would hold once every write reached it. A sync makes that image
durable, not the cache. A later write reaches both, so it does persist, and a
crash drops the third image with the cache. A lost write records no effect
for a crash to keep. Its size and timestamps are metadata the file system
writes apart, and they are recorded. This is the fault that loses data a
sync promised. A torn write keeps only some sectors of a write no sync has
covered yet, and a crash before a sync loses what was never promised.

A sync that lies returns success and does only what `writeout` does. What it
covered reaches the device's volatile cache, so an OS crash keeps it. Power
loss may keep any subset of it the barriers allow, until a later
honest `data` or `full` sync on the disk persists it, as a device flush
drains its cache. That is the bound of the lie: exactly the effects pending
when the sync was made, and no longer than the next honest sync. Barriers
stay honoured. A drawn lie is a choice like any other. `everyCrash` explores
lies instead of drawing them. With `lying_syncs = k`, each crash point is
also run with its last 1 to k `data` or `full` syncs lying (the model counts
them, and a run is told which ordinal the lies begin at), and the images
each leaves are recovered like any other. An honest sync persists what
earlier lies left, so the images of any set of lies are among those of the
run of last syncs that begins at its earliest lie. A point after `m` syncs
is run `1 + min(m, k)` times, with at most `max_states` images each. The
digest still recovers each distinct image once. A lie changes nothing the
code under test can see before a crash: reads come from the cache, and read
faults draw over sectors whose writes have been handed to the device, which
a lying sync and an honest one leave alike. So every run of a point makes
the calls the clean run made, and the prefix check holds.

A crash state is a subset of the pending effects, with all a barrier puts before
one it has, applied in the order they were issued. So of two that change one
place the later stands. An older one never lands last on a disk: a cache holds
one version of a sector, a page under writeback is not written again until that
ends, an inode has one size, and a journal replays its transactions in order. A
state with the older change alone is the one where the later is lost, and a
barrier that both were written out before allows no such state. A sync holds to
the same: a name it made durable is not taken back by an earlier change of it
that waits for another directory's sync.

`everyCrash` recovers every state a crash may leave, and their number is a
product: a file with five pending effects on one sector may have 32 contents,
beside each content of every other file. Where a context says that some of those
contents come to the same (`class`), the product is taken over the classes. The
pending effects are divided into groups that neither conflict with nor wait for
each other: the names, with whatever a barrier or ordered metadata ties to them,
and each file's bytes and metadata. The outcomes of a group are found as the
states of the whole disk are, by every subset the barriers allow, so
what a file may hold is never guessed at. The trees the names may leave are found
first, so an outcome is classed as it is found, and only the first of a class at
every path is held. Then, in each tree,
a group's outcomes that are of one class at the path the file has there are
merged, and the product is taken. Merging before the product is what makes the
sweep possible; merging per file, never per disk, is what keeps a whole older
index beside a log that was cut. A file with two paths is not classed, since
each path could class it otherwise. The tests hold the product to the states
the undivided enumeration finds, on random disks with barriers.

A state is recovered again at a later crash point although the storage is the
same, because `check` may hold it to more by then: the old file is right while a
write is under way, and a loss once the write has returned. A sweep that
recovers each storage once passes over exactly the missing last sync. Where most
points promise nothing new, a context says what `check` compares with
(`promised`, a number), and a state is recovered once for each number. The last
point, after the run returned, recovers all of its states whatever the number
says, so a number that leaves out a returned call still fails where its loss is
possible at the end.

What the model rests on, and where it is taken from: device read errors that
persist until the sector is rewritten, and silent corruption, as field
studies of disk fleets report them (Bairavasundaram et al., SIGMETRICS 2007
and FAST 2008). Misdirected and lost writes as Krioukov et al. define them (FAST
2008: a misdirected write lands at the wrong location and the intended one
keeps old data; a lost write is reported done and never written). A drive remapping a pending sector when it is written, as drive
vendors and smartmontools describe. These are recalled, not re-read. Syncs that lie: macOS documents that
`fsync` does not ask the drive to empty its cache and that `F_FULLFSYNC`
does (Apple's fsync(2) manual page). On Linux, a failed writeback can mark
the pages clean, so a later `fsync` succeeds with the data never stored
(LWN, "PostgreSQL's fsync() surprise", 2018). The model's lie is the first
kind, a device cache that a flush did not drain. The second is a lost write
seen through the cache. The
faults are opt-in and the defaults are honest storage, so no existing test
draws a new choice.

## Measurement contracts

`bench.Row(Context, WorkloadError)` declares callback, `fixture` and `stage` /
`settle` hook errors. Callers compose the callbacks' finite declared error
sets as `WorkloadError`; `RunError(WorkloadError)` adds named runner failures.
`run(ctx, units)` performs exactly the requested units and retains observable
results. Only the workload callback lies between the timer timestamps; setup
and teardown inside it still count.

A batch (warmup, calibration, retained and discarded samples, smoke) is
`stage(units)`, `run(units)`, `settle(units)`. The fixture's lifetime is the
workload's choice, with no default: `.row` builds it once before the row's first
batch and releases it after its last, so the batches meet one warm fixture and
`stage` puts back whatever a batch changed; `.batch` builds and releases it
around every batch, so nothing carries between batches, at the price of a cold
fixture each time. A fixture rebuilt for every calibration and warmup batch
made rows that only read their fixture measurably slower than the same code
held warm; the choice is explicit so that neither shape is a silent default.
`stage` and `settle` are told the batch's units, so a batch can stage the
inputs of all of them; the batch is bounded by `Options.max_batch`. A row that
cannot be batched sets `grow = false`: every sample is `initial` units, there is
no calibration, `Options.minimum` (the target of growth) does not apply, and a
sample under `resolution_multiple` clock ticks is `Unmeasurable`.

Setup failure stops the row or batch before any workload or teardown; each hook
owns cleanup of partial acquisitions through `errdefer`. A failed `stage` is
followed by no run and no settle. Every hook that succeeded is followed by its
counterpart exactly once, even when the workload fails, and the counterpart owns
releasing resources before returning an error. The first error is returned:
stage, then run, then settle, then teardown. No failed row emits a row of
results. Runner allocations are released on all exits. Drivers retain their
paired/interleaved base-candidate schedule; the runner never reorders
invocations or samples.

A real monotonic clock measures the workload, independently of any simulated
clock. Bounded calibration doubles the workload quantum until samples exceed the
minimum duration and clock-resolution multiple; unresolved rows return an error.
Smoke executes each selected row once without reading the clock.

JSONL samples remain in acquisition order, in nanoseconds per named unit.
Statistics use an even median and nearest-rank p99. Parsing rejects malformed,
duplicate or inconsistent rows. Comparisons reject incompatible units or
platforms and untimed smoke rows. They report median changes against the sum of
each run's greatest sample deviation, requiring at least three samples to flag
a change. That band describes observed noise, not statistical significance or a
performance pass/fail gate. Added and removed rows are reported explicitly.

Metadata identifies the commit, Zig version, OS and target CPU model; drivers
may supply a physical CPU name. Git revision and dirty status are uncached build
commands, so a rebuild after a commit cannot retain stale source provenance.

## Aegis types and the raw sites

shakedown builds on aegis, whose runtime is `std` only. The module is a test
dependency, but a consumer fetches aegis with it.

What is typed, and what each type catches:

- `TaskId` (`aegis.id.Id`) and `Sim.NodeId` (the network model's) name a task and
  a node. `Event`, `TaskReport`, `Trace.Record` and the watchdog's running-task
  slot carry them, so a task id cannot stand where a node id does, or in a count
  or a digest. Both are the `u32` they were, hashed as that number, so no trace
  hash and no conformance golden moved. `TaskId.fromRaw(0)`, `ids.outside`, is no
  task: calls from the driver. A simulation issues ids with one
  `aegis.id.Counter`, which never wraps: a run that has issued every id cannot
  start another task (`SystemResources`, which `async` answers by running the
  function at once and `concurrent` by `ConcurrencyUnavailable`).
- `Options.max_steps` is checked as an `aegis.bounded.Limit`: a finite maximum, zero
  included, never a sentinel. `Options.stack_size` and `Quarantine.Options.reuse_after`
  are byte counts (`aegis.units.Bytes`), the unit a page count is mistaken for.
- `Quarantine` keeps its tables beside their spin lock as an `aegis.Guarded`, so
  no access to them is made without the lock. A free of memory it never gave out
  stops with a message in every build; the `unreachable` it was let any build do
  anything.
- Contracts that were `std.debug.assert` are errors where the value comes from
  outside (`Sim.init` returns `InvalidSchedule` for a `pct` depth or length out of
  range; a trace window of zero is a trace that keeps nothing; a context a task
  frame cannot align is a spawn that does not happen), and `aegis.assert` where
  the caller is another part of this package (`release` of a task that has not
  ended, a free of a block the allocator does not hold).
- `Core.Start` names how a task begins, in place of a `State` of which four of
  seven values were invalid.

The raw sites that remain, each with the reason it is allowed:

- No danger there. Frame offsets and sizes are bytes of one frame, laid out in one
  function. Futex addresses and their bucket hash are addresses used as numbers.
  `steps`, `ready_seq`, `timer_seq` and `Steps` count up by one from zero.
  Virtual time is nanoseconds in an `i64`, all clocks in the same unit, every
  addition saturating by design (a sleep of the largest duration is a sleep for
  ever). std's durations and timestamps come in by aegis's clamped conversions,
  in `src/nanoseconds.zig`; the network model, also built as a module of its own
  for its benchmark, converts its own the same way. `Clock`, the watchdog and
  `isolate.zig` keep aegis's typed readings and spans; the core's clocks and
  deadlines and the network model keep the plain number.
  `FaultIo`'s key for the calling task is a `u64` of its caller's own choosing over
  any base `Io`: `Sim` hands it the task's number at one place.
  Hashing a task or node id into a trace digest or a seed (the digest of
  a new task, the network's input digests) takes its number.
- A C or OS boundary. `Quarantine` does page arithmetic on `usize` for `mmap`,
  `mprotect` and `madvise`.
- std's own contract. `Clock` and `Sim` read the futex word `std.Io` hands them with
  `@atomicLoad`: it is a `*const u32` of the caller's. `alloc.LockProbe` reads std's
  mutexes and flags, the locks of the code under test. `src/conformance.zig` uses
  `Io.Mutex`, `Io.Condition`, `Io.RwLock` and `Io.Event` because they are what it
  checks an `Io` with.
- 64 bits on a 32-bit target. std refuses an atomic of 64 bits there, so
  `src/wide.zig` holds such a value as two halves under a sequence count; elsewhere
  its cell is `aegis.Atomic`.

The package's glint configuration (`ci/preflight.json`) gates P003 (a function's
length), A001 (the internal fields of aegis's types), A004 (a bare value of theirs given
to arithmetic or a comparison) and Z026 (an error discarded) over `src` and `bench`, tests
and benchmarks included, and no site is exempt. An error that changes neither a test's
result nor its report goes to the log, scope `.shakedown`, as a warning: a line standard
error did not take (`stderr.zig`), a file of the build's cache that cannot be written or
deleted (`cache.zig`, `kept.zig`), a process of a case's that was not ended
(`isolate.zig`). The link
table is keyed by its two node ids (`net/Model.LinkKey`), a node's context is found by
its id, and a search's actor numbers are issued as tasks are spawned, none of them
reading an id's number.

The tests that guard these types are written with plain integers and without
importing aegis (`src/reference_test.zig`): an event hashed as its plain twin, task
ids against a model of the order tasks start in, the quarantine's eviction against
a model that adds spans and drops the oldest, and its addresses across threads. aegis
runs its own concurrency tests on this simulation, so a flaw shared by the two must
not be able to confirm itself.

## Build-tool boundary

A fetched dependency exposes the `shakedown-bench-compare` executable through
`Dependency.artifact`, registered with `installArtifact`, without fetching this
repository's test or CI dependencies. `ci/bench-consumer` checks that contract
with package fetching disabled. The embedded before/after JSONL files are
comparator test fixtures, not benchmark archives.

Preflight's `Config.bench` owns ReleaseFast build and untimed smoke registration.
The package supplies workload drivers and the comparison artifact; preflight
owns CI planning and build/test wiring. Timing never gates correctness. Manual
benchmark commands and comparator usage are documented in the README.

## Stateful testing and linearizability

Machine has no entropy or storage of its own: the caller supplies a Source and
optional output buffer. Model transitions are pure value snapshots, and the
driver owns real state and cleanup. Generation accepts an explicit allocator
and a declared error set; command arguments have the caller-owned arena lifetime,
including rejected draws and errors. Command spans encompass driver draws, so a
Case tape shrinks inputs and schedule choices together. Preconditions are checked
before driver calls. Explicit replay validates the entire trace before execution;
a removed prerequisite cannot become a spurious driver failure. Trace and length
limits are explicit errors, and generator rejection exhaustion is Unsatisfiable.

The concurrent-history checker borrows closed invocation/response intervals.
A response strictly before another invocation imposes precedence; equality permits
overlap. A pure model accepts or rejects each candidate response. Iterative DFS
keeps one snapshot per depth and considers candidates in input order. Only an
operation whose invocation precedes or equals the earliest remaining response can
be selected: all of its real-time predecessors must already have been placed.
This pruning preserves exactly the legal topological orderings. A bounded
open-addressed cache records fully rejected (placed set, model state) pairs.
An order-independent index fingerprint is confirmed with the exact placed set
and model equality, so collisions cannot prune a distinct state. Models may
supply `equal`; otherwise value equality uses `std.meta.eql`. Equal states must
admit identical future responses. Cache allocation is lazy at the first
backtrack, capacity fits the remaining byte budget, and a saturated or disabled
cache only costs search speed. A full accepting
ordering is a witness; complete rejection is a violation. Search, operation and
workspace limits and pending calls are unknown, never a successful truncated
proof. Cancellation is checked between candidates; all owned arrays unwind on
error, and only a successful witness transfers to the result. Model callbacks
are responsible for terminating and keeping referenced state immutable.

Fixtures independently model register reads/writes, journal append sequence and
reader cursors, and ledger visibility/revisions. A separate whole-permutation
oracle checks randomized small histories. These fixtures do not import consumers
and do not establish their adoption or correctness.

## Exhaustive search

`explore` is a stateless model checker over the `Source`: its `Chooser`
backend answers every draw, depth first along a path of choice points kept
across runs, and a run replays the path's prefix before it leaves it. The
search never owns a simulation: a `Sim` drawing from a searched source reports
what the search needs through the same source (`pick` names the actors a
schedule choice is between, `step` marks where an actor begins a step, `touch`
names what a step touched, `spawned` orders a new task after its parent), and
draws nothing else differently, so a failing run's tape replays under a plain
replaying source.

A step is an actor's run from one call's entry to the next, or to a wait: the
granularity at which the bounded schedule can switch. Its footprint is what the
simulation's calls touched in it (futex, task, group, disk, network, pipes,
process, the fault plan's counters) plus the memory its domain stands for, by
`Bounded.memory`. Reduction is Flanagan and Godefroid's: after each run, every
step's latest dependent step of another actor it does not already follow, by
vector clocks over each object's last write and reads since, is a race, and
the choice before that step must also try this step's actor (or every option,
where it could not run). Where that choice was a preemption, or no choice was
offered because the bound was spent, the actor is also tried where the racing
step's actor was last chosen without one (Coons, Musuvathi and McKinley), so the
bound hides no order. The options tried at a choice are not put to sleep for the
runs that try the others there, as the reduction has it without a bound: the
runs that began with an option had a preemption less left than one that comes
to it later, so they do not cover that one. With `.shared` memory every step in
which code of a task's own ran conflicts with every other such step, and the
reduction searches the orders of those that the full search does (a test checks
it); a step that only makes a call, as one that enters a wait and blocks, touches
what the call does.

The path's choice points keep their actors and options in pools
that grow and shrink with the path, since a point adds to them only while it is
the deepest; a run's steps, accesses and race analysis reuse their room. The
`bounded` schedule draws its preemption choices at every call's entry, keeps the
ready queue in arrival order (so a choice of 0 is the oldest), and gives each
task its own stream for `random`, so independent tasks' bytes do not depend on
their order.

## Targeted search

`check` owns the run: its `Runner` keeps a `target.Targets` while it draws its
own cases. The table holds each label, the highest score the current case
reported, and each label's best passing case (score, choices, bounds). It has
none under `explore`, a replayed tape or the fuzzer, so `Case.target` does
nothing there. `target.climb` knows nothing of `check`. It is given a starting
case and a `Probe` that replays a candidate tape and says whether the property
failed, what the climbed label scored, and what tape the replay drew. The
shrinker is built the same way, around its `Replay`.

The climb keeps one current tape and score. Each scan begins with the spans:
each span with two children or more, from the last back, has its children but
the last written again after themselves, and the first that raises the score is
kept. A list's elements are its children and its closing choice the last, so
this doubles a list in one replay, where a choice at a time grows it by one
fresh tail per replay (Hypothesis's span mutations make the same move). Then
from the last choice back, each choice tries, in each direction, a jump (to its recorded bound, or to 0). The
jump is kept when the score does not fall and the tape grows no longer. Failing
that, a step search: steps of 1 to 4, then doubling, then halving the gap, each
kept only when it raises the score. A replay's tape replaces the current one
whole, since a moved choice can change what every later draw means. After a rise
the scan starts again from the end. A climb ends when a whole scan raises
nothing, after `max_improvements` rises, at a failure, or when its budget is
spent. `check` climbs each label in turn, round after round while any label
rises. Every climb replay is a case (a pass counts toward `cases`, a discard
toward the ten-fold try limit), and the case it draws updates every label's
best, not only the one being climbed.

A candidate replays through `Source.Backend.extend`: its choices, then fresh
draws from a seed. A move that lengthens a list, or lets a task take one more
step, then meets real values rather than the zeros past a replay's end. The seed
is the case seed of the run's next index, so a check's seed fixes its climbs.
Scores are `f64`, compared exactly: a score coarser than its choice, a 64-bit
distance among them, is level across neighbouring values and stops a step
search. The jump exists because shakedown draws a yes-or-no decision as a
threshold inside a wide range (`more`, `chance`): crossing it by steps costs
some forty replays, and one jump does it.

## Sample types

`gen.any` draws a value of whatever type it is given, so what a test of generic
code covers is decided by the types it gives. `sample` holds the kinds whose
wrong handling goes unseen on ordinary types. Three of `Shuffled`'s values are
each another field's position and the fourth is past them all: code that takes a
tag's value for a position reads the wrong payload for the first three, whose
payloads differ in size and kind, and leaves its table at the fourth. `Eights`
and `Sixteens` end with a slice of aligned elements, since a layout that reserves
the room for the elements' alignment with the first element is wrong only where
there is no element and nothing after it. For the same reason `types` gives each
type on its own as well as in `All`: some faults show only at the end of a value.
`Eight` and `Sixteen` name their alignment, which `u64` and `u128` do not have on
every target, and carry padding. There are no floats, since a drawn NaN is not
equal to itself and each test would have to say what its round trip means.

Two of these kinds cannot be judged by comparing elements: a sentinel never
written, and a pointer aligned to less than its type says. `expect.equalDeep`
compares as std does and passes both, so `expect.wellFormed` looks at the memory:
an array's sentinel is read through a slice, since indexing the array itself past
its end gives the sentinel its type names. `gen.any` writes sentinels and
allocates with the pointer's own alignment, so what it draws is well formed. It
follows single pointers, each an allocation, and an optional pointer is null past
the depth at which lists are empty, so a type that recurs through one ends as a
type that recurs through a slice does.

## The state after a failed call

`everyFault`'s `check` can ask anything of a faulted run, so it could always ask
whether a failed call left its object alone and can be made again. Written by hand
in each context, the question was left out or asked of one field. A context's
`writeState` makes the sweep ask it, at every fault. The state is bytes a writer
is given: one function, where a snapshot and an equality would be two and an
allocation of the caller's to release, and a report can show where two states part.
What the context leaves out is what the call may change on its way to an error: a
capacity, a cache, a count of attempts.

The call made again is judged by `check` as a clean run, not by the state the
clean run left: a second attempt may draw another name or number, and whether that
matters is the context's to say. It catches the call that notes its work as done
before the step that failed, whose second attempt succeeds and does nothing. A run
that succeeds in spite of its fault has changed the state rightly, so only `check`
judges it, and a cancel that did not land leaves a clean run.

The object is made in `setUp`, often through `fio.allocator`, since it keeps the
allocator its calls use. So with `writeState` only the steps between the start and
the end of the clean run's `run` are faulted: not `setUp`'s, nor those `writeState`
and `check` make through an `Io` that counts them. `writeState` is called before
`run` in every run, the clean one too, so what it calls takes the same steps in
each. A context without `writeState` is swept over every step of the clean run.

## Whom a cancel cancels

A `FaultIo`'s planned cancel lands on the task that makes the call it is planned at. In
a sweep that task may be a helper the operation started for itself, and nothing cancels
such a helper but the operation: a cancel from outside goes to the task the operation
runs on. A helper that returned `Canceled` for a cancel nobody asked for told its caller
something no `Io` does, and a caller that then put the cancel back, as it should one of
its own, met std's assertion that it had one.

So in `everyFault` the task that calls `run` claims the plan's cancel. At another task's
call the call is made, and the cancel waits for the task that claimed it, as one put back
with `recancel` waits: it lands at that task's next cancelation point. The step stays
the moment the cancel is asked for, so each step still tries a different one. A task
already inside a wait is not woken: the cancel meets it at the call after. When `run`
returns first, the cancel is called off and the run is a clean one.

## A silent peer

An error, a short read and a cancel all come back to the code under test. A peer that
says nothing does not, and code that never thought of it passes every other fault. So
`everyFault` can make one, from the parts that were there: the `stall` fault, which
waits until a cancel, and the simulation's time, in which an hour's patience is read
at once and a wait nothing will end is a deadlock.

The silence is one connection's: from the faulted call on, calls like it on the same
handle stall. Stalling every read of the run would also silence the test's own server,
which often runs beside the client under the same `FaultIo`, and would fail a client
that rightly tries again on a new connection. Half an answer first is the case a
timeout on the first byte alone misses. The bound covers `run` and nothing else: it is
lifted, with the silence, before `writeState`, `check`, the call made again and
`tearDown`.

A stalled call's record is made when its stall ends, after calls that ended meanwhile
because of it: the sleep of a timeout beside the read, say. So the sweep asks the
`FaultIo` what had returned when the fault fired, and holds only that to the clean run.

It is asked for and not a default: it needs a simulation, only the caller knows how
long the call may take, and code that leaves its timeouts to its own caller is not
wrong.

## Growth

`expectGrowth` compares a function with itself on a larger input, never with a
number of milliseconds, so it is no timing threshold: the build mode and the speed
of the machine cancel out. What is left is noise, and each choice is about it.

The wall clock charges a run for its neighbours' turns, and a loaded machine then
fails linear work, so the time is the thread's own. On Linux and macOS that clock
counts nanoseconds. Windows moves it at the scheduler's tick, so there the cost is
the thread's cycle count (`os_thread.cycles`), which is exact. The two sizes are
run in turn and each keeps its least cost, so a slow spell is shared.

The bounds are whole powers and the limit stands at the geometric middle between
the bound and the next power, `multiple^d * sqrt(multiple)`. That is not an option:
nearer to either side, one of the two verdicts would have less room. It also means a
logarithm cannot be told from noise, so there is no bound that names one.

A floor of 5 ms is added to the limit, for a clock that steps and for a run that is
interrupted. Alone it would let a fast function's quadratic growth pass, since both
its costs lie under it. So `n` is doubled until `multiple^d * sqrt(multiple)` times
the small cost reaches the floor: the limit is then at most twice that, still half
the next power's cost at a multiple of 16. (At 4, the least allowed, the two meet, so
work one power past the bound is caught only once its cost is clear of the floor.)
A function still too cheap at the largest size is an error, because a pass would say
nothing. A cost already past the limit fails at once, whatever its size.

Memory is what `alloc.Counting` sees held at once during `run`, past what `setUp`
left: the bytes allocated over a run are time, and show there. It needs no
repetition, but has the same room, for a list whose capacity doubles, and a floor of
a page.

## Output in pieces

`std.Io.Writer.Discarding` counts bytes, and bytes are the same however they are cut.
`CountingWriter` counts drains, which are what a sink pays for. It is the
sink itself, not a layer over another writer: counting needs nothing behind it. The
buffer is given by the test, because it is the question: without one the counts are
the code's writes, with one they are the sink's. Keeping the bytes is
`Io.Writer.Allocating`'s work, so a test checks the text and its pieces in one run.

A drain that carries nothing is not counted: `Io.Writer.rebase` makes them to move
what is buffered, and they reach no sink. A drain whose bytes could not be kept is not
counted either, so the counts and the bytes kept always agree. A file sent through the
writer is read into its buffer, as std does for any writer without a `sendFile`.

## Readers

A reader implements up to four functions and std builds every other over them, so the
check calls those: they are what the reader's users call, and what they need of an
implementation is written in their code. Every expectation is taken from
`Io/Reader.zig`, its comments first and its code where they are silent. An end asked
for again is an end, because `Reader.readVec` drops one that follows bytes and relies
on the next call to repeat it. A refused byte is not read, because
`peekDelimiterInclusive` tells a full buffer from an ended stream by offering a byte
to `Writer.failing`.

Two answers are allowed at one place. When exactly a buffer's bytes are left and hold
no delimiter, `Reader.fixed` says the stream ended, and std's network reader, which
asks its writer for room before it reads, says the buffer is full. A test of either
alone would refuse one of std's own. `discard` that meets the end behind buffered
bytes gives an error and loses their count, so the check counts them itself.

std asserts a reader's limits and loops while one gives nothing. Both would end a
test without saying what was wrong, so the check puts its own functions between std's
and the reader's: a call past its limit, a refused byte counted, and a million calls
in a row that gave nothing each become the finding, and the call under way fails. The
reader's own functions are back in place while one of them runs, because a reader may
call itself through its interface.

A reader that ignores its writer and only fills its own buffer
(`std.testing.ReaderIndirect`) has no answer to the refused byte: std's delimiter
functions wait for ever on one whose buffer is full. The check reports that, since a
user of the reader would hang there. `reserved` says that the buffer's last bytes are
not to be asked for, which is also what a decompressor needs, whose `rebase` asserts
that nobody asks for its window.

## Points to reach

A property can pass without testing what it was written for: the retry
never ran, the partition never met a write. `CheckOptions.reach` names the
points a run must reach and `Case.reached` marks one. The table lives in the
`Runner`, as the targets do, so nothing outlives the run: per label, whether
the current case reached it and whether a passing case has. A case's marks
count once it passes; a discarded case is not a case, and a failing one ends
the run anyway. Marking draws nothing, so the tape of a case and its
shrinking are the same with points or without them. Once every case has
passed, `check` and `explore` fail with `error.PropertyFailed`, the report
(or `CheckReport`, its `err` `error.Unreached` and its tape empty) naming the
points no case reached. Under `explore` a point counts in any run, so the
search proves a point reachable within its bounds, or, complete, that no run
within them reaches it.

The points are declared in the options rather than registered by their first
mark (Antithesis's `sometimes(condition, label)`): a point whose code never
runs would never be registered, and that is the case this exists for. A mark
of a label the options do not name is not kept, so a helper shared by several
properties may mark points only some of them ask for. The opposite, a point
that must never be reached, needs nothing new: the body returns an error, or a
simulated task does and the run ends `failed`.

## Clocks per node

The simulation keeps one set of clocks, and they drive everything physical:
timers, latencies, `max_time`, `Sim.now`. A node made with `Sim.node` reads
them through a skew kept on its own context (a simulated process on the node
reads its node's): its reading of a clock is the simulation's, plus an offset
per clock, plus `drift_ppm` millionths of the time since the node was made.
Node zero, the test's, keeps the simulation's time, so there is one reference
a test can trust. A skew of zeros is the identity, computed as such, and draws
nothing: a simulation whose options ask for no skew, no steps and no lateness
makes the tapes and traces it made before, and the determinism golden holds.

A timeout is read on the clock of the node whose call waits, and kept, as
before, in the timer queue of its clock kind, at the simulation's reading
where the node's clock reaches the deadline. The skewed time since the node
was made is floor(e × (10^6 + drift) / 10^6) of the simulation's e, so that
reading is an exact ceiling and no search is needed; and since the drift is an
`i20`, the rate stays above zero and a node's clocks never run backwards. A
jump (`Node.stepReal`, `Node.suspendFor`, or a drawn step) changes the node's
offsets, then moves each timer waiting on that node's jumped clocks to where
the new skew reaches the reading it waits for, firing those already reached.
Only the wall clock steps back; `suspendFor` refuses a negative span, and the
monotonic offsets change only forward. A report of a sleeping task gives its
deadline on its node's clock.

What is drawn is drawn from the run's source and is on its tape: a `.drawn`
skew when the node is made (each offset and the drift a choice, 0 the
simplest, then 1, -1, 2, -2, so a shrunk case has the smallest skew that still
fails), a wall-clock step at a read of `.real` by `step_per_million`, and a
timer's lateness when its deadline is computed (`Options.clock.late`, the same
for every node, never for a task of `Sim.at`). The alternative of a lateness
per node was left out: lateness is the load of the machine running the test,
not a property of one simulated machine. The test's own setup writes to a
node's disk (`Fs.write`) stamp the simulation's time; a task's file calls
stamp its node's.

## Liveness after faults heal

`Sim.settle` is the pattern TigerBeetle's liveness mode makes of a run:
faults for a while, then none, then progress within a bound. It ends the
faults it owns: every partition and hold of the network, the fault plan,
which it empties, the nodes' drawn wall-clock steps, and every disk's drawn
storage faults, whose rates it sets to 0. What a fault left behind stays (a stalled call, a node
killed or crashed, a damaged disk: rotten or unreadable sectors, a lost
write's bytes), as it would on a real system, and the
links keep their latency and loss, which are the network the test chose. The
run then goes on in a drive mode of its own, `settle`: one step at a time,
as `step` takes them, but never moving time past the bound, as `runUntil`
does not. Between steps the driver asks whether the property holds: every
task ended, or the test's `Progress`, a predicate recovered from the test's
state by `@fieldParentPtr` as a `Hook` is. What is due at the bound itself
runs before the verdict, so a bound of ten seconds admits a timer of ten.

A property that does not hold by the bound is `stalled`, with a report of
every task still alive, gathered as a deadlock's is: the driver switches to
each waiting task, which captures its own stack. A ready task is reported
without one, since switching to it would run it. The run is paused, not
ended: a test may drive it further, or settle again with a longer bound. A
run that ends first is `ended` with its outcome, a deadlock's reports
included. The result is data, as `Outcome` is, and formats as a report a
`check` body keeps as a note before returning its error, so a failing case
shrinks and replays like any other: the faults it drew before the settle are
on its tape.

## Simulated processes

The process model (`sim/programs/Model.zig`) sits below the core and knows no
task: programs by name, process records (id, node, streams, image, environment,
heap, arena, working directory, exit) and the pipes. The core owns the tasks,
so it ends a process: `Core.endProcess` drops every task the process has but the
running one (`Core.drop`: out of the run queue, the futex queue and the timers,
never resumed, nothing unwound), and gives back what the process owned. Every
handle the disk, the network and the pipes issue records the process that
opened it (0 for the test's own), so an end closes exactly the process's own,
locks included. A handle a process was given (`StdIo.file`, `.inherit`) is a
copy of its own (`Pipes.dup`, `fs/Model.dup`); copies of a file's handle are of
one `opened` handle, whose offset and lock they share.

A task's `io_context` names the namespace of the call it makes: node, process
and, through the process, its working directory. File slots whose first
argument is a file pass through `programs/calls.fileSlot`, which turns a
simulated process's standard handles into its streams and answers pipe ends as a
pipe does; everything else reaches the file system unchanged, so traces of code
that spawns nothing are what they were. A pipe operation that would wait
returns null and the caller waits on the stream readiness every socket and pipe
change wakes. `processReplace` starts the new image on a fresh task and retires
the caller (`Core.retire`), so no task ever returns into a replaced image.
Namespaces of processes live in the core's `keep` arena until the simulation
ends: a task's last call may still name one after its process was reaped.

A process is a memory domain of its own by contract: it shares no memory with
its parent but through its streams, files, sockets and exit status, as a real
process cannot.

## Collections, ranges and one field of many

The generators of collections take functions of the test's own for their parts.
Such a function is `fn (*Source) T` or `fn (*Source, Allocator) !T`: one shape
of call for an element that allocates and one that does not, so a list of lists
needs no second family. `slice` stays as it was; `sliceAlloc` is the list whose
elements allocate.

A list of distinct values and a map draw each element in a span with the choice
to draw it, as every list does, and leave out an element whose key is there
already. Distinctness is therefore made as the tape is read and not checked
after it: a shrunk, edited or fuzzed tape gives distinct keys as a fresh one
does. A run of a hundred repeats ends the list, and is `error.Unsatisfiable`
when the list is still shorter than its least length.

A permutation is a Fisher-Yates shuffle whose choices are how far each place
reaches, so any tape gives a permutation and zeros give the order the items came
in. A subset is a choice an item, kept in order, zeros the empty one. A float in
a range is a whole number of steps from the value the range shrinks toward,
halved some number of times, as `float` is, the range's two ends among its edges.

`anyWith` is `any` for a struct with some fields drawn by the test's functions,
named in a struct literal: `anyWith(s, User, gpa, .{ .age = age })`. The rest of
the fields stay `any`'s, so a type that gains a field needs no change in its
tests. A name that is no field does not compile.

## Text from a pattern

`Pattern` is a small part of the usual regular expressions, read at compile
time: characters and escapes, classes, groups, `|`, and counted repeats. `*` and
`+` stand for at most 64, so every pattern has a longest text, and one whose
longest is past 4096 bytes does not compile. There are no anchors, no
lookaround, no back-references and no flags: a pattern is for writing text down
and finding it again, not for parsing.

Drawing walks the pattern, a choice for each alternative, repeat and class, and
the first alternative, the fewest repeats and the first character a class names
are the simplest. A negated class and `.` draw printable ASCII and match
any character but a line's end. Matching steps a set of reached positions through
the same tree, so it never backtracks: its work is bounded by the pattern's size
times its longest text, whatever the input. One type serves both, since a test
that draws an id in a shape and a snapshot that allows an id in that shape say
the same thing. Patterns are constants of a test, so a wrong one is a compile
error that names its column and no error at run time.

Text from an alphabet of the caller's own is `stringOf`, a list of characters of
a UTF-8 string, the first simplest.

## Invariants of a stateful run

A driver that declares `invariant(driver, io, state)` has it run before the
first command and after every command whose postcondition held, with the model's
state then. It is the driver's and not the model's because it looks at the real
system, and it is found by its name because a driver without one pays nothing
and changes nothing.

## A partition in one direction

The network model keeps a link in each direction already, so
`Net.partitionOneWay(from, to)` cuts one of the two: what `from` sends is lost
as in a partition, and what `to` sends arrives. `heal` ends it. A stream needs
both directions in what TCP needs both for: a connect across the cut times out,
as its answer or its asking is lost. Bytes sent the open way arrive; the model
sends no acknowledgements, so the sender is not timed out for the want of them.

## A failing case kept

With `CheckOptions.src`, the test's `@src()`, `check` writes a failure's minimal
tape to `.zig-cache/shakedown/failing/`, one file a property, and the next run
tries the tapes there first, then `.regressions`, then fresh cases. It is the text of `.regressions`,
`SHAKEDOWN_TAPE` and `Tape.format`, so a kept tape becomes a committed one by
being pasted. The cache is this machine's, and what is worth keeping for others
is committed by a person: `check` never writes into a source tree.

The place is an option because nothing else names a property: a type's name does
not say its file, and two properties that share a file would try each other's
tapes. A property without it runs exactly the cases it ran before. A tape
that passes stays, one case of cost, until newer ones push it out at sixteen;
nothing can tell a mended property from one whose failure needs a machine under
load. A line that is no tape is left out. A cache that cannot be read or written
costs the kept cases and never the run. The files are replaced whole, by a
rename, so two test programs of one package never read half of one.

## A case that ends its process

A panic, a fault and a loop without an end take the process with them, so to
shrink one the cases must run in another. `CheckOptions.isolate` does it.

**How a test program starts itself again.** The program at
`std.process.executablePathAlloc` is started with `--listen=-` and the run's
`--seed`, the protocol `zig build` itself speaks with a test program
(`std.zig.Server`): it is asked for its tests' names, then to run the one that
`src` names. The test runs from its start in the child, comes to the same
`check`, and finds in its environment (`SHAKEDOWN_ISOLATED`) the file it shares
with its parent. This needs nothing of the package's build, no second
executable, and works under every test runner that speaks Zig's protocol, on
Linux, macOS, FreeBSD and Windows alike. The child never starts another.

**What the two share** is a mapped file: the request, the outcome, and the
storage of the case's `Source`. A draw writes where the parent can read it, so
however the case ends its process, by a panic, a signal or the parent's kill, the
tape is there, and a draw costs what it did. Only a draw writes there: storage
taken from an allocator would be filled with undefined bytes when it is given and
again when it is let go, in a safe build, and the parent would read those as the
tape. The first request is all of the run's cases, in one child, at the speed they
have without `isolate`; only a case that ends the process costs a new one. The
parent shrinks: each replay is a request to the child, or to a new one after a
death. Once `shrink_for` is over the shrinker stops where it is, with the least
tape it has.

**The same failure** is the same error; or the same way of ending (the exit
code or the signal) with the same panic message, the words that hold a digit left out
since a length or an address in it changes as the case shrinks; or a hang.

**A hang is told by a limit the caller gives**, `Isolation.limit`, and has no
default: only the test's author knows a slow case from a stuck one. It is one
case's time on the monotonic clock. The parent watches a counter that each case
raises, and kills the child when one stays past the limit. A case that has begun
to panic is given longer: printing a trace can take more than a case may.

**Nothing is left waiting or behind.** Every wait of the parent has an end. On
POSIX the child leads a process group of its own and the group is killed with
SIGKILL and the child reaped, so what a case started dies too, unless it left the
group; on Windows the child alone is ended. A parent that dies first closes the
child's standard input, which ends it between requests, and a thread of the
child ends it when a case has run for longer than a parent would let it. A test
runner may itself keep the tests in one more process and take its ending, so
after a kill the parent also waits, two seconds at most, for the child's output to
end: until then something may still write to the file they share. The child itself is
then waited for as long as `Isolation.start` at most: the system may hold a killed
process, and std's wait has no end. A cancel waits for both.

**An answer stands whatever the test does next.** `check` returns nothing in the
child, so the test may fail, panic or hang after it there. Once the request is
answered none of that is the property's: the parent takes the answer and ends
the child. The child ends what it says to standard error with a line of its own,
written before the answer; the report is what stands before that line, and the
parent waits for it, two seconds at most, where a runner forwards the output of
the tests and is still to do so.

**Where it cannot be done** the cases run in this process as without the
option, and a panic prints its tape as it always has: a system without processes,
a build without threads, a compiler back end whose test runner has no server mode,
and the fuzzer, which has processes of its own. A child that starts and never
comes to the property (a test that changes from run to run, `@src()` of a helper
that is no test) fails the run as `error.Unisolated` with what the child wrote:
a check that silently did not check would be worse.

What the body writes to its context is written in the child, and the test does
not see it.

## Snapshots

A snapshot is a value printed once, looked at, kept, and compared from then on.

**It is kept in the source**, as an argument of the call: a string literal, or
`@embedFile` of a file beside the test for a long one. The expected value is then
an ordinary value of the program: the build sees when it changes, the test runs
where no source tree is, it is reviewed beside the code it tests, and there is no
name to choose, no directory of files to go stale.

**It is accepted by a program and never by a test.** A comparison that fails
fails the test, and shows the difference; it also writes what it got to
`.zig-cache/shakedown/snapshots/`, one file for each place in the source, so
tests that run at once write different files. `shakedown-snapshots` lists what
waits with each difference, and with `--accept` edits the literal, or the file
the call embeds. It checks first that the call still stands at that place with
the value the test compared, and otherwise says so and leaves the source alone. No
environment variable makes a test accept what it got, and where `CI` is set tests
write nothing down and `--accept` is refused.

**The difference** is by lines, the longest common ones kept, with their
numbers and three lines around each change; control characters are printed as
escapes, so two lines that differ only there look different. Two texts too large
to align are shown as one block replaced by another.

**What may vary is stated**: `Options.vary` names parts, each an exact text the
test knows (a temporary directory, an id it made) or a `Pattern`, and what
matches is compared and kept as `[name]`. Nothing is guessed: a rule that finds
times by itself also finds the one the test was about.

**Systems do not differ.** A line ends in LF or CRLF alike unless `exact` asks,
since a checkout may turn one into the other, and `Options.paths` compares `\` as
`/`. A value is printed as ZON by std, whose text is the same everywhere.

## Shares of the cases

`CheckOptions.shares` holds labels, each with the least percentage of passing
cases that must have been `reached` under it: the same mark as `reach`, counted
instead of asked once. A property whose generator turned out to give empty lists
nine times in ten fails, naming the share. A share is compared as counted, with
no allowance for luck, so one is set well below what the generator gives; a least
of 0 only counts. Only fresh cases are counted: a kept tape, a regression or a
climb's replay says nothing of what the generator gives. The table is the report
of a share that is too small, and `SHAKEDOWN_SHARES=1` prints it for a run that
passes.

## Several failures in one run

`CheckOptions.max_failures` lets a run go on past a failure: fresh cases that
fail as one already found are passed over, and one that fails otherwise is shrunk
and reported too, held to the same failure while it shrinks. Two failures are one when they return the same error from the
same place, the first address of the error's trace; a build without traces tells
them by the error. The first is the report, and the others are in its `more`.

## Commands at once

`Machine.concurrently` draws commands and starts them as tasks of one `Io`, each
branch a task that runs its own in order, and gives the history of what was
called and answered to `linearizable.check` under the same model: the response
of each must be one that some order of the commands, true to which ended before
which began, gives. It draws no schedule. In a simulation under `check` each case
is one order from its seed, whose tasks overlap where one waits or where
`yield_per_million` has it yield. `replayConcurrently` takes the commands from the
test: under `explore`, where a drawn command would be one more thing to search, it
runs them in every order within the bound. A command some order of the others does not
allow would be run against its precondition, so one is drawn only when every
order allows them all, which is looked at over the states the orders can be in
and not order by order. Several orders may explain what was answered and leave
different states, so nothing is asked of the machine afterwards.

## Histories by key, and calls without an answer

A history over many independent keys is as hard to order as all of them
together, and is linearizable exactly when each key's part is (Herlihy and Wing).
A model that declares `key(input)` has each part searched by itself, the limits
on operations and memory holding for each part, the steps for all.
The witness joins the parts' orders by the earliest time each operation can have
taken effect.

A call that never answered, its client gone or its wait over, may have taken
effect at any time after it began, or never. A model that declares
`unanswered(state, input)`, the state after it for whatever answer, has such calls
placed or left out by the search; one that does not gets `unknown` for them as
before, since only the model knows what a call without an answer can have done.

## Control data on datagrams

`std.Io` carries control data already: a sender's `OutgoingMessage.control`, a
receiver's `IncomingMessage.control`. So the simulation adds no call for it and speaks
the form the program is built for, Linux's, the Darwin systems' or a BSD's: code that
writes an ECN mark for `sendmsg` and reads one from `recvmsg` is tested as it is, its
parsing included. A form of the simulation's own would test another program. The bytes are
read as a kernel reads them. What a kernel refuses is `Unexpected`, as std reports it, and
a message the simulation has no answer for ends the run, named, where passing over it would
test a program that thinks it was heard. On Windows std's `Io` sends no control data and
receives none, and neither does the simulation there.

The BSDs differ among themselves, and a program meets each as it is. FreeBSD and DragonFly
take one byte for an IPv4 traffic class where Linux and Darwin take an `int`, and a source
address only on a socket bound to none (DragonFly also the bound one). NetBSD refuses an
IPv4 class and OpenBSD passes over it, and neither tells a receiver one, so `set` answers
`OptionUnsupported` for an IPv4 socket there. On a system whose form the simulation does
not know, every option that tells a receiver something is `OptionUnsupported`, and a send
with control data ends the run: the datagram would go unmarked and from another address
than the program named, and the run would pass.

What a receiver is told it has to ask for, and `std.Io` has no call for that: a program
calls `setsockopt` on the handle. A simulated handle is no descriptor, so that call
cannot be made and nothing can see it tried. The place for it was there:
`Sim.socketsOf(io)`, which a seam with raw socket calls asks already for a connect from
a bound port. `set` takes one option and answers for that one, as `setsockopt` does,
because a program turns on what its system has and goes on without the rest. A link that
told every receiver everything would pass the program that forgot to ask.

A segment size cuts the buffer into datagrams before the link, so each is lost,
delayed, doubled and marked by itself, as each is on a wire; they take packets for all
or are not sent. A receiver that asked for segments has them put together as they come,
behind the last one it has not read, by the kernel's rules and no draw: a coalescing
that came by chance would be a second source of what a slow reader already shows.

The trace holds what a sender attached and not its bytes, whose padding a program may
leave unset.

## A link that fills

Congestion control reads a network by what it does under load: datagrams come later,
then some are lost or marked. A link had a rate and an endless queue, so a sender that
never slowed down saw only delay. `Link.queue` bounds what waits for the rate and drops
what comes after it is full, as a router with a plain queue does. `Link.congestion` marks
by a threshold on the same queue, or by a chance. The threshold is the queue's length as
the datagram comes, with no average and no draw, so a test can work out by hand which one
is marked; the chance is for code that must bear a mark anywhere.

A datagram whose sender takes no marks is dropped where another is marked, as RFC 3168
has it: a link that let it through unmarked would tell nobody. What a network does to
the marks on its way is another matter, `Link.marks`, applied last, so a link can mark a
datagram and wipe the mark: the network for which a sender has to count its marks.

Streams share the rate and take room in the queue, and none of their packets is dropped
or marked. The model has no congestion window for a stream to close, and loses a stream's
packet as a delay already.

## The largest packet

A program that searches for the largest datagram a path carries needs a path that has
one. `Link.mtu` is that, in the bytes of an IP packet, the number such a program and its
tests are written with. Fragments are not modeled one by one: a datagram that may be
fragmented arrives whole, at the one delay and loss it draws. One that may not is lost
in silence by default, which is the case a program gets wrong, or refused at the send,
which is what its own system answers once it knows. The refusal comes for an address a
node has, whether or not a socket is bound there, as the kernel's does.

## Addresses that change

A protocol that survives a new address, a new port or a changed network has to be shown
one in the middle of a run. `Net.move` gives a node other addresses and leaves its sockets
open, as a kernel does: a socket bound to every address speaks from the new one, and one
bound to an address the node no longer has can send nothing. `Net.changePorts` is the
router in front of a node, which the node cannot see: its sockets keep the ports they
bound, and other nodes meet new ones. The router is no node with rules of its own, only
the ports it keeps, which is all that a peer can tell of it.

A datagram is delivered by where it was sent, asked again as it arrives. So one that was
on its way when the address changed is lost, without a second list of what to lose. A
connection is its two addresses, so one of them gone leaves both ends open and nothing
passing: that is a partition nobody heals, and it expires as one. Nobody is told, since
no packet could tell them; code that must notice does so by a timeout of its own, or by
its ends' after a minute.

The new port is the next free one and no draw, as the port of any socket is here.

## Why these choices

- **One simulated `Io`, `Sim`.** Time moves only when the test or the simulator says so, and when no task can
  run it advances to the next timer. Files, the network, programs, the scheduler and the fault plan are parts of
  that one `Io`, all state is the `Sim` value's (no globals), and every decision is seeded.
- **Layers on one primitive.** `Layer` overrides some vtable slots and forwards the rest. `Clock` and a node's
  routing are built on it, and it is the one way a test builds an `Io` double. `FaultIo` wraps every slot and
  `Sim` answers every slot, so each is a whole table; the disk, the network and the programs are parts of `Sim`,
  their slots in the `calls.zig` beside each model. A new capability is a new layer or option, never a changed
  signature.
- **One entropy source.** Property inputs, schedule choices, latency, chance faults and crash outcomes all draw
  from one `Source`, recorded as a choice tape, so shrinking an input, a fault plan and a schedule is one
  algorithm on one tape. A `Source` can be backed by `std.testing.Smith`, so one property runs as seeded cases
  under `zig build test` and coverage-guided under `--fuzz`, and a fuzzer's crash prints as a tape the test then
  shrinks.
- **A simulation's memory lies at one address in every run.** Code under test may key a map by pointer, so
  addresses decide an order, and a seed that did not repeat them would not repeat the run. `Sim.allocator()`
  hands out one region, asked for at a fixed address that lies clear of heaps and mappings, on 32-bit systems
  as well, and the same allocations and frees give the same addresses. Where the address is taken, by a second
  simulation alive at once, the region goes elsewhere and such a map may iterate in another order. A trace's
  hash takes lengths as 64 bits on every target, so a seed has one hash on all of them.
- **Fibers where shuttle can switch, baton-passing threads elsewhere**, with the same trace for the same seed on
  both executors (tested). shuttle switches on x86_64, aarch64 and riscv64, Windows included; a switch between
  threads takes about 100 times as long.
- **Strict by default**: `async_start = .any` (a task may run inline or start, never defer; only
  `Group.async` under `.deferred` defers, as std promises) and spurious wakes at 1%. A ported test that assumes
  an order std does not promise fails, and is fixed as the bug it is, never by loosening the defaults.
- **Test-only.** A package takes shakedown as a dev dependency with bay, or a lazy one without, and preflight's
  production-graph check fails a production import. shakedown allocates through an explicit `gpa`, and `Sim`'s steady step loop
  allocates nothing (a counting test).
- **A package whose raw calls bypass `Io` keeps a seam** (airlock's `src/seam.zig`): one function-pointer compare
  in production, a `Layer` over `FaultIo` in its tests, so its calls and the `Io`'s share one step sequence and
  `everyFault` covers both.

## Where systems differ

A call that does one thing on Linux and another on macOS or Windows is answered by a draw where the seed can show
both, so code that holds on one alone fails some seed; the draw is in the call's record, but for a call that waits after
it, whose record has what was drawn since. The simplest choice, 0, is the answer such code expects.

- `Dir.createFile` with `lock` and `truncate`, on a file whose lock another holds: as Linux and Windows have it, which
  truncate as they open and lock in a second call, the file is emptied under the holder, though the create then waits
  or fails with `WouldBlock`; as macOS and the BSDs have it, which open and lock in one call, it is emptied once the
  lock is had.
- `std.process.replace` with `cwd`: taken or not (std changes to it on macOS alone).

Some answers follow one system alone, the stricter, so code that holds here holds on the others:

- A port held by a connection, the listener that accepted it closed since, is not listened on again unless both share
  it (`reuse_address`), as on Linux, macOS and the BSDs. Windows lets it be.
- A connection that was reset or timed out gives its port back before its owner closes it, unless the program named the
  port it connects from: that one is held until the close, as on Linux. macOS and FreeBSD give it back too.

## What a simulated `Io` cannot reach

`std.Thread.spawn` (it runs outside the simulation, in real time: such tests move to `io.concurrent`); spin
loops on atomics (a livelock the watchdog names; the fix is an `Io.Event`); raw syscalls (they run for real:
the seam above); memory-model reorderings and preemption between `Io` points (TSan and loom's domain;
`yield_per_million` adds preemption at every `Io` call); and addresses (`expectDeterministic` catches
pointer-keyed iteration). Everything that goes through the 0.17 `Io.VTable` is simulated.

Out of scope: running real executables inside a simulation (nondeterministic), memory-model checking, black-box
fault tools (FUSE, proxies, dm-flakey: they act on other processes), mock-expectation frameworks and HTTP
mocking (a real server runs on `Sim.Net`), coverage and mutation testing, the test runner and its timeouts
(preflight's; `isolate` holds one property's cases to a limit, not tests), and a simulation across processes.
