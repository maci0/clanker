//! OpenAI / Anthropic compatibility proxy mounted on `clanker serve`.
//!
//! 1:1 forward: inbound method, query, and body bytes go upstream unchanged
//! (except a documented `model` splice). Auth comes from the provider vtable.
//! Discovery is a projection of `[models.*]`. See docs/prds/0026-llm-proxy.md.

const std = @import("std");
const json = std.json;
const config = @import("../config.zig");
const providers = @import("../llm/registry.zig");
const auth = @import("../llm/auth.zig");
const client = @import("../llm/client.zig");
const types = @import("../llm/types.zig");
const token_stats = @import("../stats/tokens.zig");
const rate_limit = @import("../llm/rate_limit.zig");
const elapsed = @import("../util/elapsed.zig");
const log = @import("../util/log.zig");
const raw_http = @import("../util/raw_http.zig");
const anthropic = @import("../llm/providers/anthropic.zig");
const xcode = @import("proxy_transcode.zig");
const http = @import("http.zig");
const build_options = @import("build_options");

pub const Surface = enum { webui, proxy, both };

pub const Family = enum { openai, anthropic };

pub const AuthResult = enum { missing, mismatch, ok };

pub const default_first_byte_s: u32 = 300;
pub const default_idle_s: u32 = 60;
pub const webui_reserved_slots: u32 = 8;

const user_agent = "clanker/" ++ build_options.version;
// Worst case: authHeaders (2) + overlayAnthropic (~3) + five copyIfPresent
// forwards. setNamed drops silently when full, so undersizing loses a
// forwarded header rather than crashing — size for the real maximum.
const extra_slots = 12;
/// Ceiling for the `anthropic-beta` value this proxy builds itself, sized
/// well past any real client's list. See `mergeBetas` for the overflow rule.
const beta_buffer_bytes = 4096;

pub fn isProxyPath(path: []const u8, surface: Surface) bool {
    return switch (surface) {
        .webui => false,
        .both => std.mem.eql(u8, path, "/proxy/v1") or std.mem.startsWith(u8, path, "/proxy/v1/"),
        .proxy => std.mem.eql(u8, path, "/v1") or std.mem.startsWith(u8, path, "/v1/"),
    };
}

/// On `.both`, strip the `/proxy` prefix so handle sees `/v1/…`.
pub fn stripProxyPrefix(path: []const u8, surface: Surface) []const u8 {
    if (surface == .both and std.mem.startsWith(u8, path, "/proxy")) return path["/proxy".len..];
    return path;
}

pub fn authorize(headers_raw: []const u8, expected: []const u8) AuthResult {
    const presented = presentedToken(headers_raw) orelse return .missing;
    // Constant-time comparison of the proxy secret: std.mem.eql returns at the
    // first differing byte, and each early return is a timing oracle an
    // attacker who can measure response latency can use to recover the key
    // byte by byte. Both sides are hashed first so the comparison runs over
    // fixed-size digests; a length mismatch is still rejected up front, which
    // leaks only the length (the caller can already observe that by sending
    // tokens of their own choosing).
    if (presented.len != expected.len) return .mismatch;
    var presented_digest: [32]u8 = undefined;
    var expected_digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(presented, &presented_digest, .{});
    std.crypto.hash.sha2.Sha256.hash(expected, &expected_digest, .{});
    if (!std.crypto.timing_safe.eql([32]u8, presented_digest, expected_digest)) return .mismatch;
    return .ok;
}

pub const Ctx = struct {
    io: std.Io,
    gpa: std.mem.Allocator,
    cfg: *const config.Config,
    environ_map: *std.process.Environ.Map,
    method: []const u8,
    /// Path after the `/proxy` strip: always `/v1/…`.
    path: []const u8,
    query: []const u8,
    headers_raw: []const u8,
    body: []const u8,
    stream: std.Io.net.Stream,
};

/// 401 from `handleConnection` before CSRF, so an SDK error parser works.
pub fn writeAuthError(stream: std.Io.net.Stream, method: []const u8, path: []const u8, headers_raw: []const u8) u16 {
    // The shared socket serves the proxy under /proxy/v1; familyOf expects
    // the /v1 form. Normalize before shaping the error, so an Anthropic SDK
    // on /proxy/v1/messages gets an Anthropic-shaped 401 rather than an
    // OpenAI one its parser may reject.
    const v1_path = stripProxyPrefix(path, .both);
    return writeEnvelope(.{
        .io = undefined,
        .gpa = undefined,
        .cfg = undefined,
        .environ_map = undefined,
        // The real method, so a HEAD that fails auth is bodyless like every
        // other HEAD rather than the "GET" this used to claim it was.
        .method = method,
        .path = v1_path,
        .query = "",
        .headers_raw = headers_raw,
        .body = "",
        .stream = stream,
    }, 401, "invalid_api_key", "Invalid API key");
}

/// Dispatch one proxy request. Returns the inbound HTTP status written.
pub fn handle(ctx: Ctx) u16 {
    if (!std.mem.startsWith(u8, ctx.path, "/v1")) {
        return writeEnvelope(ctx, 404, "unknown_endpoint", "Not a /v1 path");
    }
    if (isWebsocketUpgrade(ctx.headers_raw)) {
        return writeEnvelope(ctx, 501, "unknown_endpoint", "Realtime WebSocket is not proxied");
    }

    const family = familyOf(ctx.path, ctx.headers_raw);
    const is_get = std.mem.eql(u8, ctx.method, "GET") or std.mem.eql(u8, ctx.method, "HEAD");
    if (is_get and isModelsList(ctx.path)) {
        return writeModelsList(ctx, family);
    }
    if (is_get) {
        if (modelsId(ctx.path)) |id| return writeModelsGet(ctx, family, id);
    }
    if (isModelsList(ctx.path) or modelsId(ctx.path) != null) {
        // HEAD is served on these routes (`is_get` above), so it belongs in
        // the `Allow` list a 405 hands back.
        return writeAllow(ctx, 405, "GET, HEAD");
    }
    if (std.mem.eql(u8, ctx.path, "/v1/messages/count_tokens")) {
        return writeCountTokens(ctx);
    }
    return forward(ctx, family);
}

/// One loopback test for every serve-side binding decision (`clanker serve`
/// and the standalone proxy): a host is loopback when it is 127.0.0.1, ::1,
/// or any spelling of "localhost". Case-insensitive so "Localhost" cannot
/// turn off the protections loopback earns.
pub fn isLoopbackHost(addr: []const u8) bool {
    return std.mem.eql(u8, addr, "127.0.0.1") or std.mem.eql(u8, addr, "::1") or std.ascii.eqlIgnoreCase(addr, "localhost");
}

/// The proxy secret this configuration resolves to, or null when the proxy is
/// not token-protected.
///
/// "Not protected" has two spellings, and both have to land on null: no
/// `proxy_token_env` at all, and a named variable that is unset *or set to
/// empty*. The empty case is the one that bites: `.env.example` ships
/// `CLANKER_PROXY_TOKEN=` as a placeholder, and `environ_map.get` answers a
/// present-but-empty variable with `""`, so a request-site guard written
/// against `get` alone sent that empty string to `authorize`, which rejects
/// every request including ones carrying no token at all. The proxy answered
/// 401 to everything while the startup warning, reading the same environment,
/// reported it as serving without auth.
///
/// One resolver, so the request site and the warning cannot disagree about
/// what "set" means. A variable that is set to empty means "no token", never
/// "the empty token".
pub fn token(serve: *const config.Serve, environ_map: *std.process.Environ.Map) ?[]const u8 {
    const env_name = serve.proxy_token_env orelse return null;
    if (env_name.len == 0) return null;
    const value = environ_map.get(env_name) orelse return null;
    return if (value.len == 0) null else value;
}

/// True when the proxy is actually token-protected: `proxy_token_env` names an
/// environment variable that is present and non-empty. The startup warning in
/// `cmdServe` and in `proxy_main` is the only caller, and it must agree with
/// the request site by construction, which is what `token` above buys.
pub fn tokenInEffect(serve: *const config.Serve, environ_map: *std.process.Environ.Map) bool {
    return token(serve, environ_map) != null;
}

fn familyOf(v1_path: []const u8, headers_raw: []const u8) Family {
    const rest = v1Rest(v1_path);
    if (anthropicOnly(rest)) return .anthropic;
    if (sharedPath(rest) and headerValue(headers_raw, "anthropic-version") != null) return .anthropic;
    return .openai;
}

/// Protocol a provider kind speaks upstream. Read off the vtable so a new
/// kind does not need a row here.
fn upstreamFamily(kind: config.ProviderKind) Family {
    return familyOfProxy(providers.forKind(kind).proxy.family);
}

fn familyOfProxy(f: providers.api.ProxyFamily) Family {
    return switch (f) {
        .openai => .openai,
        .anthropic => .anthropic,
    };
}

fn joinUpstream(gpa: std.mem.Allocator, base_url: []const u8, inbound_v1_path: []const u8, query: []const u8) ![]u8 {
    const base = std.mem.trimEnd(u8, base_url, "/");
    const rest = if (std.mem.endsWith(u8, base, "/v1") and std.mem.startsWith(u8, inbound_v1_path, "/v1"))
        inbound_v1_path["/v1".len..]
    else
        inbound_v1_path;
    if (query.len == 0) return std.fmt.allocPrint(gpa, "{s}{s}", .{ base, rest });
    return std.fmt.allocPrint(gpa, "{s}{s}?{s}", .{ base, rest, query });
}

const Resolved = struct {
    provider: config.Provider,
    wire_id: []const u8,
    splice: bool,
};

const LookupError = error{ ModelNotFound, ProtocolMismatch, MissingModel, AmbiguousProvider };

/// `family` null means any configured provider (chat/messages unified routing).
pub fn lookup(cfg: *const config.Config, family: ?Family, model: ?[]const u8) LookupError!Resolved {
    if (model) |raw| {
        const trimmed = std.mem.trim(u8, raw, " \t");
        if (trimmed.len == 0) return error.MissingModel;
        if (try uniqueWire(cfg, family, trimmed)) |r| return r;
        if (try composite(cfg, family, trimmed)) |r| return r;
        if (aliasOf(cfg, trimmed)) |dest| {
            if (try composite(cfg, family, dest)) |r| return r;
        }
        // claude-code-proxy: "claude-…sonnet…" → sonnet/middle alias, or the
        // single configured provider. Lets Claude Code keep its stock model
        // names in front of a Qwen/OpenAI/Vertex backend.
        if (try claudeSizeFallback(cfg, family, trimmed)) |r| return r;
        return error.ModelNotFound;
    }
    return uniqueProvider(cfg, family);
}

fn spliceModel(gpa: std.mem.Allocator, body: []const u8, new_id: []const u8) ![]u8 {
    const span = findTopLevelStringField(body, "model") orelse return error.MissingModel;
    if (std.mem.eql(u8, span.value, new_id)) return gpa.dupe(u8, body);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.appendSlice(gpa, body[0..span.start]);
    try out.appendSlice(gpa, new_id);
    try out.appendSlice(gpa, body[span.end..]);
    return out.toOwnedSlice(gpa);
}

