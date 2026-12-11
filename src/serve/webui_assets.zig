//! Static web UI asset plumbing for `clanker serve`: which paths the embedded
//! bundle owns, which cache slot each one gets, and the process-lifetime render
//! and gzip caches in front of them.
//!
//! This is the serve layer's, not the CLI's. `cli.zig` still owns the routes
//! and the wasm render call (both need config, the registry and the sandbox);
//! everything here is pure and depends on nothing but `std`, which is why it
//! can be unit-tested without standing a server up.

const std = @import("std");

pub fn readDiskAsset(io: std.Io, root: std.Io.Dir, path: []const u8, allocator: std.mem.Allocator, limit: std.Io.Limit) ![]u8 {
    if (path.len == 0 or std.fs.path.isAbsolute(path) or std.mem.findScalar(u8, path, '\\') != null)
        return error.AccessDenied;
    var components = std.mem.splitScalar(u8, path, '/');
    while (components.next()) |component| {
        if (component.len == 0 or std.mem.eql(u8, component, ".") or std.mem.eql(u8, component, ".."))
            return error.AccessDenied;
    }
    components.reset();
    var dir = root;
    var owned = false;
    defer if (owned) dir.close(io);
    while (components.next()) |component| {
        if (components.peek() != null) {
            const child = try dir.openDir(io, component, .{ .follow_symlinks = false });
            if (owned) dir.close(io);
            dir = child;
            owned = true;
        } else {
            const file = try dir.openFile(io, component, .{ .follow_symlinks = false, .allow_directory = false });
            defer file.close(io);
            if ((try file.stat(io)).kind != .file) return error.AccessDenied;
            var reader = file.reader(io, &.{});
            return reader.interface.allocRemaining(allocator, limit);
        }
    }
    return error.AccessDenied;
}

test "readDiskAsset reads regular assets and preserves the size limit" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "ui/plugins/sample");
    try tmp.dir.writeFile(io, .{ .sub_path = "ui/plugins/sample/app.js", .data = "sample" });
    const bytes = try readDiskAsset(io, tmp.dir, "ui/plugins/sample/app.js", std.testing.allocator, .limited(7));
    defer std.testing.allocator.free(bytes);
    try std.testing.expectEqualStrings("sample", bytes);
    try std.testing.expectError(error.StreamTooLong, readDiskAsset(io, tmp.dir, "ui/plugins/sample/app.js", std.testing.allocator, .limited(5)));
}

test "readDiskAsset refuses linked assets and linked parent directories" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "themes");
    try tmp.dir.writeFile(io, .{ .sub_path = "themes/sample.json", .data = "{}" });
    try tmp.dir.symLink(io, "sample.json", "themes/linked.json", .{});
    try tmp.dir.symLink(io, "themes", "linked", .{ .is_directory = true });
    for ([_][]const u8{ "themes/linked.json", "linked/sample.json", "themes", "themes/../themes/sample.json", "/themes/sample.json", "themes//sample.json", "themes\\sample.json", "" }) |path| {
        if (readDiskAsset(io, tmp.dir, path, std.testing.allocator, .limited(64))) |bytes| {
            std.testing.allocator.free(bytes);
            return error.TestUnexpectedResult;
        } else |_| {}
    }
}

/// One cache kind per first-party webui file. `.js` is only `/webui/app.js`:
/// any other path that lands there serves app.js at the wrong URL, and the
/// browser then requests `/webui/core/core/utils.js` (and the rest of app.js's
/// relative imports) as 404s. Feature views carry their directory so they
/// cannot alias `core/goals.js` / `lib/board.js`.
///
/// Adding a first-party module is one edit per list in this file: a tag here,
/// its suffix in `kindFor`, and its request path in `asset_paths`. The caches
/// themselves are arrays indexed by this enum, so a new tag cannot ship
/// without its own slot the way it could when each was a hand-written global.
pub const Kind = enum {
    css,
    /// The compiled Tailwind sheet (`app/tailwind.css`). Its own kind: a tag
    /// that aliased `.css` served the cabinet sheet's bytes at
    /// /webui/tailwind.css.
    tailwind_css,
    js,
    boot,
    board_view,
    goals_view,
    knowledge_view,
    prompts_view,
    arena_view,
    todos_view,
    models_view,
    runs_view,
    system_view,
    vendor,
    chat,
    labels,
    goals,
    stream,
    steer,
    theme,
    slash,
    overlay,
    search,
    composer,
    chatprefs,
    ai_disclosure,
    scroll,
    run_metrics,
    markdown,
    graph,
    board,
    runs_list,
    fleet,
    utils,
    icons,
    ui,
    kit,
    dialog,
    usage,
    status,
    attachments,
    logs,
    plugins,
    palette,
    modelpicker,
    tools,
};

