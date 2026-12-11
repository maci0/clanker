//! On-disk models.dev snapshot: the store, plus lookup and specs.
//!
//! models.dev is a public, unauthenticated directory of provider/model specs
//! (context window, pricing, capabilities) maintained outside this repo, so a
//! model's metadata need not be hand-typed into config.toml and kept in sync.
//! The snapshot is downloaded once (first catalog use, or `providers refresh`
//! / `POST /api/catalog/refresh`) and then read from disk: serve start and
//! catalog search never touch the network while it is present. The in-process
//! copy in `cli.zig` is stamp-validated against this file so a refresh from
//! another process is visible without a restart. The older 24h cache path is
//! still read so an existing download survives an upgrade.
//!
//! The file lives at `state/models-dev.json` (legacy `state/cache/`). Where it
//! lives and how it is read and written is this module's, so no caller spells
//! either path again. The *download* stays in `cli.zig` (`loadModelsDev`) so
//! config load never hits the network; `api_url` is here because the store and
//! the address it is populated from are one fact.

const std = @import("std");
const atomic_write = @import("../util/atomic_write.zig");
const ensure_dir = @import("../util/ensure_dir.zig");

pub const store_path = "state/models-dev.json";
pub const legacy_path = "state/cache/models-dev.json";
pub const api_url = "https://models.dev/api.json";

pub const Specs = struct {
    context_window: ?u32 = null,
    max_tokens: ?u32 = null,
    cost_per_1m_input: ?f64 = null,
    cost_per_1m_output: ?f64 = null,
    display: ?[]const u8 = null,
    capabilities: []const []const u8 = &.{},
};

fn readFile(io: std.Io, dir: std.Io.Dir, arena: std.mem.Allocator, path: []const u8) ?[]const u8 {
    const body = dir.readFileAlloc(io, path, arena, .limited(64 * 1024 * 1024)) catch return null;
    if (body.len == 0) return null;
    return body;
}

/// Snapshot body from `dir`, or null when neither path exists.
pub fn readLocal(io: std.Io, dir: std.Io.Dir, arena: std.mem.Allocator) ?[]const u8 {
    if (readFile(io, dir, arena, store_path)) |body| return body;
    return readFile(io, dir, arena, legacy_path);
}

/// Replace the snapshot with `body`, creating `state/` if this is the first
/// populate. Atomic: a torn write would leave every later read parsing half a
/// file.
pub fn writeLocal(io: std.Io, dir: std.Io.Dir, body: []const u8) !void {
    try ensure_dir.ensureDir(dir, io, "state");
    try atomic_write.writeFile(io, dir, store_path, body);
}

/// Fingerprint of the on-disk snapshot: size and mtime of `store_path`, or
/// of the legacy path if that is all that is present. Zero when neither
/// exists (or a stat fails). The in-process catalog cache compares this
/// against the stamp it stored, so a `clanker providers refresh` from
/// another process is visible without a restart.
pub fn snapshotStamp(io: std.Io, dir: std.Io.Dir) u64 {
    if (stampOf(io, dir, store_path)) |s| return s;
    if (stampOf(io, dir, legacy_path)) |s| return s;
    return 0;
}

fn stampOf(io: std.Io, dir: std.Io.Dir, path: []const u8) ?u64 {
    const st = dir.statFile(io, path, .{}) catch return null;
    if (st.size == 0) return null;
    var h = std.hash.Wyhash.init(0xC0A1E0CA7A10C000);
    h.update(path);
    h.update(std.mem.asBytes(&st.size));
    const mtime_ns: i64 = @intCast(st.mtime.nanoseconds);
    h.update(std.mem.asBytes(&mtime_ns));
    return h.final();
}

/// True when an in-process catalog copy still matches the file it was
/// loaded from. A zero stamp is never fresh: that is "no file", and a
/// cache filled while the write failed must not hide a later populate.
pub fn cacheFresh(cached_stamp: u64, disk_stamp: u64) bool {
    return cached_stamp != 0 and cached_stamp == disk_stamp;
}

/// The stamp a body produced by one load may be filed under.
///
/// `pre` is the snapshot as it stood when the load started, `post` as it
/// stands now. A zero `pre` means the file was absent and this load wrote it,
/// so the body *is* the file and `post` is its stamp. Otherwise the body came
/// from the file, so it belongs to `pre` -- and when `post` differs, the file
/// was replaced while the load ran, so filing the body under `post` would
/// claim freshness for bytes nobody can match to the disk. Claiming `pre` is
/// the honest answer: `cacheFresh` then says no, and the next read refills
/// from the file that is actually there.
pub fn filledStamp(pre: u64, post: u64) u64 {
    return if (pre == 0) post else pre;
}

fn hostOf(url: []const u8) ?[]const u8 {
    const scheme_end = std.mem.find(u8, url, "://") orelse return null;
    const rest = url[scheme_end + 3 ..];
    const end = std.mem.findAny(u8, rest, "/?#") orelse rest.len;
    var host = rest[0..end];
    if (std.mem.findScalar(u8, host, '@')) |at| host = host[at + 1 ..];
    if (host.len == 0) return null;
    if (host[0] == '[') {
        const close = std.mem.findScalar(u8, host, ']') orelse return null;
        host = host[1..close];
    } else if (std.mem.findScalar(u8, host, ':')) |colon| {
        host = host[0..colon];
    }
    return if (host.len == 0) null else host;
}