fn forward(ctx: Ctx, family: Family) u16 {
    var arena_state = std.heap.ArenaAllocator.init(ctx.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const peek = peekBody(arena, ctx.body) catch {
        return writeEnvelope(ctx, 400, "malformed_request", "Request body is not JSON");
    };
    if (peek.stream == .bad) {
        return writeEnvelope(ctx, 400, "malformed_request", "stream must be a JSON boolean");
    }

    const chat_route = isChatCompletions(ctx.path) or isMessagesCreate(ctx.path);
    const filter: ?Family = if (chat_route) null else family;
    const resolved = lookup(ctx.cfg, filter, peek.model) catch |err| switch (err) {
        error.MissingModel => return writeEnvelope(ctx, 400, "missing_required_parameter", "model is required when more than one provider is configured"),
        error.ModelNotFound => return writeEnvelope(ctx, 404, "model_not_found", modelNotFoundMessage(arena, peek.model, ctx.cfg)),
        error.ProtocolMismatch => return writeEnvelope(ctx, 400, "protocol_mismatch", "Model does not speak this protocol"),
        error.AmbiguousProvider => return writeEnvelope(ctx, 400, "missing_required_parameter", "Send a model or configure a single provider for this protocol"),
    };

    const impl = providers.forKind(resolved.provider.kind);
    const up_family = familyOfProxy(impl.proxy.family);
    const need_xcode = chat_route and up_family != family;
    if (!chat_route and impl.proxy.chat_only) {
        return writeEnvelope(ctx, 400, "unknown_endpoint", "Vertex only serves chat / messages");
    }
    if (!impl.proxy.enabled) {
        return writeEnvelope(ctx, 400, "protocol_mismatch", "this provider is not available on the OpenAI/Anthropic proxy");
    }
    if (impl.proxy.refuses_model) |refuse| {
        if (refuse(resolved.provider.wireModelName())) |why| {
            return writeEnvelope(ctx, 400, "protocol_mismatch", why);
        }
    }

    var upstream_body = ctx.body;
    if (need_xcode) {
        upstream_body = transcodeRequest(arena, family, &resolved.provider, impl, ctx.body) catch {
            return writeEnvelope(ctx, 400, "malformed_request", "Could not transcode request for this backend");
        };
    } else if (impl.proxy.rewrite_vertex_body and isMessagesCreate(ctx.path)) {
        upstream_body = xcode.rewriteVertexBody(arena, if (resolved.splice)
            (spliceModel(arena, ctx.body, resolved.wire_id) catch {
                return writeEnvelope(ctx, 400, "missing_required_parameter", "model must be a JSON string");
            })
        else
            ctx.body) catch {
            return writeEnvelope(ctx, 400, "malformed_request", "Could not rewrite Vertex body");
        };
    } else if (resolved.splice) {
        upstream_body = spliceModel(arena, ctx.body, resolved.wire_id) catch {
            return writeEnvelope(ctx, 400, "missing_required_parameter", "model must be a JSON string");
        };
    }

    const streaming = peek.stream == .yes or wantsEventStream(ctx.headers_raw, ctx.path);
    const url = upstreamUrl(ctx.gpa, &resolved.provider, impl, ctx.path, ctx.query, streaming, need_xcode or impl.proxy.always_vtable_url) catch {
        return writeEnvelope(ctx, 502, null, "Failed to build upstream URL");
    };
    defer ctx.gpa.free(url);

    const cred = auth.resolve(.{ .io = ctx.io, .gpa = ctx.gpa, .environ_map = ctx.environ_map }, impl.auth, &resolved.provider) catch |err| {
        log.log(.error_, "proxy auth resolve provider={s}: {s}", .{ resolved.provider.name, @errorName(err) });
        return writeEnvelope(ctx, 502, null, "Failed to resolve provider credentials");
    };
    defer cred.deinit(ctx.gpa);

    const t0 = std.Io.Timestamp.now(ctx.io, .awake);
    const status = pipe(ctx, family, &resolved.provider, impl, cred, url, upstream_body, streaming, need_xcode) catch |err| {
        const ms = elapsed.since(ctx.io, t0);
        recordFail(ctx, arena, &resolved.provider, 0, @errorName(err), ms);
        // The success line below is the only proxy request record the log
        // keeps, so a failure that skipped it left the log saying nothing at
        // all: the client saw a 502, the operator saw nothing, and only
        // token_stats.jsonl (behind a module flag) held the reason. Same
        // fields, same shape, at the level the failure deserves.
        log.log(.warn, "proxy method={s} path={s} model={s} provider={s} stream={any} status={d} duration_ms={d} err={s}", .{
            ctx.method,
            ctx.path,
            resolved.wire_id,
            resolved.provider.name,
            streaming,
            if (err == error.Timeout) @as(u16, 504) else @as(u16, 502),
            ms,
            @errorName(err),
        });
        return switch (err) {
            error.Timeout => writeEnvelope(ctx, 504, null, "Upstream timed out"),
            else => writeEnvelope(ctx, 502, null, "Upstream connect failed"),
        };
    };
    const ms = elapsed.since(ctx.io, t0);
    // An upstream 5xx logged at info is the same blind spot as no line: the
    // level filter operators actually run at drops it, so a provider that has
    // been failing for ten minutes looks like a provider that has been idle.
    const level = upstreamLogLevel(status);
    log.log(level, "proxy method={s} path={s} model={s} provider={s} stream={any} status={d} duration_ms={d}", .{
        ctx.method,
        ctx.path,
        resolved.wire_id,
        resolved.provider.name,
        streaming,
        status,
        ms,
    });
    if (status >= 400) {
        recordFail(ctx, arena, &resolved.provider, status, "upstream", ms);
    }
    return status;
}

fn transcodeRequest(
    arena: std.mem.Allocator,
    client_family: Family,
    provider: *const config.Provider,
    impl: *const providers.Provider,
    body: []const u8,
) ![]u8 {
    return switch (client_family) {
        .openai => xcode.openaiToAnthropic(arena, provider, body, impl.proxy.vertex_body),
        .anthropic => xcode.anthropicToOpenai(arena, provider, body),
    };
}

fn pipe(
    ctx: Ctx,
    family: Family,
    provider: *const config.Provider,
    impl: *const providers.Provider,
    cred: auth.Credential,
    url: []const u8,
    body: []const u8,
    streaming: bool,
    need_xcode: bool,
) !u16 {
    const method = parseMethod(ctx.method) orelse return error.BadMethod;
    const uri = std.Uri.parse(url) catch return error.InvalidUrl;

    var headers = std.http.Client.Request.Headers{
        .accept_encoding = .omit,
        .user_agent = .{ .override = user_agent },
    };
    if (headerValue(ctx.headers_raw, "user-agent")) |ua| headers.user_agent = .{ .override = ua };
    if (headerValue(ctx.headers_raw, "content-type")) |ct| {
        headers.content_type = .{ .override = ct };
    } else if (body.len > 0) {
        headers.content_type = .{ .override = "application/json" };
    } else {
        headers.content_type = .omit;
    }
    var extra: [extra_slots]std.http.Header = undefined;
    var extra_len: usize = 0;
    var beta_buf: [beta_buffer_bytes]u8 = undefined;

    var scratch: providers.ExtraHeaders = undefined;
    const n = impl.authHeaders(cred, &headers, &scratch);
    for (scratch[0..n]) |h| {
        extra[extra_len] = h;
        extra_len += 1;
    }
    extra_len = overlayAnthropic(ctx, impl, cred, &extra, extra_len, &beta_buf);
    // Accept rides extra_headers: std.http 0.16's Request.Headers has no
    // `accept` field (it was removed with the auto-Accept default).
    extra_len = copyIfPresent(ctx.headers_raw, "accept", &extra, extra_len);
    extra_len = copyIfPresent(ctx.headers_raw, "openai-organization", &extra, extra_len);
    extra_len = copyIfPresent(ctx.headers_raw, "openai-project", &extra, extra_len);
    extra_len = copyIfPresent(ctx.headers_raw, "openai-beta", &extra, extra_len);
    extra_len = copyIfPresent(ctx.headers_raw, "x-client-request-id", &extra, extra_len);

    var http_client: std.http.Client = .{ .allocator = ctx.gpa, .io = ctx.io };
    defer http_client.deinit();
    var abort: client.Abort = .{};
    abort.arm(ctx.io, &http_client);
    defer abort.disarm(ctx.io);

    var watch = Watch{
        .io = ctx.io,
        .abort = &abort,
        .first_byte_ns = timeoutNs(ctx.cfg.serve.proxy_first_byte_timeout_s, default_first_byte_s),
        .idle_ns = timeoutNs(ctx.cfg.serve.proxy_idle_timeout_s, default_idle_s),
        .started = nowNs(ctx.io),
    };
    const watcher = std.Thread.spawn(.{}, Watch.loop, .{&watch}) catch |err| {
        // The watchdog is the only deadline this request has: the upstream
        // `std.http.Client` has no read timeout of its own, so without it a
        // provider that accepts and goes quiet hangs the connection forever.
        // Proceeding without the deadline is not a smaller failure than
        // refusing the request, so refuse rather than let the hang in.
        log.log(.error_, "proxy: could not start the upstream deadline watchdog for provider {s} ({s}); refusing the request", .{ provider.name, @errorName(err) });
        return error.SystemResources;
    };
    defer {
        watch.stop.store(true, .release);
        watcher.join();
    }

    rate_limit.waitFor(ctx.io, ctx.gpa, provider) catch return error.ConnectFailed;

    var req = http_client.request(method, uri, .{
        .redirect_behavior = .unhandled,
        .headers = headers,
        .extra_headers = extra[0..extra_len],
    }) catch return error.ConnectFailed;
    defer req.deinit();

    req.transfer_encoding = .{ .content_length = body.len };
    if (ctx.environ_map.get("CLANKER_DEBUG_BODY") != null) {
        log.log(.debug, "proxy upstream provider={s} bytes={d}", .{ provider.name, body.len });
    }
    if (body.len > 0) {
        var body_writer = try req.sendBodyUnflushed(&.{});
        try body_writer.writer.writeAll(body);
        try body_writer.end();
    } else {
        try req.sendBodyComplete(&.{});
    }
    try req.connection.?.flush();

    var redirect_buffer: [client.http_scratch_buf_bytes]u8 = undefined;
    var response = req.receiveHead(&redirect_buffer) catch return error.Timeout;
    watch.markByte();

    const status: u16 = @intFromEnum(response.head.status);
    const ctype = response.head.content_type orelse if (streaming) "text/event-stream" else "application/json";
    const reason = reasonPhrase(status);

    if (streaming) {
        if (need_xcode and status < 400) {
            writeStreamHead(ctx.stream, status, reason, "text/event-stream");
            try xcodeStream(ctx, family, impl, provider, &response, &watch);
            return status;
        }
        writeStreamHead(ctx.stream, status, reason, ctype);
        var buf: [client.http_scratch_buf_bytes]u8 = undefined;
        var transfer: [client.http_scratch_buf_bytes]u8 = undefined;
        const reader = response.reader(&transfer);
        var total: usize = 0;
        while (true) {
            // The head is already on the wire, so a mid-stream failure cannot
            // become a status code any more. Log which one it was: to the
            // client this is indistinguishable from an upstream that simply
            // stopped, and nothing else on this path records the cause.
            const nread = reader.readSliceShort(&buf) catch |err| {
                log.log(.warn, "proxy: upstream stream from provider {s} failed after {d} bytes ({s}); the client's stream is truncated", .{ provider.name, total, @errorName(err) });
                break;
            };
            if (nread == 0) break;
            watch.markByte();
            total += nread;
            if (total > raw_http.max_body_bytes) {
                log.log(.warn, "proxy: upstream stream from provider {s} exceeded {d} bytes and was cut short", .{ provider.name, raw_http.max_body_bytes });
                break;
            }
            // A client that hung up ends this loop: continuing to read the
            // provider's stream would spend a live upstream completion (and
            // its tokens) for bytes with nowhere to go. The head is already
            // on the wire, so the close is only visible here.
            raw_http.writeAll(ctx.stream.socket.handle, buf[0..nread]) catch |err| {
                log.log(.info, "proxy: client closed the stream from provider {s} after {d} bytes ({s}); upstream read stopped", .{ provider.name, total, @errorName(err) });
                break;
            };
        }
        return status;
    }

    var body_buf: std.ArrayList(u8) = .empty;
    defer body_buf.deinit(ctx.gpa);
    var buf: [client.http_scratch_buf_bytes]u8 = undefined;
    var transfer: [client.http_scratch_buf_bytes]u8 = undefined;
    const reader = response.reader(&transfer);
    while (true) {
        const nread = reader.readSliceShort(&buf) catch |err| {
            // The upstream died mid-body or the watchdog aborted a silent
            // one. Nothing has been written to the client yet (this loop
            // fills the buffer first), so report the failure instead of
            // delivering a truncated body as a complete response with the
            // status the upstream chose.
            return if (watch.fired.load(.acquire)) error.Timeout else err;
        };
        if (nread == 0) break;
        watch.markByte();
        if (body_buf.items.len + nread > raw_http.max_body_bytes) {
            return writeEnvelope(ctx, 502, null, "Upstream response too large");
        }
        body_buf.appendSlice(ctx.gpa, buf[0..nread]) catch return error.ConnectFailed;
    }
    if (need_xcode and status < 400) {
        var arena_state = std.heap.ArenaAllocator.init(ctx.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var err_detail: ?[]const u8 = null;
        const parsed = impl.parseResponse(arena, body_buf.items, &err_detail) catch {
            writeFixed(ctx, status, reason, "application/json", body_buf.items);
            return status;
        };
        const encoded = switch (family) {
            .openai => xcode.openaiCompletion(ctx.gpa, provider.activeModelName(), parsed),
            .anthropic => xcode.anthropicMessage(ctx.gpa, provider.activeModelName(), parsed),
        } catch {
            writeFixed(ctx, status, reason, "application/json", body_buf.items);
            return status;
        };
        defer ctx.gpa.free(encoded);
        writeFixed(ctx, status, reason, "application/json", encoded);
        peekAndRecord(ctx, provider, status, encoded, false);
        return status;
    }
    writeFixed(ctx, status, reason, ctype, body_buf.items);
    peekAndRecord(ctx, provider, status, body_buf.items, false);
    return status;
}

fn sseFrameEnd(buf: []const u8) ?usize {
    const lf = std.mem.find(u8, buf, "\n\n") orelse return std.mem.find(u8, buf, "\r\n\r\n");
    const crlf = std.mem.find(u8, buf, "\r\n\r\n") orelse return lf;
    return @min(lf, crlf);
}

fn xcodeStream(
    ctx: Ctx,
    family: Family,
    impl: *const providers.Provider,
    provider: *const config.Provider,
    response: anytype,
    watch: *Watch,
) !void {
    var transfer: [client.http_scratch_buf_bytes]u8 = undefined;
    const reader = response.reader(&transfer);
    var sse: std.ArrayList(u8) = .empty;
    defer sse.deinit(ctx.gpa);
    var payloads: std.ArrayList([]const u8) = .empty;
    defer payloads.deinit(ctx.gpa);
    var openai_st = xcode.OpenaiStream{ .model = provider.activeModelName() };
    var anth_st = xcode.AnthropicStream{ .model = provider.activeModelName() };
    var chunk_arena_state = std.heap.ArenaAllocator.init(ctx.gpa);
    defer chunk_arena_state.deinit();
    var buf: [client.http_scratch_buf_bytes]u8 = undefined;
    var total: usize = 0;
    var at_eof = false;
    // Bytes of `sse` already scanned for a frame delimiter. Each read resumes
    // three bytes back instead of rescanning the whole buffer from zero, so a
    // long event trickling in over many reads costs O(bytes) overall rather
    // than O(reads × buffered length). Three covers "\r\n\r\n" split across
    // two reads: the longest delimiter minus its first byte.
    const scan_overlap: usize = 3;
    var scanned: usize = 0;
    // Set by any exit that is not "the upstream finished". The terminal event
    // this function synthesizes below says the answer is complete, so emitting
    // it after a failed read would hand the client a truncated answer dressed
    // as a whole one.
    var truncated = false;
    while (true) {
        const nread = reader.readSliceShort(&buf) catch |err| {
            log.log(.warn, "proxy: upstream stream from provider {s} failed after {d} bytes ({s}); the client's stream is truncated", .{ provider.name, total, @errorName(err) });
            truncated = true;
            break;
        };
        if (nread == 0) {
            if (sse.items.len > 0) sse.appendSlice(ctx.gpa, "\n\n") catch {};
            at_eof = true;
        } else {
            watch.markByte();
            total += nread;
            if (total > raw_http.max_body_bytes) {
                log.log(.warn, "proxy: upstream stream from provider {s} exceeded {d} bytes and was cut short", .{ provider.name, raw_http.max_body_bytes });
                truncated = true;
                break;
            }
            sse.appendSlice(ctx.gpa, buf[0..nread]) catch |err| {
                log.log(.warn, "proxy: buffering the upstream stream from provider {s} failed ({s}); the client's stream is truncated", .{ provider.name, @errorName(err) });
                truncated = true;
                break;
            };
        }
        var from = scanned -| scan_overlap;
        while (sseFrameEnd(sse.items[from..])) |rel_end| {
            const frame_end = from + rel_end;
            const delim_len: usize = if (std.mem.startsWith(u8, sse.items[frame_end..], "\r\n\r\n")) 4 else 2;
            const frame = sse.items[0..frame_end];
            payloads.clearRetainingCapacity();
            xcode.ssePayloads(frame, &payloads, ctx.gpa) catch {};
            for (payloads.items) |payload| {
                defer _ = chunk_arena_state.reset(.retain_capacity);
                const ev = impl.parseStreamEvent(chunk_arena_state.allocator(), payload) catch continue orelse continue;
                switch (family) {
                    .openai => {
                        if (try openai_st.writeEvent(ctx.gpa, ev)) |line| {
                            defer ctx.gpa.free(line);
                            raw_http.writeAll(ctx.stream.socket.handle, line) catch {
                                log.log(.info, "proxy: client closed a transcode stream from provider {s} after {d} bytes; upstream read stopped", .{ provider.name, total });
                                return;
                            };
                        }
                    },
                    .anthropic => {
                        if (try anth_st.writeEvent(ctx.gpa, ev)) |line| {
                            defer ctx.gpa.free(line);
                            raw_http.writeAll(ctx.stream.socket.handle, line) catch {
                                log.log(.info, "proxy: client closed a transcode stream from provider {s} after {d} bytes; upstream read stopped", .{ provider.name, total });
                                return;
                            };
                        }
                    },
                }
                if (ev.done) return;
            }
            const rest = sse.items[frame_end + delim_len ..];
            std.mem.copyForwards(u8, sse.items[0..rest.len], rest);
            sse.items.len = rest.len;
            from = 0; // the residue shifted left; rescan it whole next round
        }
        scanned = sse.items.len;
        if (at_eof) break;
    }
    if (truncated) return;
    if (family == .openai) {
        if (try openai_st.writeEvent(ctx.gpa, .{ .done = true })) |line| {
            defer ctx.gpa.free(line);
            raw_http.writeAll(ctx.stream.socket.handle, line) catch {
                log.log(.info, "proxy: client closed a transcode stream from provider {s} after {d} bytes; upstream read stopped", .{ provider.name, total });
                return;
            };
        }
    } else if (!anth_st.started) {
        if (try anth_st.writeEvent(ctx.gpa, .{ .done = true })) |line| {
            defer ctx.gpa.free(line);
            raw_http.writeAll(ctx.stream.socket.handle, line) catch {
                log.log(.info, "proxy: client closed a transcode stream from provider {s} after {d} bytes; upstream read stopped", .{ provider.name, total });
                return;
            };
        }
    }
}

fn writeCountTokens(ctx: Ctx) u16 {
    // Claude Code probes this. A local estimate keeps the client working
    // when the backend is openai_compat and has no /messages/count_tokens.
    const n = @max(ctx.body.len / 4, 1);
    var buf: [64]u8 = undefined;
    const body = std.fmt.bufPrint(&buf, "{{\"input_tokens\":{d}}}", .{n}) catch "{\"input_tokens\":1}";
    writeFixed(ctx, 200, "OK", "application/json", body);
    return 200;
}

fn upstreamUrl(
    gpa: std.mem.Allocator,
    provider: *const config.Provider,
    impl: *const providers.Provider,
    path: []const u8,
    query: []const u8,
    streaming: bool,
    force_vtable: bool,
) ![]u8 {
    const use_vtable = force_vtable or
        (impl.proxy.vtable_messages and isMessagesCreate(path)) or
        (impl.proxy.vtable_chat and isChatCompletions(path));
    if (use_vtable) {
        const base = try impl.endpointUrl(gpa, provider, streaming);
        if (query.len == 0) return base;
        defer gpa.free(base);
        return std.fmt.allocPrint(gpa, "{s}?{s}", .{ base, query });
    }
    return joinUpstream(gpa, provider.base_url, path, query);
}

fn overlayAnthropic(
    ctx: Ctx,
    impl: *const providers.Provider,
    cred: auth.Credential,
    extra: *[extra_slots]std.http.Header,
    extra_len: usize,
    beta_buf: []u8,
) usize {
    if (!impl.proxy.overlay_anthropic) return extra_len;
    var len = extra_len;
    const client_ver = headerValue(ctx.headers_raw, "anthropic-version");
    if (client_ver) |v| {
        len = setNamed(extra, len, "anthropic-version", v);
    }
    const client_beta = headerValue(ctx.headers_raw, "anthropic-beta");
    const oauth = cred.strategy == .oauth_static or cred.strategy == .oauth_refresh;
    if (oauth) {
        const merged = mergeBetas(client_beta, anthropic.oauth_beta, beta_buf);
        len = setNamed(extra, len, "anthropic-beta", merged);
    } else if (client_beta) |b| {
        len = setNamed(extra, len, "anthropic-beta", b);
    }
    return len;
}

/// The merged value is borrowed by the caller and must outlive nothing but
/// the request, so it lands in the caller's stack buffer rather than in an
/// allocation: the header is read from `Ctx.gpa`, the process-lifetime serve
/// allocator, and nothing downstream owns header values, so an `allocPrint`
/// here leaked its bytes for the life of the process, once per proxied
/// request. A merged value too long for the buffer keeps `required` and
/// drops the client's list: losing an optional beta degrades the request,
/// losing the credential-mandated one is a 400 from the provider.
fn mergeBetas(client_beta: ?[]const u8, required: []const u8, buf: []u8) []const u8 {
    const raw = client_beta orelse return required;
    var it = std.mem.splitScalar(u8, raw, ',');
    while (it.next()) |part| {
        if (std.mem.eql(u8, std.mem.trim(u8, part, " "), required)) return raw;
    }
    if (raw.len + 1 + required.len > buf.len) return required;
    @memcpy(buf[0..raw.len], raw);
    buf[raw.len] = ',';
    @memcpy(buf[raw.len + 1 ..][0..required.len], required);
    return buf[0 .. raw.len + 1 + required.len];
}

fn setNamed(extra: *[extra_slots]std.http.Header, len: usize, name: []const u8, value: []const u8) usize {
    for (extra[0..len]) |*h| {
        if (std.ascii.eqlIgnoreCase(h.name, name)) {
            h.value = value;
            return len;
        }
    }
    if (len >= extra_slots) return len;
    extra[len] = .{ .name = name, .value = value };
    return len + 1;
}

fn copyIfPresent(headers_raw: []const u8, name: []const u8, extra: *[extra_slots]std.http.Header, len: usize) usize {
    const v = headerValue(headers_raw, name) orelse return len;
    return setNamed(extra, len, name, v);
}

const Watch = struct {
    io: std.Io,
    abort: *client.Abort,
    first_byte_ns: u64,
    idle_ns: u64,
    started: i64,
    first: std.atomic.Value(bool) = .init(false),
    last: std.atomic.Value(i64) = .init(0),
    stop: std.atomic.Value(bool) = .init(false),
    /// Set before `abort.trigger` so the request thread can tell "the
    /// deadline elapsed" from "the upstream failed on its own" once the
    /// aborted read returns.
    fired: std.atomic.Value(bool) = .init(false),

    fn markByte(self: *Watch) void {
        self.first.store(true, .release);
        self.last.store(nowNs(self.io), .release);
    }

    fn loop(self: *Watch) void {
        while (!self.stop.load(.acquire)) {
            std.Io.sleep(self.io, .fromNanoseconds(50 * std.time.ns_per_ms), .awake) catch return;
            const now = nowNs(self.io);
            if (!self.first.load(.acquire)) {
                if (self.first_byte_ns > 0 and now - self.started > self.first_byte_ns) {
                    self.fired.store(true, .release);
                    self.abort.trigger(self.io);
                    return;
                }
            } else if (self.idle_ns > 0) {
                const last = self.last.load(.acquire);
                if (now - last > self.idle_ns) {
                    self.fired.store(true, .release);
                    self.abort.trigger(self.io);
                    return;
                }
            }
        }
    }
};

/// Monotonic now in ns (std.time.nanoTimestamp is gone in 0.16; the Io
/// clock is the one source of time this codebase uses, the residual posix
/// exceptions being the pthread_cond_timedwait deadline reads in cli.zig /
/// tui/repl.zig, the mascot's presentation pacing, and log-line timestamps).
fn nowNs(io: std.Io) i64 {
    // i64 rather than the clock's i96: atomics cap at 64 bits, and 2^63 ns
    // of uptime is ~292 years.
    return @intCast(std.Io.Timestamp.now(io, .awake).nanoseconds);
}

fn timeoutNs(configured: ?u32, default_s: u32) u64 {
    const s = configured orelse default_s;
    if (s == 0) return 0;
    return @as(u64, s) * std.time.ns_per_s;
}

/// Process-local RED counters for the standalone `clanker-proxy` binary
/// (`zig build proxy`). The full `clanker serve --proxy` surface counts the
/// same signals through cli.zig's `recordHttpRequest` instead, so only
/// `proxy_main.zig` calls these and they are never double-counted.
///
/// Deliberately no path/model/provider labels, matching the main server's
/// `/api/metrics` contract: bounded cardinality, with the correlated
/// per-request completion log carrying the detail for diagnosis.
const StandaloneMetrics = struct {
    requests: std.atomic.Value(u64) = .init(0),
    errors: std.atomic.Value(u64) = .init(0),
    client_errors: std.atomic.Value(u64) = .init(0),
    /// `read` failures before a request completed, mirroring the full
    /// server's `read_errors_total`: a proxy resetting every stream shows
    /// up here and nowhere else.
    read_errors: std.atomic.Value(u64) = .init(0),
    accept_errors: std.atomic.Value(u64) = .init(0),
    /// Connections refused at the thread cap; `recordRequestMetrics` also
    /// books the 503 they answer, so this names how many were sheds.
    saturated: std.atomic.Value(u64) = .init(0),
    latency_ms_sum: std.atomic.Value(u64) = .init(0),
    latency_le_10ms: std.atomic.Value(u64) = .init(0),
    latency_le_100ms: std.atomic.Value(u64) = .init(0),
    latency_le_1s: std.atomic.Value(u64) = .init(0),
    latency_le_10s: std.atomic.Value(u64) = .init(0),
};

var standalone_metrics = StandaloneMetrics{};

pub fn recordRequestMetrics(status: u16, duration_ms: u64) void {
    _ = standalone_metrics.requests.fetchAdd(1, .monotonic);
    _ = standalone_metrics.latency_ms_sum.fetchAdd(duration_ms, .monotonic);
    if (status == 0 or status >= 500) _ = standalone_metrics.errors.fetchAdd(1, .monotonic);
    if (status >= 400 and status < 500) _ = standalone_metrics.client_errors.fetchAdd(1, .monotonic);
    if (duration_ms <= 10) _ = standalone_metrics.latency_le_10ms.fetchAdd(1, .monotonic);
    if (duration_ms <= 100) _ = standalone_metrics.latency_le_100ms.fetchAdd(1, .monotonic);
    if (duration_ms <= 1000) _ = standalone_metrics.latency_le_1s.fetchAdd(1, .monotonic);
    if (duration_ms <= 10_000) _ = standalone_metrics.latency_le_10s.fetchAdd(1, .monotonic);
}

/// Level at which a finished request earns a completion line, or null to stay
/// silent. Forwarded /v1 requests already log their own `proxy method=...`
/// line at info with provider/model/duration; only failures get a second
/// line, mirroring the full server's `completionLogLevel`.
pub fn requestLogLevel(status: u16) ?log.Level {
    if (status >= 500 or status == 0) return .error_;
    if (status >= 400) return .warn;
    return null;
}

pub fn recordReadError() void {
    _ = standalone_metrics.read_errors.fetchAdd(1, .monotonic);
}

pub fn recordAcceptError() void {
    _ = standalone_metrics.accept_errors.fetchAdd(1, .monotonic);
}

/// Book a connection refused at the cap. The 503 it already answered is
/// counted through `recordRequestMetrics(503, _)`; this names the shed so
/// saturation is separable from ordinary upstream 5xxs.
pub fn recordSaturated() void {
    _ = standalone_metrics.saturated.fetchAdd(1, .monotonic);
}

/// Same bucket boundaries and field names as the main server's `/api/metrics`
/// `http` block, so one dashboard or scrape parses both binaries.
pub fn snapshotRequestMetrics(buf: []u8, in_flight: u32, connection_limit: u32) ?[]const u8 {
    return std.fmt.bufPrint(buf, "{{\"ok\":true,\"requests_total\":{d},\"errors_total\":{d},\"client_errors_total\":{d},\"read_errors_total\":{d},\"accept_errors_total\":{d},\"saturated_total\":{d},\"in_flight\":{d},\"connection_limit\":{d},\"latency_ms_sum\":{d},\"latency_buckets\":{{\"le_10\":{d},\"le_100\":{d},\"le_1000\":{d},\"le_10000\":{d}}}}}", .{
        standalone_metrics.requests.load(.monotonic),
        standalone_metrics.errors.load(.monotonic),
        standalone_metrics.client_errors.load(.monotonic),
        standalone_metrics.read_errors.load(.monotonic),
        standalone_metrics.accept_errors.load(.monotonic),
        standalone_metrics.saturated.load(.monotonic),
        in_flight,
        connection_limit,
        standalone_metrics.latency_ms_sum.load(.monotonic),
        standalone_metrics.latency_le_10ms.load(.monotonic),
        standalone_metrics.latency_le_100ms.load(.monotonic),
        standalone_metrics.latency_le_1s.load(.monotonic),
        standalone_metrics.latency_le_10s.load(.monotonic),
    }) catch null;
}

fn peekAndRecord(ctx: Ctx, provider: *const config.Provider, status: u16, body: []const u8, stream: bool) void {
    _ = stream;
    if (status >= 400) return;
    var arena_state = std.heap.ArenaAllocator.init(ctx.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const usage = peekUsage(arena, body) orelse return;
    if (!ctx.cfg.modules.token_stats) return;
    const ts: i64 = @intCast(@divTrunc(std.Io.Timestamp.now(ctx.io, .real).nanoseconds, 1_000_000_000));
    token_stats.append(std.Io.Dir.cwd(), ctx.io, ctx.gpa, arena, ctx.cfg.agent.state_dir, .{
        .ts = ts,
        .provider = provider.name,
        .model = provider.activeModelName(),
        .prompt_tokens = usage.prompt_tokens,
        .completion_tokens = usage.completion_tokens,
        .total_tokens = usage.total_tokens,
        .cache_hit = usage.prompt_cache_hit_tokens,
        .cache_miss = usage.prompt_cache_miss_tokens,
        .cost = client.totalCost(provider, usage),
        .duration_ms = 0,
        .ok = true,
        .http_status = status,
        .request_id = log.getContext(),
    });
}

/// The level a finished upstream call is logged at. One `info` line for every
/// proxy request, including the ones the upstream rejected, buried a
/// provider's 5xx under the level operators filter at and made an outage
/// indistinguishable from an idle proxy in the log.
fn upstreamLogLevel(status: u16) log.Level {
    if (status >= 500) return .error_;
    if (status >= 400) return .warn;
    return .info;
}

test "upstreamLogLevel does not file an upstream 5xx as info" {
    try std.testing.expectEqual(log.Level.info, upstreamLogLevel(200));
    try std.testing.expectEqual(log.Level.info, upstreamLogLevel(204));
    try std.testing.expectEqual(log.Level.warn, upstreamLogLevel(429));
    try std.testing.expectEqual(log.Level.error_, upstreamLogLevel(500));
    try std.testing.expectEqual(log.Level.error_, upstreamLogLevel(503));
}

fn recordFail(ctx: Ctx, arena: std.mem.Allocator, provider: *const config.Provider, status: u16, err_name: []const u8, ms: u64) void {
    if (!ctx.cfg.modules.token_stats) return;
    const ts: i64 = @intCast(@divTrunc(std.Io.Timestamp.now(ctx.io, .real).nanoseconds, 1_000_000_000));
    token_stats.append(std.Io.Dir.cwd(), ctx.io, ctx.gpa, arena, ctx.cfg.agent.state_dir, .{
        .ts = ts,
        .provider = provider.name,
        .model = provider.activeModelName(),
        .prompt_tokens = 0,
        .completion_tokens = 0,
        .total_tokens = 0,
        .cache_hit = 0,
        .cache_miss = 0,
        .cost = 0,
        .duration_ms = ms,
        .ok = false,
        .http_status = status,
        .err = err_name,
        .request_id = log.getContext(),
    });
}

fn peekUsage(arena: std.mem.Allocator, body: []const u8) ?types.Usage {
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, body, .{}) catch return null;
    const obj = switch (parsed) {
        .object => |o| o,
        else => return null,
    };
    if (obj.get("usage")) |u| return usageFromValue(u);
    return null;
}

fn usageFromValue(v: json.Value) ?types.Usage {
    const obj = switch (v) {
        .object => |o| o,
        else => return null,
    };
    var u = types.Usage{};
    if (jsonU32(obj.get("prompt_tokens"))) |n| u.prompt_tokens = n;
    if (jsonU32(obj.get("completion_tokens"))) |n| u.completion_tokens = n;
    if (jsonU32(obj.get("total_tokens"))) |n| u.total_tokens = n;
    if (jsonU32(obj.get("prompt_cache_hit_tokens")) orelse jsonU32(nestedCached(obj))) |n| u.prompt_cache_hit_tokens = n;
    if (jsonU32(obj.get("input_tokens"))) |input| {
        const cache_read = jsonU32(obj.get("cache_read_input_tokens")) orelse 0;
        const cache_create = jsonU32(obj.get("cache_creation_input_tokens")) orelse 0;
        const output = jsonU32(obj.get("output_tokens")) orelse 0;
        // Each field is clamped to u32 by jsonU32, but their sums can exceed
        // it. Saturating adds keep an upstream reporting absurd counts from
        // wrapping to a small total in the stored stats (or panicking the
        // request handler in a Debug build).
        u.prompt_tokens = input +| cache_read +| cache_create;
        u.completion_tokens = output;
        u.prompt_cache_hit_tokens = cache_read;
        u.prompt_cache_miss_tokens = input +| cache_create;
        u.total_tokens = u.prompt_tokens +| u.completion_tokens;
        return u;
    }
    if (u.total_tokens == 0) u.total_tokens = u.prompt_tokens +| u.completion_tokens;
    if (u.prompt_cache_miss_tokens == 0 and u.prompt_tokens >= u.prompt_cache_hit_tokens)
        u.prompt_cache_miss_tokens = u.prompt_tokens - u.prompt_cache_hit_tokens;
    if (u.prompt_tokens == 0 and u.completion_tokens == 0 and u.total_tokens == 0) return null;
    return u;
}

fn nestedCached(obj: std.json.ObjectMap) ?std.json.Value {
    const details = obj.get("prompt_tokens_details") orelse return null;
    return switch (details) {
        .object => |o| o.get("cached_tokens"),
        else => null,
    };
}

const jsonU32 = xcode.jsonU32;

const Peek = struct {
    model: ?[]const u8 = null,
    stream: enum { absent, yes, no, bad } = .absent,
};

fn peekBody(arena: std.mem.Allocator, body: []const u8) !Peek {
    const trimmed = std.mem.trim(u8, body, " \t\r\n");
    if (trimmed.len == 0 or trimmed[0] != '{') return .{};
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, trimmed, .{}) catch return error.Malformed;
    const obj = switch (parsed) {
        .object => |o| o,
        else => return error.Malformed,
    };
    var peek = Peek{};
    if (obj.get("model")) |m| {
        peek.model = switch (m) {
            .string => |s| s,
            else => return error.Malformed,
        };
    }
    if (obj.get("stream")) |s| {
        peek.stream = switch (s) {
            .bool => |b| if (b) .yes else .no,
            else => .bad,
        };
    }
    return peek;
}

const StringSpan = struct { start: usize, end: usize, value: []const u8 };

fn findTopLevelStringField(body: []const u8, field: []const u8) ?StringSpan {
    var i: usize = 0;
    while (i < body.len and body[i] != '{') : (i += 1) {}
    if (i >= body.len) return null;
    i += 1;
    var depth: u32 = 1;
    var in_str = false;
    var escape = false;
    while (i < body.len and depth > 0) {
        const c = body[i];
        if (in_str) {
            if (escape) {
                escape = false;
            } else if (c == '\\') {
                escape = true;
            } else if (c == '"') {
                in_str = false;
            }
            i += 1;
            continue;
        }
        if (c == '"') {
            const start = i + 1;
            i += 1;
            while (i < body.len) {
                if (body[i] == '\\') {
                    i += 2;
                    continue;
                }
                if (body[i] == '"') break;
                i += 1;
            }
            if (i >= body.len) return null;
            const key = body[start..i];
            i += 1;
            while (i < body.len and (body[i] == ' ' or body[i] == '\t' or body[i] == '\n' or body[i] == '\r')) : (i += 1) {}
            if (i < body.len and body[i] == ':') {
                i += 1;
                while (i < body.len and (body[i] == ' ' or body[i] == '\t' or body[i] == '\n' or body[i] == '\r')) : (i += 1) {}
                if (depth == 1 and std.mem.eql(u8, key, field) and i < body.len and body[i] == '"') {
                    const vstart = i + 1;
                    i += 1;
                    while (i < body.len) {
                        if (body[i] == '\\') {
                            i += 2;
                            continue;
                        }
                        if (body[i] == '"') {
                            return .{ .start = vstart, .end = i, .value = body[vstart..i] };
                        }
                        i += 1;
                    }
                    return null;
                }
            }
            continue;
        }
        if (c == '{' or c == '[') depth += 1;
        if (c == '}' or c == ']') depth -= 1;
        i += 1;
    }
    return null;
}

fn uniqueWire(cfg: *const config.Config, family: ?Family, id: []const u8) LookupError!?Resolved {
    var found: ?Resolved = null;
    var it = cfg.providers.iterator();
    while (it.next()) |kv| {
        const p = kv.value_ptr;
        if (family) |f| if (!speaks(p.kind, f)) continue;
        if (p.models.get(id) == null) continue;
        if (found != null) return error.AmbiguousProvider;
        var copy = p.*;
        copy.default_model = id;
        const sku = copy.modelSku(id);
        found = .{ .provider = copy, .wire_id = sku, .splice = !std.mem.eql(u8, sku, id) };
    }
    return found;
}

fn composite(cfg: *const config.Config, family: ?Family, name: []const u8) LookupError!?Resolved {
    const slash = std.mem.findScalar(u8, name, '/') orelse return null;
    const head = name[0..slash];
    const tail = name[slash + 1 ..];
    if (head.len == 0 or tail.len == 0) return null;
    const p = cfg.providers.getPtr(head) orelse return null;
    if (family) |f| {
        if (!speaks(p.kind, f)) return error.ProtocolMismatch;
    }
    if (p.models.count() > 0 and p.models.get(tail) == null) return error.ModelNotFound;
    var copy = p.*;
    copy.default_model = tail;
    const sku = copy.modelSku(tail);
    return .{ .provider = copy, .wire_id = sku, .splice = !std.mem.eql(u8, name, sku) };
}

fn aliasOf(cfg: *const config.Config, name: []const u8) ?[]const u8 {
    return cfg.serve.proxy_aliases.map.get(name);
}

/// Both halves of `modelNotFoundMessage` are bounded, because both are things
/// this process does not choose: the alias table comes from config, and the
/// model name comes off the wire. `writeEnvelope`'s fallback is the guarantee
/// that the body is valid JSON; these are what keep the useful message the
/// normal outcome rather than the fallback. Sized so that even a
/// worst-case JSON escape of both stays inside the envelope's 1536-byte buffer
/// alongside the fixed prose.
const alias_list_cap = 240;
const requested_model_cap = 120;

/// The configured [serve.proxy_aliases] keys as a comma-separated list, so a
/// lookup miss can name what is actually available.
fn aliasList(arena: std.mem.Allocator, cfg: *const config.Config) []const u8 {
    var buf: std.ArrayList(u8) = .empty;
    var it = cfg.serve.proxy_aliases.map.iterator();
    while (it.next()) |kv| {
        // Checked before the append, not after: a check on the way out bounds
        // the list at the cap *plus* one whole key, which is how a 1000-byte
        // cap ended up able to overrun a 1536-byte buffer.
        if (buf.items.len + kv.key_ptr.*.len + 2 > alias_list_cap) {
            buf.appendSlice(arena, if (buf.items.len > 0) ", …" else "…") catch {};
            break;
        }
        if (buf.items.len > 0) buf.appendSlice(arena, ", ") catch break;
        buf.appendSlice(arena, kv.key_ptr.*) catch break;
    }
    return if (buf.items.len == 0) "(none configured)" else buf.items;
}

/// The 404 diagnostic for an unmatched model: what was asked for and what the
/// aliases are, instead of a generic miss the caller cannot act on. The name is
/// echoed back so a caller can see the typo, which means it is echoed under a
/// bound: it arrives in the request body and nothing else limits it to anything
/// a diagnostic can hold.
fn clampUtf8(s: []const u8, cap: usize) []const u8 {
    if (s.len <= cap) return s;
    var end = cap;
    // Back off a continuation byte rather than cutting a codepoint in half:
    // invalid UTF-8 makes the JSON encoder fail, which would cost the whole
    // message to save a byte of it.
    while (end > 0 and (s[end] & 0xC0) == 0x80) end -= 1;
    return s[0..end];
}

fn modelNotFoundMessage(arena: std.mem.Allocator, requested: ?[]const u8, cfg: *const config.Config) []const u8 {
    const name = requested orelse "";
    const shown = clampUtf8(name, requested_model_cap);
    const ellipsis: []const u8 = if (shown.len < name.len) "…" else "";
    return std.fmt.allocPrint(arena, "Unknown model \"{s}{s}\" for this route; known aliases: {s}", .{ shown, ellipsis, aliasList(arena, cfg) }) catch "Unknown model for this route";
}

fn claudeSizeKey(name: []const u8) ?[]const u8 {
    if (std.ascii.findIgnoreCase(name, "haiku") != null) return "haiku";
    if (std.ascii.findIgnoreCase(name, "sonnet") != null) return "sonnet";
    if (std.ascii.findIgnoreCase(name, "opus") != null) return "opus";
    return null;
}

fn claudeSizeFallback(cfg: *const config.Config, family: ?Family, name: []const u8) LookupError!?Resolved {
    const key = claudeSizeKey(name) orelse return null;
    const alt: []const u8 = if (std.mem.eql(u8, key, "haiku")) "small" else if (std.mem.eql(u8, key, "sonnet")) "middle" else "big";
    if (aliasOf(cfg, key)) |dest| {
        if (try composite(cfg, family, dest)) |r| return r;
    }
    if (aliasOf(cfg, alt)) |dest| {
        if (try composite(cfg, family, dest)) |r| return r;
    }
    return uniqueProvider(cfg, family) catch null;
}

fn uniqueProvider(cfg: *const config.Config, family: ?Family) LookupError!Resolved {
    var found: ?*const config.Provider = null;
    var it = cfg.providers.iterator();
    while (it.next()) |kv| {
        if (family) |f| if (!speaks(kv.value_ptr.kind, f)) continue;
        if (found != null) return error.AmbiguousProvider;
        found = kv.value_ptr;
    }
    const p = found orelse return error.ModelNotFound;
    const copy = p.*;
    return .{ .provider = copy, .wire_id = copy.wireModelName(), .splice = false };
}

fn speaks(kind: config.ProviderKind, family: Family) bool {
    const impl = providers.forKind(kind);
    if (!impl.proxy.speaks) return false;
    return familyOfProxy(impl.proxy.family) == family;
}

fn writeModelsList(ctx: Ctx, family: Family) u16 {
    var arena_state = std.heap.ArenaAllocator.init(ctx.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var out: std.Io.Writer.Allocating = .init(arena);
    var s = std.json.Stringify{ .writer = &out.writer };
    collectModels(ctx.cfg, family, arena, &s) catch return writeEnvelope(ctx, 500, null, "Failed to list models");
    writeFixed(ctx, 200, "OK", "application/json", out.written());
    return 200;
}

fn writeModelsGet(ctx: Ctx, family: Family, id: []const u8) u16 {
    var arena_state = std.heap.ArenaAllocator.init(ctx.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const hit = findAdvertised(ctx.cfg, family, arena, id) orelse {
        return writeEnvelope(ctx, 404, "model_not_found", "Unknown model");
    };
    var out: std.Io.Writer.Allocating = .init(arena);
    var s = std.json.Stringify{ .writer = &out.writer };
    writeOneModel(&s, family, hit.id, hit.owned_by, hit.display) catch {
        return writeEnvelope(ctx, 500, null, "Failed to encode model");
    };
    writeFixed(ctx, 200, "OK", "application/json", out.written());
    return 200;
}

const Listed = struct { id: []const u8, owned_by: []const u8, display: []const u8 };

fn collectModels(cfg: *const config.Config, family: Family, arena: std.mem.Allocator, s: *std.json.Stringify) !void {
    try s.beginObject();
    if (family == .openai) {
        try s.objectField("object");
        try s.write("list");
    }
    try s.objectField("data");
    try s.beginArray();
    var it = cfg.providers.iterator();
    while (it.next()) |kv| {
        const p = kv.value_ptr;
        if (!speaks(p.kind, family)) continue;
        var mit = p.models.iterator();
        while (mit.next()) |m| {
            const id = try advertisedAlloc(arena, cfg, family, kv.key_ptr.*, m.key_ptr.*);
            const display = m.value_ptr.display orelse m.key_ptr.*;
            try writeOneModel(s, family, id, kv.key_ptr.*, display);
        }
    }
    try s.endArray();
    if (family == .anthropic) {
        try s.objectField("has_more");
        try s.write(false);
    }
    try s.endObject();
}

fn advertisedAlloc(arena: std.mem.Allocator, cfg: *const config.Config, family: ?Family, provider_name: []const u8, wire_id: []const u8) ![]const u8 {
    var hits: u32 = 0;
    var it = cfg.providers.iterator();
    while (it.next()) |kv| {
        if (family) |f| if (!speaks(kv.value_ptr.kind, f)) continue;
        if (kv.value_ptr.models.get(wire_id) != null) hits += 1;
    }
    if (hits == 1) return wire_id;
    return std.fmt.allocPrint(arena, "{s}/{s}", .{ provider_name, wire_id });
}

fn findAdvertised(cfg: *const config.Config, family: Family, arena: std.mem.Allocator, want: []const u8) ?Listed {
    var it = cfg.providers.iterator();
    while (it.next()) |kv| {
        const p = kv.value_ptr;
        if (!speaks(p.kind, family)) continue;
        var mit = p.models.iterator();
        while (mit.next()) |m| {
            const id = advertisedAlloc(arena, cfg, family, kv.key_ptr.*, m.key_ptr.*) catch continue;
            if (std.mem.eql(u8, id, want) or std.mem.eql(u8, m.key_ptr.*, want)) {
                return .{ .id = id, .owned_by = kv.key_ptr.*, .display = m.value_ptr.display orelse m.key_ptr.* };
            }
        }
    }
    return null;
}

fn writeOneModel(s: *std.json.Stringify, family: Family, id: []const u8, owned_by: []const u8, display: []const u8) !void {
    try s.beginObject();
    try s.objectField("id");
    try s.write(id);
    switch (family) {
        .openai => {
            try s.objectField("object");
            try s.write("model");
            try s.objectField("created");
            try s.write(0);
            try s.objectField("owned_by");
            try s.write(owned_by);
        },
        .anthropic => {
            try s.objectField("type");
            try s.write("model");
            try s.objectField("display_name");
            try s.write(display);
            try s.objectField("created_at");
            try s.write("1970-01-01T00:00:00Z");
        },
    }
    try s.endObject();
}

/// The envelope this falls back to when the message would not fit. The whole
/// point of the envelope shape is that an SDK error parser reads it, and a body
/// that stops mid-string is worse for that parser than a generic one: it raises
/// a JSON decode error instead of surfacing the status.
fn truncatedEnvelope(family: Family) []const u8 {
    return switch (family) {
        .openai => "{\"error\":{\"message\":\"Request refused; the diagnostic was too long to return\",\"type\":\"invalid_request_error\",\"param\":null,\"code\":null}}",
        .anthropic => "{\"type\":\"error\",\"error\":{\"type\":\"invalid_request_error\",\"message\":\"Request refused; the diagnostic was too long to return\"}}",
    };
}

/// The envelope's writes, with one flag for "the buffer ran out" instead of a
/// `catch {}` per call. Every one of those was swallowing the only signal that
/// the body was half-written, and `Writer.fixed` fills the buffer before it
/// fails, so the result looked like JSON and was not.
const EnvelopeWriter = struct {
    w: *std.Io.Writer,
    over: bool = false,

    fn raw(self: *@This(), literal: []const u8) void {
        self.w.writeAll(literal) catch {
            self.over = true;
        };
    }

    fn jsonString(self: *@This(), value: []const u8) void {
        std.json.Stringify.value(value, .{}, self.w) catch {
            self.over = true;
        };
    }
};

fn writeEnvelope(ctx: Ctx, status: u16, code: ?[]const u8, message: []const u8) u16 {
    const family = familyOf(ctx.path, ctx.headers_raw);
    var buf: [1536]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    // `Writer.fixed` fills the buffer and *then* fails, so a swallowed error
    // here leaves valid-looking bytes that are not valid JSON. Every failure is
    // recorded and the whole body is replaced rather than shipped half-written:
    // the message reaching here is caller-controlled (`modelNotFoundMessage`
    // splices the requested model name, bounded only by the 24 MiB body cap),
    // and a 2000-character model name really did produce 1536 bytes of
    // `{"error":{"message":"Unknown model \"aaaa…` with no closing braces,
    // under a Content-Length that stated 1536.
    var env: EnvelopeWriter = .{ .w = &w };
    switch (family) {
        .openai => {
            env.raw("{\"error\":{\"message\":");
            env.jsonString(message);
            env.raw(",\"type\":\"invalid_request_error\",\"param\":null,\"code\":");
            if (code) |c| env.jsonString(c) else env.raw("null");
            env.raw("}}");
        },
        .anthropic => {
            env.raw("{\"type\":\"error\",\"error\":{\"type\":\"invalid_request_error\",\"message\":");
            env.jsonString(message);
            env.raw("}}");
        },
    }
    const body = if (env.over) truncatedEnvelope(family) else w.buffered();
    writeFixed(ctx, status, reasonPhrase(status), "application/json", body);
    return status;
}

fn methodNotAllowedBody(family: Family) []const u8 {
    return switch (family) {
        .openai => "{\"error\":{\"message\":\"Method not allowed\",\"type\":\"invalid_request_error\",\"code\":\"method_not_allowed\"}}",
        .anthropic => "{\"type\":\"error\",\"error\":{\"type\":\"invalid_request_error\",\"message\":\"Method not allowed\"}}",
    };
}

fn writeAllow(ctx: Ctx, status: u16, allow: []const u8) u16 {
    var hbuf: [512]u8 = undefined;
    const request_id = if (log.headerSafe(log.getContext())) log.getContext() else "";
    const body = methodNotAllowedBody(familyOf(ctx.path, ctx.headers_raw));
    const hdr = std.fmt.bufPrint(&hbuf, "HTTP/1.1 {d} Method Not Allowed\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nAllow: {s}\r\nX-Content-Type-Options: nosniff\r\nX-Request-ID: {s}\r\nConnection: close\r\n\r\n", .{
        status,
        body.len,
        allow,
        request_id,
    }) catch return status;
    raw_http.writeAllFd(ctx.stream.socket.handle, hdr);
    if (!isHeadMethod(ctx.method)) raw_http.writeAllFd(ctx.stream.socket.handle, body);
    return status;
}

/// RFC 9110 9.3.2: a HEAD response carries the headers the GET would send and
/// none of its content. `AGENTS.md` states it as an invariant -- every
/// body-writing responder guards HEAD -- and the proxy was the last holdout:
/// `handle` accepts HEAD on the models routes (`is_get` is GET *or* HEAD) and
/// every one of them went out through the two functions below, which wrote the
/// body unconditionally. Measured live, `HEAD /proxy/v1/models` returned 200
/// plus all 658 body bytes. Hardcoding `Connection: close` meant the stray
/// bytes died with the socket, which is the same mitigation `respond` was
/// carrying when its own version of this was fixed, and it was the bug there
/// too.
fn isHeadMethod(method: []const u8) bool {
    return std.mem.eql(u8, method, "HEAD");
}

fn writeFixed(ctx: Ctx, status: u16, reason: []const u8, content_type: []const u8, body: []const u8) void {
    var hbuf: [768]u8 = undefined;
    const request_id = if (log.headerSafe(log.getContext())) log.getContext() else "";
    const hdr = std.fmt.bufPrint(&hbuf, "HTTP/1.1 {d} {s}\r\nContent-Type: {s}\r\nContent-Length: {d}\r\nX-Content-Type-Options: nosniff\r\nX-Request-ID: {s}\r\nConnection: close\r\n\r\n", .{
        status,
        reason,
        content_type,
        body.len,
        request_id,
    }) catch return;
    raw_http.writeAllFd(ctx.stream.socket.handle, hdr);
    // `Content-Length` above still states what the GET would have sent: a HEAD
    // that lies about the length is no more useful than one that sends a body.
    if (!isHeadMethod(ctx.method)) raw_http.writeAllFd(ctx.stream.socket.handle, body);
}

fn writeStreamHead(stream: std.Io.net.Stream, status: u16, reason: []const u8, content_type: []const u8) void {
    var hbuf: [512]u8 = undefined;
    const request_id = if (log.headerSafe(log.getContext())) log.getContext() else "";
    const hdr = std.fmt.bufPrint(&hbuf, "HTTP/1.1 {d} {s}\r\nContent-Type: {s}\r\nX-Content-Type-Options: nosniff\r\nX-Request-ID: {s}\r\nConnection: close\r\n\r\n", .{
        status,
        reason,
        content_type,
        request_id,
    }) catch return;
    raw_http.writeAllFd(stream.socket.handle, hdr);
}

fn reasonPhrase(status: u16) []const u8 {
    return switch (status) {
        200 => "OK",
        201 => "Created",
        204 => "No Content",
        400 => "Bad Request",
        401 => "Unauthorized",
        403 => "Forbidden",
        404 => "Not Found",
        405 => "Method Not Allowed",
        413 => "Content Too Large",
        429 => "Too Many Requests",
        500 => "Internal Server Error",
        501 => "Not Implemented",
        502 => "Bad Gateway",
        503 => "Service Unavailable",
        504 => "Gateway Timeout",
        else => "OK",
    };
}

fn presentedToken(headers_raw: []const u8) ?[]const u8 {
    if (headerValue(headers_raw, "authorization")) |b| {
        const t = std.mem.trim(u8, b, " ");
        if (t.len >= 7 and std.ascii.eqlIgnoreCase(t[0..7], "bearer ")) {
            return std.mem.trim(u8, t[7..], " ");
        }
        return t;
    }
    if (headerValue(headers_raw, "x-api-key")) |k| return std.mem.trim(u8, k, " ");
    return null;
}

pub const headerValue = http.headerValue;

/// A caller-supplied correlation id, accepted only as a deliberately narrow,
/// single-line value because it is reflected into both logs and the response
/// headers.
pub fn correlationId(headers_raw: []const u8) ?[]const u8 {
    const value = headerValue(headers_raw, "x-request-id") orelse return null;
    if (value.len == 0 or value.len > 128) return null;
    for (value) |c| {
        if (!(std.ascii.isAlphanumeric(c) or c == '-' or c == '_' or c == '.' or c == ':')) return null;
    }
    return value;
}

fn isWebsocketUpgrade(headers_raw: []const u8) bool {
    const u = headerValue(headers_raw, "upgrade") orelse return false;
    return std.ascii.eqlIgnoreCase(u, "websocket");
}

fn wantsEventStream(headers_raw: []const u8, path: []const u8) bool {
    if (std.mem.endsWith(u8, path, "/events/stream")) return true;
    const ac = headerValue(headers_raw, "accept") orelse return false;
    return std.mem.find(u8, ac, "text/event-stream") != null;
}

fn parseMethod(s: []const u8) ?std.http.Method {
    if (std.mem.eql(u8, s, "GET")) return .GET;
    if (std.mem.eql(u8, s, "HEAD")) return .HEAD;
    if (std.mem.eql(u8, s, "POST")) return .POST;
    if (std.mem.eql(u8, s, "PUT")) return .PUT;
    if (std.mem.eql(u8, s, "DELETE")) return .DELETE;
    if (std.mem.eql(u8, s, "PATCH")) return .PATCH;
    if (std.mem.eql(u8, s, "OPTIONS")) return .OPTIONS;
    return null;
}

fn v1Rest(path: []const u8) []const u8 {
    if (std.mem.startsWith(u8, path, "/v1/")) return path[3..];
    if (std.mem.eql(u8, path, "/v1")) return "/";
    return path;
}

fn anthropicOnly(rest: []const u8) bool {
    return pathPrefix(rest, "/messages") or pathPrefix(rest, "/complete") or
        pathPrefix(rest, "/skills") or pathPrefix(rest, "/agents") or
        pathPrefix(rest, "/sessions") or pathPrefix(rest, "/environments");
}

fn sharedPath(rest: []const u8) bool {
    return pathPrefix(rest, "/models") or pathPrefix(rest, "/files");
}

fn pathPrefix(rest: []const u8, p: []const u8) bool {
    if (!std.mem.startsWith(u8, rest, p)) return false;
    if (rest.len == p.len) return true;
    const c = rest[p.len];
    return c == '/' or c == '?';
}

fn isModelsList(path: []const u8) bool {
    return std.mem.eql(u8, path, "/v1/models");
}

fn modelsId(path: []const u8) ?[]const u8 {
    const p = "/v1/models/";
    if (std.mem.startsWith(u8, path, p) and path.len > p.len) return path[p.len..];
    return null;
}

fn isChatCompletions(path: []const u8) bool {
    return std.mem.eql(u8, path, "/v1/chat/completions");
}

fn isMessagesCreate(path: []const u8) bool {
    return std.mem.eql(u8, path, "/v1/messages");
}

// ------------------------------------------------------------------- tests --

test "isProxyPath and stripProxyPrefix isolate /proxy/v1 on the shared socket" {
    try std.testing.expect(isProxyPath("/proxy/v1/models", .both));
    try std.testing.expect(isProxyPath("/proxy/v1", .both));
    try std.testing.expect(!isProxyPath("/v1/models", .both));
    try std.testing.expect(!isProxyPath("/api/run", .both));
    try std.testing.expect(!isProxyPath("/proxy/v1/models", .webui));
    try std.testing.expect(isProxyPath("/v1/chat/completions", .proxy));
    try std.testing.expect(!isProxyPath("/proxy/v1/models", .proxy));
    try std.testing.expectEqualStrings("/v1/models", stripProxyPrefix("/proxy/v1/models", .both));
    try std.testing.expectEqualStrings("/v1/models", stripProxyPrefix("/v1/models", .proxy));
}

test "familyOf uses path first and anthropic-version on shared routes" {
    try std.testing.expectEqual(Family.openai, familyOf("/v1/chat/completions", ""));
    try std.testing.expectEqual(Family.openai, familyOf("/v1/embeddings", ""));
    try std.testing.expectEqual(Family.openai, familyOf("/v1/responses", ""));
    try std.testing.expectEqual(Family.openai, familyOf("/v1/completions", ""));
    try std.testing.expectEqual(Family.openai, familyOf("/v1/audio/speech", ""));
    try std.testing.expectEqual(Family.anthropic, familyOf("/v1/messages", ""));
    try std.testing.expectEqual(Family.anthropic, familyOf("/v1/messages/count_tokens", ""));
    try std.testing.expectEqual(Family.anthropic, familyOf("/v1/messages/batches", ""));
    try std.testing.expectEqual(Family.anthropic, familyOf("/v1/complete", ""));
    try std.testing.expectEqual(Family.anthropic, familyOf("/v1/skills", ""));
    try std.testing.expectEqual(Family.openai, familyOf("/v1/completions", "anthropic-version: 2023-06-01\r\n"));
    try std.testing.expectEqual(Family.openai, familyOf("/v1/models", ""));
    try std.testing.expectEqual(Family.anthropic, familyOf("/v1/models", "GET / HTTP/1.1\r\nanthropic-version: 2023-06-01\r\n"));
    try std.testing.expectEqual(Family.openai, familyOf("/v1/files", ""));
    try std.testing.expectEqual(Family.anthropic, familyOf("/v1/files", "POST / HTTP/1.1\r\nanthropic-version: 2023-06-01\r\n"));
}

test "joinUpstream does not double /v1 on an OpenAI-style base" {
    const gpa = std.testing.allocator;
    const a = try joinUpstream(gpa, "https://api.openai.com/v1", "/v1/embeddings", "");
    defer gpa.free(a);
    try std.testing.expectEqualStrings("https://api.openai.com/v1/embeddings", a);
    const b = try joinUpstream(gpa, "https://api.anthropic.com", "/v1/messages/count_tokens", "beta=1");
    defer gpa.free(b);
    try std.testing.expectEqualStrings("https://api.anthropic.com/v1/messages/count_tokens?beta=1", b);
    const c = try joinUpstream(gpa, "https://api.openai.com/v1/", "/v1/chat/completions", "");
    defer gpa.free(c);
    try std.testing.expectEqualStrings("https://api.openai.com/v1/chat/completions", c);
}

test "lookup unique wire id, composite, alias, protocol mismatch" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var cfg = config.Config{};
    try cfg.providers.put(arena, "kimi-k3", try config.Provider.single(arena, "kimi-k3", "http://x/v1", .openai_compat, "kimi-k3", .{}));
    try cfg.providers.put(arena, "anthropic", try config.Provider.single(arena, "anthropic", "https://api.anthropic.com", .anthropic, "claude-sonnet-4-20250514", .{ .display = "Claude Sonnet 4" }));
    try cfg.serve.proxy_aliases.map.put(arena, "claude-4-sonnet", "anthropic/claude-sonnet-4-20250514");

    const a = try lookup(&cfg, .openai, "kimi-k3");
    try std.testing.expectEqualStrings("kimi-k3", a.wire_id);
    try std.testing.expect(!a.splice);
    try std.testing.expectEqualStrings("kimi-k3", a.provider.name);

    const b = try lookup(&cfg, .openai, "kimi-k3/kimi-k3");
    try std.testing.expectEqualStrings("kimi-k3", b.wire_id);
    try std.testing.expect(b.splice);

    const c = try lookup(&cfg, .anthropic, "claude-4-sonnet");
    try std.testing.expectEqualStrings("claude-sonnet-4-20250514", c.wire_id);
    try std.testing.expect(c.splice);

    const unified = try lookup(&cfg, null, "anthropic/claude-sonnet-4-20250514");
    try std.testing.expectEqualStrings("claude-sonnet-4-20250514", unified.wire_id);
    try std.testing.expectEqual(config.ProviderKind.anthropic, unified.provider.kind);

    try std.testing.expectError(error.ProtocolMismatch, lookup(&cfg, .openai, "anthropic/claude-sonnet-4-20250514"));
    try std.testing.expectError(error.ModelNotFound, lookup(&cfg, .openai, "nope"));

    try cfg.serve.proxy_aliases.map.put(arena, "sonnet", "kimi-k3/kimi-k3");
    const mapped = try lookup(&cfg, null, "claude-3-5-sonnet-20241022");
    try std.testing.expectEqualStrings("kimi-k3", mapped.wire_id);
    try std.testing.expectEqualStrings("kimi-k3", mapped.provider.name);
}

test "modelNotFoundMessage names the requested model and the known aliases" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var cfg = config.Config{};
    try cfg.serve.proxy_aliases.map.put(arena, "sonnet", "kimi-k3/kimi-k3");
    try cfg.serve.proxy_aliases.map.put(arena, "haiku", "kimi-k3/kimi-k3");
    const msg = modelNotFoundMessage(arena, "claude-3-5-sonnet-x", &cfg);
    try std.testing.expect(std.mem.find(u8, msg, "claude-3-5-sonnet-x") != null);
    try std.testing.expect(std.mem.find(u8, msg, "sonnet") != null);
    try std.testing.expect(std.mem.find(u8, msg, "haiku") != null);

    var bare = config.Config{};
    const none = modelNotFoundMessage(arena, "nope", &bare);
    try std.testing.expect(std.mem.find(u8, none, "nope") != null);
    try std.testing.expect(std.mem.find(u8, none, "(none configured)") != null);
}

test "lookup reports ambiguous when a bare wire id is configured twice" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var cfg = config.Config{};
    try cfg.providers.put(arena, "kimi-k3-a", try config.Provider.single(arena, "kimi-k3-a", "http://x1/v1", .openai_compat, "kimi-k3", .{}));
    try cfg.providers.put(arena, "kimi-k3-b", try config.Provider.single(arena, "kimi-k3-b", "http://x2/v1", .openai_compat, "kimi-k3", .{}));

    try std.testing.expectError(error.AmbiguousProvider, lookup(&cfg, .openai, "kimi-k3"));
}