pub fn kindFor(target: []const u8) Kind {
    if (std.mem.endsWith(u8, target, "tailwind.css")) return .tailwind_css;
    if (std.mem.endsWith(u8, target, ".css")) return .css;
    if (std.mem.endsWith(u8, target, "preact-boot.js")) return .boot;
    if (std.mem.endsWith(u8, target, "features/board.js")) return .board_view;
    if (std.mem.endsWith(u8, target, "features/goals.js")) return .goals_view;
    if (std.mem.endsWith(u8, target, "features/knowledge.js")) return .knowledge_view;
    if (std.mem.endsWith(u8, target, "features/prompts.js")) return .prompts_view;
    if (std.mem.endsWith(u8, target, "features/arena.js")) return .arena_view;
    if (std.mem.endsWith(u8, target, "features/todos.js")) return .todos_view;
    if (std.mem.endsWith(u8, target, "features/models.js")) return .models_view;
    if (std.mem.endsWith(u8, target, "features/runs.js")) return .runs_view;
    if (std.mem.endsWith(u8, target, "features/system.js")) return .system_view;
    if (std.mem.endsWith(u8, target, "vendor.js")) return .vendor;
    if (std.mem.endsWith(u8, target, "chat.js")) return .chat;
    if (std.mem.endsWith(u8, target, "labels.js")) return .labels;
    if (std.mem.endsWith(u8, target, "goals.js")) return .goals;
    if (std.mem.endsWith(u8, target, "stream.js")) return .stream;
    if (std.mem.endsWith(u8, target, "steer.js")) return .steer;
    if (std.mem.endsWith(u8, target, "theme.js")) return .theme;
    if (std.mem.endsWith(u8, target, "core/slash.js")) return .slash;
    if (std.mem.endsWith(u8, target, "overlay.js")) return .overlay;
    if (std.mem.endsWith(u8, target, "search.js")) return .search;
    if (std.mem.endsWith(u8, target, "composer.js")) return .composer;
    if (std.mem.endsWith(u8, target, "chatprefs.js")) return .chatprefs;
    if (std.mem.endsWith(u8, target, "ai-disclosure.js")) return .ai_disclosure;
    if (std.mem.endsWith(u8, target, "scroll.js")) return .scroll;
    if (std.mem.endsWith(u8, target, "run-metrics.js")) return .run_metrics;
    if (std.mem.endsWith(u8, target, "lib/runs-list.js")) return .runs_list;
    if (std.mem.endsWith(u8, target, "markdown.js")) return .markdown;
    if (std.mem.endsWith(u8, target, "graph.js")) return .graph;
    if (std.mem.endsWith(u8, target, "board.js")) return .board;
    if (std.mem.endsWith(u8, target, "fleet.js")) return .fleet;
    if (std.mem.endsWith(u8, target, "utils.js")) return .utils;
    if (std.mem.endsWith(u8, target, "icons.js")) return .icons;
    if (std.mem.endsWith(u8, target, "ui.js")) return .ui;
    if (std.mem.endsWith(u8, target, "kit.js")) return .kit;
    if (std.mem.endsWith(u8, target, "dialog.js")) return .dialog;
    if (std.mem.endsWith(u8, target, "usage.js")) return .usage;
    if (std.mem.endsWith(u8, target, "status.js")) return .status;
    if (std.mem.endsWith(u8, target, "attachments.js")) return .attachments;
    if (std.mem.endsWith(u8, target, "logs.js")) return .logs;
    if (std.mem.endsWith(u8, target, "plugins.js")) return .plugins;
    if (std.mem.endsWith(u8, target, "palette.js")) return .palette;
    if (std.mem.endsWith(u8, target, "modelpicker.js")) return .modelpicker;
    if (std.mem.endsWith(u8, target, "tools.js")) return .tools;
    return .js;
}

