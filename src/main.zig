//! Entry point: process setup, config/dotenv bootstrap, then hand off to cli.run.

const std = @import("std");
const vaxis = @import("vaxis");
const cli = @import("cli.zig");
const log = @import("util/log.zig");
const dotenv = @import("util/dotenv.zig");
const auto_learn = @import("agent/auto_learn.zig");
const subprocess = @import("agent/subprocess.zig");
const dap = @import("debug/dap.zig");
const jobs = @import("sandbox/jobs.zig");
const host = @import("sandbox/host.zig");
const vertex_token = @import("llm/vertex_token.zig");
const rate_limit = @import("llm/rate_limit.zig");
const config = @import("config.zig");
const raw_http = @import("util/raw_http.zig");

// `clanker repl` (src/tui/repl.zig) puts the terminal in raw mode with
// an alt-screen buffer. Without this, a panic there leaves the terminal
// broken (raw mode, alt-screen, mouse tracking all still on) with the panic
// message invisible inside the alt-screen that never gets popped, so the
// operator sees a hung, garbled terminal instead of the crash. This resets
// terminal state first, then falls through to the normal panic handler.
// (vaxis.Panic itself targets an older 3-arg std.builtin panic ABI than this
// Zig version's 2-arg one, so it can't be used directly here.)
pub const panic = std.debug.FullPanic(handlePanic);

/// One-shot claim on the terminal reset, so a panic raised *by the reset
/// itself* cannot recurse. `vaxis.recover()` writes to the tty, and on a
/// `std.Io` panic (a signal landing on a pool thread already inside a syscall
/// makes the nested `Io.Threaded.Syscall.start` hit `.blocked => unreachable`)
/// that write raises the very same panic from inside this handler. Unguarded
/// that recursed ~6900 times and overflowed the stack, printing 10001 frames
/// and never reaching `std.debug.defaultPanic` — whose own panic-during-panic
/// handling would have stopped it. See
/// docs/reports/investigations/2026-08-16-tui-resize-crash.md.
var recovery_claimed: std.atomic.Value(bool) = .init(false);

/// True for the first caller only. Kept separate from `handlePanic` because
/// `handlePanic` is `noreturn` and so cannot be called from a test.
fn claimTerminalRecovery() bool {
    return !recovery_claimed.swap(true, .seq_cst);
}

/// Per-thread "already panicking" latch. Zig's `defaultPanic` keeps its own
/// stage counter and aborts on re-entry, but a custom `handlePanic` is entered
/// *before* it and has to reproduce that itself: everything below --
/// `vaxis.recover()`, `log.logPanic`, and `defaultPanic`'s own stack-trace
/// printing -- can raise the very panic it is reporting, and without a latch
/// the cycle is unbounded. Observed as an unkillable hang with no output: a
/// panic from `Io.Threaded.Syscall.start`'s `.blocked => unreachable` whose
/// report flushed stderr back through the same dispatcher, 789 of 789 samples
/// in that cycle, nothing printed and nothing to reap.
/// See docs/reports/bugs/2026-08-23-panic-recurses-forever-instead-of-aborting.md.
///
/// Thread-local, not process-wide, because re-entry is a same-thread
/// phenomenon: killing the process from a *second* thread's first panic would
/// cut off the report the first thread is still writing, which
/// `defaultPanic`'s cross-thread handling already deals with.
threadlocal var panicking_on_this_thread: bool = false;

/// True for the first caller on this thread only. Kept separate from
/// `handlePanic` for the same reason `claimTerminalRecovery` is: `handlePanic`
/// is `noreturn` and so cannot be called from a test.
fn claimPanicReport() bool {
    if (panicking_on_this_thread) return false;
    panicking_on_this_thread = true;
    return true;
}

test "the panic report is claimed once per thread, so a nested panic aborts" {
    defer panicking_on_this_thread = false;

    try std.testing.expect(claimPanicReport());
    // A panic raised while reporting a panic -- by `vaxis.recover()`, by the
    // stderr write, or by `defaultPanic`'s trace -- re-enters `handlePanic`.
    // Every re-entry must decline, which is what turns the cycle into an
    // `abort()` instead of an unbounded recursion.
    try std.testing.expect(!claimPanicReport());
    try std.testing.expect(!claimPanicReport());
}