/// Tolerant number field: integer, float, or a numeric string all read as
/// f64; anything else (and an unparseable string) reads as null. models.dev
/// spells prices and window sizes inconsistently across providers.
pub fn jsonNum(obj: std.json.ObjectMap, key: []const u8) ?f64 {
    const v = obj.get(key) orelse return null;
    return switch (v) {
        .integer => |i| @floatFromInt(i),
        .float => |f| if (std.math.isFinite(f)) f else null,
        .number_string, .string => |s| blk: {
            const n = std.fmt.parseFloat(f64, s) catch break :blk null;
            break :blk if (std.math.isFinite(n)) n else null;
        },
        else => null,
    };
}

fn jsonU32(obj: std.json.ObjectMap, key: []const u8) ?u32 {
    const n = jsonNum(obj, key) orelse return null;
    // Bound against 2^32, not maxInt(u32) as f64: maxInt(u32) is not
    // representable in f64 and rounds up to exactly 2^32, so a guard of
    // `n > floatFromInt(maxInt(u32))` admits n == 2^32, whose `@trunc` to
    // u32 traps in Debug and wraps to 0 in ReleaseFast (a context window
    // of zero). `n >= 4294967296.0` is the first f64 past the last valid
    // u32, and every u32 is exactly representable below it, so the
    // truncating conversion after it is defined.
    if (n < 1 or n >= 4294967296.0 or n != @trunc(n)) return null;
    return @as(u32, @trunc(n));
}

// ------------------------------------------------------- raw member scanning --

// The snapshot is ~4 MB and a `Config.load` needs the handful of members that
// name configured providers. A full `std.json.Value` parse of the whole file
// cost ~350 ms of pure CPU on *every* CLI invocation, because `Config.load`
// runs `applyCatalogSpecs` unconditionally: `clanker --help` (no config) is
// 13 ms, any config-loading verb was 360 ms. So the file is walked once as
// bytes here, and only the spans that matched a provider are handed to
// `std.json`. Same shape as `tools/zig/manifest_scan.zig`, which exists for
// the same reason on the guest side.

/// One member of a JSON object: the raw key bytes (escapes unresolved) and
/// the raw span of its value (a string span includes its quotes, an
/// object/array span its braces/brackets).
pub const Member = struct { key: []const u8, value: []const u8 };

/// Walks a JSON object's members without building a value tree. Stops at the
/// first malformed byte rather than reporting it: a corrupt snapshot must
/// degrade to "no catalog specs", never fail a config load.
pub const MemberIterator = struct {
    raw: []const u8,
    i: usize,
    done: bool = false,

    /// Null when `raw` does not open an object.
    pub fn init(raw: []const u8) ?MemberIterator {
        const open = skipWs(raw, 0);
        if (open >= raw.len or raw[open] != '{') return null;
        return .{ .raw = raw, .i = open + 1 };
    }

    pub fn next(self: *MemberIterator) ?Member {
        if (self.done) return null;
        const raw = self.raw;
        var i = skipWs(raw, self.i);
        while (i < raw.len and raw[i] == ',') i = skipWs(raw, i + 1);
        if (i >= raw.len or raw[i] == '}' or raw[i] != '"') {
            self.done = true;
            return null;
        }
        const key_end = stringEnd(raw, i) orelse {
            self.done = true;
            return null;
        };
        const key = raw[i + 1 .. key_end];
        i = skipWs(raw, key_end + 1);
        if (i >= raw.len or raw[i] != ':') {
            self.done = true;
            return null;
        }
        i = skipWs(raw, i + 1);
        const val_end = valueEnd(raw, i) orelse {
            self.done = true;
            return null;
        };
        self.i = val_end;
        return .{ .key = key, .value = raw[i..val_end] };
    }
};

fn skipWs(raw: []const u8, from: usize) usize {
    var i = from;
    while (i < raw.len and (raw[i] == ' ' or raw[i] == '\t' or raw[i] == '\r' or raw[i] == '\n')) i += 1;
    return i;
}

/// Index of the closing quote of the string opening at `start`.
fn stringEnd(raw: []const u8, start: usize) ?usize {
    var i = start + 1;
    var escaped = false;
    while (i < raw.len) : (i += 1) {
        if (escaped) {
            escaped = false;
            continue;
        }
        switch (raw[i]) {
            '\\' => escaped = true,
            '"' => return i,
            else => {},
        }
    }
    return null;
}