/// Every asset of the comptime-embedded page bundle, by request path. Vendored
/// files (`/webui/vendor/*`), plugin assets (`/webui/plugins/*`), and
/// theme JSON (`/webui/themes/*`), and command catalogs
/// (`/webui/commands/*`) are served by their own routes and are
/// deliberately not here.
///
/// One list, because there used to be two: the module gate (`is_webui`, which
/// decides whether a disabled `modules.webui` should 404) and the asset route
/// itself were hand-maintained copies of the same set, and
/// `features/arena.js`, embedded and routed in `ui/webui.zig`, was
/// missing from both, so the Arena view's dynamic `import()` 404'd. Keeping
/// the set in one place is what stops the next module from doing the same.
/// `ui/webui.zig`'s `assetFor` still has to learn each new path too;
/// a test in `cli.zig` walks the source tree and fails if a file exists that
/// this list has never heard of.
pub const asset_paths = [_][]const u8{
    "/webui/tailwind.css",
    "/webui/app.js",
    "/webui/preact-boot.js",
    "/webui/core/attachments.js",
    "/webui/core/ai-disclosure.js",
    "/webui/core/chat.js",
    "/webui/core/chatprefs.js",
    "/webui/core/composer.js",
    "/webui/core/dialog.js",
    "/webui/core/goals.js",
    "/webui/core/icons.js",
    "/webui/core/labels.js",
    "/webui/core/logs.js",
    "/webui/core/modelpicker.js",
    "/webui/core/overlay.js",
    "/webui/core/palette.js",
    "/webui/core/plugins.js",
    "/webui/core/scroll.js",
    "/webui/core/run-metrics.js",
    "/webui/core/search.js",
    "/webui/core/status.js",
    "/webui/core/stream.js",
    "/webui/core/steer.js",
    "/webui/core/theme.js",
    "/webui/core/slash.js",
    "/webui/core/tools.js",
    "/webui/core/ui.js",
    "/webui/core/kit.js",
    "/webui/core/usage.js",
    "/webui/core/utils.js",
    "/webui/core/vendor.js",
    "/webui/lib/board.js",
    "/webui/lib/graph.js",
    "/webui/lib/markdown.js",
    "/webui/lib/runs-list.js",
    "/webui/features/arena.js",
    "/webui/features/board.js",
    "/webui/features/fleet.js",
    "/webui/features/goals.js",
    "/webui/features/knowledge.js",
    "/webui/features/prompts.js",
    "/webui/features/todos.js",
    "/webui/features/models.js",
    "/webui/features/runs.js",
    "/webui/features/system.js",
};

pub fn isAssetPath(path: []const u8) bool {
    for (asset_paths) |p| {
        if (std.mem.eql(u8, p, path)) return true;
    }
    return false;
}

pub const PathNorm = struct {
    path: []const u8,
    tagged: bool,
};