test "lookup splices a local alias to its wire SKU" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var cfg = config.Config{};
    var xai = try config.Provider.single(arena, "xai", "https://api.x.ai/v1", .openai_compat, "grok4.6-coding", .{ .id = "grok-4.6" });
    try xai.models.put(arena, "grok4.6-general", .{ .id = "grok-4.6", .temperature = 0.7 });
    try cfg.providers.put(arena, "xai", xai);

    const a = try lookup(&cfg, .openai, "grok4.6-coding");
    try std.testing.expectEqualStrings("grok-4.6", a.wire_id);
    try std.testing.expect(a.splice);
    try std.testing.expectEqualStrings("grok4.6-coding", a.provider.activeModelName());

    const b = try lookup(&cfg, .openai, "xai/grok4.6-general");
    try std.testing.expectEqualStrings("grok-4.6", b.wire_id);
    try std.testing.expect(b.splice);
    try std.testing.expectEqualStrings("grok4.6-general", b.provider.activeModelName());
    try std.testing.expectEqual(@as(f64, 0.7), b.provider.activeModel().temperature.?);
}

test "lookup does not mutate cfg.providers" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var cfg = config.Config{};
    var p = try config.Provider.single(arena, "vertex", "https://example", .vertex_anthropic, "claude-opus-4-6", .{});
    try p.models.put(arena, "claude-sonnet-4", .{});
    try cfg.providers.put(arena, "vertex", p);

    const r = try lookup(&cfg, .anthropic, "claude-sonnet-4");
    try std.testing.expectEqualStrings("claude-sonnet-4", r.provider.default_model);
    try std.testing.expectEqualStrings("claude-opus-4-6", cfg.providers.getPtr("vertex").?.default_model);
}