fn handlePanic(msg: []const u8, ret_addr: ?usize) noreturn {
    // Re-entry: something in the reporting path below panicked. Terminate
    // rather than report again -- a crash that cannot be printed is still a
    // crash, and a hang is strictly worse to operate than a bare abort.
    if (!claimPanicReport()) std.process.abort();
    if (claimTerminalRecovery()) vaxis.recover();
    // One structured record before the trace. Zig's default panic writes a
    // multi-line dump with no level, no timestamp and no correlation id, so in
    // `clanker serve` a crash is unparseable by the collector that would raise
    // the alert -- and the request id, being threadlocal, is only still
    // readable here on the thread that panicked. Logged after the terminal
    // reset so a repl crash does not write it into the alt-screen it is about
    // to pop. See `log.logPanic` for why this does not go through `log.log`.
    log.logPanic(msg);
    std.debug.defaultPanic(msg, ret_addr);
}

test "terminal recovery is claimed once, so a panic inside recover falls through" {
    defer recovery_claimed.store(false, .seq_cst);

    try std.testing.expect(claimTerminalRecovery());
    // A panic raised by `vaxis.recover()` re-enters `handlePanic`; every
    // re-entry must decline the reset and fall through to `defaultPanic`.
    try std.testing.expect(!claimTerminalRecovery());
    try std.testing.expect(!claimTerminalRecovery());
}

// clanker's own code logs through util/log.zig, but vendored dependencies
// (vaxis, its `.vaxis_parser` scope included) log through `std.log`, whose
// default handler writes raw multi-line text to stderr with no level control
// from us. During `clanker repl` that tears up the alt-screen: every
// unparsed key sequence painted a `warning(vaxis_parser)` line over the UI.
// Routing std.log into util/log.zig makes dependency logs honor the same
// runtime threshold (the repl raises it to `.error_` before the alt-screen
// exists) and the same one-physical-line format. `log_level = .debug`
// compiles every level in so the runtime threshold is the only filter.
pub const std_options: std.Options = .{
    .log_level = .debug,
    .logFn = stdLogFn,
};

fn stdLogFn(
    comptime level: std.log.Level,
    comptime scope: @EnumLiteral(),
    comptime fmt: []const u8,
    args: anytype,
) void {
    const mapped: log.Level = switch (level) {
        .debug => .debug,
        .info => .info,
        .warn => .warn,
        .err => .error_,
    };
    log.log(mapped, "({s}) " ++ fmt, .{@tagName(scope)} ++ args);
}

