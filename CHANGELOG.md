# Changelog

All notable changes to this project are documented here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and this project
adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

## [0.11.2] - 2027-01-01

### Added

- Simulated datagrams carry control data in the forms of FreeBSD, DragonFly, NetBSD and OpenBSD, each with what its kernel takes and refuses.

### Fixed

- `Sim.Sockets.set` answers `OptionUnsupported` for `dont_fragment` on an IPv4 socket where the system has no such option: DragonFly, NetBSD and OpenBSD.

## [0.11.1] - 2027-01-01

### Added

- Simulated datagrams carry control data, in the target system's own form on Linux and macOS: a sender's traffic class with its ECN mark, source address and, on Linux, segment size, which cuts one buffer into many. A receiver is told the mark, the local address, the time of arrival and the size of segments gathered in one buffer.
- `Sim.Net.Link.queue` bounds what waits for a link's bandwidth and drops a datagram that finds no room; `Link.congestion` marks datagrams with ECN, by chance or by the queue's length; `Link.marks` clears, swaps or falsifies marks.
- `Sim.Net.Link.mtu` is the largest packet a link carries. A longer datagram that may not be fragmented is swallowed, or refused with `MessageOversize`, as `Link.too_big` says.
- `Sim.Net.move` gives a node other addresses while its sockets stay open, and `Sim.Net.changePorts` new ports before a router, as other nodes see them.
- `Sim.Sockets.set` sets an option (`Sim.Sockets.Option`) of a simulated datagram socket, where a program calls `setsockopt`.
- `lint_rules` for glint: `SD001`, a ban on by default, names `std.testing.fuzz` and its answer, `check`. glint applies it outside test code.

### Changed

- Developed on preflight 0.28.1.

### Fixed

- A failure's report says that the next run tries its case first only when the case was kept. It said so also where `.zig-cache` could not be written; the log now says why nothing was kept, and a leak's report says when its case was.
- A cancel that reaches `check` while it keeps a failing case, ends a case's process or reads what that process wrote waits until that is done. It could lose the cases kept before, or the end of the report.
- Under `CheckOptions.isolate`, a case's process that was killed and does not end is waited for as long as `Isolation.start` at most, and then left with a warning. The wait had no end.
- What shakedown could not write to standard error, delete from `.zig-cache` or end of a case's processes is a warning in the log, scope `.shakedown`. It was dropped.
- Under `CheckOptions.isolate`, a label of `Case.target` too long for the report's first line ends in `...` there.
- `FaultIo.count` counts a call once the plan has decided its fault. It counted first, so a test that waited for a count and then had another task make the same call could see the fault fall on that one.
- `everyFault`'s cancel lands on the task that calls the context's `run`, never on a helper that task started. A cancel tried at a helper's call waits for the task's next cancelation point, and is called off when `run` returns first, which `check` sees as a clean run. It landed on the helper, whose caller was told of a cancel it never had, and a `recancel` there panicked.

## [0.11.0] - 2026-12-29

### Added