/// One past the end of the JSON value starting at `start`. Honours strings so
/// a brace inside `"a}b"` cannot close a span early.
///
/// Byte at a time on purpose. This walk reads every one of the snapshot's
/// ~4 MB, so it looks like the place to hand-vectorise, and a Debug profile
/// agrees loudly: it is 44% of `clanker stats` there. It is not. LLVM already
/// turns this loop into ~1.5 GB/s of straight-line code in ReleaseFast (~2.5 ms
/// for the whole file), and a hand-written 32-lane "skip to the next structural
/// byte" scan measured 10% *slower* on the real snapshot, whose short dense
/// strings never let a lane run pay for its setup. Profile a release build
/// before touching this.
fn valueEnd(raw: []const u8, start: usize) ?usize {
    if (start >= raw.len) return null;
    switch (raw[start]) {
        '"' => return (stringEnd(raw, start) orelse return null) + 1,
        '{', '[' => {
            var depth: usize = 0;
            var in_string = false;
            var escaped = false;
            var i = start;
            while (i < raw.len) : (i += 1) {
                const c = raw[i];
                if (escaped) {
                    escaped = false;
                    continue;
                }
                if (in_string) {
                    switch (c) {
                        '\\' => escaped = true,
                        '"' => in_string = false,
                        else => {},
                    }
                    continue;
                }
                switch (c) {
                    '"' => in_string = true,
                    '{', '[' => depth += 1,
                    '}', ']' => {
                        depth -= 1;
                        if (depth == 0) return i + 1;
                    },
                    else => {},
                }
            }
            return null;
        },
        // Bare scalar: number / true / false / null.
        else => {
            var i = start;
            while (i < raw.len and raw[i] != ',' and raw[i] != '}' and raw[i] != ']' and
                raw[i] != ' ' and raw[i] != '\t' and raw[i] != '\r' and raw[i] != '\n') i += 1;
            return i;
        },
    }
}

/// Every top-level member of the snapshot, in document order. Empty when the
/// body is not an object, which is what a truncated download reads as.
pub fn topLevelMembers(arena: std.mem.Allocator, body: []const u8) []const Member {
    var out: std.ArrayList(Member) = .empty;
    var it = MemberIterator.init(body) orelse return &.{};
    while (it.next()) |m| out.append(arena, m) catch return out.items;
    return out.items;
}

/// The raw span of `key` inside the object `obj_raw`, or null.
fn memberSpan(obj_raw: []const u8, key: []const u8) ?[]const u8 {
    var it = MemberIterator.init(obj_raw) orelse return null;
    while (it.next()) |m| if (std.mem.eql(u8, m.key, key)) return m.value;
    return null;
}

/// A JSON string span's contents. Borrows when there is nothing to unescape,
/// which is every `api` URL the catalog has ever carried; anything else goes
/// through `std.json` for just that one small token.
fn spanString(arena: std.mem.Allocator, span: []const u8) ?[]const u8 {
    if (span.len < 2 or span[0] != '"' or span[span.len - 1] != '"') return null;
    const inner = span[1 .. span.len - 1];
    if (std.mem.findScalar(u8, inner, '\\') == null) return inner;
    return std.json.parseFromSliceLeaky([]const u8, arena, span, .{}) catch null;
}

/// A top-level catalog member with the three fields provider matching needs.
/// `findProviderSpan` used to re-derive them from the raw span on every call,
/// and it is called once per configured provider: a config naming P providers
/// that models.dev does not name by id walked the ~4 MB snapshot P times over,
/// sub-scanning each member for `api` and re-parsing each member's `env` array
/// every pass.
///
/// They are filled on first use rather than up front. Extracting them for
/// every member is itself a second pass over the whole snapshot (`memberSpan`
/// walks each member's object, and the spans sum to the file), and the
/// ordinary configured provider -- `anthropic`, `openai`, `deepseek` are all
/// models.dev ids -- is answered by the exact-name rung, which reads none of
/// them. `resolved` memoizes across the providers that do reach the fallback.
pub const IndexedProvider = struct {
    key: []const u8,
    value: []const u8,
    /// Whether the three fields below have been extracted from `value` yet.
    resolved: bool = false,
    /// Empty when the member is not an object or carries no `api`.
    api: []const u8 = "",
    host: ?[]const u8 = null,
    envs: []const []const u8 = &.{},
};

/// Every member as a match candidate, in document order. Only the key and the
/// raw span are read here; see `IndexedProvider` for why the rest waits.
pub fn indexProviders(arena: std.mem.Allocator, members: []const Member) []IndexedProvider {
    const out = arena.alloc(IndexedProvider, members.len) catch return &.{};
    for (members, out) |m, *e| e.* = .{ .key = m.key, .value = m.value };
    return out;
}

/// Fills `api` / `host` / `envs` from the member's raw span, once.
fn resolveMatchFields(arena: std.mem.Allocator, e: *IndexedProvider) void {
    if (e.resolved) return;
    e.resolved = true;
    if (e.value.len == 0 or e.value[0] != '{') return;
    if (memberSpan(e.value, "api")) |span| {
        if (spanString(arena, span)) |api| {
            e.api = api;
            e.host = hostOf(api);
        }
    }
    if (memberSpan(e.value, "env")) |envs| {
        // `env` is a small array of names; parsing just that span is
        // cheaper than a second raw-array walker for one field.
        e.envs = std.json.parseFromSliceLeaky([]const []const u8, arena, envs, .{}) catch &[_][]const u8{};
    }
}