// Zig 0.16 only runs test blocks in the root file; reference every module
// containing tests so `zig build test` picks them all up.
comptime {
    _ = @import("hooks/config.zig");
    _ = @import("hooks/runner.zig");
    _ = @import("agent/loop_guard.zig");
    _ = @import("config.zig");
    _ = @import("llm/types.zig");
    _ = @import("llm/registry.zig");
    _ = @import("llm/catalog.zig");
    _ = @import("llm/models_dev.zig");
    _ = @import("llm/rate_limit.zig");
    _ = @import("llm/providers/api.zig");
    _ = @import("llm/providers/common.zig");
    _ = @import("llm/sampling_profiles.zig");
    _ = @import("llm/providers/openai.zig");
    _ = @import("llm/providers/anthropic.zig");
    _ = @import("llm/providers/vertex.zig");
    _ = @import("llm/providers/vertex_anthropic.zig");
    _ = @import("llm/providers/azure.zig");
    _ = @import("llm/providers/gemini.zig");
    _ = @import("llm/providers/codex.zig");
    _ = @import("llm/providers/grok.zig");
    _ = @import("llm/providers/responses.zig");
    _ = @import("llm/auth.zig");
    _ = @import("llm/oauth_store.zig");
    _ = @import("llm/oauth_native.zig");
    _ = @import("llm/oauth_command.zig");
    _ = @import("llm/oauth_plugins/registry.zig");
    _ = @import("llm/client.zig");
    _ = @import("llm/cache_cold.zig");
    _ = @import("sandbox/protocol.zig");
    _ = @import("sandbox/host.zig");
    _ = @import("sandbox/runtime.zig");
    _ = @import("sandbox/python_wasi.zig");
    _ = @import("toolhost/registry.zig");
    _ = @import("toolhost/manifest.zig");
    _ = @import("toolhost/usage.zig");
    _ = @import("agent/system_prompt.zig");
    _ = @import("agent/loop.zig");
    _ = @import("agent/advisor.zig");
    _ = @import("agent/thinking.zig");
    _ = @import("agent/ttsr.zig");
    _ = @import("agent/subprocess.zig");
    _ = @import("sandbox/kernel.zig");
    _ = @import("debug/dap.zig");
    _ = @import("peers/mesh.zig");
    _ = @import("peers/command.zig");
    _ = @import("peers/dm_room.zig");
    _ = @import("serve/live.zig");
    _ = @import("serve/mesh_net.zig");
    _ = @import("serve/http.zig");
    _ = @import("serve/a2a_reply_cache.zig");
    _ = @import("serve/webui_assets.zig");
    _ = @import("serve/webui_strip.zig");
    _ = @import("agent/session.zig");
    _ = @import("agent/workspace.zig");
    _ = @import("agent/prune.zig");
    _ = @import("agent/spill.zig");
    _ = @import("sandbox/jobs.zig");
    _ = @import("agent/graph.zig");
    _ = @import("agent/subagent.zig");
    _ = @import("util/dotenv.zig");
    _ = @import("util/env_name.zig");
    _ = @import("util/secret_dotenv.zig");
    _ = @import("util/prompt_fence.zig");
    _ = @import("util/log.zig");
    _ = @import("util/redact.zig");
    _ = @import("util/append_line.zig");
    _ = @import("util/atomic_write.zig");
    _ = @import("agent/sqlite.zig");
    _ = @import("util/plugin_state.zig");
    _ = @import("util/file_lock.zig");
    _ = @import("util/cas_lock.zig");
    _ = @import("improve/disk_cap.zig");
    _ = @import("tui/edit_distance.zig");
    _ = @import("tui/error_hint.zig");
    _ = @import("tui/no_color.zig");
    _ = @import("util/elapsed.zig");
    _ = @import("sandbox/seed_rng.zig");
    _ = @import("util/ensure_dir.zig");
    _ = @import("util/json.zig");
    _ = @import("util/raw_http.zig");
    _ = @import("util/run_lock.zig");
    _ = @import("util/toml_bridge.zig");
    _ = @import("util/toml_edit.zig");
    _ = @import("util/tool_out.zig");
    _ = @import("util/tool_reply.zig");
    _ = @import("util/fs_skip.zig");
    _ = @import("util/glob.zig");
    _ = @import("util/tail.zig");
    _ = @import("util/file_tail.zig");
    _ = @import("util/utf8.zig");
    _ = @import("util/session_id.zig");
    _ = @import("util/fuzz_corpus.zig");
    _ = @import("util/alarm_store.zig");
    _ = @import("util/http_client.zig");
    _ = @import("util/http_abort.zig");
    _ = @import("util/deadline.zig");
    _ = @import("util/sanitize.zig");
    _ = @import("util/build_mode.zig");
    // The lock every subsystem without an `Io` handle shares (process table,
    // job table, A2A cache). Its exclusion property is only observable across
    // threads, so it carries its own test, and a `test` in a `src/` module
    // this block does not name never runs.
    _ = @import("util/spin_mutex.zig");
    _ = @import("agent/auto_learn.zig");
    _ = @import("evals/scorers.zig");
    _ = @import("evals/runner.zig");
    _ = @import("improve/proposal.zig");
    _ = @import("improve/plan.zig");
    _ = @import("improve/backlog.zig");
    _ = @import("improve/history.zig");
    _ = @import("improve/reverts.zig");
    _ = @import("improve/inert_check.zig");
    _ = @import("improve/engine.zig");
    _ = @import("improve/retire.zig");
    _ = @import("improve/worktree.zig");
    _ = @import("gate/checks.zig");
    _ = @import("mcp/server.zig");
    _ = @import("acp/server.zig");
    _ = @import("acp/vendor.zig");
    _ = @import("acp/client.zig");
    _ = @import("acp/fallback_spawn.zig");
    _ = @import("acp/driver.zig");
    _ = @import("llm/gcp_jwt.zig");
    _ = @import("llm/vertex_token.zig");
    _ = @import("peers/chatrooms.zig");
    _ = @import("peers/phonebook.zig");
    _ = @import("peers/session_sync.zig");
    _ = @import("agent/private_todos.zig");
    _ = @import("stats/tokens.zig");
    _ = @import("llm/stream.zig");
    _ = @import("util/width.zig");
    _ = @import("tui/transcript.zig");
    _ = @import("tui/theme.zig");
    _ = @import("tui/syntax.zig");
    _ = @import("tui/turn_stats.zig");
    _ = @import("tui/mascot.zig");
    _ = @import("tui/clipboard.zig");
    _ = @import("tui/repl.zig");
    _ = @import("tui/slash_plugins.zig");
    _ = @import("cli/cli_plugins.zig");
    _ = @import("agent/session_events.zig");
    _ = @import("agent/session_fts.zig");
    _ = @import("serve/proxy.zig");
    _ = @import("serve/proxy_transcode.zig");
    _ = @import("cli.zig");
    _ = @import("doctor.zig");
    _ = @import("cli/update.zig");
    _ = @import("autoresearch/harness.zig");
    _ = @import("autoresearch/loop.zig");
    _ = @import("agent/workflows.zig");
    _ = @import("agent/goal_prompt.zig");
    _ = @import("agent/goal_loop.zig");
    _ = @import("schedule/store.zig");
    _ = @import("schedule/runner.zig");
    _ = @import("schedule/command.zig");
    _ = @import("preset/preset.zig");
    _ = @import("records/common.zig");
    _ = @import("records/reports.zig");
    _ = @import("records/research.zig");
    _ = @import("records/rfc.zig");
    _ = @import("records/adr.zig");
    _ = @import("records/prd.zig");
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    // The Zig lib dir is resolved on first use (`host.zigLibDir`), not here:
    // it costs a fork+exec of the compiler and only `zig_std` and the improve
    // engine's std-symbol help ever read it.
    //
    // These live for the whole process, but freeing them keeps the debug
    // allocator's leak report meaningful: a real leak should not hide behind a
    // known one.
    defer subprocess.deinitProcessRegistry();
    defer dap.deinitLive();
    defer jobs.deinit(init.io, gpa);
    defer vertex_token.deinit(init.io, gpa);
    defer rate_limit.deinit(init.io, gpa);
    // A client that hangs up before reading its response must surface as
    // `EPIPE` at the write that noticed, not as SIGPIPE killing `serve`
    // (and, via a closed stdout pipe, any verb piped to `head`). See
    // `raw_http.ignoreSigpipe`.
    raw_http.ignoreSigpipe();
    // Residual posix: process rlimits have no std.Io equivalent; go lower.
    std.posix.setrlimit(.STACK, .{ .cur = std.math.maxInt(u64), .max = std.math.maxInt(u64) }) catch {};
    const arena = init.arena.allocator();

    var arg_list: std.ArrayList([]const u8) = .empty;
    defer arg_list.deinit(gpa);
    var args_it = init.minimal.args.iterate();
    while (args_it.next()) |arg| try arg_list.append(gpa, arg);

    var diag: []const u8 = "";
    var cmd_out: cli.Command = .help;
    const opts = cli.parseWithCommand(arg_list.items, &diag, &cmd_out) catch |err| {
        // Out of memory here is a system failure, not a malformed
        // invocation: exit 1 (general error), not 2 (usage error), so
        // scripts can tell "you typed it wrong" apart from "the machine
        // could not do it".
        if (err == error.OutOfMemory) {
            log.log(.error_, "out of memory", .{});
            if (cli.output_mode == .json) cli.writeErrorEnvelope(init.io, .failure, "out of memory", "");
            std.process.exit(1);
        }
        // The rejected argument is quoted back in most of these, and it is
        // whatever the caller typed: a mistyped flag, or a whole task prompt
        // the shell split on a stray quote. Elide it once here so no arm has
        // to think about length. `diag` itself stays intact for the
        // comparisons and the suggestion lookups below, which key off the
        // real spelling.
        var shown_buf: [128]u8 = undefined;
        const shown = cli.elideArg(&shown_buf, diag);
        var missing_buf: [256]u8 = undefined;
        switch (err) {
            error.MissingTask => cli.printUsageError(init.io, "`clanker run` needs a task: clanker run \"fix the build\" (or just clanker \"fix the build\")", .{}),
            error.ExtraTask => cli.printUsageError(init.io, "`clanker run` takes one task but got a second argument: '{s}'. If that is part of the same task, the shell split it: a `\"` inside the task ends the quoted string, so quote the whole task and escape any inner ones as \\\"", .{shown}),
            error.UnknownCommand => cli.printUnknownCommand(init.io, shown),
            error.UnknownArg => if (cli.suggestFlagFor(diag, cmd_out)) |suggestion|
                cli.printUsageError(init.io, "unrecognized argument '{s}'; did you mean `{s}`?", .{ shown, suggestion })
            else
                cli.printUsageError(init.io, "unrecognized argument '{s}'", .{shown}),
            error.MissingArg => cli.printUsageError(init.io, "{s}", .{cli.formatMissingArg(&missing_buf, diag, shown)}),
            error.BadSeed => cli.printUsageError(init.io, "--seed wants a non-negative integer, got '{s}'", .{shown}),
            error.BadIters => cli.printUsageError(init.io, "--iters wants a non-negative integer, got '{s}'", .{shown}),
            error.BadReasoningEffort => cli.printUsageError(init.io, "--reasoning-effort wants none, low, medium, high, or max, got '{s}'", .{shown}),
            error.BadBackend => cli.printUsageError(init.io, "--backend wants grok, claude, or codex, got '{s}'", .{shown}),
            error.BadBudget => cli.printUsageError(init.io, "--budget wants a non-negative integer, got '{s}'", .{shown}),
            error.BadRounds => cli.printUsageError(init.io, "--rounds wants a non-negative integer, got '{s}'", .{shown}),
            // Both port flags parse the same way, so naming only one of them
            // sent a `--proxy-port` caller to the flag they never typed.
            error.BadOutput => cli.printUsageError(init.io, "--output wants auto, text, or json, got '{s}'", .{shown}),
            error.BadPort => cli.printUsageError(init.io, "--webui-port and --proxy-port want a 16-bit port number, got '{s}'", .{shown}),
            error.BadDirection => cli.printUsageError(init.io, "--direction wants 'min' or 'max', got '{s}'", .{shown}),
            error.BadJudge => cli.printUsageError(init.io, "--judge wants 'self' or 'third', got '{s}'", .{shown}),
            error.BadSessionId => cli.printUsageError(init.io, "invalid session id '{s}'; use 1-64 letters, numbers, dashes, or underscores", .{shown}),
            error.ArenaMixedPositions => cli.printUsageError(init.io, "use --for/--against for a two-way match or repeated --position for a battle royale, not both", .{}),
            error.ArenaTooFewPositions => cli.printUsageError(init.io, "a battle royale needs at least 2 --position flags (3 to 8 is the interesting range)", .{}),
            error.CompareTooFewModels => cli.printUsageError(init.io, "a comparison needs at least 2 --with flags, or none at all to compare every configured provider", .{}),
            error.FlagNotForCommand => cli.printUsageError(init.io, "{s} is not an option for this command; run `clanker {s} --help`", .{ diag, cli.commandName(cmd_out) }),
            error.BadSubcommand => cli.printUsageError(init.io, "unrecognized subcommand '{s}'; run `clanker {s} --help`", .{ shown, cli.commandName(cmd_out) }),
            error.PromptLooksLikeCommand => cli.printUsageError(init.io, "'{s}' looks like a quoted command; drop the quotes to run it, or use `clanker run \"{s}\"` to submit it as a task", .{ shown, shown }),
            error.OutOfMemory => unreachable,
        }
        const skip_hint = skipUsageHint(err, diag, err == error.UnknownArg and cli.suggestFlagFor(diag, cmd_out) != null);
        if (!skip_hint and cli.output_mode != .json) {
            if (err == error.UnknownCommand or arg_list.items.len < 2) {
                cli.printUsageHint(init.io);
            } else {
                cli.printUsageHintFor(init.io, cli.usageHintTarget(cmd_out, arg_list.items[1]));
            }
        }
        // Usage errors (bad/missing args) are the caller's fault, not
        // clanker's: exit nonzero so scripts and `&&` chains don't mistake a
        // rejected invocation for success.
        std.process.exit(2);
    };

    // CLANKER_LOG_LEVEL externalizes the log level for headless/service
    // deployments (systemd, docker) that cannot pass --verbose on the
    // invocation. --verbose still wins when both are given: it is the
    // explicit, in-the-moment ask.
    if (init.environ_map.get("CLANKER_LOG_LEVEL")) |lvl| {
        if (log.Level.fromStr(lvl)) |level|
            log.setLevel(level)
        else
            log.log(.warn, "CLANKER_LOG_LEVEL '{s}' is not one of debug|info|warn|error; ignoring", .{lvl});
    }
    if (opts.profile) |p| log.log(.info, "profile '{s}' requested via --profile (overlay between local and env)", .{p});
    // Arm the overlay before any command runs so every Config.load below it
    // (--dump-config's explicit one included, which passes the same name)
    // sees the profile; without this only --dump-config honored the flag.
    if (opts.profile) |p| config.setProfileOverlay(p);
    if (opts.dump_config) {
        // The load error is reported, never discarded. This used to
        // `catch null` and print one "check config.toml syntax" line for every
        // failure, so a missing profile, an unknown default_provider and a
        // non-integer field were indistinguishable -- and the two that have
        // nothing to do with config.toml still blamed it. Same hint table the
        // normal path uses, so both surfaces name the same cause.
        const merged: config.Config = (if (opts.profile) |p|
            config.Config.loadWithProfile(init.io, arena, std.Io.Dir.cwd(), "config.toml", "config.local.toml", p)
        else
            config.Config.load(init.io, arena, std.Io.Dir.cwd(), "config.toml", "config.local.toml")) catch |err| {
            if (config.Config.takeLoadDiagnostic()) {
                cli.printKind(init.io, .failure, "", "could not load configuration ({s}); correct the setting reported above", .{@errorName(err)});
            } else if (recoveryHint(err)) |h| {
                cli.printKind(init.io, .failure, "", "could not load configuration ({s}): {s}", .{ @errorName(err), h });
            } else {
                cli.printKind(init.io, .failure, "", "could not load configuration ({s}); check config.toml syntax or run `clanker setup` to create one", .{@errorName(err)});
            }
            std.process.exit(1);
        };
        // Allocating, not a fixed buffer: the merged config of a machine
        // with a dozen providers is well past any stack-sized dump, and a
        // config dump that silently stops halfway is worse than none.
        var out: std.Io.Writer.Allocating = .init(arena);
        if (merged.writeJson(&out.writer, arena)) {
            cli.writeStdOut(init.io, out.written()) catch |err| {
                if (err == error.BrokenPipe) std.process.exit(0);
                cli.printKind(init.io, .failure, "", "{s}: could not write config JSON to stdout", .{@errorName(err)});
                std.process.exit(1);
            };
        } else |err| {
            cli.printKind(init.io, .failure, "", "could not render the config as JSON ({s})", .{@errorName(err)});
            std.process.exit(1);
        }
        std.process.exit(0);
    }
    // Order is the precedence: `--quiet` overrides CLANKER_LOG_LEVEL above,
    // and `--verbose` overrides both. Two flags on one invocation asking for
    // opposite things resolves toward more output rather than refusing.
    if (opts.quiet) log.setLevel(.error_);
    if (opts.verbose) log.setLevel(.debug);

    // Load API keys and other secrets from $CLANKER_ENV_FILE or ./.env
    // (existing real env vars always win). Gated by the modules.dotenv flag,
    // and skipped for --help/--version/schema: none of them touches a provider
    // or reads a key, so there is no reason to read config.toml/.env off disk
    // or print the "loaded N key(s)" line ahead of that command's own output.
    if (opts.command != .help and opts.command != .version and opts.command != .schema) {
        const early_cfg = config.Config.loadQuiet(init.io, arena, std.Io.Dir.cwd(), "config.toml", "config.local.toml") catch null;
        if (early_cfg) |c| {
            if (c.modules.dotenv) dotenv.load(init.io, gpa, init.environ_map);
        } else {
            dotenv.load(init.io, gpa, init.environ_map); // no config: still try .env
        }
    }
    cli.run(init, opts) catch |err| {
        // A downstream reader such as `head` closing early is successful
        // pipeline control, not an operator-facing clanker failure. Every
        // list/table command writes through this boundary, so handle it once.
        if (err == error.BrokenPipe) std.process.exit(0);
        // Common failures get a human line with a recovery hint, not a
        // timestamped log record: this is an interactive moment, not a log
        // collector ingest path.
        const hint: ?[]const u8 = if (config.Config.takeLoadDiagnostic())
            "configuration is invalid; correct the setting reported above"
        else
            recoveryHint(err);
        if (hint) |h| {
            cli.printKind(init.io, .failure, "", "{s}", .{h});
        } else {
            cli.printKind(init.io, .failure, "", "{s}", .{@errorName(err)});
        }
        std.process.exit(1);
    };
}