test "spliceModel rewrites only the top-level model string" {
    const gpa = std.testing.allocator;
    const body = "{\"model\":\"kimi-k3/kimi-k3\",\"tools\":[{\"x\":1}],\"extra\":true}";
    const out = try spliceModel(gpa, body, "kimi-k3");
    defer gpa.free(out);
    try std.testing.expectEqualStrings("{\"model\":\"kimi-k3\",\"tools\":[{\"x\":1}],\"extra\":true}", out);
    const same = try spliceModel(gpa, "{\"model\":\"kimi-k3\"}", "kimi-k3");
    defer gpa.free(same);
    try std.testing.expectEqualStrings("{\"model\":\"kimi-k3\"}", same);
}

test "proxy policy is on the vtable, not a kind switch" {
    try std.testing.expect(providers.forKind(.openai_compat).proxy.vtable_chat);
    try std.testing.expect(providers.forKind(.azure_openai).proxy.vtable_chat);
    try std.testing.expect(providers.forKind(.anthropic).proxy.overlay_anthropic);
    try std.testing.expect(providers.forKind(.vertex_anthropic).proxy.vertex_body);
    try std.testing.expect(providers.forKind(.vertex).proxy.rewrite_vertex_body);
    try std.testing.expect(!providers.forKind(.gemini).proxy.enabled);
    // A Responses-API vtable has no chat-completions or messages counterpart
    // for the proxy to transcode to, so it must not inherit "speaks".
    try std.testing.expect(!providers.forKind(.codex).proxy.enabled);
    try std.testing.expect(!providers.forKind(.codex).proxy.speaks);
    try std.testing.expect(!speaks(.codex, .openai));
    try std.testing.expect(!speaks(.gemini, .openai));
    try std.testing.expect(!speaks(.vertex, .anthropic));
    try std.testing.expect(speaks(.openai_compat, .openai));
    try std.testing.expect(speaks(.vertex_anthropic, .anthropic));
    try std.testing.expectEqual(Family.anthropic, upstreamFamily(.vertex));
    try std.testing.expectEqual(Family.openai, upstreamFamily(.gemini));
}