/// Strip a `/webui/~<8-hex>/` cache-bust prefix. The tag itself is not verified
/// against the current build: any well-formed prefix maps to the live asset so
/// a mid-session rebuild does not 404 open tabs still holding the old URL.
pub fn normalizePath(raw: []const u8, buf: []u8) PathNorm {
    const pfx = "/webui/~";
    if (!std.mem.startsWith(u8, raw, pfx)) return .{ .path = raw, .tagged = false };
    if (raw.len < pfx.len + 9 or raw[pfx.len + 8] != '/') return .{ .path = raw, .tagged = false };
    const tag = raw[pfx.len .. pfx.len + 8];
    for (tag) |c| {
        const ok = (c >= '0' and c <= '9') or (c >= 'a' and c <= 'f') or (c >= 'A' and c <= 'F');
        if (!ok) return .{ .path = raw, .tagged = false };
    }
    const rest = raw[pfx.len + 9 ..];
    if (buf.len < "/webui/".len + rest.len) return .{ .path = raw, .tagged = false };
    @memcpy(buf[0.."/webui/".len], "/webui/");
    @memcpy(buf["/webui/".len..][0..rest.len], rest);
    return .{ .path = buf[0 .. "/webui/".len + rest.len], .tagged = true };
}

/// A gzipped asset, compressed on first request and kept for the rest of
/// the process. The inputs are embedded at build time and identical for every
/// visitor, so compressing per request would burn CPU for the same bytes; the
/// buffer is intentionally never freed, being a cache that lives as long as
/// the server. A failed attempt (OOM, or output that didn't shrink) is
/// remembered too, so it is not retried on every hit.
pub const GzipCache = struct {
    /// Connection threads race for this. Whoever moves it out of `idle`
    /// compresses; anyone arriving meanwhile serves the file uncompressed for
    /// that one request instead of blocking behind a ~100ms compression. A
    /// lock would be the other option, but nothing here is worth waiting for:
    /// the identity encoding is always a correct answer.
    state: std.atomic.Value(State) = .init(.idle),
    /// Only read after `state` reads `.ready`, which is stored with release
    /// ordering after this is written.
    body: []const u8 = &.{},
    /// Identity of the bytes `body` is the gzip of: their length and hash.
    /// One slot can be offered more than one body -- the document is cached
    /// untagged and then served with its cache-bust tag and import map
    /// rewritten in -- so a ready slot may only answer a caller whose bytes
    /// hash the same. Written before the `.ready` store, read only after
    /// `.ready` loads acquire, like `body`.
    key_len: usize = 0,
    key_hash: u64 = 0,

    const State = enum(u8) { idle, compressing, ready, failed };
};

/// A rendered web UI asset, kept for the life of the process.
///
/// The markup, stylesheet and script are compiled into this binary, so they
/// cannot change while it runs, and when a rebuild changes them, hot reload
/// replaces the process, so a stale entry is not reachable. Without this every
/// request paid for reading the tool's wasm off disk, instantiating a zwasm
/// module, and JSON-decoding the result: 348ms and 187 KB for app.js on this
/// machine, on a connection the server closes immediately afterwards.
///
/// Races are resolved the way GzipCache resolves them: whoever moves the state
/// out of `idle` publishes, and a thread arriving meanwhile renders it the slow
/// way for that one request rather than blocking. Rendering twice is wasteful,
/// never wrong.
pub const RenderCache = struct {
    state: std.atomic.Value(State) = .init(.idle),
    /// Only read after `state` reads `.ready`.
    body: []const u8 = &.{},

    /// No `failed`: see `renderAbandon`.
    const State = enum(u8) { idle, rendering, ready };
};

/// Claims the right to publish into `cache`. True for at most one caller at a
/// time; every other thread renders its own copy for that one request instead
/// of blocking, which is wasteful and never wrong.
pub fn renderClaim(cache: *RenderCache) bool {
    return cache.state.cmpxchgStrong(.idle, .rendering, .acq_rel, .acquire) == null;
}

/// Publishes bytes the caller has handed over for the life of the process.
pub fn renderPublish(cache: *RenderCache, owned: []const u8) void {
    // Written before the state so a thread that reads `.ready` is guaranteed
    // to see the finished slice.
    cache.body = owned;
    cache.state.store(.ready, .release);
}