/// `findProvider`'s rule over raw spans: exact name, then exact `api` URL,
/// then same host, then a shared `api_key_env`, each taking the first hit in
/// document order. Returns the matched provider's raw JSON span, so the
/// caller parses one provider instead of the whole snapshot.
///
/// An exact name hit stops the walk: it outranks every fallback, so nothing
/// later in the document can change the answer. That is the ordinary case --
/// `anthropic`, `openai`, `deepseek` are all models.dev ids -- and it means a
/// configured provider costs a key comparison, not a scan of its models.
pub fn findProviderSpan(
    arena: std.mem.Allocator,
    index: []IndexedProvider,
    name: []const u8,
    base_url: []const u8,
    api_key_env: ?[]const u8,
) ?[]const u8 {
    // Names first, on their own pass. An exact name hit outranks every
    // fallback wherever it sits in the document, so finding it here gives the
    // same answer the interleaved walk gave -- and costs only key comparisons,
    // leaving every member's `api`/`env` unextracted.
    if (name.len > 0) {
        for (index) |e| {
            if (std.mem.eql(u8, e.key, name)) return e.value;
        }
    }
    const want_base = std.mem.trimEnd(u8, base_url, "/");
    const want_host = hostOf(base_url);
    var api_match: ?[]const u8 = null;
    var host_fallback: ?[]const u8 = null;
    var env_fallback: ?[]const u8 = null;
    for (index) |*e| {
        // Nothing below can beat a hit already recorded, so stop once all
        // three fallbacks are decided rather than resolving the rest.
        if (api_match != null and host_fallback != null and env_fallback != null) break;
        resolveMatchFields(arena, e);
        if (api_match == null and e.api.len > 0 and want_base.len > 0 and
            std.mem.eql(u8, std.mem.trimEnd(u8, e.api, "/"), want_base)) api_match = e.value;
        if (host_fallback == null) if (want_host) |wh| {
            if (e.host) |eh| {
                if (std.mem.eql(u8, eh, wh)) host_fallback = e.value;
            }
        };
        if (env_fallback == null) if (api_key_env) |want_env| {
            for (e.envs) |name_in_env| {
                if (std.mem.eql(u8, name_in_env, want_env)) {
                    env_fallback = e.value;
                    break;
                }
            }
        };
    }
    return api_match orelse host_fallback orelse env_fallback;
}

/// The catalog provider for this clanker provider: exact name, then exact
/// `api` URL, then same host, then a shared `api_key_env`.
pub fn findProvider(
    catalog: std.json.Value,
    name: []const u8,
    base_url: []const u8,
    api_key_env: ?[]const u8,
) ?std.json.Value {
    if (catalog != .object) return null;
    if (name.len > 0) {
        if (catalog.object.get(name)) |e| return e;
    }
    const want_base = std.mem.trimEnd(u8, base_url, "/");
    const want_host = hostOf(base_url);
    var host_fallback: ?std.json.Value = null;
    var env_fallback: ?std.json.Value = null;
    var it = catalog.object.iterator();
    while (it.next()) |kv| {
        const entry = kv.value_ptr.*;
        if (entry != .object) continue;
        const api: []const u8 = if (entry.object.get("api")) |v| switch (v) {
            .string => |s| s,
            else => "",
        } else "";
        if (api.len > 0 and want_base.len > 0 and std.mem.eql(u8, std.mem.trimEnd(u8, api, "/"), want_base))
            return entry;
        if (host_fallback == null) if (want_host) |wh| {
            if (hostOf(api)) |eh| {
                if (std.mem.eql(u8, eh, wh)) host_fallback = entry;
            }
        };
        if (env_fallback == null) {
            if (api_key_env) |want_env| {
                if (entry.object.get("env")) |envs| {
                    if (envs == .array) {
                        for (envs.array.items) |e| {
                            if (e == .string and std.mem.eql(u8, e.string, want_env)) {
                                env_fallback = entry;
                                break;
                            }
                        }
                    }
                }
            }
        }
    }
    return host_fallback orelse env_fallback;
}

/// A catalog model matching `model_name`: exact key, then the part after the
/// last `/` (OpenRouter-style ids against a vendor's own table).
/// The raw span of a provider's `models` object, or null when the provider
/// member is not an object or carries none.
pub fn modelsSpan(provider_span: []const u8) ?[]const u8 {
    return memberSpan(provider_span, "models");
}

/// The raw span of one model inside a `models` object span: exact id first,
/// then the segment after the last `/`, matching `findModel`'s rule.
///
/// Raw so the caller parses one model instead of the provider. A provider's
/// span is the bulk of the snapshot for the aggregators (OpenRouter alone is
/// hundreds of models, and `models` is nearly all of the member's bytes), and
/// `Config.load` reads the specs of the handful of models the config actually
/// names. Parsing the whole provider into a `std.json.Value` tree to look up
/// two of them allocated the entire subtree per configured provider on every
/// CLI invocation; scanning for the member costs one pass and no allocation.
pub fn findModelSpan(models_raw: []const u8, model_name: []const u8) ?[]const u8 {
    if (memberSpan(models_raw, model_name)) |span| return span;
    if (std.mem.findScalarLast(u8, model_name, '/')) |slash| {
        return memberSpan(models_raw, model_name[slash + 1 ..]);
    }
    return null;
}

pub fn findModel(provider_entry: std.json.Value, model_name: []const u8) ?std.json.Value {
    if (provider_entry != .object) return null;
    const models_v = provider_entry.object.get("models") orelse return null;
    if (models_v != .object) return null;
    if (models_v.object.get(model_name)) |m| return m;
    if (std.mem.findScalarLast(u8, model_name, '/')) |slash| {
        return models_v.object.get(model_name[slash + 1 ..]);
    }
    return null;
}

