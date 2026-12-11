const std = @import("std");
const build_zon = @import("build.zig.zon");

// Pure-logic modules under tools/zig/ that don't export the tool ABI (run/scratch/host_arena).
// They are imported by other tools, not standalone guests, so the wasm build skips them
// and `zig build test` runs their tests on the host target instead.
const host_tested_helpers = [_][]const u8{ "advisor_logic", "agency_sync_logic", "alphaxiv_client", "arena_match", "autolearn_logic", "autoresearch_logic", "calculator_logic", "cards", "cas_lock_record", "char_len", "commit_logic", "compare_logic", "compact_hint", "config_logic", "doc_scaffold", "feedback_logic", "flat_json", "gauntlet_logic", "gh_cache", "gh_format", "gh_url", "goal_store", "graph_listing", "grep_outline", "hashline", "image_logic", "kernel_magic", "knowledge_logic", "llm_budget", "log_view", "manifest_scan", "memory_embed", "mention_expand", "model_reply", "model_stats_logic", "notifications_logic", "notes_logic", "num", "patch_logic", "plugin_config_logic", "prompt_quote", "providers_logic", "record_rename", "research_queries", "rewind_logic", "run_plan_logic", "schedule_cron", "schedule_logic", "search_parse", "session_export_logic", "sessions_logic", "skills_logic", "spill_logic", "strip_xml", "symbolic_regression_logic", "thinking_logic", "webui_addon_logic", "workflows_logic", "write_goal_logic" };

/// The `tools/zig` helpers the host links directly, so the CLI and the guest
/// that shares a file run the same source rather than two copies of it.
const linked_helpers = [_][]const u8{ "skills_logic", "schedule_cron", "schedule_logic", "cas_lock_record", "commit_logic", "thinking_logic", "llm_budget", "advisor_logic", "autoresearch_logic", "providers_logic", "workflows_logic", "spill_logic", "mention_expand", "compact_hint", "knowledge_logic", "goal_store", "sessions_logic" };

/// `base` plus one module per linked helper. Unlike the wasm guests and the
/// `host_tested_helpers` test modules below, these get no named-module import
/// of a `src/util` file: `src/main.zig` imports those into `root`, and a file
/// may belong to only one module per compilation, so a helper linked here
/// cannot also see them by name (the recorded reason thinking_logic and
/// advisor_logic carry their own cap).
fn linkedHelperImports(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    base: []const std.Build.Module.Import,
    char_len_mod: *std.Build.Module,
) []const std.Build.Module.Import {
    const imports = b.allocator.alloc(std.Build.Module.Import, base.len + linked_helpers.len) catch @panic("OOM");
    @memcpy(imports[0..base.len], base);
    for (linked_helpers, imports[base.len..]) |stem, *slot| {
        slot.* = .{ .name = stem, .module = b.createModule(.{
            .root_source_file = b.path(b.fmt("tools/zig/{s}.zig", .{stem})),
            .target = target,
            .optimize = optimize,
        }) };
    }
    // `schedule_logic` reaches the cron parser by name, the one linked helper
    // that depends on another. A file may belong to only one module per
    // compilation, so it cannot also pull `schedule_cron.zig` in by path: that
    // would put the same file in the `schedule_logic` module and in the
    // `schedule_cron` one above, and the compiler refuses the second copy.
    // Wire the instance already created here into it.
    for (imports[base.len..]) |*slot| {
        if (!std.mem.eql(u8, slot.name, "schedule_logic")) continue;
        for (imports[base.len..]) |dep| {
            if (std.mem.eql(u8, dep.name, "schedule_cron")) slot.module.addImport("schedule_cron", dep.module);
        }
    }
    // Same rule for `char_len`: `sessions_logic` shares a file with the host
    // CLI and enforces the search minimum in it, so the count behind that
    // minimum must be the one the guest and the tests use.
    for (imports[base.len..]) |*slot| slot.module.addImport("char_len", char_len_mod);
    return imports;
}

