const std = @import("std");

/// What a project that depends on shakedown builds: the module, and the two
/// programs build tools take from it, the benchmark comparison and the
/// fuzzer. The tests, programs, example and gate are `dev`'s.
pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    //=====================================================================
    // The module. Pure Zig over `std` and aegis, whose runtime is `std` only:
    // nothing to link and no build options, so nothing a consumer has to
    // match. It is a test dependency: a package imports it from its test
    // modules and never from production code.
    //=====================================================================

    // aegis's types are in shakedown's API (task ids, byte counts, limits),
    // so a build links one aegis: bay gives a graph one version of each
    // package, the consumer's aegis and shakedown's being the same.
    const aegis = b.dependency("aegis", .{ .target = target, .optimize = optimize });
    // A simulation's fibers are shuttle's contexts.
    const shuttle = b.dependency("shuttle", .{ .target = target, .optimize = optimize });
    const module = b.addModule("shakedown", .{
        .root_source_file = b.path("src/shakedown.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{ .{ .name = "aegis", .module = aegis.module("aegis") }, .{ .name = "shuttle", .module = shuttle.module("shuttle") } },
    });

    // Available to build tools without building tests.
    const comparison = b.addExecutable(.{
        .name = "shakedown-bench-compare",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/bench/compare.zig"),
            .imports = &.{ .{ .name = "aegis", .module = aegis.module("aegis") }, .{ .name = "measuring", .module = b.createModule(.{ .root_source_file = b.path("src/bench.zig"), .target = target, .optimize = optimize, .imports = &.{.{ .name = "aegis", .module = aegis.module("aegis") }} }) } },
            .target = target,
            .optimize = optimize,
        }),
    });
    b.installArtifact(comparison);

    // Continuous fuzzing of a package's properties, off the landing path.
    const fuzzer = b.addExecutable(.{
        .name = "shakedown-fuzz",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/fuzz/main.zig"),
            .imports = &.{ .{ .name = "fuzz_findings", .module = b.createModule(.{ .root_source_file = b.path("src/fuzz.zig"), .target = target, .optimize = optimize, .imports = &.{.{ .name = "shakedown", .module = module }} }) }, .{ .name = "aegis", .module = aegis.module("aegis") }, .{ .name = "shakedown", .module = module } },
            .target = target,
            .optimize = optimize,
        }),
    });
    b.installArtifact(fuzzer);

    // Lists and accepts the snapshots a test run left waiting.
    const snapshots = b.addExecutable(.{
        .name = "shakedown-snapshots",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/snapshots/main.zig"),
            .imports = &.{ .{ .name = "aegis", .module = aegis.module("aegis") }, .{ .name = "shakedown", .module = module } },
            .target = target,
            .optimize = optimize,
        }),
    });
    b.installArtifact(snapshots);
}