/// Whether the "Run `clanker ... --help` for usage" line is suppressed after
/// a parse diagnostic. These messages already name the next keystroke or the
/// command's own help, so repeating `clanker --help` after them restates the
/// list. `flag_suggested` is the UnknownArg case only, where the did-you-mean
/// already spells the flag.
///
/// A missing positional is named, with a full example, by
/// `cli.missing_arg_lines`, so the hint would only restate it. A flag left
/// without its value gets the bare `'--provider' needs a value` form, which
/// names neither the shape it wants nor where to read it: it was the one usage
/// error that left the operator nowhere to go.
fn skipUsageHint(err: anyerror, diag: []const u8, flag_suggested: bool) bool {
    return switch (err) {
        error.MissingTask,
        error.ExtraTask,
        error.BadSessionId,
        error.FlagNotForCommand,
        error.BadSubcommand,
        error.PromptLooksLikeCommand,
        // UnknownCommand is handled whole inside printUnknownCommand
        // (did-you-mean, and the hint only when there is no suggestion).
        error.UnknownCommand,
        => true,
        error.MissingArg => !std.mem.startsWith(u8, diag, "-"),
        error.UnknownArg => flag_suggested,
        else => false,
    };
}

/// The operator-facing recovery line for a failure, or null when the bare
/// error name is all there is to say. A function rather than an inline switch
/// because `--dump-config` needs the same table: it used to `catch null` the
/// load and report "check config.toml syntax" for every error, so a typo'd
/// `--profile`, an unknown `default_provider` and a bad integer all blamed a
/// file that was fine, while the normal path a few lines above named each one.
fn recoveryHint(err: anyerror) ?[]const u8 {
    return switch (err) {
        error.MissingConfig => "config.toml not found; run `clanker setup` to create one",
        error.MissingProfile => "the --profile name has no profiles/<name>.toml; see the path named above, or drop --profile",
        error.DefaultProviderUnknown => "default_provider names a provider not in config; run `clanker doctor`",
        error.ToolWasmMissing => "a tool's .wasm module is missing; run `zig build tools`",
        error.ToolDescriptorMissing => "an internal tool has no descriptor in agent.tools_dir; point it at the checkout's tools/manifests, then run `zig build tools`",
        error.ModuleDisabled => "this module is disabled in config.toml",
        error.UnknownProvider => "no provider by that name in the merged config (config.toml + config.local.toml); run `clanker providers check` for the list",
        error.ProviderCheckFailed => "provider check failed; run `clanker doctor` to diagnose",
        error.InvalidSessionId => "invalid session id; use 1-64 letters, numbers, dashes, or underscores",
        error.TerminalSizeUnavailable => "terminal size is unavailable; resize the terminal and try again",
        error.SessionNotFound => "no saved conversation by that id; run `clanker sessions` for the list",
        error.GoalNotFound => "the requested saved goal does not exist; add it with `clanker add-goal` or choose an id from the goal board",
        error.ImprovementNotFound => "no improvement by that id; they look like imp-... in state/improvements.jsonl",
        error.ToolFailed => "the internal tool returned an error; run `clanker doctor` to check the build",
        error.ToolBadOutput => "the internal tool returned unreadable output; run `clanker doctor` to check the build",
        error.GateFailed => "one or more gates failed (see output above)",
        error.EvalsFailed => "one or more evals failed (see output above)",
        error.UnknownEval => "no eval by that name; run `clanker eval` with no argument to list them",
        error.PresetsDirUnusable => "presets/ could not be created or opened; check permissions in the working directory",
        error.HttpError => "the HTTP request failed; check the provider's status and your network",
        error.HttpStatus => "the remote server answered with an HTTP error; check the URL and your network",
        error.ArenaRefused => "the arena match was refused (see output above)",
        error.CompareRefused => "the comparison was refused (see output above)",
        // A write that fails is a disk or a permission fact, not a name to
        // read out. `clanker --help > /dev/full` answered "error:
        // NoSpaceLeft" and `clanker doctor > /root/out` answered
        // "error.AccessDenied": both are ordinary operator situations and
        // both were the one failure with nothing a person can act on.
        error.NoSpaceLeft => "the output ran out of space; free some and re-run the command",
        error.AccessDenied, error.PermissionDenied => "the output file is not writable; check the path and its permissions",
        error.BrokenPipe => "the reader closed the pipe; nothing was lost on clanker's side",
        else => null,
    };
}

