const std = @import("std");
const config = @import("build/config.zig");
const artifacts = @import("build/artifacts.zig");
const tests_graph = @import("build/tests.zig");
const gates = @import("build/gates.zig");

/// Import zjs into a host executable and apply its cold-start layout where
/// supported. Hosts providing their own linker script retain control of it.
pub fn linkExecutable(exe: *std.Build.Step.Compile, dep: *std.Build.Dependency) void {
    exe.root_module.addImport("zjs", dep.module("zjs"));
    const target = exe.rootModuleTarget();
    if (exe.kind != .exe or exe.root_module.optimize != .fast or
        target.os.tag != .linux or target.cpu.arch != .aarch64 or target.ofmt != .elf or
        exe.linker_script != null or exe.use_lld == false) return;

    exe.link_function_sections = true;
    exe.setLinkerScript(dep.path("src/exec/embed_hot_layout_aarch64.ld"));
}

pub fn build(b: *std.Build) void {
    const optimize = b.standardOptimizeOption(.{});
    const target = b.standardTargetOptions(.{ .default_target = nativeReleaseTarget(b.graph.host.result, optimize) });
    const zjs_enable_opcode_profile = b.option(bool, "zjs_enable_opcode_profile", "Enable per-opcode profiling scopes") orelse false;
    // Final bytecode layout. `short` is the release configuration; `plain`
    // stays reachable as an A/B diagnostic.
    const zjs_compiler_layout = b.option([]const u8, "zjs_compiler_layout", "compiler final layout: short (default) or plain (diagnostic)") orelse "short";
    if (!std.mem.eql(u8, zjs_compiler_layout, "plain") and !std.mem.eql(u8, zjs_compiler_layout, "short")) {
        std.debug.print("error: invalid -Dzjs_compiler_layout value '{s}': expected plain or short\n", .{zjs_compiler_layout});
        std.process.exit(1);
    }
    // OOM-injection coverage instrumentation (v1): records deduplicated
    // Runtime native and GC cell allocation call sites. Default off and comptime
    // gated, so the default build's allocation hot path is unchanged.
    // `zig build test-oom -Dzjs_oom_coverage=true` prints the count.
    const zjs_oom_coverage = b.option(bool, "zjs_oom_coverage", "Record distinct allocation call sites for the OOM corpus coverage report") orelse false;
    const zjs_force_gc = b.option(bool, "zjs_force_gc", "Force a full GC before each runtime heap allocation") orelse false;
    // Quarantine every dynamic atom slot retired by the last sweep so immediate
    // reuse cannot mask a stale ID. Debug/ReleaseSafe diagnostic only; disabled
    // by default and erased at comptime when off. See docs/atom-rooting.md.
    // `zig build test -Dzjs_ownership_audit=true`.
    const zjs_ownership_audit = b.option(bool, "zjs_ownership_audit", "Quarantine the atom slots retired by the last sweep so borrowed-atom use-after-free trips an assertion instead of being masked by slot reuse (audit tier; never ReleaseFast)") orelse false;
    const engine_option_inputs: config.EngineOptionInputs = .{
        .enable_opcode_profile = zjs_enable_opcode_profile,
        .compiler_layout = zjs_compiler_layout,
        .scalar_arguments_length = b.option(bool, "zjs_scalar_arguments_length", "Compile private strict arguments.length reads to the actual arity in short layout") orelse false,
        .oom_coverage = zjs_oom_coverage,
        .force_gc = zjs_force_gc,
        .ownership_audit = zjs_ownership_audit,
    };
    const engine_options = config.addEngineOptions(b, engine_option_inputs);

    const ctx = config.Ctx{
        .b = b,
        .target = target,
        .optimize = optimize,
        .engine_inputs = engine_option_inputs,
        .engine_options = engine_options,
        .gate_run_cpus = config.gateRunCpus(b),
    };
    const engine_artifacts = artifacts.addEngineArtifacts(ctx);
    // Named src tests stay referenced; `--test-filter` selects them.
    writeUnitTestManifest(b);
    const test_graph = tests_graph.addTestGraph(ctx, engine_artifacts);
    gates.addGates(ctx, engine_artifacts, test_graph);
}