/// models.dev `reasoning` / `tool_call` / `modalities.input` as the tags
/// `config.Model.capabilities` accepts.
pub fn capabilities(arena: std.mem.Allocator, m: std.json.Value) ![]const []const u8 {
    var caps: std.ArrayList([]const u8) = .empty;
    if (m != .object) return caps.toOwnedSlice(arena);
    if (m.object.get("reasoning")) |r| if (r == .bool and r.bool) try caps.append(arena, "thinking");
    if (m.object.get("tool_call")) |t| if (t == .bool and t.bool) try caps.append(arena, "tool_use");
    if (m.object.get("modalities")) |mo| if (mo == .object) {
        if (mo.object.get("input")) |in| if (in == .array) {
            for (in.array.items) |item| {
                if (item != .string) continue;
                if (std.mem.eql(u8, item.string, "image")) try caps.append(arena, "image_in");
                if (std.mem.eql(u8, item.string, "video")) try caps.append(arena, "video_in");
                if (std.mem.eql(u8, item.string, "audio")) try caps.append(arena, "audio_in");
            }
        };
    };
    return caps.toOwnedSlice(arena);
}

pub fn specs(arena: std.mem.Allocator, m: std.json.Value) !Specs {
    var out = Specs{};
    if (m != .object) return out;
    if (m.object.get("limit")) |l| if (l == .object) {
        out.context_window = jsonU32(l.object, "context");
        out.max_tokens = jsonU32(l.object, "output");
    };
    if (m.object.get("cost")) |c| if (c == .object) {
        out.cost_per_1m_input = jsonNum(c.object, "input");
        out.cost_per_1m_output = jsonNum(c.object, "output");
    };
    if (m.object.get("name")) |n| {
        if (n == .string and n.string.len > 0) out.display = n.string;
    }
    out.capabilities = try capabilities(arena, m);
    return out;
}

// ------------------------------------------------------------------- tests --

const sample =
    \\{
    \\  "xai": {
    \\    "api": "https://api.x.ai/v1",
    \\    "env": ["XAI_API_KEY"],
    \\    "models": {
    \\      "grok-4.6": {
    \\        "name": "Grok 4.6",
    \\        "limit": {"context": 500000, "output": 250000},
    \\        "cost": {"input": 2, "output": 6},
    \\        "reasoning": true,
    \\        "tool_call": true,
    \\        "modalities": {"input": ["text", "image"]}
    \\      }
    \\    }
    \\  }
    \\}
;

test "findProvider prefers the catalog name, then the api URL" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const catalog = try std.json.parseFromSliceLeaky(std.json.Value, arena, sample, .{});

    try std.testing.expect(findProvider(catalog, "xai", "", null) != null);
    try std.testing.expect(findProvider(catalog, "nope", "https://api.x.ai/v1", null) != null);
    try std.testing.expect(findProvider(catalog, "nope", "https://other.test/v1", null) == null);
}

const multi_sample =
    \\{
    \\  "alpha": {"api": "https://alpha.test/v1", "env": ["ALPHA_KEY"], "models": {"a1": {}}},
    \\  "beta":  {"api": "https://beta.test/v1",  "env": ["BETA_KEY"],  "models": {"b1": {}}},
    \\  "gamma": {"api": "https://beta.test/v2",  "env": ["SHARED_KEY"],"models": {"g1": {}}}
    \\}
;

/// The span scanner is what `Config.load` uses, so its answer must be the one
/// `findProvider` would have given on the same bytes -- every rung of the
/// rule, not just the exact-name case that covers the configured providers.
fn expectSameMatch(arena: std.mem.Allocator, body: []const u8, name: []const u8, base_url: []const u8, env: ?[]const u8) !void {
    const catalog = try std.json.parseFromSliceLeaky(std.json.Value, arena, body, .{});
    const want = findProvider(catalog, name, base_url, env);
    const members = topLevelMembers(arena, body);
    const got_span = findProviderSpan(arena, indexProviders(arena, members), name, base_url, env);
    if (want == null) {
        try std.testing.expect(got_span == null);
        return;
    }
    const got = try std.json.parseFromSliceLeaky(std.json.Value, arena, got_span.?, .{});
    // Providers are distinguishable by `api`, so that field identifies which
    // one each route landed on.
    try std.testing.expectEqualStrings(want.?.object.get("api").?.string, got.object.get("api").?.string);
}

test "findProviderSpan matches findProvider on name, api, host, and env" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Exact name wins over an api URL that names a different provider.
    try expectSameMatch(arena, multi_sample, "alpha", "https://beta.test/v1", null);
    // Exact api URL, no name.
    try expectSameMatch(arena, multi_sample, "nope", "https://beta.test/v1", null);
    // Same host, different path: falls back to the first host match.
    try expectSameMatch(arena, multi_sample, "nope", "https://beta.test/v9", null);
    // Only the env name is shared.
    try expectSameMatch(arena, multi_sample, "nope", "https://unrelated.test/v1", "SHARED_KEY");
    // Nothing matches.
    try expectSameMatch(arena, multi_sample, "nope", "https://unrelated.test/v1", "NO_SUCH_KEY");
    // Trailing slash is trimmed on both sides, as findProvider does.
    try expectSameMatch(arena, multi_sample, "", "https://alpha.test/v1/", null);
    // The single-provider fixture with a real models tree.
    try expectSameMatch(arena, sample, "xai", "", null);
    try expectSameMatch(arena, sample, "nope", "https://api.x.ai/v1", null);
    try expectSameMatch(arena, sample, "nope", "https://other.test/v1", null);
}