test "a failed output write names the disk fact, not the Zig error name" {
    // The write boundary is the one failure every piped command can hit, and
    // the bare error name is the least actionable thing a CLI can print.
    try std.testing.expect(recoveryHint(error.NoSpaceLeft) != null);
    try std.testing.expect(recoveryHint(error.AccessDenied) != null);
    // A closed reader stays exit 0 (handled before the hint table), so its
    // line is only ever reached by a write that is not the pipeline.
    try std.testing.expect(std.mem.indexOf(u8, recoveryHint(error.NoSpaceLeft).?, "space") != null);
}

test "a missing profile and a missing config.toml do not share one hint" {
    // The two used to be the same error value (`.overlay` reused
    // `.required`'s error.MissingConfig), so `--profile typo` printed
    // "config.toml not found; run `clanker setup` to create one" -- a file
    // that exists, and a remedy that cannot help. Distinct errors are only
    // half the fix; the table has to distinguish them too.
    const missing_profile = recoveryHint(error.MissingProfile).?;
    const missing_config = recoveryHint(error.MissingConfig).?;
    try std.testing.expect(!std.mem.eql(u8, missing_profile, missing_config));
    // And it has to name the layer that actually failed.
    try std.testing.expect(std.mem.find(u8, missing_profile, "profiles/") != null);
    try std.testing.expect(std.mem.find(u8, missing_profile, "--profile") != null);
    try std.testing.expect(std.mem.find(u8, missing_profile, "clanker setup") == null);
}