test "the model-refusal rule is the vtable's, and only Vertex answers it" {
    const refuse_vertex = providers.forKind(.vertex).proxy.refuses_model;
    try std.testing.expect(refuse_vertex != null);
    // A Claude id rides the Anthropic publisher and is served; a Gemini one
    // is not, and the vtable carries the sentence rather than the host.
    try std.testing.expect(refuse_vertex.?("claude-opus-4-6") == null);
    try std.testing.expectEqualStrings(
        "Vertex Gemini is not available on the OpenAI/Anthropic proxy",
        refuse_vertex.?("gemini-2.5-flash").?,
    );
    // Every other kind states no rule, so nothing is refused by accident.
    try std.testing.expect(providers.forKind(.openai_compat).proxy.refuses_model == null);
    try std.testing.expect(providers.forKind(.anthropic).proxy.refuses_model == null);
}

test "authorize accepts Bearer and x-api-key" {
    try std.testing.expectEqual(AuthResult.ok, authorize("GET /\r\nAuthorization: Bearer secret\r\n", "secret"));
    try std.testing.expectEqual(AuthResult.ok, authorize("GET /\r\nx-api-key: secret\r\n", "secret"));
    try std.testing.expectEqual(AuthResult.mismatch, authorize("GET /\r\nAuthorization: Bearer nope\r\n", "secret"));
    try std.testing.expectEqual(AuthResult.missing, authorize("GET /\r\nHost: x\r\n", "secret"));
}