test "topLevelMembers spans values without parsing them" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const members = topLevelMembers(arena, multi_sample);
    try std.testing.expectEqual(@as(usize, 3), members.len);
    try std.testing.expectEqualStrings("alpha", members[0].key);
    try std.testing.expectEqualStrings("gamma", members[2].key);
    // The span is the whole object, so it re-parses on its own.
    const gamma = try std.json.parseFromSliceLeaky(std.json.Value, arena, members[2].value, .{});
    try std.testing.expectEqualStrings("https://beta.test/v2", gamma.object.get("api").?.string);

    // A brace inside a string must not close a span early, and a truncated
    // body must degrade to "no members" rather than a bogus one.
    const braced =
        \\{"a": {"note": "}{"}, "b": {"api": "https://b.test"}}
    ;
    const m2 = topLevelMembers(arena, braced);
    try std.testing.expectEqual(@as(usize, 2), m2.len);
    try std.testing.expectEqualStrings("b", m2[1].key);
    try std.testing.expectEqual(@as(usize, 0), topLevelMembers(arena, "[1,2]").len);
    try std.testing.expectEqual(@as(usize, 0), topLevelMembers(arena, "not json").len);
    try std.testing.expectEqual(@as(usize, 0), topLevelMembers(arena, "{\"a\": {\"unterminated").len);
}

test "value spans survive escapes and structural bytes at every offset" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // A quote, a backslash or a brace has to behave the same wherever it
    // lands, including past any block a future block-at-a-time walk would
    // read. Padding shifts every following structural byte one place per
    // iteration.
    var pad: usize = 0;
    while (pad < 40) : (pad += 1) {
        const filler = try arena.alloc(u8, pad);
        @memset(filler, 'x');
        const body = try std.fmt.allocPrint(
            arena,
            "{{\"a\": {{\"note\": \"{s}\\\"}}{{[\\\\\", \"n\": 1}}, \"b\": {{\"api\": \"https://b.test\"}}}}",
            .{filler},
        );
        const m = topLevelMembers(arena, body);
        try std.testing.expectEqual(@as(usize, 2), m.len);
        try std.testing.expectEqualStrings("b", m[1].key);
        // Each span must still be valid JSON on its own.
        const a = try std.json.parseFromSliceLeaky(std.json.Value, arena, m[0].value, .{});
        try std.testing.expectEqual(@as(i64, 1), a.object.get("n").?.integer);
        const b = try std.json.parseFromSliceLeaky(std.json.Value, arena, m[1].value, .{});
        try std.testing.expectEqualStrings("https://b.test", b.object.get("api").?.string);
    }

    // A string ending in a lone backslash never terminates: the member walk
    // must stop rather than run off the end or report a bogus span.
    try std.testing.expectEqual(@as(usize, 0), topLevelMembers(arena, "{\"a\": \"tail\\").len);
}

test "findModel matches a wire SKU and a slashed alias tail" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const catalog = try std.json.parseFromSliceLeaky(std.json.Value, arena, sample, .{});
    const p = findProvider(catalog, "xai", "", null).?;
    try std.testing.expect(findModel(p, "grok-4.6") != null);
    try std.testing.expect(findModel(p, "xai/grok-4.6") != null);
    try std.testing.expect(findModel(p, "grok4.6-coding") == null);
}

test "findModelSpan answers the same models findModel does, without parsing the provider" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const index = indexProviders(arena, topLevelMembers(arena, sample));
    const provider = findProviderSpan(arena, index, "xai", "", null).?;
    const models_raw = modelsSpan(provider).?;

    // The raw span is the model object itself, so `specs` reads it exactly as
    // it reads the subtree the whole-provider parse used to produce.
    const span = findModelSpan(models_raw, "grok-4.6").?;
    const m = try std.json.parseFromSliceLeaky(std.json.Value, arena, span, .{});
    const s = try specs(arena, m);
    try std.testing.expectEqual(@as(u32, 500000), s.context_window.?);
    try std.testing.expectEqualStrings("Grok 4.6", s.display.?);

    // Same alias rule as findModel: the tail after the last slash, and no
    // match for a name the catalog does not carry.
    try std.testing.expect(findModelSpan(models_raw, "xai/grok-4.6") != null);
    try std.testing.expect(findModelSpan(models_raw, "grok4.6-coding") == null);

    // A provider member with no `models` object reads as "no models", not as
    // a match on some other member.
    try std.testing.expect(modelsSpan("{\"api\":\"https://example.invalid\"}") == null);
}