/// shakedown's development: its tests, fault programs, example, consumer
/// checks and benchmarks, under preflight's gate. Run through bay, which gives
/// `tools` and holds shakedown as a dependency of this build.
pub fn dev(b: *std.Build, tools: type) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    // The clock's no-lost-wake stress test: how many real threads sit in
    // timed waits, and how many steps the clock moves under them.
    const stress_threads = b.option(u32, "stress-threads", "Threads in the clock stress test (default 1000)") orelse 1000;
    const stress_rounds = b.option(u32, "stress-rounds", "Clock steps in the clock stress test (default 10000)") orelse 10_000;
    const test_filter = b.option([]const u8, "test-filter", "Select tests by name");
    const package = b.dependency("shakedown", .{ .target = target, .optimize = optimize });
    const p = package.builder;
    const module = package.module("shakedown");
    const aegis_dependency = p.dependency("aegis", .{ .target = target, .optimize = optimize });
    const shuttle_dependency = p.dependency("shuttle", .{ .target = target, .optimize = optimize });

    //=====================================================================
    // Tests
    //=====================================================================

    const test_options = b.addOptions();
    test_options.addOption(u32, "stress_threads", stress_threads);
    test_options.addOption(u32, "stress_rounds", stress_rounds);
    const tests = b.addTest(.{
        .name = "shakedown-tests",
        .filters = if (test_filter) |filter| &.{filter} else &.{},
        .root_module = b.createModule(.{
            .root_source_file = p.path("src/tests.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    tests.root_module.addOptions("build_options", test_options);
    tests.root_module.addImport("aegis", aegis_dependency.module("aegis"));
    tests.root_module.addImport("shuttle", shuttle_dependency.module("shuttle"));
    // The suite is shakedown, so it is the shakedown the test runner finds.
    tests.root_module.addImport("shakedown", tests.root_module);

    const test_step = b.step("test", "Run the tests, the fault programs and the example");
    const unit_run = b.addRunArtifact(tests);
    test_step.dependOn(&unit_run.step);
    // The suite alone: what the fuzzer runs (`bay unit --fuzz`), every
    // binary of it having properties.
    b.step("unit", "Run the shakedown suite alone, without the programs and the example").dependOn(&unit_run.step);

    // A build-time API contract: an isolated consumer requests the comparator
    // artifact, using only a path dependency and with package fetching off.
    const empty_packages = b.addWriteFiles();
    _ = empty_packages.add("README", "No packages.\n");
    copyPackage(b, empty_packages, aegis_dependency);
    copyPackage(b, empty_packages, shuttle_dependency);
    const comparison_consumer = b.addSystemCommand(&.{ b.graph.zig_exe, "build", "--build-file", "ci/bench-consumer/build.zig", "--system" });
    comparison_consumer.addDirectoryArg2(empty_packages.getDirectory(), .{});
    comparison_consumer.setEnvironmentVariable("ZIG_GLOBAL_CACHE_DIR", ".zig-cache/bench-consumer-global");
    comparison_consumer.setCwd(p.path("."));
    comparison_consumer.has_side_effects = true;
    b.step("check-bench-consumer", "Smoke-run the comparator as an isolated dependency artifact").dependOn(&comparison_consumer.step);

    // Real crash replay (Linux, root, by hand before a cut; never in CI):
    // what a real file system recovers to under dm-log-writes, against what
    // `Sim.Fs` reaches.
    const crash_replay = b.addExecutable(.{
        .name = "shakedown-crash-replay",
        .root_module = b.createModule(.{
            .root_source_file = p.path("crashreplay/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "shakedown", .module = module }},
        }),
    });
    b.step("crash-replay", "Build the real crash replay (Linux, run as root by hand)").dependOn(&b.addInstallArtifact(crash_replay, .{}).step);
    const crash_replay_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = p.path("crashreplay/main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "shakedown", .module = module }},
    }) });

    // The fuzzing runner's own parts: its command line among them.
    const fuzzer_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = p.path("src/fuzz/main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{ .{ .name = "fuzz_findings", .module = b.createModule(.{ .root_source_file = p.path("src/fuzz.zig"), .target = target, .optimize = optimize, .imports = &.{.{ .name = "shakedown", .module = module }} }) }, .{ .name = "aegis", .module = p.dependency("aegis", .{ .target = target, .optimize = optimize }).module("aegis") }, .{ .name = "shakedown", .module = module } },
    }) });

    // As are the snapshots program's.
    const snapshots_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = p.path("src/snapshots/main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{ .{ .name = "aegis", .module = aegis_dependency.module("aegis") }, .{ .name = "shakedown", .module = module } },
    }) });

    const check_step = b.step("check", "Compile the tests, programs and example without running them");
    check_step.dependOn(&tests.step);
    check_step.dependOn(&fuzzer_tests.step);
    test_step.dependOn(&b.addRunArtifact(fuzzer_tests).step);
    check_step.dependOn(&snapshots_tests.step);
    test_step.dependOn(&b.addRunArtifact(snapshots_tests).step);
    // The replay's own parts are tested and compiled with the rest; the
    // replay itself runs only by hand.
    check_step.dependOn(&crash_replay.step);
    test_step.dependOn(&b.addRunArtifact(crash_replay_tests).step);

    // The 32-bit draw regression compiles enabled portable APIs without a
    // hosted Io. Both targets exercise pointer-sized indexing independently.
    const source32_step = b.step("check-source32", "Compile portable draws for wasm32 and x86 Linux");
    for ([_][]const u8{ "wasm32-freestanding", "x86-linux-musl" }) |triple| {
        const cross_target = b.resolveTargetQuery(std.Target.Query.parse(.{ .arch_os_abi = triple }) catch @panic("invalid target"));
        const cross_module = b.dependency("shakedown", .{ .target = cross_target, .optimize = optimize }).module("shakedown");
        const fixture = b.addObject(.{
            .name = "source32",
            .root_module = b.createModule(.{
                .root_source_file = p.path("ci/source32.zig"),
                .target = cross_target,
                .optimize = optimize,
                .imports = &.{.{ .name = "shakedown", .module = cross_module }},
            }),
        });
        source32_step.dependOn(&fixture.step);
    }
    // A consumer on a 32-bit target reaches the whole module, the simulation
    // and FaultIo with it: the suite, compiled for 32-bit x86 Linux, whose word
    // holds no 64-bit atomic, keeps every part of it building there.
    {
        const x86_target = b.resolveTargetQuery(std.Target.Query.parse(.{ .arch_os_abi = "x86-linux-musl" }) catch @panic("invalid target"));
        const tests32 = b.addTest(.{
            .name = "shakedown-tests32",
            .root_module = b.createModule(.{
                .root_source_file = p.path("src/tests.zig"),
                .target = x86_target,
                .optimize = optimize,
            }),
        });
        tests32.root_module.addOptions("build_options", test_options);
        tests32.root_module.addImport("aegis", p.dependency("aegis", .{ .target = x86_target, .optimize = optimize }).module("aegis"));
        tests32.root_module.addImport("shuttle", p.dependency("shuttle", .{ .target = x86_target, .optimize = optimize }).module("shuttle"));
        tests32.root_module.addImport("shakedown", tests32.root_module);
        // Compiled under `check` only: the suite's runs and hardened builds
        // take native tests, and preflight's sanitizer jobs refuse a 32-bit one.
        const suite32_step = b.step("check-suite32", "Compile the suite for 32-bit x86 Linux, and a consumer for 32-bit Windows");
        suite32_step.dependOn(&tests32.step);
        // Windows' handles are pointers, so the simulation numbers its files,
        // pipes and processes otherwise there: a program that names `Sim.init`
        // compiles all of that for a pointer of 32 bits.
        const windows_target = b.resolveTargetQuery(std.Target.Query.parse(.{ .arch_os_abi = "x86-windows-gnu" }) catch @panic("invalid target"));
        const consumer32 = b.addExecutable(.{
            .name = "shakedown-consumer32",
            .root_module = b.createModule(.{
                .root_source_file = p.path("ci/consumer.zig"),
                .target = windows_target,
                .optimize = optimize,
                .imports = &.{.{ .name = "shakedown", .module = b.dependency("shakedown", .{ .target = windows_target, .optimize = optimize }).module("shakedown") }},
            }),
        });
        suite32_step.dependOn(&consumer32.step);
        check_step.dependOn(suite32_step);
    }
    check_step.dependOn(source32_step);
    test_step.dependOn(source32_step);
    const source32_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = p.path("ci/source32.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "shakedown", .module = module }},
        }),
    });
    const source32_test_step = b.step("test-source32", "Run the portable draw regression");
    source32_test_step.dependOn(&b.addRunArtifact(source32_tests).step);
    test_step.dependOn(source32_test_step);
    check_step.dependOn(&source32_tests.step);

    // What does not compile, and says why: each case is a whole program.
    const declarations_step = b.step("check-declarations", "Reject declarations that mean nothing, with their errors");
    for (rejected) |case| {
        const object = b.addObject(.{
            .name = b.fmt("reject-{s}", .{case.name}),
            .root_module = b.createModule(.{
                .root_source_file = p.path(b.fmt("ci/declarations/{s}.zig", .{case.name})),
                .target = target,
                .optimize = optimize,
                .imports = &.{.{ .name = "shakedown", .module = module }},
            }),
        });
        object.expect_errors = .{ .contains = case.error_text };
        declarations_step.dependOn(&object.step);
    }
    check_step.dependOn(declarations_step);
    test_step.dependOn(declarations_step);

    // A use after free and a one-byte overflow on a quarantine must kill the
    // process, so they run in a child: the program spawns itself once per
    // case and passes only when every child died of its access.
    const fault = b.addExecutable(.{
        .name = "quarantine-fault",
        .root_module = b.createModule(.{
            .root_source_file = p.path("src/testing/quarantine_fault.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "shakedown", .module = module }},
        }),
    });
    test_step.dependOn(&b.addRunArtifact(fault).step);
    check_step.dependOn(&fault.step);

    // A simulation's task that overflows its stack must die on the guard
    // page below it, in a child as above.
    const stack_fault = b.addExecutable(.{
        .name = "stack-fault",
        .root_module = b.createModule(.{
            .root_source_file = p.path("src/testing/stack_fault.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "shakedown", .module = module }},
        }),
    });
    test_step.dependOn(&b.addRunArtifact(stack_fault).step);
    check_step.dependOn(&stack_fault.step);

    //=====================================================================
    // Example: built AND run against the module a consumer gets.
    // examples/usage.zig is also README.md's Usage block (bay docs --
    // usage), so the snippet a reader copies is code CI executes.
    //=====================================================================

    const example = b.addExecutable(.{
        .name = "usage",
        .root_module = b.createModule(.{
            .root_source_file = p.path("examples/usage.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "shakedown", .module = module }},
        }),
    });
    const examples_step = b.step("examples", "Build and run the examples");
    examples_step.dependOn(&b.addRunArtifact(example).step);
    test_step.dependOn(examples_step);
    check_step.dependOn(&example.step);
    const quickstart = b.addExecutable(.{
        .name = "quickstart",
        .root_module = b.createModule(.{ .root_source_file = p.path("examples/quickstart.zig"), .target = target, .optimize = optimize, .imports = &.{.{ .name = "shakedown", .module = module }} }),
    });
    const run_quickstart = b.addRunArtifact(quickstart);
    run_quickstart.expectStdOutEqual("3 attempts over 3 seconds\n");
    examples_step.dependOn(&run_quickstart.step);
    check_step.dependOn(&quickstart.step);

    b.getInstallStep().dependOn(check_step);

    //=====================================================================
    // The gate. preflight is a dev dependency: a project depending on
    // shakedown never sees it. Its benchmarks measure through shakedown,
    // which this build holds as the package itself.
    //=====================================================================

    // A project that depends on shakedown by path, with the packages its
    // manifest depends on: the build a consumer gets.
    tools.preflight.addConsumerCheck(b, p, .{ .package = "shakedown", .program = p.path("ci/consumer.zig") });
    tools.preflight.addCi(b, p, .{
        .tests = test_step,
        // The release tier runs the suite with safety on, fuzzes its
        // properties (the suite alone, as every binary of it has them) and
        // runs it under ThreadSanitizer, where a race in the threads
        // executor shows.
        .hardened = .{ .fuzz_step = "unit", .tsan_step = "unit" },
        // `bay bench` runs them in ReleaseFast, by hand; never timed in CI,
        // where `bay test` runs each once.
        .bench = .{
            .programs = &.{
                .{ .name = "shakedown-bench", .source = "bench/main.zig" },
                .{ .name = "shakedown-net-bench", .source = "bench/net.zig" },
                .{ .name = "shakedown-model-bench", .source = "bench/b6.zig" },
                .{ .name = "shakedown-bench-compare", .source = "src/bench/compare.zig", .timed = false },
            },
            .imports = tools.preflight.Bench.importsFrom(benchImports),
            .target = target,
            .optimize = optimize,
        },
    });
}

/// Each declaration that is refused (`ci/declarations`), and how its compile error ends.
const rejected = [_]struct { name: []const u8, error_text: []const u8 }{
    .{ .name = "any_with_unknown_field", .error_text = "has no field b" },
    .{ .name = "pattern_open_repeat", .error_text = "column 5: a repeat has its most: {m,n}" },
};

/// The benchmarks' own modules in the mode a benchmark builds in: an imported
/// module keeps its own mode, so a ReleaseFast benchmark over a Debug module
/// would time the Debug module. preflight adds shakedown itself. `b` is the
/// development build.
fn benchImports(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.lang.Optimize) []const std.Build.Module.Import {
    const package = b.dependency("shakedown", .{ .target = target, .optimize = optimize });
    const p = package.builder;
    const aegis = p.dependency("aegis", .{ .target = target, .optimize = optimize }).module("aegis");
    // Git state is a build input, not a cached configuration-time observation.
    const revision = b.addSystemCommand(&.{ "git", "rev-parse", "HEAD" });
    revision.setCwd(p.path("."));
    revision.has_side_effects = true;
    const status = b.addSystemCommand(&.{ "git", "status", "--porcelain", "--untracked-files=normal" });
    status.setCwd(p.path("."));
    status.has_side_effects = true;
    const provenance = b.addWriteFiles();
    // Every benchmark requests these files. Identical cached output paths can
    // be rewritten while a sibling compiler reads them; give each writer its
    // own temporary directory, with Git state still observed on every build.
    provenance.mode = .tmp;
    _ = provenance.addCopyFile(revision.captureStdOut(.{}), "revision.txt");
    _ = provenance.addCopyFile(status.captureStdOut(.{}), "status.txt");
    const options = provenance.add("options.zig", "const std = @import(\"std\");\n" ++
        "pub const commit = std.mem.trim(u8, @embedFile(\"revision.txt\"), \"\\r\\n\") ++ (if (@embedFile(\"status.txt\").len != 0) \"-dirty\" else \"\");\n");
    const provenance_module = b.createModule(.{ .root_source_file = options, .target = target, .optimize = optimize });
    return b.allocator.dupe(std.Build.Module.Import, &.{
        .{ .name = "bench_options", .module = provenance_module },
        .{ .name = "network_model", .module = b.createModule(.{ .root_source_file = p.path("src/sim/net/Model.zig"), .target = target, .optimize = optimize, .imports = &.{.{ .name = "aegis", .module = aegis }} }) },
        .{ .name = "measuring", .module = b.createModule(.{ .root_source_file = p.path("src/bench.zig"), .target = target, .optimize = optimize, .imports = &.{.{ .name = "aegis", .module = aegis }} }) },
        .{ .name = "aegis", .module = aegis },
    }) catch @panic("OOM");
}

/// Copies `dependency`'s package to its hash in `packages`, but for what a build left beside its
/// files: a workspace's member stands in for its release as the tree it is worked on in, whose
/// `zig-pkg` may hold a whole Zig, and goes and comes with its own builds.
fn copyPackage(b: *std.Build, packages: *std.Build.Step.WriteFile, dependency: *std.Build.Dependency) void {
    const io = b.graph.io;
    const package = dependency.builder;
    // By its path from the working directory, as Zig finds every other file of a package: it looks for `package.path(".")`
    // of a fetched one below the build file's directory, which bay keeps in the cache.
    b.dependOnDirectoryContents(b.graph.cwdRelativePath(package.root.toString(b.graph.arena) catch @panic("OOM")));
    var dir = package.root.openDir(io, ".", .{ .iterate = true }) catch |err| std.debug.panic("{s}: {t}", .{ package.pkg_hash, err });
    defer dir.close(io);
    var entries = dir.iterate();
    while (entries.next(io) catch |err| std.debug.panic("{s}: {t}", .{ package.pkg_hash, err })) |entry| {
        if (entry.name[0] == '.' or std.mem.eql(u8, entry.name, "zig-pkg") or std.mem.eql(u8, entry.name, "zig-out")) continue;
        const name = b.graph.dupeString(entry.name);
        const to = b.pathJoin(&.{ package.pkg_hash, name });
        switch (entry.kind) {
            .directory => _ = packages.addCopyDirectory(package.path(name), to, .{}),
            .file => _ = packages.addCopyFile(package.path(name), to),
            else => {},
        }
    }
}