test "complete is Anthropic; completions is OpenAI" {
    try std.testing.expectEqual(Family.anthropic, familyOf("/v1/complete", ""));
    try std.testing.expectEqual(Family.openai, familyOf("/v1/completions", ""));
}

test "upstreamUrl keeps embeddings, count_tokens, and files off the chat path" {
    const gpa = std.testing.allocator;
    const openai_impl = providers.forKind(.openai_compat);
    var openai = config.Provider{ .name = "o", .base_url = "https://api.openai.com/v1", .default_model = "m" };
    const emb = try upstreamUrl(gpa, &openai, openai_impl, "/v1/embeddings", "", false, false);
    defer gpa.free(emb);
    try std.testing.expectEqualStrings("https://api.openai.com/v1/embeddings", emb);
    const files = try upstreamUrl(gpa, &openai, openai_impl, "/v1/files", "limit=10", false, false);
    defer gpa.free(files);
    try std.testing.expectEqualStrings("https://api.openai.com/v1/files?limit=10", files);
    const resp = try upstreamUrl(gpa, &openai, openai_impl, "/v1/responses", "", false, false);
    defer gpa.free(resp);
    try std.testing.expectEqualStrings("https://api.openai.com/v1/responses", resp);

    const anth_impl = providers.forKind(.anthropic);
    var anth = config.Provider{ .name = "a", .base_url = "https://api.anthropic.com", .kind = .anthropic, .default_model = "c" };
    const count = try upstreamUrl(gpa, &anth, anth_impl, "/v1/messages/count_tokens", "", false, false);
    defer gpa.free(count);
    try std.testing.expectEqualStrings("https://api.anthropic.com/v1/messages/count_tokens", count);
    const batches = try upstreamUrl(gpa, &anth, anth_impl, "/v1/messages/batches", "", false, false);
    defer gpa.free(batches);
    try std.testing.expectEqualStrings("https://api.anthropic.com/v1/messages/batches", batches);
    const msgs = try upstreamUrl(gpa, &anth, anth_impl, "/v1/messages", "", false, false);
    defer gpa.free(msgs);
    try std.testing.expectEqualStrings("https://api.anthropic.com/v1/messages", msgs);
}