test "specs reads context, output, cost, display, and capabilities" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const catalog = try std.json.parseFromSliceLeaky(std.json.Value, arena, sample, .{});
    const m = findModel(findProvider(catalog, "xai", "", null).?, "grok-4.6").?;
    const s = try specs(arena, m);
    try std.testing.expectEqual(@as(u32, 500000), s.context_window.?);
    try std.testing.expectEqual(@as(u32, 250000), s.max_tokens.?);
    try std.testing.expectEqual(@as(f64, 2), s.cost_per_1m_input.?);
    try std.testing.expectEqual(@as(f64, 6), s.cost_per_1m_output.?);
    try std.testing.expectEqualStrings("Grok 4.6", s.display.?);
    try std.testing.expectEqual(@as(usize, 3), s.capabilities.len);
    try std.testing.expectEqualStrings("thinking", s.capabilities[0]);
    try std.testing.expectEqualStrings("tool_use", s.capabilities[1]);
    try std.testing.expectEqualStrings("image_in", s.capabilities[2]);
}

test "jsonNum rejects non-finite catalog numbers" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const obj = try std.json.parseFromSliceLeaky(std.json.Value, arena,
        \\{"nan":"NaN","inf":"Infinity","negative_inf":"-inf","overflow":1e9999,"price":"0.125","zero":0,"integer":42}
    , .{});
    for ([_][]const u8{ "nan", "inf", "negative_inf", "overflow" }) |key| {
        try std.testing.expect(jsonNum(obj.object, key) == null);
    }
    try std.testing.expectEqual(@as(f64, 0.125), jsonNum(obj.object, "price").?);
    try std.testing.expectEqual(@as(f64, 0), jsonNum(obj.object, "zero").?);
    try std.testing.expectEqual(@as(f64, 42), jsonNum(obj.object, "integer").?);
}

test "specs ignores non-finite prices and invalid token limits" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_][]const u8{ "\"NaN\"", "\"Infinity\"", "1e9999", "-1", "0", "0.5", "1.5", "4294967296" }) |value| {
        const body = try std.fmt.allocPrint(arena, "{{\"limit\":{{\"context\":{s},\"output\":{s}}},\"cost\":{{\"input\":\"NaN\",\"output\":\"Infinity\"}}}}", .{ value, value });
        const m = try std.json.parseFromSliceLeaky(std.json.Value, arena, body, .{});
        const s = try specs(arena, m);
        try std.testing.expect(s.context_window == null);
        try std.testing.expect(s.max_tokens == null);
        try std.testing.expect(s.cost_per_1m_input == null);
        try std.testing.expect(s.cost_per_1m_output == null);
    }
    const m = try std.json.parseFromSliceLeaky(std.json.Value, arena,
        \\{"limit":{"context":"4294967295","output":1.0},"cost":{"input":0,"output":"0.125"}}
    , .{});
    const s = try specs(arena, m);
    try std.testing.expectEqual(@as(u32, 4294967295), s.context_window.?);
    try std.testing.expectEqual(@as(u32, 1), s.max_tokens.?);
    try std.testing.expectEqual(@as(f64, 0), s.cost_per_1m_input.?);
    try std.testing.expectEqual(@as(f64, 0.125), s.cost_per_1m_output.?);
}

test "specs skips a zero context or output rather than treating it as a cap" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const m = try std.json.parseFromSliceLeaky(std.json.Value, arena,
        \\{"limit":{"context":0,"output":0}}
    , .{});
    const s = try specs(arena, m);
    try std.testing.expect(s.context_window == null);
    try std.testing.expect(s.max_tokens == null);
}

test "readLocal prefers state/models-dev.json over the legacy cache path" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try tmp.dir.createDirPath(io, "state/cache");
    try tmp.dir.writeFile(io, .{ .sub_path = legacy_path, .data = "legacy" });
    try tmp.dir.writeFile(io, .{ .sub_path = store_path, .data = "current" });
    const body = readLocal(io, tmp.dir, arena) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("current", body);
}

test "readLocal falls back to the legacy 24h cache path" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try tmp.dir.createDirPath(io, "state/cache");
    try tmp.dir.writeFile(io, .{ .sub_path = legacy_path, .data = "legacy" });
    const body = readLocal(io, tmp.dir, arena) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("legacy", body);
}

test "readLocal treats a missing or empty file as absent" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try std.testing.expect(readLocal(io, tmp.dir, arena) == null);
    try tmp.dir.createDirPath(io, "state");
    try tmp.dir.writeFile(io, .{ .sub_path = store_path, .data = "" });
    try std.testing.expect(readLocal(io, tmp.dir, arena) == null);
}

test "writeLocal creates state/ on the first populate and replaces the snapshot" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try writeLocal(io, tmp.dir, "first");
    try std.testing.expectEqualStrings("first", readLocal(io, tmp.dir, arena) orelse return error.TestUnexpectedResult);
    try writeLocal(io, tmp.dir, "second");
    try std.testing.expectEqualStrings("second", readLocal(io, tmp.dir, arena) orelse return error.TestUnexpectedResult);
}

test "snapshotStamp is stable for an untouched file and changes on rewrite" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try std.testing.expectEqual(@as(u64, 0), snapshotStamp(io, tmp.dir));
    try writeLocal(io, tmp.dir, "first");
    const a = snapshotStamp(io, tmp.dir);
    const b = snapshotStamp(io, tmp.dir);
    try std.testing.expect(a != 0);
    try std.testing.expectEqual(a, b);
    try writeLocal(io, tmp.dir, "second");
    const c = snapshotStamp(io, tmp.dir);
    try std.testing.expect(c != 0);
    try std.testing.expect(c != a);
}