/// A claim that could not be completed. The only way that happens is the
/// allocation of the copy to keep, and the slot goes back to `.idle`: never to
/// a terminal `failed`, because `RenderCache` re-renders on a miss, so such a
/// state would not stop the retry, only stop it from ever publishing. One
/// transient OOM would then pin that asset to the uncached path (348ms and
/// 187 KB per request for app.js) for the rest of the process's life, with
/// nothing in the log to say why.
///
/// `GzipCache` is the deliberate contrast: it does remember a failure, because
/// there the identity encoding is always a correct answer and re-compressing
/// on every hit would be pure waste.
pub fn renderAbandon(cache: *RenderCache) void {
    cache.state.store(.idle, .release);
}

const kind_count = std.enums.values(Kind).len;

var render_caches = [_]RenderCache{.{}} ** kind_count;
var gzip_caches = [_]GzipCache{.{}} ** kind_count;

pub fn renderCache(kind: Kind) *RenderCache {
    return &render_caches[@intFromEnum(kind)];
}

pub fn gzipCache(kind: Kind) *GzipCache {
    return &gzip_caches[@intFromEnum(kind)];
}

/// The key a `GzipCache` slot is published under: the bytes' length and a
/// Wyhash. Hashing on every hit costs a pass over the body -- nothing beside
/// a gzip `.best` pass -- and is what keeps one slot from answering for a
/// different body than the one it compressed.
pub fn gzipKeyFor(raw: []const u8) struct { len: usize, hash: u64 } {
    return .{ .len = raw.len, .hash = std.hash.Wyhash.hash(0x6A09E667F3BCC909, raw) };
}

pub fn gzipCached(gpa: std.mem.Allocator, cache: *GzipCache, raw: []const u8) ?[]const u8 {
    const key = gzipKeyFor(raw);
    switch (cache.state.load(.acquire)) {
        // A ready slot answers only its own bytes. Offering it a different
        // body (the tagged document after the untagged one published) used
        // to hand back the first body's gzip under the second's ETag; a
        // mismatch serves this request uncompressed -- always correct --
        // rather than evicting what every other visitor is hitting.
        .ready => return if (cache.key_len == key.len and cache.key_hash == key.hash) cache.body else null,
        // `.failed` remembers a body that would not compress. A different
        // body offered to the same slot was never attempted, so it is
        // served uncompressed this once rather than pinned to identity
        // encoding for the life of the process on another body's failure.
        .failed => return null,
        .compressing => return null,
        .idle => {},
    }
    if (cache.state.cmpxchgStrong(.idle, .compressing, .acq_rel, .acquire) != null) return null;

    // .best, not .default: this runs once per process and the result is
    // reused for every request after, so the extra CPU here is paid once
    // while the smaller body is what every visitor actually downloads.
    const compressed = gzipAlloc(gpa, raw, .best) orelse {
        cache.key_len = key.len;
        cache.key_hash = key.hash;
        cache.state.store(.failed, .release);
        return null;
    };
    // Published in this order so a thread that reads `.ready` is guaranteed to
    // see the finished slice (and its key, written the same way).
    cache.body = compressed;
    cache.key_len = key.len;
    cache.key_hash = key.hash;
    cache.state.store(.ready, .release);
    return compressed;
}

pub fn gzipAlloc(gpa: std.mem.Allocator, raw: []const u8, level: std.compress.flate.Compress.Options) ?[]const u8 {
    // Bounded by input plus gzip framing (10-byte header, 8-byte footer,
    // deflate block overhead): a buffer sized to exactly `raw.len` can
    // never hold the framed output, so every body incompressible or small
    // enough that framing exceeds the saving fell back to identity -- and
    // for a body under 9 bytes `Compress.init`'s `> 8` assert fired in
    // Debug. The cap keeps a never-shrinking body from allocating more
    // than input + slack, so running out of space still just means
    // serving the identity encoding.
    const cap = std.math.add(usize, raw.len, 64) catch return null;
    var out = std.Io.Writer.Allocating.initCapacity(gpa, cap) catch return null;
    errdefer out.deinit();
    const window = gpa.alloc(u8, std.compress.flate.max_window_len) catch return null;
    defer gpa.free(window);

    var compress = std.compress.flate.Compress.init(&out.writer, window, .gzip, level) catch return null;
    compress.writer.writeAll(raw) catch return null;
    compress.finish() catch return null;

    return out.toOwnedSlice() catch return null;
}