test "sseFrameEnd finds both LF and CRLF frame separators" {
    try std.testing.expectEqual(@as(?usize, 0), sseFrameEnd("\n\nrest"));
    try std.testing.expectEqual(@as(?usize, 0), sseFrameEnd("\r\n\r\nrest"));
    try std.testing.expectEqual(@as(?usize, 3), sseFrameEnd("abc\n\nrest"));
    try std.testing.expectEqual(@as(?usize, 3), sseFrameEnd("abc\r\n\r\nrest"));
    try std.testing.expect(sseFrameEnd("abc\r\n") == null);
}

test "correlation ids are safe for logs and response headers" {
    try std.testing.expectEqualStrings("edge-17:abc", correlationId("GET / HTTP/1.1\r\nX-Request-ID: edge-17:abc\r\n").?);
    try std.testing.expect(correlationId("GET / HTTP/1.1\r\nX-Request-ID: bad value\r\n") == null);
    try std.testing.expect(correlationId("GET / HTTP/1.1\r\nX-Request-ID: bad\rvalue\r\n") == null);
}

test "405 method-not-allowed body follows the request family" {
    try std.testing.expectEqualStrings(
        "{\"error\":{\"message\":\"Method not allowed\",\"type\":\"invalid_request_error\",\"code\":\"method_not_allowed\"}}",
        methodNotAllowedBody(.openai),
    );
    try std.testing.expectEqualStrings(
        "{\"type\":\"error\",\"error\":{\"type\":\"invalid_request_error\",\"message\":\"Method not allowed\"}}",
        methodNotAllowedBody(.anthropic),
    );
}

test "standalone request metrics count RED signals with bounded buckets" {
    recordRequestMetrics(200, 5);
    recordRequestMetrics(200, 500);
    recordRequestMetrics(404, 1);
    recordRequestMetrics(502, 120_000);
    var buf: [512]u8 = undefined;
    recordReadError();
    recordReadError();
    recordAcceptError();
    recordSaturated();
    const body = snapshotRequestMetrics(&buf, 3, 64) orelse return error.NoBody;
    try std.testing.expect(std.mem.find(u8, body, "\"requests_total\":4") != null);
    try std.testing.expect(std.mem.find(u8, body, "\"errors_total\":1") != null);
    try std.testing.expect(std.mem.find(u8, body, "\"client_errors_total\":1") != null);
    try std.testing.expect(std.mem.find(u8, body, "\"read_errors_total\":2") != null);
    try std.testing.expect(std.mem.find(u8, body, "\"accept_errors_total\":1") != null);
    try std.testing.expect(std.mem.find(u8, body, "\"saturated_total\":1") != null);
    try std.testing.expect(std.mem.find(u8, body, "\"in_flight\":3") != null);
    try std.testing.expect(std.mem.find(u8, body, "\"connection_limit\":64") != null);
    try std.testing.expect(std.mem.find(u8, body, "\"le_10\":2") != null);
    try std.testing.expect(std.mem.find(u8, body, "\"le_100\":2") != null);
    try std.testing.expect(std.mem.find(u8, body, "\"le_1000\":3") != null);
    try std.testing.expect(std.mem.find(u8, body, "\"le_10000\":3") != null);
    try std.testing.expect(std.mem.find(u8, body, "\"latency_ms_sum\":120506") != null);
}