test "a missing tool descriptor does not send the operator to rebuild wasm" {
    // Both failures came back as `error.ToolWasmMissing`, so a tools_dir
    // pointing at a directory without the manifest answered "run `zig build
    // tools`". That build compiles what the manifests describe, so it comes
    // back green and the command fails the same way: a remedy that cannot
    // help is worse than none.
    const descriptor = recoveryHint(error.ToolDescriptorMissing).?;
    const wasm = recoveryHint(error.ToolWasmMissing).?;
    try std.testing.expect(!std.mem.eql(u8, descriptor, wasm));
    try std.testing.expect(std.mem.find(u8, descriptor, "agent.tools_dir") != null);
    // The wasm remedy stays on the wasm failure, and only there.
    try std.testing.expect(std.mem.find(u8, wasm, "zig build tools") != null);
}

test "a flag left without its value still gets a help hint" {
    // `clanker run --provider` used to print one line, "'--provider' needs a
    // value", and stop: no shape, no example, no page to read. Every other
    // parse diagnostic names where to go next.
    try std.testing.expect(!skipUsageHint(error.MissingArg, "--provider", false));
    try std.testing.expect(!skipUsageHint(error.MissingArg, "--mascot-size", false));
    // A missing positional keeps the hint off: missing_arg_lines already
    // names the command and a full invocation.
    try std.testing.expect(skipUsageHint(error.MissingArg, "<peer>", false));
    // An unrecognized flag is only self-explaining when there is no
    // did-you-mean to read instead.
    try std.testing.expect(skipUsageHint(error.UnknownArg, "--providr", true));
    try std.testing.expect(!skipUsageHint(error.UnknownArg, "--providr", false));
}