test "every cache kind gets its own slot" {
    // slash.js was on asset_paths but reused app.js's render/gzip slot: a gzip
    // client got app.js at /webui/core/slash.js and then requested
    // /webui/core/core/utils.js (and the rest of app.js's relative imports)
    // as 404s. Array-backed slots make that unrepresentable; this pins that
    // the indexing stays one-to-one.
    for (std.enums.values(Kind), 0..) |a, i| {
        for (std.enums.values(Kind)[i + 1 ..]) |b| {
            try std.testing.expect(renderCache(a) != renderCache(b));
            try std.testing.expect(gzipCache(a) != gzipCache(b));
        }
    }
}

test "a render slot an abandoned publish left behind can still be published" {
    var cache: RenderCache = .{};

    // One request claims the slot and then cannot keep the bytes: the `gpa.dupe`
    // on the publish path is the only failure there is.
    try std.testing.expect(renderClaim(&cache));
    renderAbandon(&cache);

    // The next request re-renders, because a miss always re-renders here, and
    // it must be able to publish what it rendered. It could not: the abandoned
    // slot read `.failed` while the claim accepted only `.idle`, so one
    // transient allocation failure served that asset the slow way forever.
    try std.testing.expect(renderClaim(&cache));
    renderPublish(&cache, "rendered");
    try std.testing.expect(cache.state.load(.acquire) == .ready);
    try std.testing.expectEqualStrings("rendered", cache.body);
}

test "one claim at a time, and a published slot is claimed no more" {
    // The other side of the same transition: recovering from an abandoned claim
    // must not make the slot publishable twice over.
    var cache: RenderCache = .{};
    try std.testing.expect(renderClaim(&cache));
    try std.testing.expect(!renderClaim(&cache));

    renderPublish(&cache, "rendered");
    try std.testing.expect(!renderClaim(&cache));
    try std.testing.expectEqualStrings("rendered", cache.body);
}

test "cache-bust prefix is stripped only when well-formed" {
    var buf: [128]u8 = undefined;
    const tagged = normalizePath("/webui/~0a1b2c3d/core/utils.js", &buf);
    try std.testing.expect(tagged.tagged);
    try std.testing.expectEqualStrings("/webui/core/utils.js", tagged.path);

    const short = normalizePath("/webui/~0a1b/core/utils.js", &buf);
    try std.testing.expect(!short.tagged);
    try std.testing.expectEqualStrings("/webui/~0a1b/core/utils.js", short.path);

    const plain = normalizePath("/webui/core/utils.js", &buf);
    try std.testing.expect(!plain.tagged);
    try std.testing.expectEqualStrings("/webui/core/utils.js", plain.path);
}

test "a gzip slot answers only the bytes it compressed" {
    // The document is cached untagged and then served tagged, so one slot
    // can be offered two bodies. Answering the second with the first's
    // gzip under the second's ETag is a corrupt response, not a cache hit:
    // the slot must refuse, and the caller serves its own bytes instead.
    var cache: GzipCache = .{};
    defer if (cache.state.load(.acquire) == .ready) std.testing.allocator.free(cache.body);
    const first = "untagged document";
    const second = "tagged document, rewritten";
    const got = gzipCached(std.testing.allocator, &cache, first).?;
    try std.testing.expect(got.len > 0);
    try std.testing.expect(gzipCached(std.testing.allocator, &cache, second) == null);
    // Same bytes again still hit, and a fresh slot compresses the second
    // body on its own terms.
    try std.testing.expectEqualStrings(got, gzipCached(std.testing.allocator, &cache, first).?);
    // The defers above hand both slots back so the testing allocator
    // does not report the publish as a leak.
    var other: GzipCache = .{};
    defer if (other.state.load(.acquire) == .ready) std.testing.allocator.free(other.body);
    const got2 = gzipCached(std.testing.allocator, &other, second).?;
    try std.testing.expect(got2.len > 0);
}