test "requestLogLevel mirrors the full server's completion levels" {
    try std.testing.expectEqual(@as(?log.Level, null), requestLogLevel(200));
    try std.testing.expectEqual(@as(?log.Level, .warn), requestLogLevel(401));
    try std.testing.expectEqual(@as(?log.Level, .warn), requestLogLevel(404));
    try std.testing.expectEqual(@as(?log.Level, .error_), requestLogLevel(500));
    try std.testing.expectEqual(@as(?log.Level, .error_), requestLogLevel(0));
}

test "usageFromValue saturates sums instead of wrapping huge upstream counts" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // Each field is within u32, but the sums are not: a misbehaving upstream
    // reporting 3G input + 2G cached must not wrap to a small total in the
    // stored stats (or panic the request handler in a Debug build).
    const body = "{\"usage\":{\"input_tokens\":3000000000,\"cache_read_input_tokens\":2000000000,\"output_tokens\":1000000000}}";
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, body, .{});
    const u = (usageFromValue(parsed.object.get("usage").?)).?;
    try std.testing.expectEqual(@as(u32, std.math.maxInt(u32)), u.prompt_tokens);
    try std.testing.expectEqual(@as(u32, 3_000_000_000), u.prompt_cache_miss_tokens);
    try std.testing.expectEqual(@as(u32, 1_000_000_000), u.completion_tokens);
    try std.testing.expectEqual(@as(u32, std.math.maxInt(u32)), u.total_tokens);
    // Normal values are unchanged by the saturating arithmetic.
    const plain_body = "{\"usage\":{\"input_tokens\":100,\"cache_read_input_tokens\":20,\"cache_creation_input_tokens\":5,\"output_tokens\":30}}";
    const plain_parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, plain_body, .{});
    const p = (usageFromValue(plain_parsed.object.get("usage").?)).?;
    try std.testing.expectEqual(@as(u32, 125), p.prompt_tokens);
    try std.testing.expectEqual(@as(u32, 105), p.prompt_cache_miss_tokens);
    try std.testing.expectEqual(@as(u32, 155), p.total_tokens);
}

test "models list and get are scoped to the route family" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var cfg = config.Config{};
    try cfg.providers.put(arena, "kimi-k3", try config.Provider.single(arena, "kimi-k3", "http://x/v1", .openai_compat, "kimi-k3", .{}));
    try cfg.providers.put(arena, "anthropic", try config.Provider.single(arena, "anthropic", "https://api.anthropic.com", .anthropic, "claude-sonnet-4-20250514", .{ .display = "Claude Sonnet 4" }));

    var out: std.Io.Writer.Allocating = .init(arena);
    var s = std.json.Stringify{ .writer = &out.writer };
    try collectModels(&cfg, .openai, arena, &s);
    try std.testing.expect(std.mem.find(u8, out.written(), "kimi-k3") != null);
    try std.testing.expect(std.mem.find(u8, out.written(), "claude-sonnet-4-20250514") == null);

    try std.testing.expect(findAdvertised(&cfg, .openai, arena, "kimi-k3") != null);
    try std.testing.expect(findAdvertised(&cfg, .anthropic, arena, "claude-sonnet-4-20250514") != null);
    try std.testing.expect(findAdvertised(&cfg, .openai, arena, "claude-sonnet-4-20250514") == null);
    try std.testing.expect(findAdvertised(&cfg, .anthropic, arena, "kimi-k3") == null);
}

/// A connected stream socket pair standing in for one proxy connection: index 0
/// is the responder's end, index 1 reads back what it wrote. The proxy answers
/// straight onto the fd, so "what came out" is only observable this way; the
/// same shape `cli.zig` uses for `respond`.
fn testProxySocketPair() ![2]std.posix.fd_t {
    var pair: [2]std.posix.fd_t = undefined;
    if (std.c.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM, 0, &pair) != 0) return error.NoSocketPair;
    return pair;
}

/// Runs `writeEnvelope` over a socket pair and returns everything it wrote.
/// `buf` is the caller's, so the slice outlives this frame.
fn envelopeCapture(buf: []u8, method: []const u8, path: []const u8, status: u16, code: ?[]const u8, message: []const u8) ![]const u8 {
    const pair = try testProxySocketPair();
    defer _ = std.c.close(pair[1]);
    _ = writeEnvelope(.{
        .io = undefined,
        .gpa = undefined,
        .cfg = undefined,
        .environ_map = undefined,
        .method = method,
        .path = path,
        .query = "",
        .headers_raw = "",
        .body = "",
        .stream = .{ .socket = .{ .handle = pair[0], .address = undefined } },
    }, status, code, message);
    // Close the writing half so the read sees EOF rather than blocking: the
    // question is what came out, not how long a peer would wait for it.
    _ = std.c.close(pair[0]);
    var used: usize = 0;
    while (used < buf.len) {
        const n = std.c.read(pair[1], buf[used..].ptr, buf.len - used);
        if (n <= 0) break;
        used += @intCast(n);
    }
    return buf[0..used];
}

fn bodyOf(response: []const u8) ![]const u8 {
    const sep = std.mem.find(u8, response, "\r\n\r\n") orelse return error.NoHeaderTerminator;
    return response[sep + 4 ..];
}

test "a proxy HEAD carries the headers and none of the body" {
    // RFC 9110 9.3.2 and AGENTS.md's invariant. `handle` accepts HEAD on the
    // models routes, and every proxy response went out through writeFixed,
    // which wrote the body unconditionally: measured live,
    // `HEAD /proxy/v1/models` returned 200 and all 658 body bytes.
    var head_buf: [2048]u8 = undefined;
    const head_out = try envelopeCapture(&head_buf, "HEAD", "/v1/models", 404, "model_not_found", "No such model");
    const head_body = try bodyOf(head_out);
    try std.testing.expectEqual(@as(usize, 0), head_body.len);
    // The declared length still says what the GET would have sent.
    try std.testing.expect(std.mem.find(u8, head_out, "Content-Length: 0\r\n") == null);

    // Control: the same call as a GET still writes the whole body.
    var get_buf: [2048]u8 = undefined;
    const get_out = try envelopeCapture(&get_buf, "GET", "/v1/models", 404, "model_not_found", "No such model");
    const get_body = try bodyOf(get_out);
    try std.testing.expect(get_body.len > 0);
    try std.testing.expect(std.mem.find(u8, get_body, "No such model") != null);
    // Both declare the same length: only the body differs.
    const head_len = std.mem.find(u8, head_out, "Content-Length:").?;
    const get_len = std.mem.find(u8, get_out, "Content-Length:").?;
    try std.testing.expectEqualStrings(
        head_out[head_len .. std.mem.find(u8, head_out[head_len..], "\r\n").? + head_len],
        get_out[get_len .. std.mem.find(u8, get_out[get_len..], "\r\n").? + get_len],
    );
}

test "an over-long diagnostic answers valid JSON instead of a half-written one" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // The message the caller controls. A 2000-character model name filled the
    // envelope's fixed 1536-byte buffer and every writer's error was swallowed,
    // so the reply was `{"error":{"message":"Unknown model \"aaaa…` with no
    // closing braces, under a Content-Length that agreed with it.
    const huge = try arena.alloc(u8, 4000);
    @memset(huge, 'a');
    var buf: [4096]u8 = undefined;
    const out = try envelopeCapture(&buf, "GET", "/v1/chat/completions", 404, "model_not_found", huge);
    const body = try bodyOf(out);
    const parsed = std.json.parseFromSlice(std.json.Value, arena, body, .{}) catch |err| {
        std.debug.print("envelope body is not JSON ({s}): {s}\n", .{ @errorName(err), body });
        return error.EnvelopeNotJson;
    };
    defer parsed.deinit();
    try std.testing.expect(parsed.value.object.get("error") != null);

    // And the message that reaches it is bounded in the first place, so the
    // fallback above stays a backstop rather than the normal answer.
    var cfg = config.Config{};
    const msg = modelNotFoundMessage(arena, huge, &cfg);
    try std.testing.expect(msg.len < 1024);
    try std.testing.expect(std.mem.find(u8, msg, "…") != null);
    var normal_buf: [2048]u8 = undefined;
    const normal = try envelopeCapture(&normal_buf, "GET", "/v1/chat/completions", 404, "model_not_found", msg);
    const normal_body = try bodyOf(normal);
    const normal_parsed = try std.json.parseFromSlice(std.json.Value, arena, normal_body, .{});
    defer normal_parsed.deinit();
    // The useful diagnostic survived: this is not the generic fallback.
    try std.testing.expect(std.mem.find(u8, normal_body, "known aliases") != null);
}

test "the alias list is bounded before the append, not after" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var cfg = config.Config{};
    // The old check ran after the append, so the real bound was the cap plus
    // one whole key: a single long alias could carry the list past it.
    var name_buf: [64]u8 = undefined;
    var i: usize = 0;
    while (i < 40) : (i += 1) {
        const key = try arena.dupe(u8, try std.fmt.bufPrint(&name_buf, "alias-number-{d}-with-a-long-name", .{i}));
        try cfg.serve.proxy_aliases.map.put(arena, key, "kimi-k3");
    }
    const list = aliasList(arena, &cfg);
    try std.testing.expect(list.len <= alias_list_cap + 4);
    try std.testing.expect(std.mem.find(u8, list, "…") != null);

    // No aliases at all still reads as a sentence rather than an empty gap.
    var empty = config.Config{};
    try std.testing.expectEqualStrings("(none configured)", aliasList(arena, &empty));
}

test "clampUtf8 never cuts a codepoint in half" {
    // A truncated codepoint is invalid UTF-8, which makes the JSON encoder fail
    // and costs the whole message to save a byte of it.
    try std.testing.expectEqualStrings("ab", clampUtf8("ab", 8));
    // "é" is two bytes: a cap of 3 must stop at 2, not split it.
    try std.testing.expectEqualStrings("a", clampUtf8("aé", 2));
    try std.testing.expectEqualStrings("aé", clampUtf8("aéb", 3));
    // Three-byte codepoint, cap landing inside it.
    try std.testing.expectEqualStrings("a", clampUtf8("a…b", 2));
    try std.testing.expectEqualStrings("a", clampUtf8("a…b", 3));
    try std.testing.expectEqualStrings("a…", clampUtf8("a…b", 4));
}

test "tokenInEffect is true only when the named variable is present and non-empty" {
    // The two spellings of "the proxy is not token-protected" — no
    // proxy_token_env at all, or one set to a variable that is absent or empty
    // — must both read as false, so the startup warning fires for both.

    // No proxy_token_env: never protected.
    var no_token = config.Config{};
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    try env.put("SOME_TOKEN", "value");
    try std.testing.expect(!tokenInEffect(&no_token.serve, &env));

    // proxy_token_env set, but the variable is absent: not protected (the
    // request-site guard is skipped), so this is the silent case the warning
    // must catch.
    var unset = config.Config{};
    unset.serve.proxy_token_env = "PROXY_TOKEN";
    try std.testing.expect(!tokenInEffect(&unset.serve, &env));

    // proxy_token_env set and the variable present and non-empty: protected.
    var set = config.Config{};
    set.serve.proxy_token_env = "SOME_TOKEN";
    try std.testing.expect(tokenInEffect(&set.serve, &env));

    // proxy_token_env set and the variable present but empty: not protected.
    var empty = config.Config{};
    empty.serve.proxy_token_env = "EMPTY_TOKEN";
    try env.put("EMPTY_TOKEN", "");
    try std.testing.expect(!tokenInEffect(&empty.serve, &env));
}

test "an empty proxy token variable resolves to no token, not the empty token" {
    // `.env.example` ships `CLANKER_PROXY_TOKEN=` as a placeholder, so a
    // present-but-empty variable is the shape an operator actually has. The
    // request site must take it from the same resolver the warning reads, and
    // must not hand "" to `authorize`: that rejected every request, including
    // ones with no token at all, while the warning said the proxy was serving
    // unauthenticated.
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    try env.put("PROXY_TOKEN", "");

    var empty = config.Config{};
    empty.serve.proxy_token_env = "PROXY_TOKEN";
    try std.testing.expectEqual(@as(?[]const u8, null), token(&empty.serve, &env));

    var unset = config.Config{};
    unset.serve.proxy_token_env = "ABSENT_TOKEN";
    try std.testing.expectEqual(@as(?[]const u8, null), token(&unset.serve, &env));

    var no_env = config.Config{};
    try env.put("PROXY_TOKEN", "s3cret");
    // No proxy_token_env: the variable being set is irrelevant, there is no
    // name to read it through.
    try std.testing.expectEqual(@as(?[]const u8, null), token(&no_env.serve, &env));
    try std.testing.expectEqualStrings("s3cret", token(&empty.serve, &env).?);

    // The empty name is a config mistake, not a lookup of "".
    var blank_name = config.Config{};
    blank_name.serve.proxy_token_env = "";
    try std.testing.expectEqual(@as(?[]const u8, null), token(&blank_name.serve, &env));
}