test "cacheFresh is never true with a zero stamp" {
    try std.testing.expect(!cacheFresh(0, 0));
    try std.testing.expect(!cacheFresh(0, 1));
    try std.testing.expect(!cacheFresh(1, 0));
    try std.testing.expect(cacheFresh(1, 1));
    try std.testing.expect(!cacheFresh(1, 2));
}

test "filledStamp files a body under the version it was read from" {
    // Unchanged across the load: the two agree, and the body is the file.
    try std.testing.expectEqual(@as(u64, 7), filledStamp(7, 7));
    // Replaced while the load ran: the body is still the `pre` version, so it
    // must not claim the `post` stamp, which would read as fresh forever.
    try std.testing.expectEqual(@as(u64, 7), filledStamp(7, 9));
    try std.testing.expect(!cacheFresh(filledStamp(7, 9), 9));
    // No file before the load, so this load wrote it and the body *is* the
    // file: the post stamp is the honest one.
    try std.testing.expectEqual(@as(u64, 9), filledStamp(0, 9));
}

const fuzz_corpus = @import("../util/fuzz_corpus.zig");

/// Seed snapshots for the member-scanner fuzz target, in the shapes the real
/// `state/models-dev.json` takes and the shapes a truncated or tampered
/// download takes: a provider member with a nested `models` object, one whose
/// api URL lives inside a string holding braces, a closed object with trailing
/// garbage, and the empty / non-object bodies the loader degrades on.
const snapshot_fuzz_corpus = [_][]const u8{
    fuzz_corpus.entry(
        \\{"openai":{"api":"https://api.openai.com/v1","env":["OPENAI_API_KEY"],"models":{"gpt-4o":{"name":"GPT-4o"}}}}
    ),
    fuzz_corpus.entry(
        \\{"weird":{"api":"https://x.test/}","note":"}{","models":{"m":{"name":"M"}},"env":["K"]}}
    ),
    fuzz_corpus.entry(
        \\{"a":{"api":"https://a.test/v1"},"b":{"api":"https://b.test/v1"}}
    ),
    fuzz_corpus.entry(
        \\{"a": {"unterminated
    ),
    fuzz_corpus.entry(
        \\{"a": {"b": {"c": [1, 2, {"d": "e"}]}}}
    ),
    fuzz_corpus.entry(
        \\{},"trailing":"garbage"
    ),
    fuzz_corpus.entry("[1,2,3]"),
    fuzz_corpus.entry(""),
};

test "fuzz: a scanned member is a window of the snapshot and re-parses on its own" {
    // `MemberIterator` / `valueEnd` / `stringEnd` are a hand-rolled byte walk
    // over the whole models.dev snapshot -- a multi-megabyte file fetched from
    // the network and then read on every config load. It is the one place in
    // the harness that decides byte ranges in a document nobody in this repo
    // wrote, so a span reaching past the end, a member whose `value` does not
    // re-parse, or a `depth` underflow on a stray `}` is a crash or a garbage
    // match on the next `Config.load`. The existing tests are hand-written
    // examples; this drives arbitrary byte layouts through the same walk.
    //
    // Liveness is half the contract. The rest are the properties every caller
    // relies on: a key and a value are windows of the input, the value span
    // re-parses as JSON on its own (that is what `findProviderSpan`'s callers
    // do with it), a scan that finds nothing yields no members, and scanning
    // is deterministic (same bytes, same members) -- a mutation that made the
    // walker order-dependent would fuzz clean forever otherwise.
    const Ctx = struct {
        fn one(_: void, smith: *std.testing.Smith) anyerror!void {
            var buf: [8192]u8 = undefined;
            const input = buf[0..smith.slice(&buf)];

            var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena_state.deinit();
            const arena = arena_state.allocator();

            const members = topLevelMembers(arena, input);
            const base = @intFromPtr(input.ptr);
            for (members) |m| {
                const kp = @intFromPtr(m.key.ptr);
                const vp = @intFromPtr(m.value.ptr);
                try std.testing.expect(kp >= base);
                try std.testing.expect(vp >= base);
                try std.testing.expect(kp + m.key.len <= base + input.len);
                try std.testing.expect(vp + m.value.len <= base + input.len);
                try std.testing.expect(m.key.len <= input.len);
                try std.testing.expect(m.value.len <= input.len);

                // The value span is handed to `std.json` by the provider
                // lookup, so it must be a self-contained JSON value. This is
                // the oracle that a mis-tracked brace or an early close
                // fails, not a crash.
                _ = std.json.parseFromSliceLeaky(std.json.Value, arena, m.value, .{}) catch |err| switch (err) {
                    error.OutOfMemory => return err,
                    else => return error.ValueSpanDidNotReparse,
                };
            }

            // Determinism and the empty-body contract.
            var arena2 = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena2.deinit();
            const again = topLevelMembers(arena2.allocator(), input);
            try std.testing.expectEqual(members.len, again.len);
            for (members, again) |a, b| {
                try std.testing.expectEqualStrings(a.key, b.key);
                try std.testing.expectEqualStrings(a.value, b.value);
            }
            if (std.mem.indexOfScalar(u8, input, '{') == null) {
                try std.testing.expectEqual(@as(usize, 0), members.len);
            }
        }
    };
    try std.testing.fuzz({}, Ctx.one, .{ .corpus = &snapshot_fuzz_corpus });
}