fn writeUnitTestManifest(b: *std.Build) void {
    const gpa = b.allocator;
    const io = b.graph.io;
    // The manifest is a function of the `src/` tree, so the cached
    // configuration is stale whenever a directory gains or loses an entry, a
    // source file's contents change, or the manifest itself goes missing.
    const root = b.root;
    var dir = root.openDir(io, "src", .{ .iterate = true }) catch fail("open src\n", .{});
    defer dir.close(io);
    b.dependOnDirectoryContents(b.path("src"));
    var walker = dir.walk(gpa) catch fail("walk src\n", .{});
    defer walker.deinit();
    var paths: std.ArrayList([]const u8) = .empty;
    defer paths.deinit(gpa);
    while (walker.next(io) catch fail("walk src\n", .{})) |entry| {
        if (entry.kind == .directory) b.dependOnDirectoryContents(b.path(b.pathJoin(&.{ "src", entry.path })));
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.path, ".zig")) continue;
        if (std.mem.startsWith(u8, entry.path, "cli/")) continue;
        b.dependOnFileContents(b.path(b.pathJoin(&.{ "src", entry.path })));
        const source = dir.readFileAlloc(io, entry.path, gpa, .limited(32 << 20)) catch fail("read src\n", .{});
        if (!hasColumnZeroNamedTest(source)) continue;
        paths.append(gpa, gpa.dupe(u8, entry.path) catch @panic("OOM")) catch @panic("OOM");
    }
    std.mem.sort([]const u8, paths.items, {}, pathLess);
    var out: std.ArrayList(u8) = .empty;
    out.appendSlice(gpa, "// Generated by build.zig. Do not edit.\ncomptime {\n") catch @panic("OOM");
    for (paths.items) |rel| out.print(gpa, "    _ = @import(\"../src/{s}\");\n", .{rel}) catch @panic("OOM");
    out.appendSlice(gpa, "}\n") catch @panic("OOM");
    const manifest = "zig-out/unit_test_manifest.zig";
    b.dependOnFileContents(b.path(manifest));
    var root_dir = root.openDir(io, ".", .{}) catch fail("open build root\n", .{});
    defer root_dir.close(io);
    if (root_dir.readFileAlloc(io, manifest, gpa, .limited(32 << 20))) |prev| {
        if (std.mem.eql(u8, prev, out.items)) return;
    } else |_| {}
    root_dir.createDirPath(io, "zig-out") catch fail("create zig-out\n", .{});
    root_dir.writeFile(io, .{ .sub_path = manifest, .data = out.items }) catch fail("write manifest\n", .{});
}

fn nativeReleaseTarget(host: std.Target, optimize: std.builtin.Optimize) std.Target.Query {
    if (optimize != .fast or host.os.tag != .linux or host.cpu.arch != .aarch64) return .{};
    const model = host.cpu.model.name;
    if (!std.mem.eql(u8, model, "cortex_a725") and !std.mem.eql(u8, model, "cortex_x925")) return .{};

    // Generic scheduling reduces the cold script footprint. Drop the three
    // scheduling preferences that differ between these cores so either can
    // configure the build. Keep the host's instruction-set extensions.
    const generic = &std.Target.aarch64.cpu.generic;
    var features = host.cpu.features;
    features.removeFeatureSet(std.Target.aarch64.featureSet(&.{ .cmp_bcc_fusion, .avoid_ldapur, .use_fixed_over_scalable_if_equal_cost }));
    var missing = generic.features;
    missing.removeFeatureSet(features);
    return .{ .cpu_model = .{ .explicit = generic }, .cpu_features_add = features, .cpu_features_sub = missing };
}

test "native release scheduling is shared across Cortex-A725 and Cortex-X925" {
    const arm = std.Target.aarch64.cpu;
    var host = @import("builtin").target;
    host.os.tag = .linux;
    host.cpu = arm.cortex_a725.toCpu(.aarch64);
    const a725 = nativeReleaseTarget(host, .fast);
    host.cpu = arm.cortex_x925.toCpu(.aarch64);
    const x925 = nativeReleaseTarget(host, .fast);
    try std.testing.expect(a725.cpu_model == .explicit and a725.cpu_model.explicit == &arm.generic);
    try std.testing.expect(a725.eql(x925));
    host.cpu.features.addFeature(@backingInt(std.Target.aarch64.Feature.sve2_aes));
    try std.testing.expect(nativeReleaseTarget(host, .fast).cpu_features_add.isEnabled(@backingInt(std.Target.aarch64.Feature.sve2_aes)));
    try std.testing.expect(nativeReleaseTarget(host, .debug).isNative());
    host.cpu = arm.cortex_a55.toCpu(.aarch64);
    try std.testing.expect(nativeReleaseTarget(host, .fast).isNative());
}

fn hasColumnZeroNamedTest(source: []const u8) bool {
    return std.mem.startsWith(u8, source, "test \"") or std.mem.indexOf(u8, source, "\ntest \"") != null;
}

fn pathLess(_: void, lhs: []const u8, rhs: []const u8) bool {
    return std.mem.order(u8, lhs, rhs) == .lt;
}

fn fail(comptime format: []const u8, args: anytype) noreturn {
    std.debug.print("error: " ++ format, args);
    std.process.exit(1);
}