- `Machine.concurrently` draws commands, runs them at once in several tasks and fails with `error.NotLinearizable` when no order of them explains their responses; `Machine.replayConcurrently` runs commands given, for `explore` to run in every schedule.
- `linearizable.check` orders each key's part of a history by itself for a model that declares `key(input)`, and places or leaves out operations that never answered for one that declares `unanswered(state, input)`.
- `CheckOptions.shares` (`Share`): the least percentage of passing cases that must reach a label of `Case.reached`; a smaller one fails the run as `error.ShareTooSmall`, and `SHAKEDOWN_SHARES=1` prints them for a run that passes.
- `CheckOptions.max_failures` lets a run go on past a failure and report several distinct ones, the others in `CheckReport.more`.
- `snapshot.value` and `snapshot.text` compare what a test printed with a value kept in its source, a literal or an embedded file, and show what changed by lines. `snapshot.Options` states what may vary. The program `shakedown-snapshots` lists what changed and, with `--accept`, writes it in the source; a test never does.
- `CheckOptions.isolate` (`Isolation`) runs a property's cases in a process of their own, the test program started again: a case that panics, faults or runs past a limit fails as `error.Crashed` or `error.Hung` and is shrunk, and `shakedown-fuzz` writes such a crash's minimal tape.
- `CheckOptions.src`, the test's `@src()`: a failure's minimal tape is kept in `.zig-cache/shakedown/failing`, and the next run tries it first.
- A `Machine` driver that declares `invariant(driver, io, state)` has it called before the first command and after each whose postcondition held.
- `Sim.Net.partitionOneWay` cuts what some nodes send to others and leaves what they send back.
- `gen.pattern` draws text of a shape, and `Pattern` matches it: characters, classes, groups, alternatives and bounded repeats, read at compile time, matched without backtracking.
- `gen.sliceAlloc`, a list whose elements allocate; `gen.distinct` and `gen.map`, whose values and keys stay distinct however a tape is shrunk; `gen.shuffle`, `gen.subset`, `gen.floatRange`, `gen.stringOf` (text in an alphabet of the caller's), and `gen.anyWith`, `gen.any` with some fields drawn by the test's own functions.

### Changed

- Pins aegis 0.7.0 and shuttle 0.8.0.

### Fixed

- A simulation awaits an `Io.Group` that was awaited on another Io before. It took what that Io had left in the empty group for members, and ended as a deadlock.
- A shrinker that has made its `max_shrink_runs` replays stops there. It went on making the candidates it had left, each a copy of the tape, and tried none: minutes for a tape of many thousand choices.

## [0.10.1] - 2026-12-27

### Changed

- The README opens its usage with a short whole program, `examples/quickstart.zig`, which the tests run.

### Fixed

- On a 32-bit system a simulation's `allocator()` lays memory out the same way in every run of a seed, as on a 64-bit one: its region asks for a fixed address there too, so maps keyed by pointer iterate alike and `expectDeterministic` holds for them. Where the address is taken the region goes elsewhere, as before.
- A file call's lengths count in a trace's hash as 64 bits on every target. On a 32-bit system a seed that writes files had another hash than on a 64-bit one; hashes taken on 64-bit systems stay.

## [0.10.0] - 2026-12-25

### Breaking

- `Sim.Net.link`'s error set has `NetworkUnreachable`, as every call of the simulated network shares one set. `link` does not return it; a `switch` over its errors with no `else` needs the case.

### Removed

- `Exploration.redundant`: no run is cut short as a repeat any more.
- `Sim.Fs.ImageDigests`: a file's image keeps its own digest, so `Sim.Fs.Snapshot.digest` takes no argument, and `Sim.Fs.Snapshot.digestAs` the contents alone. With it go `Sim.Fs.ImageDigests.init`, `Sim.Fs.ImageDigests.of`, `Sim.Fs.ImageDigests.deinit` and its fields, `Sim.Fs.ImageDigests.gpa` and `Sim.Fs.ImageDigests.held`.

### Changed

- Pins aegis 0.6.0 and shuttle 0.7.0.
- On a simulated disk, iterating `Dir.cwd()` itself fails with `AccessDenied`, as any directory opened without `iterate` does. std calls it illegal, and Linux has no listing for it; it listed the root, whatever the process's working directory was. Open `"."` with `.iterate = true`.

### Fixed

- `FaultIo` counts and decides an operation tried again after `Io.operateTimeout` or `Socket.receiveTimeout` ran out of time. std leaves the batch of such a call uncanceled and makes the next in its place, which was taken for the same one: a stall planned for the first receive silenced every later one, and a fault planned for the second never came.
- A cancel planned on a batched operation is in the trace, and in what `everyFault` tells `check`, only where it landed. Under blocked protection it was recorded though the read was made.
- `FaultIo` over std's `Io.Threaded` on Windows takes `Batch.awaitConcurrent`'s and `Io.operateTimeout`'s `ConcurrencyUnavailable` as it comes: the operation std gave up on is unused, those after it stay submitted. A safe build panicked on a union field that was not active.
- `fail_after` on `batchAwaitAsync` and `batchAwaitConcurrent` is made: the await returns the error, and what completed is there for `next`. It was accepted and recorded, and the await succeeded.
- `Clock`: a wake that comes as a timed futex wait returns `Canceled` goes to the next waiter. For a moment after the canceled wait had looked for one it could still be given to it, and was lost.
- `everyFault` on a simulation holds a run to the calls it began, not only to those that returned. A process killed in a call, as code that starts one does when it fails, or killed in the clean run alone, was called `Nondeterministic`; its call is counted in `EveryFaultReport.excused`. No fault is tried at a call that never returned in the clean run, and `EveryFaultReport.untried` counts those.
- `everyFault` tries every fault at a step, however many `errors`, `lost_answers` and `faultsFor` name. Those past the thirty-second were left out, with the cancel and the short transfers, and nothing said so.
- `everyCrash` takes the point after `run` returned for the last one where a process was killed in a call too. It took an earlier one, so a constant `promised` could hide a sync that is missing.
- `everyCrash` fills `diagnostics` when `setUp` or the run itself fails, with the error and the trace; a run that deadlocked, ran out of time or was ended otherwise is named as `everyFault` names it, and so is a recovery, which was `error.CheckFailed`.
- `alloc.Quarantine` with `reuse_after` keeps an entry for each block it holds, not for each block ever freed: a soak run's memory grew by 24 bytes a free.
- `alloc.Quarantine` and `Sim.allocator` give a freed block's pages back on FreeBSD, NetBSD, OpenBSD, DragonFly and illumos too, where they kept their contents, in memory or in swap, until `deinit`.
- `explore` with shared memory, the default, tries the choices below every order its preemption bound allows. A task that had been tried first at a choice was taken for searched when it came later, which a step that only blocks does not undo, so those runs were cut short of their choices and the search was called complete. A search may make more runs than it did.
- `explore` returns `Nondeterministic` for a run that ends before the choice it was made to change, and for one offered another number of alternatives at a choice of more than `max_branch`. Both passed as a complete search.
- A simulated file's streaming write moves the offset of every copy of its handle, as a read and a seek do: two children given one log in turn, or a parent that writes after one, wrote over each other.
- `expectDeterministic`, and `everyCrash`'s check that a run repeats the clean one, see what a file is given by a streaming write, alone or in a batch, and by `MemoryMap.write`, the same for a pipe and for standard output, and how a streaming read or write failed. Such a call left the same record whatever its bytes, so a body that wrote others in each run passed. The trace hash of a seed changes with it, and so does the simulation's determinism digest (0.17.1: `0x45b37d42d2de13ae`).
- On a simulated disk, `Dir.createFile` with `lock` and `truncate` empties a file whose lock another holds before it has the lock, in the seeds that draw it: Linux and Windows truncate as they open and lock in a second call. It emptied the file only after, as macOS does, so code that loses the holder's data on Linux passed.
- `everyCrash` with a `class`, and `Sim.Fs.crashStates`, find a state seen before by its digest. Each new one was compared with all found so far, so a file with 16 unsynced sectors cost two billion comparisons a crash point; and every state found was held until the point was done, where now only those still to be gone on from are, and one of each class.
- `everyCrash` with a `class` recovers the state in which a bad sector was written again with the bytes it had, apart from the one in which that write was lost. The first was taken for the second and left out.
- Names on a simulated disk with `.names = .darwin` that hold a Greek iota subscript with another mark (U+1FB3 U+0301 and U+1FB4) are one name, as canonical equivalence has them.
- `Dir.createFile` over a Unix socket's path on a simulated disk fails with `NoDevice`, as `Dir.openFile` does. It emptied the socket's file and took writes.
- A task may close the sockets, files and directories it held when its node was killed or crashed, or when the disk was crashed or restored under it. The first close of a handle the simulation took ends the run as `double_close` no more, so the ordinary `defer stream.close(io)` of a canceled task no longer hides the restart a test is about. A second close still does.
- A connect on a simulated network given up at the very time its handshake arrives resets the connection, and leaves the end a server may have accepted already to that server. It took that end away, so the server's next read answered `SocketUnconnected` and its one close ended the run as `double_close`.
- A stream of a simulated network that is aborted, or closed with bytes unread, takes all it had on its way with it. With other traffic queued, some of it could stay behind, so that its peer read later bytes without the earlier ones, or a clean end of the stream after bytes that were lost.
- What a simulated node sends from a socket bound to every address, or connects without a local address, comes from an address its destination can answer: the loopback address it goes to, for datagrams as for connections, else the node's first address of the destination's family. It was the node's first address whatever the destination, so the answer to a datagram over IPv6 was lost, one asked at 127.0.0.1 was answered from 10.x.x.x, and a server reached over IPv6 saw an IPv4 client. A connect from a node with no address of the destination's family fails with `NetworkUnreachable`.
- A host name lookup on a simulated network that is canceled before it starts closes its queue, as `HostName.lookup` says it always does. A canceled `HostName.connect` could wait on that queue for ever, and the run ended as a `deadlock`.
- A file whose `File.Reader` has no buffer can be sent to a simulated stream (`Writer.sendFile`, `sendFileAll`): the simulation answers `Unimplemented`, as `Io.Threaded` does, and std copies through the stream writer's buffer. It hit an assertion in std.
- A host name that is an IP address written out (`127.0.0.1`, `10.0.0.1`) is looked up as that address on a simulated network, in its own family alone, as on a real system. It was `UnknownHostName`, so `std.http.Client` could not fetch `http://127.0.0.1/`.
- A lost answer (`IoFault.fail_after`) on `groupConcurrent` is refused when it is set (`FaultNotApplicable`), as one on `concurrent` is: the task had started, and its caller, told it had not, ran the work a second time.
- `shakedown-fuzz` keeps the whole name of a failing test that has an apostrophe in it. It cut the name there, so the finding was filed under the wrong name, where another could write over it, and its replay could run other tests.
- `gen.float` and `gen.any` draw an `f16`, `f80`, `f128` or `c_longdouble`, and `gen.int` an `i1`: they did not compile for these.
- A task that a simulated process leaves behind woken but not yet run takes its timeout with it. The run went on to that time, or ended as `time_limit` where it is a `deadlock`.
- A simulated stream closed after an abortive disconnect (Windows' AFD `PARTIAL_DISCONNECT`) sends its reset alone. The close sent an end of the stream too, which could come first, so that the peer read a clean end after lost bytes.
- A client on a simulated network that closed before the server accepted it is gone, and its port free, once its connection times out or is reset. It held both to the end of the run.
- A port of a simulated node that a connection holds is taken for every other: listening on it is `AddressInUse` unless both share it (`reuse_address`), as on Linux and macOS, where a server that closed its listener with a connection open could listen again without; and a connect takes a port that is free, where it could take one a bound connect held, so that a server saw two connections from one address. A connection that was reset or timed out holds its port no more, though its owner has yet to close it, unless the program named the port it connects from: as on Linux.
- `Sim.node` gives a node that names no address one that no node has: a node given `10.0.0.3` could share it with the third node made, whose datagrams then went to the first. An address given to two nodes is refused by an assertion.
- `std.process.replace` in a simulation fails with `SystemResources` where the environment the new program's children inherit cannot be allocated. It went on, and they started with an empty one.
- A simulation compiles for 32-bit Windows (`x86-windows-gnu`): the handles that name its processes and pipes there took more than 32 bits.

## [0.9.0] - 2026-12-23

### Breaking

- `Sim.Fs.CrashStateIterator` keeps its search to itself, behind one field whose type is private: `Sim.Fs.CrashStateIterator.fs`, `Sim.Fs.CrashStateIterator.before`, `Sim.Fs.CrashStateIterator.units`, `Sim.Fs.CrashStateIterator.chosen_at`, `Sim.Fs.CrashStateIterator.used`, `Sim.Fs.CrashStateIterator.order`, `Sim.Fs.CrashStateIterator.kept`, `Sim.Fs.CrashStateIterator.depth`, `Sim.Fs.CrashStateIterator.started`, `Sim.Fs.CrashStateIterator.done`, `Sim.Fs.CrashStateIterator.emitted`, `Sim.Fs.CrashStateIterator.seen` and `Sim.Fs.CrashStateIterator.limit` are gone, and with them the functions `Sim.Fs.CrashStateIterator.conflicts` and `Sim.Fs.CrashStateIterator.requires`. A caller has `next`, `bounded` and `deinit`; code that takes the iterator from `crashStates` and uses no other field is unchanged.
- `expectDeterministic` fails with the new `error.Unfinished`, which `DeterminismError` now holds, and says how the body ended, where both runs of it fail or are ended by the simulation in the same way. It passed, though nothing after that point was compared.

### Added

- `EveryFaultReport.last` counts the crash states of the last point that `everyCrash` recovers again though an earlier point recovered them under the same promise.

### Changed

- `everyCrash` recovers every state of the last crash point, after the operation returned, whatever a context's `promised` says. A `promised` that leaves out a call that returned, such as a constant for a `check` that compares the disk with what the run did, fails there when the loss is still possible at the end; before, such a sweep passed.
- The documentation of `everyCrash` says what a large `EveryFaultReport.rejudged` means: a context without `promised` has each state recovered again at every later crash point that leaves it.

### Fixed

- The crash states of the simulated disk apply what a crash keeps in the order it was issued, so of two changes to one sector, one file's length and bytes, its metadata or one name the later stands. They also put the older last, which no disk does: a file created with `truncate`, written, put behind a barrier and then named could be found empty. A sweep has fewer states for the same operation, and under a limit it reaches later ones it did not reach before.
- A name that a sync of one directory made durable is not taken back after a crash by an earlier change of it that another directory's sync was still to persist.
- A `FaultIo` laid over a simulation, under any `Layer` or none, knows the simulation's tasks: a cancel it lands, one re-armed and the cancel protection set through it are the task's own. All tasks shared them, since a task was taken for its thread. Its own bookkeeping no longer makes calls of the simulation, so a run through one takes fewer steps, and a sweep of it has fewer points.
- Over std's Threaded, a cancel a task re-armed and the cancel protection it set end with the task. They stayed with its pool thread, so the next task there was cancelled though nothing cancelled it.
- An await on a batch with a stalled operation goes to the base for the operations the base holds as pending (std's Threaded on Windows, Uring). It waited out its timeout, or for ever.
- `everyFault` on a simulation calls `tearDown` after a run the simulation ended: a deadlock, a time limit, a stuck task, a call it does not model.
- `everyCrash` names the call made at a failing point's step where tasks overlap.
- The end of a stream, a reset and the refusal of a connect cross a simulated link as bytes do: with its latency, held by `hold`, queued by `partition`. They reached the other side at once, so code that waits for the end of a stream through a partition passed.
- A Unix socket's path is a file on the node's simulated disk, which outlives its listener: listening there again is `AddressInUse` until it is deleted, and a connect to one whose listener is gone is `ConnectionRefused`. A Unix listener holds no TCP port.
- A stream runs out of time only by a partition or lost packets, not by a `hold` of a minute or a slow bandwidth.
- `shutdown(.recv)` on a simulated TCP stream leaves its peer's writes alone.
- One vectored write to a simulated stream is one packet of up to 64 KiB, however often its pattern repeats, and waits where every packet is under way.
- A process killed as it connects takes its half-open connection with it, a connection that dies before it is accepted leaves the backlog, and a Unix connect given up never touches a socket opened since.
- Simulated listeners that both set `reuse_address` share a port, and an accepted end shares its listener's.
- A host name lookup that waits for its queue goes on when a node is added meanwhile, where it read freed memory.
- `std.process.replace` on a simulation closes what the process had open but its standard streams: its files with their locks, its sockets, its pipe ends. Without an `environ_map` it passes on the environment the process started with. Whether the new program starts in `options.cwd` the seed draws, and the call's record in the trace says which: Zig 0.17's std changes to it on macOS alone, so a program that sets its own directory first is right everywhere.
- `Child.wait` and `Child.kill` on a simulation end the run as `double_close` where the parent has closed a stream of the child's by hand and left it in the `Child`.
- A file on the simulated disk handed to a child (`StdIo.file`, `.inherit`) is the child's own copy, which stays open when the parent closes its own. The copies share an offset and a lock.
- A program registered during a run, new or in place of another, leaves the processes already spawned with the program they were spawned from.
- A write of at most 512 bytes to a simulated pipe waits until all of it fits, so writers that share a pipe do not come into the middle of it. A pipe with every end closed keeps no buffer, and a process's end no longer looks at every end ever made.
- `crashStates` and `everyCrash` end where many pending effects touch one name or one sector, as after six unsynced saves through one temporary name: what they cost follows the trees a crash can leave, not the subsets of the effects. A search that is cut short for its length sets the new `CrashStateIterator.bounded`, and `everyCrash` counts the point as `bounded`.
- One vectored write to a simulated file is one write of the disk, whatever its buffers and however often its pattern repeats: one draw of each write fault, and no crash state tears it inside a sector. It takes at most a mebibyte of a repeated pattern at once.
- Bytes damaged on the simulated disk stay damaged when a write already handed to the device under them is made durable, by the sync of another file or by a crash that keeps it. So do damaged zeros that a length change, or a write past them, grew the file by.
- A bad sector of the simulated disk reads again after a crash only if the write over it, or the cut before it, was durable.
- `crashStates` gives the state in which a rename that changes only the case of a name was kept.
- A barrier on the simulated disk orders no effect that was written out only after an earlier barrier behind what that one ordered, so `crashStates` gives the states in which the later of the two alone was kept.
- On the simulated disk, creating, linking or renaming into a directory that was deleted while a handle to it is open is `FileNotFound`, as on Linux and macOS.
- On the simulated disk, renaming a file onto another link of it in another directory leaves both, and renaming an entry to its own name does nothing. A directory with files in it can change the case of its name where names have none.
- The shrinker goes on when a swap of two sibling spans leaves a shorter tape, where it panicked and the failing tape was lost.
- A `.window` trace lets go of the names of records it no longer keeps, so it does not grow with the run.
- `linearizable` with more rejected states than `max_cache_entries` keeps a quarter of the cache free, so a lookup no longer walks all of it.
- `shakedown-fuzz --store` takes a relative path: the store was made in the package's own directory and the session reported as having run no input.
- `alloc.Quarantine` stops at a second free of a block in every build. In ReleaseFast, or through `rawFree`, it took the block back twice, and with `reuse_after` unmapped it twice, the second time perhaps another's memory.
- `alloc.Quarantine` and `Sim.allocator` answer a length near the largest `usize` with `OutOfMemory`, where they panicked.
- A tape printed as a case ends its process is written whole whatever its length: one that filled the handler's buffer to the byte was cut.
- `Source.more` ends a list on a choice of 0 for an average of 1,000,000 or more too, and draws one early in a `check` without a panic.
- `gen.any` ends for a type that recurs through a slice from a source that does not record, as it does from one that does.
- `Plan`: an entry with `after` counts its calls from the one after the call its entry fired for, whichever of the two is listed first. Listed second, it counted that very call, and its own fault was lost. An entry whose match went to an entry before it no longer counts as fired.
- `explore` with `.per_process` memory tries every order the preemption bound allows, those of a task that was yet to start when another was chosen too. It left some out and said `complete`. It makes more runs than before for it: orders it took for covered were not, so no option sleeps there any more. In the package's own test, at one preemption, it makes 2032 runs, where `.shared` makes 7882.
- `explore` fails with `Unsatisfiable` when every run was discarded, and is not `complete` when a run drew more than `max_choices`. What it does after a run grows with the run and no longer with its square.
- `Sim` under `.pct` runs a task of a higher priority as soon as it is ready, as probabilistic concurrency testing has it, and not only at a change point or when the running one waits. A seed may take another order than before.
- `Sim`: a wake goes past a futex waiter whose wait a cancel or its timeout has ended already, to one still waiting. A mutex could stay unlocked with a task waiting for it, which ended the run as a deadlock.
- `Sim`: a cancel requested before a task awaits another passes to the awaited one, and a member added to a group after the group was canceled is canceled too, both as on std's threaded `Io`. Both ended as deadlocks.
- `Sim` with `.async_start = .deferred` starts a member that another adds with `Group.async` while the group is awaited.
- The task `Sim.run` and `Sim.start` make, and an `at` hook's, belong to the simulation's first node, whichever node's `Io` the test called last. Killing that node canceled the test.
- `Sim.step` under a bounded schedule goes on when a process that was to run next was ended between two steps, where it panicked.
- `Sim.fsOf`, `Sim.programsOf` and `Sim.socketsOf` find the simulation beneath any `Layer`, a `Clock` among them, where they gave null: a seam over such a layer made its raw calls on the real system, in the test's own directory. A layer that overrides `futexWake` and does not pass a wake on still hides the simulation. A package's tests that wrap a simulation this way reach the simulated disk once the package takes this version; until then they still reach the real one.

## [0.8.3] - 2026-12-22

### Added

- `everyCrash` takes which bytes of a file come to the same from a context that declares `class(ctx, path, bytes) !?u64`, and recovers one state for each combination of classes in place of one for each combination of bytes. It is for a file with a checksum that is made again when it is refused, which a crash can leave torn in more ways than a sweep can recover. `EveryFaultReport.unmerged` and `EveryFaultReport.classed` count the states before the classes and after. A context without `class` is swept as before.

## [0.8.2] - 2026-12-22

### Added

- `everyCrash` takes what a run has promised from a context that declares `promised(ctx) u64`, and recovers a state once for each number: fewer recoveries, for a context that says what its `check` compares. `EveryFaultReport.rejudged` counts the states recovered again since an earlier crash point left them.
- `Sim.Fs.setFaults(rates)`: changes the rates storage faults are drawn at during a run, so a test can aim one at a part of it, such as the writes a failed sync loses.
- `EveryFaultOptions.silent_peer`: `everyFault` also tries, at every network read and accept, a peer that says nothing from there on, and at a read one that gives half of what it gave and then nothing, on that connection alone. `run` must end within the virtual time given. A run that waits for ever is a `CheckFailed` with `error.Deadlock` in the report, one past the bound with `error.TimeLimit`, and the test does not hang. It needs `EveryFaultOptions.sim` (`error.NoVirtualTime` without one). `Injected.silent` tells `check` of it. Null, the default, tries none.
- `expectReader(gpa, ctx, expected, options)`: holds an implementation of `std.Io.Reader` to what std's functions over it count on. A fresh reader for each run gives `expected` through `stream`, `readSliceShort`, `peek`, `take`, `takeDelimiterInclusive`, `takeDelimiterExclusive`, `takeDelimiter`, `discard` and `discardShort`, over buffers of 0, 1 and more bytes (`ReaderOptions.buffers`), with delimiters past the buffer, from a source that gives one byte at a time, to the end and past it. `error.ContractBroken` comes with a `ReaderReport` naming the call, the buffer and the place in the stream; a reader that gives more than its limit or nothing for ever is reported, where std asserts or waits. `ReaderOptions.reserved` is what a reader keeps of its buffer, as a decompressor its window.
- `CountingWriter`: a `std.Io.Writer` that counts what reaches it: the drains, their bytes, and the smallest and the largest of them, over a buffer the test chooses, none included, keeping the bytes (`.keep`) or not (`.discard`). Output handed on in small pieces has the right bytes and too many drains.
- `expectGrowth(gpa, io, ctx, options)`: a function run on an input of size n and on one `multiple` times as large fails with `error.GrowthExceeded` when its cost grows faster than its bound, held for the calling thread's CPU time (`GrowthOptions.time`) and for the most bytes it holds at once (`GrowthOptions.memory`), each `.constant`, `.linear`, `.quadratic`, `.cubic` or not held. The limit is the bound's growth times the square root of `multiple`, plus 5 ms for the time and a page for the memory; `n` is doubled until the function's time stands clear of the 5 ms, and one too cheap at the largest size is `error.Unmeasurable`. `GrowthReport` holds the sizes, the costs and the limits.
- `everyFault` checks the object a failed call leaves, for a context that declares `writeState(ctx, io, writer)`: what it writes after each call its fault failed must equal what it wrote before the call (`error.StateChanged` in the report, whose trace ends with where the two part), and `run`, made again on the same object with no fault, must succeed and pass `check` as a clean run (`EveryFaultReport.Failure.retry` marks a failure of that second call). With it only the steps `run` makes are faulted, so `setUp` may make the object through `fio.allocator`. `EveryFaultReport.retried` counts the calls that passed both. A context without `writeState` is swept without these.
- `sample`: types with a field of every kind a serializer, a layout, a clone or a hash has a case for, for `gen.any` to draw values of: integers of odd widths up to 64 bits (`sample.Integers`) and past them (`sample.WideIntegers`), enums whose values are not their positions or are below 0 (`sample.Enums`), a tagged union over such an enum (`sample.Choice`), arrays and slices with a sentinel (`sample.Terminated`), slices that may be empty (`sample.Slices`), optionals (`sample.Optionals`), nested and recursive pointers (`sample.Pointers`), a slice aligned past its elements (`sample.Overaligned`), and slices of elements aligned to 16 and to 8 that end their value (`sample.Sixteens`, `sample.Eights`). `sample.types` lists them and `sample.All` has a field of each.
- `expect.wellFormed(value)`: every array and slice in `value` is followed by the sentinel its type names, and every slice and single pointer is aligned as its type says. `expect.equalDeep` compares elements, as std's does, and sees neither.
- `gen.any` draws single pointers, each pointing to a drawn value allocated from `gpa`, and slices whose type names an alignment, allocated with it. An optional pointer is null where values nest too deep for lists, so a type that recurs through one ends.

### Changed

- Development on airlock 0.8.3.

### Fixed

- `everyCrash` recovers at each crash point every state the point can leave, those an earlier point left too: a state that is right before a call returns is judged again after it, so a `check` that compares the disk with what has returned finds a missing sync. A sweep makes more recoveries for it; a slow one declares `promised`.
- `IoFault.short`, `EveryFaultOptions.short` and the README say what `short(0)` is on a network read: the peer's close, where std's `net.Stream.Reader` ends the stream. On a write and on a streaming read of a file it is no progress.
- `gen.any` writes the sentinel of an array whose type names one.

## [0.8.1] - 2026-12-20

### Changed

- Development on preflight 0.23.1, the workflow generated for it; `site` in ci/preflight.json says what the package
  is in a release's `site.json`.
- Development on preflight 0.21.1, the workflow generated for it. ci/workflow.json gives the Linux release legs' measured seconds (`legs_seconds`, from the latest nightly) in place of `release_legs`, which preflight 0.21 refuses; each tier folds the legs into the fewest jobs they fit.
- Pins aegis 0.5.1 and shuttle 0.6.1.

## [0.8.0] - 2026-12-18

### Breaking

- `Case.io` is gone: a property's body uses `std.testing.io`, which is the case's own under Zig's fuzzer too. The fuzzer's test runner makes a `std.testing.allocator` for each input and checks it as the input returns, but keeps one `std.testing.io` for every input, and a task of an `Io.Group` is freed by its worker after its await has returned: a body that ran tasks on `std.testing.io` had them freed into an allocator already checked (warp's parallel snappy decoder test, `free of invalid memory` in a hardened fuzz run). `check` now ends `std.testing.io` as each input ends, its threads joined, and makes it again, as it gives each case one outside the fuzzer; `Case.io` was the way around it, and every property body using `std.testing.io` is now right. Migration: `case.io()` becomes `std.testing.io`.
- `alloc.LockProbe` is made for its lock's type, `alloc.LockProbe(Lock)`, and given the lock itself: `var probe: LockProbe(@TypeOf(lock)) = .init(gpa, &lock);`. `alloc.LockProbe.Held` is gone with `alloc.LockProbe.Held.context`, `alloc.LockProbe.Held.isHeld`, `alloc.LockProbe.Held.flag`, `alloc.LockProbe.Held.guarded`, `alloc.LockProbe.Held.mutex` and `alloc.LockProbe.Held.spinMutex`; `alloc.LockProbe.init` takes the lock where it took a `Held`, and `alloc.LockProbe.allocator`, `alloc.LockProbe.calls`, `alloc.LockProbe.underLock`, `alloc.LockProbe.firstOffender` and `alloc.LockProbe.expectNone` are the same on `LockProbe(Lock)`. `alloc.LockProbe.Offender` (`alloc.LockProbe.Offender.call`, `alloc.LockProbe.Offender.len`, `alloc.LockProbe.Offender.stack`, `alloc.LockProbe.Offender.stack_len`, `alloc.LockProbe.Offender.format`) and `alloc.LockProbe.Call` (`alloc.LockProbe.Call.alloc`, `alloc.LockProbe.Call.resize`, `alloc.LockProbe.Call.remap`, `alloc.LockProbe.Call.free`) are `alloc.LockProbe(Lock).Offender` and `alloc.LockProbe(Lock).Call`, unchanged. Its private fields `alloc.LockProbe.child`, `alloc.LockProbe.total`, `alloc.LockProbe.locked` and `alloc.LockProbe.first` are the generic type's, and `alloc.LockProbe.held` is its `lock`. The probe holds a pointer of the lock's own type and asks it through its API, where `Held` kept an erased pointer and made a pointer to an aegis `Guarded` from it, which aegis reserves to itself.
- A timed futex wait on a `Clock` (`Event.waitTimeout`, `Condition.waitTimeout`) is woken through the clock's `Io`, or a layer over it, and no longer by a wake sent straight to the base; `Clock.layer` overrides `futexWake` for it. Migration: pass the `Io` the waiter uses to `set`, `signal` or `futexWake`, as std asks.
- `alloc.Unwiped.sees` is gone. It said whether `Allocator.free` hands an allocator the bytes the program left, which is std's build mode, and it read that through `std.debug.runtime_safety`, which Zig 0.17 deprecates with no way left for a package to read std's mode. A test is the root module, whose mode std takes, so it asks its own: `const sees = !@import("builtin").optimize.runtimeSafety();`.
- `everyCrash`'s context takes the recovery's allocator: `recover(ctx, io, gpa)` and `check(ctx, io, gpa)`, where they were `recover(ctx, io)` and `check(ctx, io)`. Each recovery hands them an `alloc.Untraced` of its own, and each run's simulation has one over the `gpa` given to `everyCrash`: the clean run's, and each crash point's, which its recoveries share since a recovery restores the point's storage. A leak in any of them fails the sweep with `error.CheckFailed`, the report's failure `error.Leaked` at its crash point, after the point runs again on traced allocators whose report names each leaked block. What `run` allocates comes from `sim.allocator()`, taken in `setUp`. Migration: add the `gpa` parameter to `recover` and `check`, and allocate there from it instead of `std.testing.allocator`.
- `FaultIo.counts`, `Steps.next` and `Sim.Watchdog.Watched.calls` are cells that hold their 64-bit counts on every target, where each was an `aegis.Atomic`, which a 32-bit target refuses for 64 bits: on a target whose word holds the count the cell is that `aegis.Atomic` as before, and on a 32-bit one (x86, arm, riscv32, wasm32) it holds the count as two 32-bit halves under a sequence count. A simulation, `FaultIo`, a clock and the steps they share now build for 32-bit targets; `check-source32` compiles the whole suite for 32-bit x86 Linux so they stay that way. A simulation's thread names (`Sim`'s watchdog runner) are 32 bits, the width every system gives them.
- `IoFault.Callback.ctx` and `IoFault.Callback.f` are gone: a callback is `IoFault.Callback.hook`, a `*Hook` embedded in the caller's state, which its function recovers by `@fieldParentPtr`, where `ctx` went through `*anyopaque`. Migration: embed a `Hook` in the state the callback reads and pass `.hook = &state.hook`.
- `FaultIo.tasks` and `FaultIo.watching` are of the public types `FaultIo.Tasks` and `FaultIo.Watching`, whose counts and states are aegis cells behind `FaultIo`'s lock; read them through `FaultIo`'s functions, as before.
- `Sim.Watchdog.signal` is an `aegis.Atomic` of the watchdog's signal count, where it was a `std.atomic.Value(u32)`; and `Sim.Watchdog.Watched.since`, `Sim.Watchdog.Watched.read_at` and `Sim.Watchdog.Watched.marked` are aegis readings, `Sim.Watchdog.Watched.ran` an aegis span, where each was an `i64` of nanoseconds.
- `Source.from` can be `Source.From.extend` (a tape's choices, then a generator from a seed past its end), and `Source.Backend`'s `replay` carries that generator (`past`); a switch over either names the new arm.
- `Sim.Fs.failReads` adds a bad range to the file, joined with any it meets, where it replaced the file's one range; a zero length still clears them all. A write over bad bytes makes them readable again, as a drive remaps a sector when it is written, and a truncation drops what the file no longer holds. Migration: to replace a range, clear with `failReads(path, 0, 0)` first; to keep a range across a write, mark it again after the write. No dependent package calls it.
- `Sim.Outcome` gains `double_close`: a task that closes a handle it already closed (a pipe end, a file, a directory, a socket, a simulated process's standard handle) ends the run there, with the task's report and its stack where it closed. The second close was ignored, so a real double close, which on a real system may shut whatever reused the number, never showed in a test. A switch over `Sim.Outcome` names the new tag. A close outside the simulation's tasks panics.
- `Sim.Outcome` gains `unmodeled` (`Sim.Unmodeled`: the task's report, the call, a device control's code, and what was missing): a call the simulation has no answer for ends the run there, as `double_close` does, where it answered a plausible system error. These are a device control it has no model of (it answered `STATUS_INVALID_HANDLE` or `-EBADF`), any other operation no part answers (`Unexpected`), an `Io` call no part models (`Unexpected`, else the first error of the call's set, or nothing), and a network call in a run with `Options.net` null (`Unexpected`, or nothing). A plausible error hid what the simulation lacked: Windows' AFD disconnect (Fixed, below) answered as a bad handle left uplink's deadlines unable to end a read, nine of its tests running into the step or time limit. Migration: a `switch` on `Sim.Outcome` adds the arm, or an `else`; a test that meets one models what it asked, or gives the run the network or disk it forgot. A call outside the simulation's tasks panics, naming it.
- `Sim.Watchdog.Watched.limit` is a `units.Duration(.nanosecond, i64)`, where it was an `i64` of nanoseconds, and the watchdog keeps every time it reads in aegis's typed spans and readings (the times since a call, the CPU time a thread had, the time between samples): no count of nanoseconds is converted by hand. A stuck task's report gives its idle time as aegis writes a span (`95ms`), where it wrote `95 ms`. Migration: `.limit = nanoseconds` becomes `.limit = .fromRaw(nanoseconds)`; `Sim.Options.watchdog` is unchanged.
- A fault's callback and a simulation's timed event recover their caller's state by type: `shakedown.Hook` is a struct of one function, `run(hook: *Hook, io)`, which the caller embeds as a field of its own state and recovers with `@fieldParentPtr("hook", hook)`. `IoFault.Callback` is `{ .hook = &state.hook, .then = ... }`, where it was `{ .ctx = &state, .f = f }`; `Sim.at(t, &state.hook)` takes the hook, where it took `ctx` and `f`. No context passes through `*anyopaque`, so no cast back to it is the caller's to get right (review-1028 §12). Migration: give the state a `hook: shakedown.Hook = .{ .run = f }` field, make `f` take `(hook: *shakedown.Hook, io: Io)` and recover the state by `@fieldParentPtr`.

### Added

- `expect`: std.testing's `expectEqual`, `expectEqualDeep`, `expectError` and `expectEqualSlices` as `expect.equal`, `expect.equalDeep`, `expect.failure` and `expect.equalSlices`, comparing as std's do and failing with their errors and lines, a value printed through one printer that is not generic. std prints a failure with `{any}`, a formatter per compared type compiled into every test binary: shakedown's own suite uses these, and its largest compile (riscv64 ReleaseSafe) is 8% smaller in LLVM instructions (1.31M to 1.20M; std's formatting 77k to 6k), the order-free sorts made unstable with it.
- `alloc.Untraced`: a `std.heap.SafeAllocator` that checks leaks, double frees and corrupted blocks as `std.testing.allocator` does, without its stack trace per allocation. In a Debug build that unwinding was most of the time of tests that allocate often: sweep's syntax corpus took 22.7 s of which almost all was unwinding, and chronicle's crash sweeps of its index writes 33 s each, close enough to the test runner's 120 s bound that a loaded machine ran them out. `alloc.Untraced.run(gpa, ctx, body)` runs a body on one, and on a leak runs it again on a traced allocator, whose report names each leaked block, and returns `error.Leaked`.
- `corpus.rows(gpa, text, ctx, row)`: `row(ctx, gpa, line)` on each line of a vector file that is not empty, each row with an `alloc.Untraced` of its own through `alloc.Untraced.run`. The first row that fails stops the run, and a warning names its line number and text.
- `FaultIo.faultsNotMade`: how many planned faults were not made because what they need could not be had for memory.
- `EveryFaultOptions.sim`: each run of an `everyFault` sweep, the clean one and every faulted one, on a fresh `Sim` of these options, the run's one fault planned as its fault part, and `setUp`, `run`, `check` and `tearDown` in its root task. Code that runs tasks concurrently is swept in the one order its seed draws, the same in every run, where on a real `Io` a faulted run could part from the clean one for the machine's order alone; other seeds take other orders. `check` gets the simulation's `Io` past its fault part (`Sim.unfaultedIo`, internal), so its calls are not steps of the run.
- `Sim.Options.fault_part`: the fault part's trace and `io.random` seed; given, the simulation has a fault part with no faults planned too, and `Sim.faults` returns it.
- `Sim.fsOf` (and `programsOf`, `socketsOf`) sees through a `FaultIo` over a simulation, its fault part or one a test layers over `Sim.io`: a sweep's `setUp` puts its files on the simulated disk with `Sim.fsOf(fio.io())`.
- `Source.belowIndex(max)`: a draw in `[0, max]` as a `usize`, for an index into something in memory on every target, drawn from its caller's site as `below` is.
- `Trace.keep` appends a record for a caller whose own work goes on whatever the trace holds: a record it cannot store, out of memory, is hashed and counted in `Trace.dropped`, and `Trace.format` ends with how many were dropped. A simulation's and a `FaultIo`'s calls record through it, where a record that could not be stored was dropped unseen.
- `FaultIo.unnamed`: how many handles opened while paths are tracked had a path that could not be stored, out of memory. Their calls carry no path, so a plan entry that matches by path misses them; the count says so, where they were left unnamed unseen.
- `IoFault.fits(call)`: whether a fault can be injected into a call, `IoFault.check` without the reason it cannot.
- `Source.actor_space_size`: how many actor numbers `Source.actorSpace` gives a simulation, `1 << 24`.
- `shakedown-fuzz --build-arg` (repeated) gives every session's build, and the replay that shrinks a finding, an argument of the package's build, in order: preflight's fuzz steps give theirs `-Dci-fuzzing=true`, which builds the fuzzed tests with LLVM, the backend whose coverage Zig's fuzzer reads (the self-hosted x86_64 backend's binaries report none, and the fuzzer stops on an empty coverage file). The runner's command line is tested, in `test` and compiled in `check`.
- `Sim.socketsOf(io)`: a simulated node's sockets, for a seam whose raw socket calls go past the `Io`, in the same shape as `programsOf` and `fsOf`. `Sim.Sockets.connect(address, .{ .local, .reuse_address, .timeout, .interface })` binds the local endpoint before it connects, as a socket made by hand is bound. The bind follows the network's rules: an IP the node does not hold is refused, port 0 takes a free ephemeral port, a wildcard becomes the IP the connect goes from, and a port that a stream or listener of the node holds binds again only when both share it (`reuse_address`; `ListenOptions.reuse_address` now marks a listener's port shared). A second connection with the same source and destination is refused, as a kernel refuses one. A refused bind is `AddressUnavailable`, as a kernel's connect reports it, and another family than the destination's is `AddressFamilyUnsupported`. The connect is otherwise the simulation's own: it is recorded, cancelable, and ends at its timeout. A connect restricted to an interface (`.interface`) ends the run `unmodeled`, since a simulated node has no interfaces to name. reactor's sockets made for a bind or an option before the connect can now be served on a simulated node instead of the system's.
- Clocks per node: `Node.Options.clock` skews a node's clocks against the simulation's, `.set` exactly or `.drawn` from the source within bounds: a wall-clock offset, a monotonic offset, a drift in parts per million (an `i20`, so a clock always runs forward), and wall-clock steps at reads of `.real` (`step_per_million`, up to `step_max`, forward or back). `Node.now` reads a node's clocks; `Node.stepReal` steps its wall clock, backwards too, and `Node.suspendFor` jumps its boot and real clocks forward, as `Clock`'s do; timers on a node's clocks keep the readings they wait for, so a jump fires those it passes. `Options.clock.late` makes each timer fire up to that late, drawn per timer. Node zero keeps the simulation's time. Everything drawn is on the tape and shrinks; with no skew and no lateness nothing is drawn and runs are what they were.
- Liveness after faults heal: `Sim.settle(.{ .within = d, .until = ... })` heals every partition and hold, empties the fault plan and stops drawn wall-clock steps, then runs the simulation a step at a time, time never past the bound, until every task has ended (`.finished`) or the test's predicate holds (`.holds`, a `Sim.Progress` recovered by `@fieldParentPtr`). It returns `Sim.Settled`: `live` with the time it took, `stalled` with a report of every task still alive (what it waits on, where it was started, its stack), the run paused and free to go on, or `ended` with the outcome that ended the run first. It formats as a report, for a failing test to print or keep as a note.
- Points to reach: `CheckOptions.reach` and `ExploreOptions.reach` name the points a run must reach, and `Case.reached(label)` marks one, from the body or from a task of its simulations. Once every case has passed, a point no passing case reached fails the run with `error.PropertyFailed`, the report naming each point never reached (`CheckReport.err` is `error.Unreached`, its tape empty), so a property cannot pass without testing what it was written for. Marking draws nothing: tapes and shrinking are unchanged. A label the options do not name is not kept; `SHAKEDOWN_TAPE` and the fuzzer ignore points.
- Storage faults drawn from the run's source: `Sim.Fs.Options.faults` (`Sim.Fs.Faults`) gives each kind a chance in a million, all 0 by default. `rot_per_million` inverts a sector at rest that a read reaches, in what reads return and in the durable image. `latent_error_per_million` makes such a sector unreadable until a write covers it. `misdirect_per_million` lands a write whole at another sector of the same file, the file keeping the size the write asked for. Only calls through the simulation's `Io` draw them, a read at most one of each kind. Each is a choice on the tape, so a failing case shrinks to the faults it needs and replays them. `corrupt`, `failReads` and `misdirectNextWrite` drive the same model by hand.
- `Sim.Fs.Faults.lost_write_per_million`: a write the device reports done and never stores. The call succeeds and reads return its bytes until a crash drops the cache. No sync makes it durable, since the file system believes the device has it. A later write over the same bytes does reach storage, and the file's size and timestamps do. It loses data a sync promised, unlike a torn write or a crash before a sync.
- `Sim.Fs.Faults.sync_lie_per_million`: a `data` or `full` sync that returns success and does only what a writeout does. An OS crash keeps what it covered, and power loss may keep any subset of it, until the next honest sync on the disk persists it. Barriers stay honoured. `EveryCrashOptions.lying_syncs = k` explores lies instead of drawing them. At every crash point it also recovers the images left if the last 1 to k syncs lied: a point after `m` syncs runs `1 + min(m, k)` times, each with up to `max_states` images. The default is 0, honest syncs only.
- `Sim.settle` also ends drawn storage faults: every disk's `Fs.Options.faults` rates go to 0, so a liveness check meets no new fault, while the damage already done (rotten or unreadable sectors, a lost write's bytes) stays.
- Targeted search: `Case.target(score, label)` reports how far a case got toward something `check` should steer toward. Once half of the cases have run, `check` climbs each label's highest-scoring case. Each scan first writes each span's children twice (a list's elements doubled, in one replay), then from the last choice back each choice jumps to its bound and to 0, then steps up and down by the largest step that raises the score (an exponential, then a binary search); after a rise the scan starts again. The climb works on the tape, so it steers a property's inputs and its simulations' schedules, faults and latencies alike. Its replays count as cases, a failure it finds is shrunk as any other, and the report names the highest score each label reached.
- `Source.Backend.extend`: a tape's choices, then fresh draws from a seed past its end, for a climb's replays.
- `EveryFaultOptions.shard`: one of `count` contiguous ranges of the clean run's steps, as `EveryCrashOptions.shard` is of the crash points, so a long operation's fault sweep runs as several tests inside a watchdog; every shard makes the clean run. `shakedown.Shard` is the one type both take. relic's cancel sweeps of prune (423 steps) and `repack -a -d` (367) passed the 120 s watchdog under load.
- `EveryCrashOptions.shard`: one of `count` contiguous ranges of the crash points, so a long operation's crash sweep runs as several tests, each well inside a watchdog. A range keeps together the points that leave the same states, so the shards do not repeat each other's recoveries (a state two ranges both reach is recovered in each); interleaved points would each have recovered nearly every state. relic's crash tests of `repack --cruft -d` (576 points) and prune (418) run 50-90 s alone under load.
- A simulated node looks up `localhost` and its subdomains as a system does (RFC 6761 §6.3): IPv4's loopback, then IPv6's, on the port asked and as the family allows, each the asking node itself, with no `Net.dns` entry. Before, the name was `UnknownHostName`, so a program that dials `localhost` could not run on the network.
- `shakedown.tasks`: `reap(T, io, &future)` cancels a task a test started and reads its outcome, a cancel being the reaping itself and any other failure printed beside the test's own; `Result(function)` names what `io.concurrent(function, ...)` returns, for a future kept in a field. From cloak's tests, for every package's.

### Changed

- The benchmarks are a program of their own, in a layer of their own above the public module, where they were declared test support: their calls of `check` are the workload they time, never a test's. The comparison program builds from `src/bench/compare.zig`, the entry the package installs, and `bench/compare.zig`, which only forwarded to it, is gone.
- `check`, in a test outside the fuzzer and given `std.testing.allocator`, gives each case a `std.testing.allocator` and a `std.testing.io` of its own, as preflight's fuzzer gives each input, and a case that leaves any of that allocator's memory live at its end fails the run as `error.Leaked`, reported with its tape as it ran: not shrunk, and no case runs after it, since what it kept went with its allocator. Memory one case kept for the next and the test freed at its end, such as a test helper's list, passed every local run and failed only the hosted fuzz job, whose check is per input. The case's `std.testing.io` is ended, its threads joined, before its leaks are counted: a task of an `Io.Group` frees itself on its worker after the group's await has returned, so on the test's own Io a parallel decoder's task could still be live when the case was checked. The test's `std.testing.io` ends when `check` begins, so a task the test started on it must have ended by then, as under the fuzzer; the test has a fresh one when `check` returns. Each of the run's allocators has its own canary, so memory made before the run and freed inside a case, or the other way, panics as under the fuzzer. `check`'s own bookkeeping allocates from the test's allocator, set aside while the cases run; given another allocator, `check` runs as before.
- Requires Zig 0.17.1 (`minimum_zig_version`), the family's Zig. A simulation's run of a seed that waits on an `Io.Event` with a timeout differs from 0.17.0's: 0.17.1's `Event.waitTimeout` reads the clock for its deadline before it waits, one more call in the trace.
- Development on preflight 0a1f5b9, and the workflow generated for its ci, release and nightly tiers.
- `alloc.Erased.overwritten` (and so the unseen counts of `Erased` and `Unwiped`) judges a block by its bytes in every build, where it first asked std's mode through the deprecated `std.debug.runtime_safety`; this module's own mode would be wrong wherever shakedown builds in another mode than the test. A block the program left with every byte 0xaa, in a build where `Allocator.free` does not fill, is now counted unseen, a skip, where it failed as unerased; never a pass.
- Pins aegis 0.5.0 and shuttle 0.6.0.
- shakedown's own development holds it to the family's policy: `"policy": "family"` in ci/preflight.json, beside the hardened profile ci/workflow.json declares; the hardened and hardened-tsan legs pass. The release tier also runs the unit suite under ThreadSanitizer.
- The usage example (README.md's Usage) makes its file durable through airlock and fails that sync through `airlock.testing`'s seam over a `FaultIo`, where it called `File.sync` on the `FaultIo` directly: the family's code syncs through airlock, so the snippet a reader copies does too. airlock is a dev dependency; a project depending on shakedown never sees it.
- What shakedown tells a person running it goes through `std.log`, scope `.shakedown`, where it was written to standard error by hand: a failed property's report and a determinism check's (`check`, `explore`, `expectDeterministic` and the sweeps, when no `diagnostics` keeps it), the allocator probes' failures (`Erased.expectErased`, `Unwiped.expectNone`, `LockProbe.expectNone`), the watchdog's stuck task, a reaped task's second failure (`tasks.reap`, which printed with `std.debug.print`), as warnings, and the simulation a task panicked in (`Sim.panic`), as an error. The program's log function decides where each goes and what a refused write means, where a write standard error refused was dropped at each site; under the test runner a warning is printed and fails nothing, so a test that expects the failure passes as before. The text is unchanged but for the prefix the log function writes (`shakedown:` is now the scope's).
- A note or a score a case cannot keep, out of memory (`Case.note`, `Case.target`), ends the case as `error.OutOfMemory`, as the run's own allocations do, where it was dropped: a report then lacked a note the property wrote, and a climb a score, with nothing to say so.
- A future or a group member the simulation has no task for (its tasks or memory exhausted) runs at once, as before, and its record's outcome is the digest of the reason, where it was 0, the outcome of one run at once by choice.
- A datagram's duplicate the network cannot send for want of memory fails the send with `OutOfMemory`, as the datagram itself does; one it cannot send because every packet is in flight is still not sent.
- `Quarantine`: a block's free never needs memory, so a freed block is always quarantined (the allocation reserves its slot, and fails as out of memory where it cannot); a free whose pages the system would not take back gives the range back whole, where the pages stayed resident in a quarantined range.
- `fuzz.Cache.read` fails with the read error a coverage file gives, where it skipped the file as one the fuzzer was still writing; a file too short for its header is still skipped.
- The conformance checks: a cancel that passes cancel protection is reported as `error.CancelLeaked`, where the check reached `unreachable`; the files check fails when its scratch directory cannot be removed after the checks passed, where the failure was dropped.
- The reap test's reached flag is an aegis `Atomic` of a two-state enum, where it was a `std.atomic.Value(bool)`. Tests only.
- `assert.invariant` where `assert.pre` was, as aegis 0.3.0 keeps one name for the always-on contract.
- `everyCrash` draws no crash state at a point whose storage (the fs model's whole state: images, tree, journal) is the previous point's: a call between them that changed nothing stored leaves the same states, each recovered or found repeated there. They are counted in `repeated` as drawing them would have counted them, so the report is the same; the cost is one prefix run and one digest per such point (chronicle's densest shard drew about 94 repeated states a point).

### Fixed

- The conformance check "cancel protection holds a cancel back until lifted" waits for its cancel at a sleep once the protection is lifted: one check there missed a cancel asked for after the lift, as a canceller slower than the 1 ms lifter asked it on a loaded runner, and an `Io` that conforms was reported as not. The simulation's determinism digest moves with the workload (0.17.1: `0xfc4fe1deff281ee1`).
- A planned `error.Canceled` is a cancel wherever it is planned: a seam's raw call (`FaultIo.beginForeign`) and `FaultIo`'s own calls get it only where the task's cancel protection lets a cancel land, as `.cancel` always did. Under blocked protection the call is made: a seam's cleanup that blocks its cancels around an unlink, as airlock's does, was handed `Canceled` there, which std promises it never gets.
- A `Clock`'s timed futex waits no longer poll: the advance that reaches a deadline wakes its waiter. Each looked at its timer again every `Options.recheck` (1 ms), so a thousand of them kept a slow machine's cores from the thread moving the clock. A timed batch wait still re-checks, since the base blocks on its files.
- A bounded search (`explore`) reaches a schedule where a task one call makes ready runs before the caller's next step. A preemption was offered only before a call, so after a wake or a spawn the caller ran on to its next `Io` call. If its next steps made none (a lock taken uncontended, a queue put with no getter waiting: atomics alone), the woken task could not run first at any bound, though a real scheduler may run it at once. The end of a call that makes another task ready is now a preemption point, as CHESS makes every synchronising call one. A root that sends two messages to a dispatcher whose worker posts to the same queue reaches the worker's result before the second message at three preemptions, where no bound reached it before.
- `FaultIo` keeps a cancel pending for the calling task across its own bookkeeping: its lock is now taken with the task's cancels blocked on the base until it is released, so the trace's and tables' allocations are no cancelation point of the task's. A Debug allocator on Darwin captures a stack at each allocation, and std's unwinder takes its lock with a cancelable `lock` on the task's own thread state and unwinds by frame pointers on the `Canceled` it gets when that lock is contended. A cancel that reached a task between two of its waits was taken by the record of the call in between and dropped, the task's later waits could not be canceled, and its group's cancel waited forever (relic's lfs cancel sweep, a reactor deadline watcher parked in its `Deadlines.deinit`, macOS push run 45486356538). `FaultIo.Tasks.protect` sets the protection, through the base by default; a simulation's fault part sets none, since no allocator reaches a simulated task's cancel and a call through the base would take a step of the run. A base without cancelation, as std's `Io.failing`, whose protection calls are unreachable, is neither asked nor set.
- A planned fault that `FaultIo` cannot hold for memory (a cancel, a short operation's buffers, a batch's state) is counted (`FaultIo.faultsNotMade`), and `everyFault` fails a run with any as `error.OutOfMemory`: the fault was silently not made, so the run passed as clean and the sweep counted a fault it never injected.
- `shakedown-fuzz` reads the input Zig saved through aegis's whole-file read, and returns a cancel there, where std's `readFileAlloc` could lose a cancel on the file's length and the program reported the input as unreadable.
- `FaultIo.allocator` refuses every resize and remap without asking the child, as `alloc.NoResize` does, where it passed the child's answer through: whether a block grows in place depends on what the child held before the run (`std.testing.allocator` fills its buckets in order), so the same remap was in place in a clean run and refused in its faulted rerun, and `everyFault` called the run nondeterministic at a call no fault touched (uplink's riscv64 TLS sweeps, release run 43875177668). Each growth is now an allocation and a copy in every run; the refusal still takes its step and is traced, and `everyFault` no longer tries a fault on one.
- `everyFault` names both sides of a nondeterministic run: after the faulted run's records, the report (`EveryFaultReport.Failure.trace`) shows the clean run's, from a little before the first difference to a little past the fault's step, where it showed the faulted run's alone and the call the clean run made there could not be seen (uplink's TLS sweeps on riscv64, release run 43786929194).
- shakedown-fuzz names a leak: a case that ends the process on the testing allocator's leak check (Zig's fuzzer exits 1 with no panic) is a finding that says `leak`, its message the first leaked address as the allocator logs it, and its stack each leak with the stack of its allocation, where it read `crash, exited with code 1: no panic message printed`, like a budget exit (hull's and parallax's leaks). `findings.leakMessage` and `findings.leakStack` read them, and `Crash.leaked` says which ending it was.
- A simulation's region lands at its fixed address on FreeBSD: FreeBSD takes an address hint below the data segment's limit as no hint and mapped the region elsewhere, so its addresses did not repeat from run to run. It now asks with `MAP_FIXED` and `MAP_EXCL`, which fails rather than replace a mapping where the address is taken.
- The test that reads a thread blocked in the kernel compares two readings both taken while the thread waits: Linux gives a thread's CPU clock and state in two reads, so the first reading to see it blocked could hold a CPU time from just before it blocked (arm64 Linux, riscv64). Where the system names no thread (FreeBSD), the test is skipped, where it waited forever for the thread to name itself.
- The file conformance check keeps its scratch directory under `.zig-cache/tmp`, as `std.testing.tmpDir` does, not in the tree the tests run from: on a FreeBSD test machine that tree is the host's 9p share, where a read does not see a write through a shared map.
- Development: the process tests' child programs write standard output through a streaming writer, where a positional one wrote it at an offset: output redirected to a file the child was appending to was written over from the start.
- shakedown-fuzz keeps a compile error's own line in a session it reports with nothing a check said: `path:line:column: error: message` and the notes after it, where only lines that begin with `error:` were kept and the report's tail was the failed build's command line (hull's fuzz job, release run 43792022761).
- A searched simulation's tasks no longer share actor numbers past `1 << 24` tasks: a task's number was its id joined bitwise to the simulation's space, so the ids past the space ran into the next simulation's numbers, and a search took two tasks for one. Each task now gets the next number of its simulation's space as it is spawned, the same numbers as before below that, and a searched simulation that has issued them all cannot start another task (`SystemResources`, as one that has issued every id cannot). Elsewhere, where a number only seeds a task's random bytes, they wrap in the space.
- A `check` case that ends its process (a panic, `unreachable`, any failed safety check: what aborts) prints the tape it drew on the way out, after the panic's message and stack: `shakedown: a case ended the process; SHAKEDOWN_TAPE=<tape> replays it`, from a SIGABRT handler `check` installs in test builds on POSIX hosts. `shakedown-fuzz` takes that tape for the finding, where it read the input Zig's fuzzer saved, which under Zig 0.17 need not hold the case's draws (a property's draws come from the fuzzer by call site): riverrun's proof property reached `unreachable` under `--fuzz`, was saved as the empty input, and its replay passed, so it could not be found again. The finding keeps the panic's stack too (`stack:`), where it kept the message alone, and says where its tape came from (`tape:`). The same line makes a crash in `check`'s own seeded cases replayable.
- `shakedown-fuzz` keeps a crash: a property that panics (or a test the fuzzer's session ends by a signal or an exit) is a finding, written as a failed property's is, `test`, `error` (the ending and the panic's message), `found` and `minimal` first, which preflight's fuzz steps read, then the input Zig's fuzzer saved, as hex, and whether its tape (the input's 8-byte draws, as `corpus.fromTape` writes them; the empty input is the empty tape) crashes again when replayed outside the fuzzer. It reported "the session failed with nothing check reported" and the last 4000 bytes of output, which a long stack trace filled, the message above it cut, and the input left in the cache for the next session to overwrite (riverrun's fuzz step, a 0-byte input). A crash is not shrunk: it ends the process that would shrink it. A session that fails otherwise prints the output's panic and error lines ahead of its tail.
- `shakedown-fuzz` names a session whose test binary lists no instrumented code (a coverage file with `pcs_len` 0, which Zig's build runner calls corrupted: gantry's run 43684532407): the build compiled the tests without the fuzzer's instrumentation, as the self-hosted x86_64 backend does, and LLVM is asked for with the package's option through `--build-arg` (preflight's `-Dci-fuzzing=true`, from 42a0de4).
- A simulated connect returns the socket with its own end as its address, the source the peer sees, as a kernel's connect reads it back (`Io.Threaded` asks `getsockname`); it returned the destination. A program that read its stream's local address (uplink's `Dialed` documents `stream.socket.address` as the local end) got the peer's on the simulation.
- A simulated stream socket answers Windows' AFD `PARTIAL_DISCONNECT` as the system does: `SEND` and `RECEIVE` end those directions, and `ABORTIVE` ends both at once, what was in flight lost and the peer reset, its handle left for its owner to close; every operation under way on it ends. It answered `STATUS_INVALID_HANDLE`, so on Windows reactor's deadline abort ended nothing, and a read past its deadline waited for ever.
- A simulation's write to standard output returns a cancel the process's Io answers it with, where the cancel was dropped and the write failed with `error.Unexpected` against the simulated disk: a simulation run in a task of a real Io that was canceled lost that cancel. An operation and a batch's await carry it to their caller, and a batch keeps the submissions not yet completed.
- `short(0)` is refused on `fileReadPositional` (`FaultNotApplicable`), and `everyFault` no longer tries it there: a positional read that moves nothing is the end of the file, so the fault faked a short file the code under test could not tell from a real one, where a streaming read's 0 is no progress. A faulted positional read is an error (`fail`, `fail_after`) or a real short read (`short(n)`, n > 0).
- A fault FaultIo answers in place of a call keeps what the call owes its caller on an error. A failed or canceled `netLookup` closes its `resolved` queue before it returns, as `HostName.lookup` promises even on error, where a reader of the queue (reactor's resolve, std's `connectMany`) waited forever. A canceled `groupAwait` returns only once every member of the group has run, as `Group.await` promises: the cancel goes to the members and they are waited for. The write-file calls (`netWriteFile`, `fileWriteFileStreaming`, `fileWriteFilePositional`) are never failed with `ReadFailed` or `EndOfStream`, which their caller reads from the file reader's own state, which a call not made never sets (`FaultNotInErrorSet` in a plan). Every other slot was checked and owes nothing on an error: a handle it would hand back is not made, a batch stays the caller's to cancel, an out-buffer is not read past an error.
- `everyFault` compares a faulted run with the clean run by step, not by the order calls returned in. A fault that ends a waiting call early (a server's accept, a read another task waits on) moved that call's record ahead of later ones, and the run was called `Nondeterministic` though it made exactly the clean run's calls; every sweep of a server stopped at its accept loop. Up to the fault's step a run must still make exactly the clean run's calls, the same call with the same arguments at the same step, and every call that returned before the fault fired must have returned as it did; only a call still waiting then is excused its outcome. `EveryFaultReport.excused` counts those, `IoTrace.entriesKept` gives each record's step and hashes (`IoTrace.Entry`) in `.all` and `.last`, and `IoEvent.callHash` hashes a call without its outcome. everyFault's doc says to make every call through the faulted `Io` inside `run`.
- A simulated connection to a loopback address comes from that loopback address, as a kernel's does: the server sees its client at 127.0.0.1 or ::1, where it saw the node's own address (a proxy's `Forwarded: for=` and any check of a client's address read wrong).
- A fault FaultIo answers in place of a call is recorded before what the call owes runs: a `groupAwait` canceled in its place cancels the group's members, whose calls return `Canceled`, and their records now come after the fault's, where `everyFault` excuses a call that was still waiting when the fault fired. Before, they came first, were compared with the clean run's and failed the sweep as `Nondeterministic` (found by uplink's TLS server sweep on the simulated network).

## [0.6.0] - 2026-10-28

### Breaking

- `FaultIo.last_batch` (private, though declared `pub`) and a batch's `batch` are aegis pointer cells (`aegis.Atomic(?*T)`, aegis 0.2.3), where they were `std.atomic.Value`: same orderings, no escape.

### Changed

- Pins aegis 0.2.3 and preflight 0.18.4.
- Pins shuttle 0.5: the simulation's fibers are typed contexts, each started with its baton and switched with no message, so the start no longer casts its argument back.
- Pins shuttle 0.5.0.

## [0.5.0] - 2026-10-27

### Breaking

- `Sim.Watchdog.Watched` reads aegis cells: `running` an `aegis.Atomic(TaskId)`, `calls` an `aegis.Atomic(Sim.Watchdog.Calls)`, `stuck` an `aegis.Atomic(Sim.Watchdog.Stuck)` (`running` or `stuck`, no longer a bool), `runner` an `aegis.Atomic` of the thread. `Sim.Watchdog`'s thread is `started()`, no longer a field.
- `FaultIo`'s fields are its own: the plan, trace, path table, seed, cancels held and batch states sit behind its lock, and its counts are aegis cells. Read them through `trace()`, `fired()`, `count()` and `steps()`, as before; `fired` takes a `*FaultIo`.
- The allocators' and `Steps`' counters are aegis `Atomic` cells (`Erased.unerased_count` and `unseen_count`, `Unwiped.count` and `unseen_count`, `LockProbe`'s, `Steps`'); read them through their functions.

### Changed

- Pins aegis 0.2.1.
- Every lock holds what it guards (aegis `BlockingGuarded`: `FaultIo`'s, `Clock`'s, the watchdog's), and time from std enters as aegis's checked nanoseconds, saturating past ±292 years as before, in one conversion that `Clock` and the simulation share.
- A simulated task's life is an aegis `state.Machine`: a move it does not allow stops the run instead of leaving the scheduler in a state no edge reaches.
- The conformance files check reads its file back with `aegis.own.readFile`, which states the file's length before it reads, so a simulation's trace of the conformance workload changes.
- Pins shuttle 0.4.0.

## [0.4.18] - 2026-10-25

### Added

- `Sim.Fs.Snapshot.digest`: a tree's identity whatever history and inode numbers reached it (every path in name order, which of them name one inode, each inode's kind, metadata, bytes, target and damage; inodes no path reaches left out), 128 bits. It keeps each file image's digest in a `Sim.Fs.ImageDigests`, which holds the image, so the states of one crash point, sharing every file none of them changed, hash each file once.
- `EveryFaultReport.repeated`: the crash states `everyCrash` did not recover again.

### Changed

- Pins preflight 0.17.3.
- `everyCrash` recovers each distinct crash state once: a state an earlier crash point already left (the same `digest`) is counted in `repeated` and not recovered again, since recovery sees nothing but that storage. Most points of a long operation leave the states the points before it left; relic's crash test of maintenance's loose-objects task made 31,520 recoveries of 447 distinct states.

### Fixed

- The watchdog counts the time a task could run, not real time: its thread's CPU time, and all the time the thread is blocked in the kernel, where it could not have made a call either. On a loaded Mac a task's thread waited for a CPU a whole watchdog time after the mark, and the watchdog aborted the process over a task that had not had the time to reach its call (sim_test's 50 ms watchdog test). The watchdog reads the thread from its own: `/proc/self/task/<tid>/stat` and the thread's CPU clock on Linux, `thread_info` on macOS, the system's process snapshot on Windows. Where nothing can be read, real time counts, as before. `Sim.Watchdog.Watched` takes the thread as `runner`, null for none.
- A cancel `FaultIo` planned at a cancelation point under blocked protection landed on a thread none of the base's tasks run on: std's `Threaded` keeps no protection for the test's own thread, and FaultIo asked it. FaultIo now keeps the protection each task sets through it (`swapCancelProtection`) and asks the base only for a task that set none; an `everyFault` sweep of code that blocks cancels around its teardown (relic's lock files) saw a cancel taken in there that a real run never meets.

## [0.4.17] - 2026-10-24

### Changed

- Pins aegis 0.1.17 and shuttle 0.3.3.

## [0.4.16] - 2026-10-21

### Fixed

- On Windows, a simulated process's standard error was taken for its standard output where the test process's two shared one handle, as a hosted runner's steps do: the simulation tells a process's streams apart by the handle its code names. Each simulation, before it runs, now gives the test process standard handles no two of its streams share (each that shares an earlier one's gets a duplicate of it, `SetStdHandle`); a test makes them share and runs a child's output and errors through. conduit's simulated pipes test was red on every Windows leg so.
- The clock stress test steps its clock for the rounds asked, or as many as 20 s of real time holds: on the riscv64 machine QEMU emulates, its thousand waiters ran past the hosted job's limit (811 s on the 2026-10-21 nightly), where they finish in about two minutes in a local VM. The stress is in how the waiters interleave, which the rounds a budget holds still exercise.

## [0.4.15] - 2026-10-21

### Added

- `Sim.Fs.ownership(inode)`: the device, owner and group of the file a stat through the simulation's `Io` reports as `inode` (null for an inode no file has), which `std.Io`'s stat does not carry, so a seam that builds a platform's whole stat over a simulation (airlock's) fills them from the model. `Sim.Fs.Options` names the volume's `device` and the simulated process's `uid` and `gid` (1, 1000 and 1000 by default): a file takes the owner and group at create, a set-owner call through the `Io` changes them, and they persist as the file's other metadata does.

## [0.4.14] - 2026-10-20

### Changed

- `Sim.Fs` finds a name in a directory by a hash every name keeps (the same for any two names the file system calls the same, Darwin's and Windows' folding included), where each lookup compared the name with every entry of the disk; and two crash states compare their entries by the names they share before looking any up. A crash exploration of a git ref update on a Darwin-named disk spent most of its time there.

## [0.4.13] - 2026-10-20

### Added

- `Case.io()`: the `Io` for a case's own work. It is `std.testing.io`, except under the fuzzer, where each input has an `Io` of its own, joined when the input ends. Zig 0.17's fuzzing runner keeps one `std.testing.io` for all of a target's inputs while `std.testing.allocator` is a new one per input, and `Io.Threaded` frees a group's task on the thread that ran it after the group's await has returned, so a property that started tasks on `std.testing.io` could free one into the next input's allocator ("corrupted footer metadata").

## [0.4.12] - 2026-10-20

### Fixed

- `Sim.Fs`: the `createFile` that makes a file with read-only permissions returns a handle that writes it, as POSIX `open` with `O_CREAT` and Windows' `CreateFile` do (the permissions are for later opens); it was `error.AccessDenied`, which stopped git's way of writing a loose object (0444) in a simulation.

## [0.4.11] - 2026-10-17

### Changed

- Pins shuttle 0.3.0 (its pool makes a stack usable when first handed out) and aegis 0.1.12.

## [0.4.10] - 2026-10-17

### Added

- `bench.Row.latency`: a row whose units are timed one at a time, that many, so its median and p99 are a latency distribution's rather than batch means'. For a unit that is a round trip to another process or machine, where a mean hides the tail; each unit is held to `bench.latency_resolution_multiple` (100) clock resolutions. parley's benchmarks time requests to a server process with it.

## [0.4.9] - 2026-10-17

### Fixed

- A simulation's watchdog could abort the process when its own sample came late: it gave a task marked stuck until twice the watchdog time after the task's last call, so a mark taken late (the watchdog's thread descheduled on a loaded host) left the task no time to reach the call that ends the run. The second watchdog time now counts from the mark (cloak's suite aborted once in the VM just after its restart).

## [0.4.8] - 2026-10-17

### Fixed

- `leak.run` refuses options whose measurements past the first round cannot reach the floor below which a test says nothing (`leak.floor`, 10 000): such a run reported a |t| of zero, "no leak", having tested nothing (cloak's RSA row did).

## [0.4.7] - 2026-10-17

### Added

- `leak`: timing-leak tests, whether an operation's time depends on its secret input. Two classes of input, a fixed one and random ones, are measured interleaved in a random order and compared with Welch's t-test, uncropped, cropped at a hundred percentiles and in second order (dudect). For the built code a constant-time claim rests on: cloak's kernels first.

## [0.4.6] - 2026-10-17

### Fixed

- `gen.any` draws slices: drawing a type with a slice in it failed to compile (the length of a nested list was computed as a shift of an untyped constant by a run-time amount), so a property over such a type could not be written.

## [0.4.5] - 2026-10-15

### Fixed

- `Clock` reports a cancel to a timed wait whose deadline has already passed: `futexWait` returned at once, as a timeout, and a canceled task waiting in a loop of such waits never saw its cancel (a test bounded by real time looped 10 s). It returns `error.Canceled` when one is pending, as its `sleep` did and the base's own wait does. A read blocked in the kernel is the base's, untouched by the clock.

## [0.4.4] - 2026-10-15

### Added

- A fault plan's `.nth` trigger takes `after`, another entry's index: its calls count only once that entry has fired. A fault meant to follow another (a cancel found by the look after a write that made no progress) is placed by the plan, whatever calls a concurrent task makes before it (conduit's InputWriter test took a cancel check from the writer's own wait as the one it meant, on a riscv64 kernel's timing).

## [0.4.3] - 2026-10-14

### Fixed

- The simulation's watchdog starts its thread with the stack std gives a thread, where it asked for 64 KiB, and a `.threads` simulation gives each task's thread at least 256 KiB whatever `stack_size` asks: libc refuses a stack below its minimum (glibc's is 128 KiB on aarch64, where std asserts on the refusal), so a test linking libc there, a ThreadSanitizer run among them, crashed at the first watched simulation (eleven of aegis's tests).

## [0.4.2] - 2026-10-14

### Added

- Properties for the three parsers of what reaches shakedown from outside: a tape written as text parses back to its choices (`SHAKEDOWN_TAPE`), benchmark rows parse or are refused whatever the bytes, and the fuzz runner's findings borrow from the output they are read from.
- `gen.bytesInto`, a prefix of a buffer of any length filled with any bytes, and `gen.mutated`, a parser's input made from its examples with a few edits (a byte changed, the tail cut, bytes added), or else any bytes: the simplest is the first example whole, so a failure shrinks toward input the parser accepts. Four packages kept a copy of one or the other.

### Changed

- A simulation reserves its regions on riscv64 and loongarch, where std's Linux map flags name no NORESERVE and the build failed; a reservation with no access is charged no commit there either.
- shakedown's own suite names itself `shakedown`, so preflight's runner finds the quarantine it backs `std.testing.allocator` with in the hardened run.

## [0.4.1] - 2026-10-13

### Changed

- The fiber executor runs on shuttle 0.2: a fiber keeps its stack beside its context, which no longer carries it. Pins shuttle 0.2.0.

## [0.4.0] - 2026-10-13

### Breaking

- shakedown depends on [shuttle](https://github.com/pedronaugusto/shuttle) at run time: a simulation's fibers are shuttle's contexts, on shuttle's stacks. A project that depends on shakedown fetches shuttle with it, and one that pins shuttle itself shares the one revision bay selects.

### Changed

- Fibers run on Windows too, and `.fibers` and `.auto` take them there: Win32 fibers retire, as shuttle's switch keeps the thread information block's stack bounds on the running stack, so the system grows a task's stack, raises its stack overflow and walks it as on a thread's own.
- Fibers run on riscv64.
- The context switch, the first frame, the ThreadSanitizer annotations and the bounded frame walk are shuttle's; the executor keeps the threads kind.
- Pins preflight 0.4.3.

## [0.3.2] - 2026-10-13

### Fixed

- `Sim.Options.stack_size` defaults to a megabyte on Windows (256 KiB elsewhere): std's NT path conversion needs more than 256 KiB in a Debug build, so code under test that opens a file overflowed its task's stack.

### Changed

- Pins aegis 0.1.3 and preflight 0.4.0.

## [0.3.1] - 2026-10-12

### Changed

- The benchmarks take shakedown from preflight, which adds the one the package declares, where their imports gave it a second time.
- The README says what a build without bay must do for one aegis: pin the aegis release shakedown pins, and ask for both with the same target and mode.

## [0.3.0] - 2026-10-12

### Breaking

- `.aegis = .consumer` and `useAegis` are gone. bay gives a graph one version of each package, so a project with aegis in its own graph and shakedown already share one, and nothing binds them by hand. aegis is a plain dependency of shakedown, no longer lazy.

### Changed

- Pins aegis 0.1.1.
- The benchmarks and the 32-bit check take shakedown's own module, where they built a copy of it to bind aegis to.

## [0.2.6] - 2026-10-12

### Changed

- Pins preflight 0.3.4.

## [0.2.5] - 2026-10-12

### Changed

- The context switch is a function per architecture; 0.2.4's own source checks refused the one that held both for its length. Nothing a user sees changes.

## [0.2.4] - 2026-10-12

### Fixed

- Simulations on fibers on x86_64 keep what the switching code holds in vector registers. The context switch declared them clobbered only by their AVX-512 names, `zmm`, which the compiler does not take on a CPU without AVX-512, so optimized code kept values in `xmm` registers across a switch for the next task to overwrite. The switch declares them as `xmm` and `ymm` too.

## [0.2.3] - 2026-10-12

### Fixed

- Simulations on fibers run right in optimized builds on aarch64. The context switch declared the link register clobbered by the name std gives it, `x30`, which the compiler does not take for the link register, so optimized code kept a pointer in it across a switch, and read through a code address once back: a crash or a corrupt value in ReleaseSafe and ReleaseFast on aarch64 (macOS and Linux). The executor's switch declares it as `lr`.
- A task blocked on a fiber records where it waits by walking its frames inside its own stack. std's unwinder, on aarch64 Darwin, restores a frame's saved registers reading up from its frame pointer, which past the fiber's first frame reads beyond the stack and faults; the crash handler then hung on the unwinder's own lock.

## [0.2.2] - 2026-10-12

### Added

- `CheckOptions.fuzz`: false keeps a check from the fuzzer, for a test that asserts how `check` ran (its cases, its seed, the error it returned, its report). Under the fuzzer `check` runs the fuzzer's inputs instead, and such a test failed there on every input.

### Fixed

- Simulations on fibers run under ThreadSanitizer: each fiber is made known to it and each switch announced. It followed the thread by its stack, read one fiber's stack as another's, and crashed or hung.
- A region lands at its fixed address under ThreadSanitizer too. The address it asks for elsewhere is ThreadSanitizer's shadow memory on x86_64 Linux, so its addresses did not repeat there.

- A task reused for another job is reset field by field, leaving its context alone: on the threads executor its thread waits on the context's turn while the next job is laid out, and the whole task was copied over it, the turn included, which ThreadSanitizer reports as a race.

## [0.2.1] - 2026-10-12

### Fixed

- A fiber on x86_64 starts its function with the stack a call leaves it, 8 mod 16. It started 8 bytes off, and code built optimized, which moves 16 bytes at a time to and from the stack on that promise, faulted: every simulation on fibers crashed in ReleaseSafe and ReleaseFast on x86_64 (Linux and macOS).

## [0.2.0] - 2026-10-11

### Breaking

- shakedown is developed with [bay](https://github.com/pedronaugusto/bay): preflight is a dev dependency, and the tests, fault programs, example, consumer checks and benchmarks are the development build's (`bay test`, `bay check`, `bay bench`). What a project that depends on shakedown builds is unchanged: the module and the two programs.
- `shakedown-fuzz --bay <path>` builds the package's step as `bay dev <step>`, for a package developed with bay.
- `CrashEveryFaultOptions` is `EveryCrashOptions`, and `EveryCrashError` names
  what `everyCrash` returns.
- `alloc.Unwiped.expectNone` decides per block: a free through `rawFree` is
  seen in every build, and only a block `Allocator.free` overwrote first
  (`unseen`) makes it skip. It skipped in every Debug and ReleaseSafe build.

- `Case.sim` allocates the simulation from the case's arena: a case that
  allocates and frees heavily in one long simulation keeps its peak until the
  case ends. A search or a property pays no allocator per case for it.
- A connected stream that closes having read all it was sent closes in order:
  its peer reads what was sent, then the end of the stream; a write to it then
  resets the writer. A close leaving bytes unread resets the peer, as before.

- `Sim` spawns processes: `std.process.spawn` and `run` start the programs
  registered on `Sim.programs()`, and fail with `FileNotFound` for any other,
  where every process call failed with `Unexpected`. `TaskReport.Waiting` adds
  `process`, a wait for a simulated process to end.

- shakedown depends on [aegis](https://github.com/pedronaugusto/aegis), whose runtime is
  `std` only: the id, byte-count, limit and lock types below are its. A consumer
  fetches it with shakedown.
- `Sim.Event.task` and `.node`, `TaskReport.id` and `.node`, `TaskReport.Waiting.task`
  and `Trace.Record.task` are `TaskId` and `Sim.NodeId`, distinct id types, in place
  of `u32`; `.raw()` is the number. A trace records the same numbers, so its hashes
  are unchanged. `Record.task` is `ids.outside`, not 0, for no task.
- `Sim.Options.stack_size` and `alloc.Quarantine.Options.reuse_after` are byte counts
  (`aegis.units.Bytes(usize)`), in place of `usize`: `.stack_size = .fromRaw(64 * 1024)`.
- `Sim.init` and `DeterminismError` add `InvalidSchedule`, for a `pct` schedule
  whose `depth` is not 1 to 16 or whose `length` is 0, which were a failed
  assertion in Debug and out-of-range memory use in release builds.
- `Trace.Mode` `.window = 0` and `.last = 0` keep no records, as `.off` does, in
  place of a failed assertion.
- A task whose context or result wants more alignment than a task frame gives (64
  bytes) cannot start: `async` runs the function at once, `concurrent` returns
  `ConcurrencyUnavailable`. It was a failed assertion in Debug and a misaligned
  frame in release builds.
- A free of memory `alloc.Quarantine` never gave out stops with a message in every
  build, where it reached `unreachable`.

- `bench.Row(Context, WorkloadError)` and `bench.run(WorkloadError, ...)`
  declare finite callback errors; `bench.RunError(WorkloadError)` composes them
  with runner failures instead of widening the public API to `anyerror`.

- `Sim.Event` and `TaskReport` add `node`. The conformance golden changes because
  every trace now records an Io namespace; scheduler choices are unchanged.
  `Sim.init` and `DeterminismError` add `InvalidLink` for invalid network setup.


- Benchmark JSONL uses the shared `bench.Result` schema, with ns/unit samples
  and provenance, replacing the repository's former aggregate-only rows.

- `Sim` now simulates file and directory calls by default. Set `Options.fs = null`
  to disable storage. Its conformance trace digest includes filesystem inputs.
- `EveryFaultReport` adds `bounded`, the count of crash points whose disk-image
  enumeration exceeded the requested bound.

- `IoFault` has `fail_after`, `spurious_wake` and `stall`: a switch over it names
  them.
- A planned `cancel` lands only where std would deliver one: under blocked cancel
  protection the call is made, and the trace records it unfaulted. `everyFault`
  tells `check` no fault was injected in such a run.
- `FaultIo` counts, steps, plans and traces each operation of a `Batch` once, as
  a call of its own, so steps and counts of code that batches include them.

### Added

- A seam's raw sync on `Sim.Fs` (`flush`, `flushDir`) made by a simulated task
  is a step of the run like any `Io` call: the schedule may switch there, it is
  a crash point of `everyCrash`, a search sees it touch the disk, and the trace
  records it as a foreign call. airlock's simulated route syncs through it.
- `shakedown-fuzz --step <name>` fuzzes a step other than `test`, one whose
  every test binary has a property (the fuzzer refuses a binary with none);
  shakedown's own is `unit`, the suite alone.
- `Sim.programsOf(io)` and the process seams on `Sim.Programs`, for a package
  whose own calls start, signal and wait for processes past `std.process`:
  `terminal` (a master and a slave, one file each, over two pipes and a
  window size; the slave is a terminal to a program), `pipe`, `windowSize` and `setWindowSize`, `end` (a child ended as
  a term at once, as an uncaught signal does), `poll` (a wait that does not
  wait) and `waitFor` (a wait with a deadline). Each is a step of the run.
- A pipe end handed to a child (`StdIo.file`, `.inherit`) is the child's own
  copy, as an inherited descriptor is: the parent closing its end leaves the
  child's open, and the other side sees the end of the stream only when every
  copy is closed. `File.isTty` and the ANSI calls on a pipe end answer as a
  pipe does, where they returned `error.Canceled`.
- `Sim.fsOf(io)`: the simulated disk an `Io` of a simulation works on (its
  node's), null for any other `Io`, so a seam whose raw calls go past the `Io`
  makes them on the simulation whenever it is handed one.

- `shakedown-fuzz`: continuous fuzzing of a package's properties, its corpora
  in a store outside the package, each failure shrunk and written down as the
  regression to commit. `SHAKEDOWN_TAPE` now shrinks the tape it replays.

- `crashreplay/` (`zig build crash-replay`): real crash replay under
  dm-log-writes on Linux, by hand, checking that every state a real file system
  recovers to is one `Sim.Fs` reaches. ext4, xfs and btrfs, five workloads: every
  recovered state is in the model.

- `alloc.Erased`: checks every block is erased, every byte zero, by the time
  it is freed; valid in every build for frees through `rawFree`, and it counts
  rather than passes the frees `Allocator.free` hid.

- `.aegis = .consumer` and `useAegis` (build.zig): a project with aegis in its own
  graph binds shakedown to it, so its tests link one aegis and shakedown's types
  are the project's own; aegis is now a lazy dependency of shakedown.

- `explore`: a property run once for every way its choices can go, its
  simulations on the new `Sim.Schedule.bounded` (preemption-bounded, every
  switch a choice), with dynamic partial-order reduction and sleep sets;
  `ExploreOptions.memory = .per_process` takes nodes and simulated processes for
  separate memories. Finds the four planted bugs and proves their fixes within
  two preemptions. `Source.Chooser` is the backend a search drives a source with.

- Simulated processes (`Sim.programs()`, `Sim.Options.programs`): a real
  `main` registered by name runs as a process when `std.process` spawns it, with
  its own tasks, pipes or files for its standard streams, environment, working
  directory, heap and arena; `Child.wait`, `kill` and `std.process.replace`
  work as on a real system, and a killed process or a node that goes down gives
  back the files, locks, sockets and memory it held.

- `alloc.Unwiped`: an allocator that scans every block as it is freed for bytes that
  must not outlive their owner (keys, tokens, passwords), counts the blocks that
  held one and keeps the first with the frames of its free. It refuses resizes, so a
  moved or shrunk block is seen with the contents it had. `Unwiped.sees` says whether
  the build shows it a free's contents: `Allocator.free` fills the block with
  `undefined` first where runtime safety is on, and `expectNone` skips the test there
  instead of passing it.
- `alloc.LockProbe`: an allocator that counts the calls made while a lock is held
  and keeps the first with its frames. `Held.guarded`, `Held.flag`, `Held.mutex` and
  `Held.spinMutex` read an aegis lock (`Guarded`, `BlockingGuarded` or `Order.Ordered`, through its
  own `isHeld`), an atomic flag, a `std.Io.Mutex` and a `std.atomic.Mutex`.
- `bench.Row` states what its batches need, outside timing, in the declared error
  set of the workload: a `fixture` (`setup`, optional `teardown`) whose `lifetime`
  the workload chooses, `.row` (built once, every warmup, calibration and sample
  meets it warm) or `.batch` (built for each batch alone); `stage(ctx, units)` and
  `settle(ctx, units)` around every batch; and `grow = false` for a workload whose
  every unit needs its own stage, which takes samples of exactly `initial` units and
  refuses one too short to read. Each hook that succeeded is followed by its
  counterpart, even when the workload fails; the first error is the one returned.

- `Machine(Model)`: bounded stateful command generation, preconditions, pure
  transitions, driver postconditions, validated replay and shared tape shrinking.
- `linearizable`: deterministic model checking of invocation/response histories,
  real-time ordering, witnesses and explicit unknown outcomes for incomplete or
  bounded searches, with cancellation and allocation failure cleanup.

- B5 simulated TCP, UDP, Unix sockets, node-local disks and DNS, deterministic
  link latency/loss/duplication/reordering/bandwidth, partitions, hold/release,
  resets, cooperative node kill/crash/restart, and replay/resource contract tests.
- Network batches retain blocked operations and honor deadlines and cancellation.
  Pooled packets and sockets avoid allocation during warmed transfer and reuse.
- RPC, gossip and model message rows use the shared measuring module. CI and
  workflow generation now use preflight's published integration seam directly.

- `bench`: named workloads and units, warmup, bounded clock-resolution-aware
  batches, retained samples, best/median/p99, throughput and JSONL provenance.
  Smoke runs execute each workload once without timing.
- The `shakedown-bench-compare` executable and dependency artifact compare two
  JSONL runs, report observed noise and flag changes outside it without timing
  pass/fail. Deterministic statistics, serialization, comparison and fake-clock
  contracts cover measuring; shakedown's own rows use it.

- `Sim.Fs`: a directory tree, synthetic handles, sparse copy-on-write pages,
  symlinks, hard links, permissions, virtual timestamps, locks and explicit mmap
  synchronization, all through the simulation's existing `Io`.
- Separate live and persisted state, sector tearing, reordered writes, strict
  and ordered metadata, `crashStates`, snapshots, and raw `flush`/`flushDir`
  writeout, barrier, data and full durability for seams. Materializing crashes
  and iterators returns allocation errors explicitly. `os_crash` distinguishes
  writeout durability from power loss.
- `everyCrash` checks recovery at every call boundary over bounded, distinct
  persisted disk images; reports include incomplete bounds and recovery traces.
  `IoFault.crash` abandons simulation tasks without executing defers.
- Storage corruption, latent read errors, misdirected writes, byte capacity,
  POSIX/Darwin/Windows names and configurable timestamp granularity.
- File conformance against std's Threaded Io, differential operation properties,
  airlock durability-contract checks and filesystem benchmark rows.

- `IoFault.fail_after`, a lost answer: the call is made, then returns the error.
  `EveryFaultOptions.lost_answers` tries it at every step that can lose its
  answer.
- `IoFault.spurious_wake`, a futex wait woken by no one; `IoFault.stall`, a call
  that waits until a cancel ends it, and a batched operation kept pending until
  its batch is canceled, so an await waits out its timeout.
- `IoFault.Callback.then`: what happens to the call once the callback has run, a
  fault of its own, checked with the plan.
- `Clock.Options.advance`: `.auto` fires each timer as it is armed, the clocks
  moving to its deadline and `late` past it.
- `Sim.Watchdog` and `Sim.Options.watched_by`, a watchdog several simulations
  share; `check` shares one among its cases' simulations, which no longer start a
  thread each.

### Fixed

- Fuzzing a `check` property gives each input a runner of its own. The test runner checks for leaks after every fuzz input, and a shared runner kept its arena between inputs, so a fuzz run failed with a false leak at the first input that grew it.
- Under `--fuzz`, a property whose cases allocate failed every input with a leak:
  the runner kept its arena and tape for the next input on the test's allocator,
  which the test runner checks after each one. It keeps them on the page allocator.

- A `Sim` directory listing resumes after the last entry it returned, by a
  cookie each entry keeps, as readdir does: a listing that removes what it
  lists (a prune of temporary files) no longer skips the entry after each one
  removed. The conformance golden changes with it.

- `Sim.Fs.crashStates` tries each subset of pending effects in the orders that
  can leave different trees, those where conflicting effects (one sector, one
  file's length or metadata, one name) trade places, rather than every
  permutation: the same states, checked against every order by a test, at a
  cost that a batch of three files no longer makes factorial.

- `check` fuzzes under `zig build test --fuzz` in a project that depends on
  shakedown: it asked its own module's `builtin.fuzz`, which a dependency is
  built without, so no property was ever a fuzz test outside this repository.
  It now asks the test runner.

- Isolate generated benchmark provenance files and check full native Windows stack-fault statuses, rejecting ordinary exit code 5.

- Portable `Source.integer` and enum, choice and float generators compile on
  32-bit targets while preserving seeded draws and replay.

- Determinism captures a tagged outcome; successful runs do not compare an
  inactive error field.

- `recancel` after a cancel `FaultIo` landed re-arms it for the task's next
  cancelation point, instead of reaching a base that never canceled the task,
  where std's threaded `Io` panics. std's `Queue` does so after a partial put.
- Every call a `Sim` does not simulate yet that can return `error.Canceled` is a
  cancelation point, as are `lockStderr` and `tryLockStderr`.
- A `Clock`'s timed batch wait whose timer has fired looks once more without
  waiting, instead of waiting out another `recheck`.

- `Layer(State, overrides)`: an `Io` that overrides some vtable slots, keeps its
  state in itself and forwards every other slot to its base.
- `Clock`: a manual clock over any base `Io`, with separate awake, boot and real
  clocks, suspend and wall-clock steps, timers fired in deadline and arming order,
  and `awaitArmed`, bounded by an `Io.Timeout` on the base, as the barrier
  before `advance`.
- `alloc.Counting`, an allocator that counts calls, refusals and bytes live, at
  their peak and in total.
- `alloc.Quarantine`, an allocator that never hands out an address twice and can
  end each block at an inaccessible page.
- `alloc.NoResize`, an allocator that refuses every resize and remap, so the
  allocation count `std.testing.checkAllAllocationFailures` depends on repeats
  from run to run.
- `corpus.entry`, `corpus.entries` and `corpus.encode`, which build
  `std.testing.Smith` inputs at compile time, `corpus.fromTape`, which turns a
  recorded tape into one, and `corpus.repeat`, text written any number of times
  as a static constant.
- `Source`, the one source of random decisions: a seeded generator whose draws
  are fixed per seed, a recorded tape replayed, or the fuzzer's input. A
  recording source keeps every draw, with its bound, on a tape grouped into the
  spans `begin` and `end` mark; a choice of 0 is always the simplest.
  `integer` draws edges and small values more often, and `more` decides one
  more element of a list.
- `gen`: integers, ranges, floats, booleans, enums, `oneOf`, `weighted`,
  slices, strings (ASCII, UTF-8 or bytes), `any` value of a type by reflection,
  and `filter`, each laid out so that a smaller tape is a simpler value.
- `check`: a property run over the committed regressions and then seeded
  cases, its failures shrunk on the tape and printed with the tape that
  replays them, its notes and its error return trace; `SHAKEDOWN_TAPE`,
  `SHAKEDOWN_SEED` and `SHAKEDOWN_CASES`; under `--fuzz`, the same property on
  the fuzzer's input. `CheckOptions.diagnostics` takes the failure as a
  `CheckReport` instead of printing it.
- `Sim`: a simulated `Io` that runs tasks one at a time on fibers, Win32 fibers
  or threads, with the `fifo`, `random` and `pct` schedules, virtual time that
  moves to the next timer when every task waits, futexes, groups, select and
  cancelation, every choice std leaves open drawn from one source, and outcomes
  that name each waiting task of a deadlock with its stack. `start`, `step`,
  `runFor`, `runUntil` and `at` drive it a frame at a time; `Options.faults`
  puts a `FaultIo` outermost; `allocator` lays memory out alike in every run;
  a watchdog ends a run whose task stops calling into it. `Case.sim` makes one
  whose schedule shrinks with the case.
- `expectDeterministic`, which runs a body twice from one seed and names the
  first call, or the first step's state checksum, that differs.
- `conformance`, std's `Io` guarantees as checks to run against any `Io`.
- `panic`, a panic handler that prints the seed, tape and last calls of the
  simulation a task panicked in.
- `FaultIo`: an `Io` that counts, traces and faults every slot and operation by
  plan, with paths for opened files and directories, seeded `io.random`, an
  allocator under the same plan, and `beginForeign` and `endForeign` for a
  seam's own calls.
- `Plan`, `Trace`, `Steps` and `Match`, the generic plan, trace and step counter
  `FaultIo` is built on, for a package's own call types. A trace in `.window`
  mode keeps the newest records and the rolling hash and nothing that grows
  with the run.
- `everyFault`: every single fault at every step of an operation, with a check
  that every faulted run made the clean run's calls up to its fault. Each run is
  checked before its `tearDown`, every run draws `io.random` from the seed in its
  options, and `EveryFaultReport` frees its trace with the allocator it was made
  with.

### Changed

- Pins aegis 0.1.0.

[Unreleased]: https://github.com/pedronaugusto/shakedown/commits/main