fn lessThanUtf8(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

/// Refuse to configure against pristine upstream dependencies.
///
/// patches/*.patch are load-bearing local fixes to the pinned vaxis and
/// zwasm sources (patches/README.md): without `vaxis-winch-self-pipe` the
/// REPL aborts on terminal resize, and the others are behavior the tests
/// and TUI silently lose. They live outside git (applied to the extracted
/// dependency cache by scripts/apply-patches.sh), so nothing else notices
/// when they are missing: every target would still build green, just with
/// the fixes compiled out. This check runs at configure time — before any
/// compilation — and names the fix, so the patch-then-build ordering trap
/// (`apply-patches.sh` cannot patch trees that were never extracted)
/// surfaces as a visible failure instead of an unpatched build.
fn requireDependencyPatches(
    b: *std.Build,
    zwasm_dep: *std.Build.Dependency,
    vaxis_dep: *std.Build.Dependency,
) void {
    const PatchCheck = struct {
        dep_name: []const u8,
        /// File inside the extracted package the patch edits.
        sub_path: []const u8,
        /// A line only the patched tree contains. Safe against upstream
        /// drift because both packages are hash-pinned in build.zig.zon;
        /// re-derive these alongside the patch when a pin moves.
        marker: []const u8,
        patch_file: []const u8,
    };
    const checks = [_]PatchCheck{
        .{
            .dep_name = "vaxis",
            .sub_path = "src/tty.zig",
            .marker = "var winch_pipe: [2]posix.fd_t",
            .patch_file = "vaxis-winch-self-pipe",
        },
        .{
            .dep_name = "vaxis",
            .sub_path = "src/Vaxis.zig",
            .marker = "sixel_graphics: bool = false,",
            .patch_file = "vaxis-sixel-graphics",
        },
        .{
            .dep_name = "vaxis",
            .sub_path = "src/Parser.zig",
            .marker = "'M' => .{ .codepoint = Key.kp_enter },",
            .patch_file = "vaxis-ss3-keypad-enter",
        },
        .{
            .dep_name = "zwasm",
            .sub_path = "src/interp/mvp.zig",
            .marker = "if (dbg.on(\"mem.cksum\"))",
            .patch_file = "zwasm-lazy-mem-cksum",
        },
    };

    var threaded = std.Io.Threaded.init(b.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var failed = false;
    for (checks) |c| {
        const dep = if (std.mem.eql(u8, c.dep_name, "vaxis")) vaxis_dep else zwasm_dep;
        const file_path = dep.path(c.sub_path).getPath(b);
        const contents = std.Io.Dir.cwd().readFileAlloc(io, file_path, b.allocator, .limited(4 << 20)) catch |err| {
            std.debug.print(
                "clanker: cannot read {s} from dependency '{s}' ({s}); the extraction looks broken, clear the zig cache and retry\n",
                .{ c.sub_path, c.dep_name, @errorName(err) },
            );
            std.process.exit(1);
        };
        if (std.mem.find(u8, contents, c.marker) == null) {
            std.debug.print(
                \\clanker: dependency '{s}' is missing local patch '{s}'
                \\  (no `{s}` in {s})
                \\
                \\No target here builds correctly against the pristine upstream
                \\package; patches/README.md documents what each patch carries.
                \\
                \\On a fresh clone first extract the pinned trees, then patch:
                \\  zig build --fetch=all
                \\  scripts/apply-patches.sh
                \\Then:  zig build
                \\
            ,
                .{ c.dep_name, c.patch_file, c.marker, c.sub_path },
            );
            failed = true;
        }
    }
    if (failed) std.process.exit(1);
}

pub fn build(b: *std.Build) void {
    const optimize = b.standardOptimizeOption(.{});

    // Keep the package version machine-checkable. Release policy and notes live
    // in RELEASES.md and CHANGELOG.md; this catches malformed SemVer before it
    // can become a binary version, user agent, package version, or tag.
    _ = std.SemanticVersion.parse(build_zon.version) catch
        @panic("build.zig.zon .version must be valid SemVer");

    // Zig 0.16 only: `minimum_zig_version` in build.zig.zon is a floor, so a
    // 0.15 or 0.17 toolchain would otherwise reach the compile and fail with a
    // wall of std-API errors. Name the requirement before the build starts.
    //
    // The patch release is part of the pin, not a floor under it. Matching
    // major.minor only accepted every 0.16.x, so a build config resolved with
    // 0.16.1 compiled against a compiler `minimum_zig_version` does not name,
    // and one stdlib patch is enough to change codegen on an unchanged tree.
    // Every other reader of that field refuses a mismatch
    // (.githooks/pre-commit exits nonzero, scripts/setup.sh exits nonzero, CI
    // installs exactly this release), so the configure step was the one place a
    // wrong patch level reached the compiler silently. Taking a newer patch
    // release is a deliberate bump of `minimum_zig_version`, which those readers
    // pick up from the same field.
    const zig_version = @import("builtin").zig_version;
    const zig_pin = std.SemanticVersion.parse(build_zon.minimum_zig_version) catch
        @panic("build.zig.zon minimum_zig_version must be valid SemVer");
    if (zig_version.major != zig_pin.major or zig_version.minor != zig_pin.minor or
        zig_version.patch != zig_pin.patch)
    {
        std.debug.print(
            "clanker requires zig {s} exactly (found {d}.{d}.{d}); build.zig.zon's minimum_zig_version names the release CI installs\n",
            .{ build_zon.minimum_zig_version, zig_version.major, zig_version.minor, zig_version.patch },
        );
        std.process.exit(1);
    }

    // Single source of truth for the version clanker reports (`--version`,
    // the `clanker/<version>` user agent): build.zig.zon's `.version` field,
    // piped through as a build option so it can never drift from a
    // hand-copied literal.
    const build_options = b.addOptions();
    build_options.addOption([]const u8, "version", build_zon.version);
    // The zig the gates shell out to. `zig fmt` and `zig ast-check` run with
    // `cwd` set to a staging or temp directory, so a bare "zig" is resolved
    // against a PATH the spawn does not reliably see; the interpreter running
    // this build is both the right version and an absolute path. Release
    // builds omit it: the path is host-specific, useless on any other machine,
    // and would make otherwise identical release artifacts byte-different.
    const zig_exe_for_options: []const u8 = if (optimize == .Debug) b.graph.zig_exe else "";
    build_options.addOption([]const u8, "zig_exe", zig_exe_for_options);

    // The host, with one adjustment: zwasm links libc, and on a glibc host the
    // crt1.o carries SFrame relocations this lld cannot resolve, so linux
    // builds against Zig's bundled musl instead. Shared by the harness and the
    // tests — they want the same thing, and drift between them is what made
    // `zig build test` unrunnable off x86_64-linux once before.
    const host = b.graph.host.result;
    const native_query: std.Target.Query = if (host.os.tag == .linux)
        .{ .cpu_arch = host.cpu.arch, .os_tag = .linux, .abi = .musl }
    else
        .{};

    // The harness defaults to the machine building it. This was a hard
    // x86_64-linux-musl pin, so every other host produced a binary it could
    // not execute — `./zig-out/bin/clanker` died with an exec format error on
    // an arm64 mac. `-Dtarget=` still cross-compiles for release builds.
    const exe_target = b.standardTargetOptions(.{ .default_target = native_query });

    // Both fetched dependencies, up front: the patch check below reads their
    // extracted sources, and everything further down reuses these instances
    // rather than resolving the same package twice.
    const zwasm_dep = b.dependency("zwasm", .{ .target = exe_target, .optimize = optimize });
    const vaxis_dep = b.dependency("vaxis", .{ .target = exe_target, .optimize = optimize });
    requireDependencyPatches(b, zwasm_dep, vaxis_dep);

    // zwasm: pure-Zig WebAssembly runtime used for the tool sandbox.
    // target/optimize passed through: without them the module compiled at
    // zwasm's own default (Debug), so even a ReleaseSafe clanker ran every
    // tool on a Debug interpreter.
    const zwasm_mod = zwasm_dep.module("zwasm");

    // vaxis: native-tty TUI library (Phase 1 of the libvaxis migration,
    // see docs/ROADMAP.md). Declares its own standardTargetOptions, so
    // target/optimize must be passed explicitly or its module resolves
    // against its own defaults instead of ours. Native-only — irrelevant
    // to the wasm32-freestanding tool build below.
    const vaxis_mod = vaxis_dep.module("vaxis");

    // toml: parses config.toml/config.local.toml. Vendored
    // (vendor/toml), not fetched — see vendor/toml/README.md.
    const toml_mod = b.createModule(.{
        .root_source_file = b.path("vendor/toml/src/root.zig"),
        .target = exe_target,
        .optimize = optimize,
    });

    // Same file the wasm guests and the host test modules get, so an "at least
    // N characters" floor is counted the same way wherever it is enforced.
    // Declared before the first `linkedHelperImports` call, which needs it.
    const helper_char_len_mod = b.createModule(.{
        .root_source_file = b.path("tools/zig/char_len.zig"),
        .target = exe_target,
        .optimize = optimize,
    });

    // ui/vendor.zig: embeds ui/vendor/* (vendored third-party JS served by the
    // host HTTP server). Separate module so @embedFile resolves within ui/.
    const ui_vendor_mod = b.createModule(.{
        .root_source_file = b.path("ui/vendor.zig"),
        .target = exe_target,
        .optimize = optimize,
    });

    // Translated sqlite3.h for src/agent/sqlite.zig. 0.16 deprecates @cImport;
    // C translation lives in the build system, so the header is translated
    // once per target and imported as a module ("sqlite3_h"). One per target:
    // the harness builds against `exe_target` while `zig build test` compiles
    // for `test_target`, and C type sizes must follow whichever binary is
    // being compiled. The amalgamation itself (sqlite3.c) is still compiled
    // into each consuming module below.
    const sqlite_h_exe = b.addTranslateC(.{
        .root_source_file = b.path("vendor/sqlite/sqlite3.h"),
        .target = exe_target,
        .optimize = optimize,
    });
    const sqlite_h_test = b.addTranslateC(.{
        .root_source_file = b.path("vendor/sqlite/sqlite3.h"),
        .target = b.resolveTargetQuery(native_query),
        .optimize = optimize,
    });

    // ---------------------------------------------------------------- harness
    const exe = b.addExecutable(.{
        .name = "clanker",
        .use_llvm = true,
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = exe_target,
            .optimize = optimize,
            // Debug info embeds the absolute checkout path (DWARF comp-dir
            // and per-file paths), so two clean builds of the same source
            // from differently-named directories produce byte-different
            // Debug binaries. Debug builds keep symbols and embed
            // build_options.zig_exe for local gate runs; release builds strip
            // symbols and omit zig_exe so shipped artifacts do not encode the
            // build host.
            .strip = optimize != .Debug,
            // Stack canaries. Zig's default leaves them off, the linux
            // release targets link musl (whose _FORTIFY_SOURCE is a no-op),
            // and no other flag in this build adds one, so a buffer overrun
            // in a shipped binary had no stack guard behind it. Native
            // modules only: the wasm guests below have no protector runtime.
            .stack_protector = true,
            // Position-independent code for the executable (ASLR). Zig 0.16
            // has no `.pie` on `addExecutable` options; the field lives on
            // the Compile step, set just below (`exe.pie = true`).
            .pic = true,
            .imports = linkedHelperImports(b, exe_target, optimize, &.{
                .{ .name = "zwasm", .module = zwasm_mod },
                .{ .name = "build_options", .module = build_options.createModule() },
                .{ .name = "vaxis", .module = vaxis_mod },
                .{ .name = "toml", .module = toml_mod },
                .{ .name = "vendor", .module = ui_vendor_mod },
            }, helper_char_len_mod),
        }),
    });
    exe.pie = true;
    b.installArtifact(exe);
    // Vendored SQLite (session event store). Host-only: WASM guests never
    // link it; the store lives behind the harness like every native surface.
    exe.root_module.addCSourceFile(.{
        .file = b.path("vendor/sqlite/sqlite3.c"),
        .flags = &.{
            "-DSQLITE_ENABLE_FTS5",
            "-DSQLITE_OMIT_LOAD_EXTENSION",
            "-DSQLITE_DQS=0",
            "-DSQLITE_OMIT_DEPRECATED",
            "-DSQLITE_DEFAULT_MEMSTATUS=0",
        },
    });
    exe.root_module.addIncludePath(b.path("vendor/sqlite"));
    // The translated header module, beside the C source it declares (the
    // import list above is built before `test_target`/`sqlite_h_exe` exist).
    exe.root_module.addImport("sqlite3_h", sqlite_h_exe.createModule());

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    if (b.args) |args| run_cmd.addArgs(args);
    const run_step = b.step("run", "Run clanker");
    run_step.dependOn(&run_cmd.step);

    // ------------------------------------------------------------------ proxy
    // `zig build proxy`: clanker-proxy, the compatibility proxy alone — no web
    // UI, agent, TUI, or tool host, so none of the vaxis/zwasm/vendor deps.
    // Not part of the default install; built only when asked for.
    const proxy_exe = b.addExecutable(.{
        .name = "clanker-proxy",
        .use_llvm = true,
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/proxy_main.zig"),
            .target = exe_target,
            .optimize = optimize,
            .strip = optimize != .Debug,
            .stack_protector = true,
            .pic = true,
            .link_libc = true,
            .imports = &.{
                .{ .name = "build_options", .module = build_options.createModule() },
                .{ .name = "toml", .module = toml_mod },
            },
        }),
    });
    proxy_exe.pie = true;
    const proxy_step = b.step("proxy", "Build clanker-proxy (standalone compatibility proxy)");
    proxy_step.dependOn(&b.addInstallArtifact(proxy_exe, .{}).step);

    // ------------------------------------------------------------------ tests
    // Run one test instead of the whole suite: the full run (Zig + the bun
    // --test suites) is minutes, so a contributor iterating on one `test`
    // block needs a tight loop. The filter is a substring match applied at
    // compile time (Zig 0.16's `zig test --test-filter`), so the test binary
    // only registers matching tests. A filter also unhooks the bun JS suites
    // and the clispec binary check below: they take no filter, so running
    // them made the one-test loop spawn ~50 bun processes (and fail outright
    // with no bun on PATH) for a Zig-only change. Unfiltered runs them all;
    // for a JS-only loop run `bun test <file>` directly.
    const test_filter = b.option([]const u8, "test-filter", "run only Zig unit tests whose name contains this substring (a filter matching nothing passes with 0 tests; also skips the bun JS suites and clispec check)") orelse "";
    const test_filters: []const []const u8 = if (test_filter.len > 0) &.{test_filter} else &.{};
    // Tests run on the host's own architecture, so `zig build test` works on any
    // dev machine rather than only an x86_64 linux one. Deliberately not
    // `exe_target`: a `-Dtarget=` cross-compile would produce a test binary the
    // build runner cannot execute.
    const test_target = b.resolveTargetQuery(native_query);
    const zwasm_test_dep = b.dependency("zwasm", .{ .target = test_target, .optimize = optimize });
    const vaxis_test_dep = b.dependency("vaxis", .{ .target = test_target, .optimize = optimize });
    const toml_test_mod = b.createModule(.{
        .root_source_file = b.path("vendor/toml/src/root.zig"),
        .target = test_target,
        .optimize = optimize,
    });
    const ui_vendor_test_mod = b.createModule(.{
        .root_source_file = b.path("ui/vendor.zig"),
        .target = test_target,
        .optimize = optimize,
    });
    const test_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = test_target,
        .optimize = optimize,
        .imports = linkedHelperImports(b, test_target, optimize, &.{
            .{ .name = "zwasm", .module = zwasm_test_dep.module("zwasm") },
            .{ .name = "build_options", .module = build_options.createModule() },
            .{ .name = "vaxis", .module = vaxis_test_dep.module("vaxis") },
            .{ .name = "toml", .module = toml_test_mod },
            .{ .name = "vendor", .module = ui_vendor_test_mod },
            .{ .name = "sqlite3_h", .module = sqlite_h_test.createModule() },
        }, helper_char_len_mod),
    });
    // The committed config.toml, for the config.zig test that checks it still
    // documents every key the loader accepts. Test-only on purpose: the
    // running binary has no use for the file's text, and embedding it in the
    // exe to serve one test would ship it to every user.
    test_mod.addAnonymousImport("config_toml", .{ .root_source_file = b.path("config.toml") });

    // The session event store's host tests need SQLite in the test binary too.
    test_mod.addCSourceFile(.{
        .file = b.path("vendor/sqlite/sqlite3.c"),
        .flags = &.{
            "-DSQLITE_ENABLE_FTS5",
            "-DSQLITE_OMIT_LOAD_EXTENSION",
            "-DSQLITE_DQS=0",
            "-DSQLITE_OMIT_DEPRECATED",
            "-DSQLITE_DEFAULT_MEMSTATUS=0",
        },
    });
    test_mod.addIncludePath(b.path("vendor/sqlite"));

    const exe_tests = b.addTest(.{ .root_module = test_mod, .use_llvm = true, .filters = test_filters });
    const run_tests = b.addRunArtifact(exe_tests);
    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&run_tests.step);
    // The suite cannot call `main` with a real argv. This runs the binary
    // and checks schema, `-o json`, and a JSON-mode failure.
    const clispec_check = b.addExecutable(.{
        .name = "clispec_check",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/cli/clispec_check.zig"),
            .target = test_target,
            .optimize = optimize,
        }),
    });
    const run_clispec = b.addRunArtifact(clispec_check);
    run_clispec.addArtifactArg(exe);
    if (test_filter.len == 0) test_step.dependOn(&run_clispec.step);
    // Chat scroll math lives in the shipped ESM helper; bun test drives
    // that file, not a Zig reimplementation.
    const scroll_js_test = b.addSystemCommand(&.{ "bun", "test" });
    scroll_js_test.addFileArg(b.path("ui/app/core/scroll.test.mjs"));
    if (test_filter.len == 0) test_step.dependOn(&scroll_js_test.step);
    // The critical-path preloads and the lazy-view failure path are contracts
    // of the served HTML/JS; pin them against the embedded files.
    const webui_load_js_test = b.addSystemCommand(&.{ "bun", "test" });
    webui_load_js_test.addFileArg(b.path("ui/app/webui-load.test.mjs"));
    if (test_filter.len == 0) test_step.dependOn(&webui_load_js_test.step);
    // Radii and type steps are tokens, not literals: a stray `border-radius:
    // 12px` reads as no bug at all, so nothing catches the sheet drifting back
    // toward the rounded-card default one declaration at a time.
    const design_tokens_js_test = b.addSystemCommand(&.{ "bun", "test" });
    design_tokens_js_test.addFileArg(b.path("ui/app/design-tokens.test.mjs"));
    if (test_filter.len == 0) test_step.dependOn(&design_tokens_js_test.step);
    // The Tailwind sheet is a committed build product, so a utility written
    // into markup and never regenerated would silently style nothing.
    const tailwind_js_test = b.addSystemCommand(&.{ "bun", "test" });
    tailwind_js_test.addFileArg(b.path("ui/app/tailwind.test.mjs"));
    if (test_filter.len == 0) test_step.dependOn(&tailwind_js_test.step);
    // The component kit's variant table is a table of class strings: a typo in
    // it renders a view with no styling and nothing else would notice.
    const kit_js_test = b.addSystemCommand(&.{ "bun", "test" });
    kit_js_test.addFileArg(b.path("ui/app/core/kit.test.mjs"));
    if (test_filter.len == 0) test_step.dependOn(&kit_js_test.step);
    // What a visitor actually downloads, and what it is allowed to grow to.
    // These numbers are the regression record for the critical path.
    const weight_budget_js_test = b.addSystemCommand(&.{ "bun", "test" });
    weight_budget_js_test.addFileArg(b.path("ui/app/weight-budget.test.mjs"));
    if (test_filter.len == 0) test_step.dependOn(&weight_budget_js_test.step);
    // Operator vs Chat column widths live in the shipped stylesheet.
    const layout_js_test = b.addSystemCommand(&.{ "bun", "test" });
    layout_js_test.addFileArg(b.path("ui/app/core/layout.test.mjs"));
    if (test_filter.len == 0) test_step.dependOn(&layout_js_test.step);
    // Which call sites may write the screen-reader-only live region by hand:
    // an action that writes only it announces to a screen reader and stays
    // invisible to everyone else.
    const session_notice_js_test = b.addSystemCommand(&.{ "bun", "test" });
    session_notice_js_test.addFileArg(b.path("ui/app/session-notice.test.mjs"));
    if (test_filter.len == 0) test_step.dependOn(&session_notice_js_test.step);
    // The page shell and the class lists views build it from: each case is a
    // defect the browser recovered from silently.
    const shell_js_test = b.addSystemCommand(&.{ "bun", "test" });
    shell_js_test.addFileArg(b.path("ui/app/shell.test.ts"));
    if (test_filter.len == 0) test_step.dependOn(&shell_js_test.step);
    // WCAG AA contrast for the cabinet palettes and every named theme.
    const contrast_js_test = b.addSystemCommand(&.{ "bun", "test" });
    contrast_js_test.addFileArg(b.path("ui/app/contrast.test.ts"));
    if (test_filter.len == 0) test_step.dependOn(&contrast_js_test.step);
    const markdown_js_test = b.addSystemCommand(&.{ "bun", "test" });
    markdown_js_test.addFileArg(b.path("ui/app/lib/markdown.test.mjs"));
    if (test_filter.len == 0) test_step.dependOn(&markdown_js_test.step);
    // The graph node's duration bar is a share of the slowest step, which is
    // a division that once had a node object on the denominator.
    const graph_js_test = b.addSystemCommand(&.{ "bun", "test" });
    graph_js_test.addFileArg(b.path("ui/app/lib/graph.test.mjs"));
    if (test_filter.len == 0) test_step.dependOn(&graph_js_test.step);
    // The Runs list derives a date and a state from a summary that carries
    // neither directly; its clock has to agree with graph_listing.runOrderKey.
    const runs_list_js_test = b.addSystemCommand(&.{ "bun", "test" });
    runs_list_js_test.addFileArg(b.path("ui/app/lib/runs-list.test.mjs"));
    if (test_filter.len == 0) test_step.dependOn(&runs_list_js_test.step);
    // The Activity timeline merges two feeds that are each incomplete alone.
    const board_js_test = b.addSystemCommand(&.{ "bun", "test" });
    board_js_test.addFileArg(b.path("ui/app/lib/board.test.mjs"));
    if (test_filter.len == 0) test_step.dependOn(&board_js_test.step);
    const labels_js_test = b.addSystemCommand(&.{ "bun", "test" });
    labels_js_test.addFileArg(b.path("ui/app/core/labels.test.mjs"));
    if (test_filter.len == 0) test_step.dependOn(&labels_js_test.step);
    // The provider-availability contract: rows marked usable:false stay
    // listed as inventory but never reach the chat picker's set.
    const utils_js_test = b.addSystemCommand(&.{ "bun", "test" });
    utils_js_test.addFileArg(b.path("ui/app/core/utils.test.mjs"));
    if (test_filter.len == 0) test_step.dependOn(&utils_js_test.step);
    // Every Refresh button in the page reaches a handler that gives busy
    // feedback: three shipped with no listener at all.
    const refresh_js_test = b.addSystemCommand(&.{ "bun", "test" });
    refresh_js_test.addFileArg(b.path("ui/app/core/refresh.test.mjs"));
    if (test_filter.len == 0) test_step.dependOn(&refresh_js_test.step);
    // The plugin host's three contracts with the page: `refresh` is reachable
    // on re-entry, each plugin announces into its own live region, and the rail
    // is navigated in rail order rather than registration order.
    const plugin_host_js_test = b.addSystemCommand(&.{ "bun", "test" });
    plugin_host_js_test.addFileArg(b.path("ui/app/core/plugins.test.mjs"));
    if (test_filter.len == 0) test_step.dependOn(&plugin_host_js_test.step);
    const activity_js_test = b.addSystemCommand(&.{ "bun", "test" });
    activity_js_test.addFileArg(b.path("ui/plugins/activity/activity.test.mjs"));
    if (test_filter.len == 0) test_step.dependOn(&activity_js_test.step);
    const files_js_test = b.addSystemCommand(&.{ "bun", "test" });
    files_js_test.addFileArg(b.path("ui/plugins/files/files.test.mjs"));
    if (test_filter.len == 0) test_step.dependOn(&files_js_test.step);
    // Registered here because build.zig names each JS suite by hand: a suite
    // nobody lists is never run, and a test that is never run is not a gate.
    const files_icons_js_test = b.addSystemCommand(&.{ "bun", "test" });
    files_icons_js_test.addFileArg(b.path("ui/plugins/files/icons.test.mjs"));
    if (test_filter.len == 0) test_step.dependOn(&files_icons_js_test.step);
    const music_js_test = b.addSystemCommand(&.{ "bun", "test" });
    music_js_test.addFileArg(b.path("ui/plugins/music/music.test.mjs"));
    if (test_filter.len == 0) test_step.dependOn(&music_js_test.step);
    const music_dock_js_test = b.addSystemCommand(&.{ "bun", "test" });
    music_dock_js_test.addFileArg(b.path("ui/plugins/music/dock.test.ts"));
    if (test_filter.len == 0) test_step.dependOn(&music_dock_js_test.step);
    const office_js_test = b.addSystemCommand(&.{ "bun", "test" });
    office_js_test.addFileArg(b.path("ui/plugins/office/office.test.mjs"));
    if (test_filter.len == 0) test_step.dependOn(&office_js_test.step);
    const arena3d_js_test = b.addSystemCommand(&.{ "bun", "test" });
    arena3d_js_test.addFileArg(b.path("ui/plugins/arena3d/arena3d.test.mjs"));
    if (test_filter.len == 0) test_step.dependOn(&arena3d_js_test.step);
    const composer_suggest_js_test = b.addSystemCommand(&.{ "bun", "test" });
    composer_suggest_js_test.addFileArg(b.path("ui/app/composer-suggest.test.mjs"));
    if (test_filter.len == 0) test_step.dependOn(&composer_suggest_js_test.step);
    const board_card_js_test = b.addSystemCommand(&.{ "bun", "test" });
    board_card_js_test.addFileArg(b.path("ui/app/features/board-card.test.mjs"));
    if (test_filter.len == 0) test_step.dependOn(&board_card_js_test.step);
    // Card detail saves that must not look saved before the server keeps
    // them, plus the run diff's superseded-request guard.
    const board_save_js_test = b.addSystemCommand(&.{ "bun", "test" });
    board_save_js_test.addFileArg(b.path("ui/app/features/board-save.test.mjs"));
    if (test_filter.len == 0) test_step.dependOn(&board_save_js_test.step);
    // The board and goals views hand each other over at bind time instead of
    // importing each other; this suite walks ui/'s import graph and fails on
    // any cycle, so a mutual import cannot come back unnoticed.
    const board_goals_cycle_js_test = b.addSystemCommand(&.{ "bun", "test" });
    board_goals_cycle_js_test.addFileArg(b.path("ui/app/features/board-goals-cycle.test.mjs"));
    if (test_filter.len == 0) test_step.dependOn(&board_goals_cycle_js_test.step);
    const harden_js_test = b.addSystemCommand(&.{ "bun", "test" });
    harden_js_test.addFileArg(b.path("ui/app/core/harden.test.mjs"));
    if (test_filter.len == 0) test_step.dependOn(&harden_js_test.step);
    const theme_js_test = b.addSystemCommand(&.{ "bun", "test" });
    theme_js_test.addFileArg(b.path("ui/app/core/theme.test.mjs"));
    if (test_filter.len == 0) test_step.dependOn(&theme_js_test.step);
    const slash_js_test = b.addSystemCommand(&.{ "bun", "test" });
    slash_js_test.addFileArg(b.path("ui/app/core/slash.test.mjs"));
    if (test_filter.len == 0) test_step.dependOn(&slash_js_test.step);
    const distill_js_test = b.addSystemCommand(&.{ "bun", "test" });
    distill_js_test.addFileArg(b.path("ui/app/core/distill.test.mjs"));
    if (test_filter.len == 0) test_step.dependOn(&distill_js_test.step);
    const run_metrics_js_test = b.addSystemCommand(&.{ "bun", "test" });
    run_metrics_js_test.addFileArg(b.path("ui/app/core/run-metrics.test.mjs"));
    if (test_filter.len == 0) test_step.dependOn(&run_metrics_js_test.step);
    const models_js_test = b.addSystemCommand(&.{ "bun", "test" });
    models_js_test.addFileArg(b.path("ui/app/features/models.test.mjs"));
    if (test_filter.len == 0) test_step.dependOn(&models_js_test.step);
    // Settings fields are typed by the descriptor's declared config_types,
    // not by typeof on whatever value happens to be saved.
    const tools_js_test = b.addSystemCommand(&.{ "bun", "test" });
    tools_js_test.addFileArg(b.path("ui/app/core/tools.test.mjs"));
    if (test_filter.len == 0) test_step.dependOn(&tools_js_test.step);
    const compare_js_test = b.addSystemCommand(&.{ "bun", "test" });
    compare_js_test.addFileArg(b.path("ui/plugins/compare/compare.test.mjs"));
    if (test_filter.len == 0) test_step.dependOn(&compare_js_test.step);
    const search_js_test = b.addSystemCommand(&.{ "bun", "test" });
    search_js_test.addFileArg(b.path("ui/plugins/search/search.test.mjs"));
    if (test_filter.len == 0) test_step.dependOn(&search_js_test.step);
    const mesh_js_test = b.addSystemCommand(&.{ "bun", "test" });
    mesh_js_test.addFileArg(b.path("ui/plugins/mesh/mesh.test.mjs"));
    if (test_filter.len == 0) test_step.dependOn(&mesh_js_test.step);
    // A plugin.json capability declaration must name what that addon's app.js
    // actually calls, and every pluginApi member needs a declarable name.
    const plugin_caps_js_test = b.addSystemCommand(&.{ "bun", "test" });
    plugin_caps_js_test.addFileArg(b.path("ui/plugins/capabilities.test.mjs"));
    if (test_filter.len == 0) test_step.dependOn(&plugin_caps_js_test.step);
    const arena_js_test = b.addSystemCommand(&.{ "bun", "test" });
    arena_js_test.addFileArg(b.path("ui/app/features/arena.test.mjs"));
    if (test_filter.len == 0) test_step.dependOn(&arena_js_test.step);
    // The run graph's shell: the minimap's pointer gestures have a keyboard
    // spelling, and both share one jump implementation.
    const runs_graph_js_test = b.addSystemCommand(&.{ "bun", "test" });
    runs_graph_js_test.addFileArg(b.path("ui/app/features/runs-graph.test.mjs"));
    if (test_filter.len == 0) test_step.dependOn(&runs_graph_js_test.step);
    // The Skills panel renders its cards into the container; the shipped
    // loadSkills is driven over the DOM stub.
    const skills_js_test = b.addSystemCommand(&.{ "bun", "test" });
    skills_js_test.addFileArg(b.path("ui/app/core/skills.test.mjs"));
    if (test_filter.len == 0) test_step.dependOn(&skills_js_test.step);
    // The chat composer's steering ledger: what was sent mid-run, in what
    // order, and what the run never consumed.
    const steer_js_test = b.addSystemCommand(&.{ "bun", "test" });
    steer_js_test.addFileArg(b.path("ui/app/core/steer.test.mjs"));
    if (test_filter.len == 0) test_step.dependOn(&steer_js_test.step);
    // Which model and reasoning effort a conversation runs on: the per-chat
    // pin, its bound, and the browser default it falls back to.
    const chatprefs_js_test = b.addSystemCommand(&.{ "bun", "test" });
    chatprefs_js_test.addFileArg(b.path("ui/app/core/chatprefs.test.mjs"));
    if (test_filter.len == 0) test_step.dependOn(&chatprefs_js_test.step);
    const modelpicker_js_test = b.addSystemCommand(&.{ "bun", "test" });
    modelpicker_js_test.addFileArg(b.path("ui/app/core/modelpicker.test.mjs"));
    if (test_filter.len == 0) test_step.dependOn(&modelpicker_js_test.step);
    // The Chat search box's answer ordering: a debounced query whose older
    // request lands last must not repaint the panel.
    const chat_js_test = b.addSystemCommand(&.{ "bun", "test" });
    chat_js_test.addFileArg(b.path("ui/app/core/chat.test.mjs"));
    if (test_filter.len == 0) test_step.dependOn(&chat_js_test.step);
    // The shared copy path's fallback, which every copy button takes on a
    // plain-http origin, the clipboard API being withheld there.
    const vendor_js_test = b.addSystemCommand(&.{ "bun", "test" });
    vendor_js_test.addFileArg(b.path("ui/app/core/vendor.test.mjs"));
    if (test_filter.len == 0) test_step.dependOn(&vendor_js_test.step);
    // Reduced motion as a setting: which rules in the only first-party sheet
    // move something, and whether the one unlayered guard names every one.
    const motion_js_test = b.addSystemCommand(&.{ "bun", "test" });
    motion_js_test.addFileArg(b.path("ui/app/motion.test.mjs"));
    if (test_filter.len == 0) test_step.dependOn(&motion_js_test.step);
    // The overlay focus trap: what it counts as a tab stop, so a disclosure fold
    // inside a dialog cannot walk Tab off the end of the dialog.
    const overlay_js_test = b.addSystemCommand(&.{ "bun", "test" });
    overlay_js_test.addFileArg(b.path("ui/app/core/overlay.test.mjs"));
    if (test_filter.len == 0) test_step.dependOn(&overlay_js_test.step);
    // The Jump palette has to answer on the first Ctrl+K, before any lazy view
    // module has loaded, so the shipped stand-in refs are part of its contract.
    const palette_js_test = b.addSystemCommand(&.{ "bun", "test" });
    palette_js_test.addFileArg(b.path("ui/app/core/palette.test.mjs"));
    if (test_filter.len == 0) test_step.dependOn(&palette_js_test.step);
    // The two list states a panel reports: "loaded, and there is nothing" and
    // "could not load, here is why, try again". A call site hand-rolling
    // either one is how they drifted apart, so both are tested where they live.
    const ui_js_test = b.addSystemCommand(&.{ "bun", "test" });
    ui_js_test.addFileArg(b.path("ui/app/core/ui.test.mjs"));
    if (test_filter.len == 0) test_step.dependOn(&ui_js_test.step);

    // Logic that lives in a tool rather than in src/ still needs its tests run.
    // `zig build test` compiled only src/main.zig, so every `test` block under
    // tools/zig/ was dead: it built for wasm32-freestanding, where nothing runs
    // it, and no host target ever saw it. Only tools that import nothing from
    // the guest ABI can be tested this way — a module pulling in lib.zig
    // declares `extern "env"` functions the host test binary cannot link — so
    // the pure ones are listed rather than globbed, which is also what keeps
    // "is this testable" an explicit property of a file.
    const helper_utf8_mod = b.createModule(.{
        .root_source_file = b.path("src/util/utf8.zig"),
        .target = test_target,
        .optimize = optimize,
    });
    const helper_session_id_mod = b.createModule(.{
        .root_source_file = b.path("src/util/session_id.zig"),
        .target = test_target,
        .optimize = optimize,
    });
    // The Smith encoding every fuzz corpus seed goes through, so a seed is
    // the input the harness reads and not the same string minus its first
    // four bytes.
    const helper_fuzz_corpus_mod = b.createModule(.{
        .root_source_file = b.path("src/util/fuzz_corpus.zig"),
        .target = test_target,
        .optimize = optimize,
    });
    // `schedule_logic` is the one helper that needs another by name, because a
    // path import would put `schedule_cron.zig` in two modules at once. It is
    // built after this loop, against the very module the loop builds
    // `schedule_cron`'s own test from.
    var helper_schedule_cron_mod: ?*std.Build.Module = null;
    for (host_tested_helpers) |stem| {
        if (std.mem.eql(u8, stem, "schedule_logic")) continue;
        const mod = b.createModule(.{
            .root_source_file = b.path(b.fmt("tools/zig/{s}.zig", .{stem})),
            .target = test_target,
            .optimize = optimize,
            .imports = &.{
                // The same `utf8` import the wasm guests get, so a helper that
                // caps text on a codepoint boundary reaches the one shared
                // helper instead of carrying a second copy of the loop.
                .{ .name = "utf8", .module = helper_utf8_mod },
                // Same shape: the shared session-id alphabet, which
                // `rewind_logic` validates through rather than re-spelling.
                .{ .name = "session_id", .module = helper_session_id_mod },
                // Same shape: the fuzz-corpus seed encoding, so a helper's
                // corpus reaches its harness intact.
                .{ .name = "fuzz_corpus", .module = helper_fuzz_corpus_mod },
                // Same shape: the codepoint count every "at least N
                // characters" guard is written against.
                .{ .name = "char_len", .module = helper_char_len_mod },
            },
        });
        if (std.mem.eql(u8, stem, "schedule_cron")) helper_schedule_cron_mod = mod;
        test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = mod, .filters = test_filters })).step);
    }
    // `host_tested_helpers` lists it, so a helper nobody tests cannot slip in
    // by editing the loop's condition instead of the list.
    std.debug.assert(helper_schedule_cron_mod != null);
    var schedule_logic_listed = false;
    for (host_tested_helpers) |stem| {
        if (std.mem.eql(u8, stem, "schedule_logic")) schedule_logic_listed = true;
    }
    std.debug.assert(schedule_logic_listed);
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/zig/schedule_logic.zig"),
            .target = test_target,
            .optimize = optimize,
            .imports = &.{.{ .name = "schedule_cron", .module = helper_schedule_cron_mod.? }},
        }),
        .filters = test_filters,
    })).step);
    // The sandbox tests load zig-out/tools/*.wasm, which is build output and
    // therefore absent from a fresh checkout: `zig build test` failed there
    // with FileNotFound on a tool nobody had built yet. The dependency is
    // declared with tools_step below, where the step it names exists.

    // -------------------------------------------------------------- fmt gate
    // `zig build fmt`: format-check the checkout without the agent loop or an
    // API key. Uses the interpreter running this build (b.graph.zig_exe), so
    // no PATH lookup and no version drift. Zig 0.16's `zig fmt` errors
    // without explicit path arguments, and a root walk would reach the
    // gitignored zig-pkg/ dependency extractions, so the source trees are
    // listed: every location holding committed .zig files, nothing else.
    const fmt_paths = [_][]const u8{ "src", "tests", "tools", "ui", "vendor", "build.zig" };
    const fmt_argv = [_][]const u8{ b.graph.zig_exe, "fmt", "--check" } ++ fmt_paths;
    const fmt_cmd = b.addSystemCommand(&fmt_argv);
    const fmt_step = b.step("fmt", "Format-check all Zig source");
    fmt_step.dependOn(&fmt_cmd.step);

    // `zig build fmt-fix`: auto-format the checkout (the mutating sibling of
    // the check above). Runs zig fmt without --check, rewriting any file that
    // deviates from canonical formatting.
    const fmt_fix_argv = [_][]const u8{ b.graph.zig_exe, "fmt" } ++ fmt_paths;
    const fmt_fix_cmd = b.addSystemCommand(&fmt_fix_argv);
    const fmt_fix_step = b.step("fmt-fix", "Auto-format all Zig source");
    fmt_fix_step.dependOn(&fmt_fix_cmd.step);

    // `zig build quick-check`: format-check + compile in parallel — the
    // fastest possible signal that a proposed patch is syntactically valid and
    // builds. The improve loop uses this before committing to full test-suite
    // compilation, so a syntax error costs seconds rather than minutes per
    // wasted iteration.
    const quick_check_step = b.step("quick-check", "Fast fmt+compile check (no tests)");
    quick_check_step.dependOn(&fmt_cmd.step);
    quick_check_step.dependOn(b.getInstallStep());

    // ------------------------------------------------------- wasm tool builds
    // `zig build tools` compiles every guest tool under tools/zig/ (lib.zig
    // and the host-tested helpers listed above are skipped) into a
    // wasm32-freestanding module installed at zig-out/tools/<name>.wasm.
    const tools_step = b.step("tools", "Compile tools/zig/*.zig into zig-out/tools/*.wasm");
    // The dependency the sandbox tests need, declared here because tools_step
    // does not exist above: without it `zig build test` on a fresh checkout
    // fails with FileNotFound on zig-out/tools/*.wasm, since that is build
    // output and nothing has built it yet.
    test_step.dependOn(tools_step);
    const tool_target = b.resolveTargetQuery(.{
        .cpu_arch = .wasm32,
        .os_tag = .freestanding,
    });
    const tool_utf8_mod = b.createModule(.{
        .root_source_file = b.path("src/util/utf8.zig"),
        .target = tool_target,
        .optimize = .ReleaseSmall,
    });
    // The logs, autolearn, and autoresearch guests tail output through the
    // host's one line-boundary helper rather than copies of it.
    const tool_tail_mod = b.createModule(.{
        .root_source_file = b.path("src/util/tail.zig"),
        .target = tool_target,
        .optimize = .ReleaseSmall,
    });
    // The gh and git guests mirror the host's exec_pattern_allow decision, so
    // they match with the host's own glob rather than a second copy of it.
    const tool_glob_mod = b.createModule(.{
        .root_source_file = b.path("src/util/glob.zig"),
        .target = tool_target,
        .optimize = .ReleaseSmall,
    });
    // The list_files guest walks the same tree ck_fs_find does, so it skips the
    // same cache and vendor directories from the host's table, not a copy.
    const tool_fs_skip_mod = b.createModule(.{
        .root_source_file = b.path("src/util/fs_skip.zig"),
        .target = tool_target,
        .optimize = .ReleaseSmall,
    });
    // The spill, rewind, and janitor guests validate session ids against the
    // same alphabet the host session store enforces, from this one file.
    const tool_session_id_mod = b.createModule(.{
        .root_source_file = b.path("src/util/session_id.zig"),
        .target = tool_target,
        .optimize = .ReleaseSmall,
    });
    // The alarm guest owns state/alarms.json and the system prompt reads it;
    // both parse rows from this one record declaration, not a copy each.
    const tool_alarm_store_mod = b.createModule(.{
        .root_source_file = b.path("src/util/alarm_store.zig"),
        .target = tool_target,
        .optimize = .ReleaseSmall,
    });
    // Checked narrowing from a model-supplied JSON number to a fixed-width
    // integer, shared by every guest that reads one. `@trunc` out of range is
    // garbage in ReleaseSmall, which is how these ship, so the range check has
    // to live in one place rather than in each guest's clamp.
    const tool_num_mod = b.createModule(.{
        .root_source_file = b.path("tools/zig/num.zig"),
        .target = tool_target,
        .optimize = .ReleaseSmall,
    });
    // The character count behind every "at least N characters" floor a guest
    // states, so `sessions` and `note_forget` cannot disagree about whether a
    // floor counts bytes or codepoints.
    const tool_char_len_mod = b.createModule(.{
        .root_source_file = b.path("tools/zig/char_len.zig"),
        .target = tool_target,
        .optimize = .ReleaseSmall,
    });
    // The Smith encoding a fuzz corpus seed needs, the same file the host test
    // modules get, so a helper's corpus means the same thing in both.
    const tool_fuzz_corpus_mod = b.createModule(.{
        .root_source_file = b.path("src/util/fuzz_corpus.zig"),
        .target = tool_target,
        .optimize = .ReleaseSmall,
    });
    // The schedule guest's cron arithmetic and its validation both come from
    // tools/zig, and the host links the same two files, so `schedule_logic`
    // reaches the parser by name rather than by path in every compilation.
    const tool_schedule_cron_mod = b.createModule(.{
        .root_source_file = b.path("tools/zig/schedule_cron.zig"),
        .target = tool_target,
        .optimize = .ReleaseSmall,
    });

    var threaded = std.Io.Threaded.init(b.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const tools_src_path = b.pathFromRoot("tools/zig");
    var dir = std.Io.Dir.openDirAbsolute(io, tools_src_path, .{ .iterate = true }) catch |err| {
        std.debug.panic("cannot open {s}: {s}", .{ tools_src_path, @errorName(err) });
    };
    defer dir.close(io);

    var names: std.ArrayList([]const u8) = .empty;
    var it = dir.iterate();
    while (it.next(io) catch |err| std.debug.panic("cannot enumerate {s}: {s}", .{ tools_src_path, @errorName(err) })) |entry| {
        if (entry.kind != .file) continue;
        if (!std.mem.endsWith(u8, entry.name, ".zig")) continue;
        // Shared guest libraries, imported by other guests rather than shipped
        // as tools of their own: lib.zig is the ABI half every guest imports;
        // records_grep.zig is pulled into the five record-store guests by
        // relative path and has no descriptor, so neither gets a standalone
        // wasm built here.
        if (std.mem.eql(u8, entry.name, "lib.zig")) continue;
        if (std.mem.eql(u8, entry.name, "records_grep.zig")) continue;
        const stem = entry.name[0 .. entry.name.len - 4];
        const is_helper = for (host_tested_helpers) |h| {
            if (std.mem.eql(u8, stem, h)) break true;
        } else false;
        if (is_helper) continue;
        names.append(b.allocator, b.dupe(stem)) catch @panic("OOM");
    }
    std.mem.sort([]const u8, names.items, {}, lessThanUtf8);

    for (names.items) |stem| {
        const tool = b.addExecutable(.{
            .name = stem,
            .root_module = b.createModule(.{
                .root_source_file = b.path(b.fmt("tools/zig/{s}.zig", .{stem})),
                .target = tool_target,
                .optimize = .ReleaseSmall,
                .imports = &.{
                    .{ .name = "utf8", .module = tool_utf8_mod },
                    .{ .name = "tail", .module = tool_tail_mod },
                    .{ .name = "glob", .module = tool_glob_mod },
                    .{ .name = "fs_skip", .module = tool_fs_skip_mod },
                    .{ .name = "session_id", .module = tool_session_id_mod },
                    .{ .name = "alarm_store", .module = tool_alarm_store_mod },
                    .{ .name = "num", .module = tool_num_mod },
                    .{ .name = "char_len", .module = tool_char_len_mod },
                    .{ .name = "fuzz_corpus", .module = tool_fuzz_corpus_mod },
                    .{ .name = "schedule_cron", .module = tool_schedule_cron_mod },
                },
            }),
        });
        tool.entry = .disabled;
        // Zig does not pass `export fn` names to wasm-ld when the entry point is
        // disabled, so the functions get gc'd out of the export section.
        // -rdynamic exports every exported symbol — the tool ABI depends on it.
        tool.rdynamic = true;
        const install = b.addInstallArtifact(tool, .{
            .dest_dir = .{ .override = .{ .custom = "tools" } },
        });
        tools_step.dependOn(&install.step);
    }

    // ui/webui.zig: internal WASM guest that serves the web UI. Not in
    // tools/zig/ (web UI is not an LLM-callable tool), so added explicitly.
    // Imports tools/zig/lib.zig as "lib.zig" to match @import("lib.zig").
    {
        const lib_mod = b.createModule(.{
            .root_source_file = b.path("tools/zig/lib.zig"),
            .target = tool_target,
            .optimize = .ReleaseSmall,
        });
        const webui_mod = b.createModule(.{
            .root_source_file = b.path("ui/webui.zig"),
            .target = tool_target,
            .optimize = .ReleaseSmall,
            .imports = &.{
                .{ .name = "lib.zig", .module = lib_mod },
            },
        });
        const webui_tool = b.addExecutable(.{
            .name = "webui",
            .root_module = webui_mod,
        });
        webui_tool.entry = .disabled;
        webui_tool.rdynamic = true;
        const webui_install = b.addInstallArtifact(webui_tool, .{
            .dest_dir = .{ .override = .{ .custom = "ui" } },
            .dest_sub_path = "app.wasm",
        });
        tools_step.dependOn(&webui_install.step);
    }

    // C and C++ tools (tools/c/*.c, tools/cpp/*.cpp) compile through Zig's
    // bundled clang into the same wasm32-freestanding target as the Zig
    // tools above — no separate toolchain to be missing on a checkout that
    // can already run `zig build`, unlike the AssemblyScript tools' node
    // dependency. A tool shares tools/c/ck.h by #include, not a
    // build.zig.zon dependency, so nothing here needs a package entry.
    const c_langs = [_]struct { dir: []const u8, ext: []const u8, flags: []const []const u8 }{
        .{ .dir = "tools/c", .ext = ".c", .flags = &.{"-std=c17"} },
        .{ .dir = "tools/cpp", .ext = ".cpp", .flags = &.{ "-std=c++17", "-fno-exceptions", "-fno-rtti" } },
    };
    for (c_langs) |lang| {
        const lang_src_path = b.pathFromRoot(lang.dir);
        var lang_dir = std.Io.Dir.openDirAbsolute(io, lang_src_path, .{ .iterate = true }) catch |err| {
            std.debug.panic("cannot open {s}: {s}", .{ lang_src_path, @errorName(err) });
        };
        defer lang_dir.close(io);

        var lang_names: std.ArrayList([]const u8) = .empty;
        var lang_it = lang_dir.iterate();
        while (lang_it.next(io) catch |err| std.debug.panic("cannot enumerate {s}: {s}", .{ lang_src_path, @errorName(err) })) |entry| {
            if (entry.kind != .file) continue;
            if (!std.mem.endsWith(u8, entry.name, lang.ext)) continue;
            lang_names.append(b.allocator, b.dupe(entry.name[0 .. entry.name.len - lang.ext.len])) catch @panic("OOM");
        }
        std.mem.sort([]const u8, lang_names.items, {}, lessThanUtf8);

        for (lang_names.items) |stem| {
            const tool = b.addExecutable(.{
                .name = stem,
                .root_module = b.createModule(.{
                    .target = tool_target,
                    .optimize = .ReleaseSmall,
                }),
            });
            tool.root_module.addCSourceFile(.{
                .file = b.path(b.fmt("{s}/{s}{s}", .{ lang.dir, stem, lang.ext })),
                .flags = lang.flags,
            });
            tool.entry = .disabled;
            tool.rdynamic = true;
            const install = b.addInstallArtifact(tool, .{
                .dest_dir = .{ .override = .{ .custom = "tools" } },
            });
            tools_step.dependOn(&install.step);
        }
    }

    // Every tool is built before any test runs, for the reason given where the
    // test step is declared.
    run_tests.step.dependOn(tools_step);
    // The pty-driven `tui-test` step (src/tui/testing/) drove the old
    // hand-rolled REPL (src/tui/*) over a real pty; removed with it when
    // the REPL migrated to libvaxis (src/tui/repl.zig).

    // -------------------------------------------------------------- e2e tests
    // Black-box tests (tests/e2e/) that spawn the actual built `clanker`
    // binary as a subprocess against a scripted local mock LLM server
    // (tests/e2e/mock_llm.zig), proving CLI -> Agent.run -> LLM client ->
    // sandboxed WASM tool execution end to end with no API key and no
    // network egress. Separate from `zig build test`: it needs the exe
    // actually installed first (unlike any unit test) and spawns real
    // subprocesses, so it belongs behind its own, slower step.
    const e2e_options = b.addOptions();
    // The binary under test is where this build installed it: a
    // `zig build -Doptimize=ReleaseSafe --prefix out/x` cross build used to
    // run `zig build e2e` against a stale `zig-out/bin/clanker` from an
    // earlier Debug build, because the path was hardcoded to the default
    // prefix while the install honoured `--prefix`. `b.exe_dir` is the
    // resolved bin directory (default `<root>/zig-out/bin`, else
    // `<prefix>/bin`), so derive both paths from it.
    e2e_options.addOption([]const u8, "clanker_bin", if (std.fs.path.isAbsolute(b.exe_dir))
        b.pathJoin(&.{ b.exe_dir, "clanker" })
    else
        b.pathFromRoot(b.pathJoin(&.{ b.exe_dir, "clanker" })));
    // The spawned clanker's cwd is an isolated temp dir (so a test's file
    // effects never touch the real checkout), but tool descriptors ("wasm":
    // "zig-out/tools/x.wasm") and Config.load's tools_dir are both resolved
    // relative to cwd with no override flag — so the harness symlinks the
    // real zig-out into the temp dir and points tools_dir at the real
    // manifests directory absolutely, rather than duplicating either.
    e2e_options.addOption([]const u8, "zig_out_dir", if (std.fs.path.isAbsolute(b.install_path))
        b.install_path
    else
        b.pathFromRoot(b.install_path));
    e2e_options.addOption([]const u8, "tools_manifests_dir", b.pathFromRoot("tools/manifests"));
    // A record store scaffolds new records from its own README.md inventory
    // and TEMPLATE.md, so an /api/<store> journey needs those files in the
    // temp cwd. The harness copies them out of the real docs/ tree rather
    // than hand-rolling a second set that would drift from the guests.
    e2e_options.addOption([]const u8, "docs_dir", b.pathFromRoot("docs"));
    const raw_http_mod = b.createModule(.{
        .root_source_file = b.path("src/util/raw_http.zig"),
        .target = test_target,
        .optimize = optimize,
        .link_libc = true,
    });
    const e2e_mod = b.createModule(.{
        .root_source_file = b.path("tests/e2e/main.zig"),
        .target = test_target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "e2e_options", .module = e2e_options.createModule() },
            .{ .name = "raw_http", .module = raw_http_mod },
        },
    });
    // `-Dtest-filter` reaches the e2e journeys too. Without it the only way to
    // re-run one journey is the whole suite, and the two pty journeys alone
    // take minutes (one of them floods 4000 resizes), which is what makes
    // investigating a single failing journey impractical.
    const e2e_tests = b.addTest(.{ .root_module = e2e_mod, .filters = test_filters });
    const run_e2e = b.addRunArtifact(e2e_tests);
    run_e2e.step.dependOn(b.getInstallStep());
    run_e2e.step.dependOn(tools_step);
    const e2e_step = b.step("e2e", "Run black-box e2e tests against the built clanker binary + a mock LLM server");
    e2e_step.dependOn(&run_e2e.step);
}
