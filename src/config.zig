//! Configuration loading: `config.toml` (committed example) merged with
//! `config.local.toml` (gitignored, user-specific). API keys are never stored
//! here, providers reference an environment variable by name instead.
//!
//! Providers and their models are declared separately: `[providers.<name>]`
//! holds connection settings (kind, base_url, api_key_env), and a top-level
//! `[models."<provider>/<model>"]` table (keyed by that composite id, each
//! entry naming its own `provider`) holds the model settings, inspired by
//! Kimi Code's config.toml shape. `distributeModels` files each entry into
//! its provider's `Provider.models` map at load time, so everything below
//! that point (`Provider.activeModel()`, `resolveProvider`, `merge`, and
//! every caller across the LLM client/agent loop) still sees the same
//! per-provider model map it always has, only the on-disk shape changed.

const std = @import("std");
const json = std.json;
const log = @import("util/log.zig");
const toml_bridge = @import("util/toml_bridge.zig");
const atomic_write = @import("util/atomic_write.zig");
const utf8 = @import("util/utf8.zig");
const env_names = @import("util/env_name.zig");
const models_dev = @import("llm/models_dev.zig");
const llm_registry = @import("llm/registry.zig");
const acp_vendor = @import("acp/vendor.zig");
const test_env = @import("util/test_env.zig");

/// A schema failure is reported before it reaches the command dispatcher.
/// Keeping the original TOML source here is intentional: the intermediate
/// JSON value tree has no spans, while the operator needs the line they wrote.
threadlocal var diagnostic_source: ?DiagnosticSource = null;
threadlocal var diagnostic_scope: []const u8 = "";
threadlocal var diagnostic_emitted: bool = false;
threadlocal var diagnostics_suppressed: bool = false;
threadlocal var last_load_diagnostic: bool = false;

/// The one sink for every operator-facing diagnostic this module prints, so
/// `loadQuiet`'s suppression flag means what its name says: the speculative
/// startup dotenv probe prints nothing and the command's own load prints each
/// error once. A direct `log.log` here bypasses the flag, and an invalid
/// config reports twice.
fn cfgLog(level: log.Level, comptime fmt: []const u8, args: anytype) void {
    if (diagnostics_suppressed) return;
    log.log(level, fmt, args);
}

const DiagnosticSource = struct {
    file_name: []const u8,
    raw: []const u8,
};

/// The named profile overlay requested on the command line (`--profile
/// <name>`), set once at startup before any command runs. Every later
/// `Config.load`/`loadQuiet` in this process applies it; without this only
/// the caller that passed the name explicitly saw the overlay and the rest
/// of the run silently read base+local only, so `clanker --dump-config
/// --profile p` and `clanker run --profile p` described two different
/// configs on one invocation.
///
/// Process-global, deliberately *not* threadlocal like the diagnostic state
/// above: a spawned thread got a fresh null and reverted to base+local. That
/// made `clanker serve --profile p`'s `ConfigWatch` thread validate a stack
/// the process is not running, so every config edit either logged "config
/// changed but does not load ... keeping the last known good config" against
/// a process that was fine, or green-lit a restart into a config that cannot
/// boot. Written once on the main thread before any command runs and read
/// everywhere after, so the unsynchronized access is a publish, not a race.
var overlay_profile: ?[]const u8 = null;

/// Names the profile every subsequent load overlays between the local file
/// and the struct defaults. An explicit `loadWithProfile` argument still
/// wins over this.
pub fn setProfileOverlay(name: ?[]const u8) void {
    overlay_profile = name;
}

/// The armed overlay name, for a caller that has to carry `--profile` across
/// a process boundary rather than load with it: `buildServeArgvTail` repeats
/// it on the hot-reload re-exec, which otherwise drops back to base+local.
pub fn profileOverlay() ?[]const u8 {
    return overlay_profile;
}

/// Comma-separated accepted `kind` spellings for the diagnostic that tells a
/// config which values this binary takes. Derived from the enum at comptime,
/// so a new arm cannot leave the message stale.
fn enumSpellingList(comptime T: type, comptime quote: bool) []const u8 {
    comptime {
        var out: []const u8 = "";
        for (std.meta.fieldNames(T), 0..) |name, i| {
            if (i > 0) out = out ++ ", ";
            out = out ++ (if (quote) "\"" ++ name ++ "\"" else name);
        }
        return out;
    }
}

/// The wire format a provider speaks. One tag per entry in the
/// `src/llm/registry.zig` registry; the tag *is* the `kind = "..."` spelling,
/// so adding a provider means adding a tag here and a row there, and nothing
/// else in this file.
pub const ProviderKind = enum {
    openai_compat,
    anthropic,
    /// Anthropic models served through Google Vertex AI: same message format,
    /// but the model lives in the URL and auth is a GCP bearer token.
    vertex_anthropic,
    /// Google Vertex AI. Gemini generateContent by default; a Claude model
    /// id uses the Anthropic Vertex wire instead. Same GCP auth as
    /// `vertex_anthropic`.
    vertex,
    /// Azure OpenAI chat completions: same body as openai_compat, but the
    /// deployment is in the URL and the key rides `api-key`.
    azure_openai,
    /// Google Gemini generateContent (AI Studio).
    gemini,
    /// OpenAI Responses API through a ChatGPT/Codex OAuth grant or API key.
    codex,
    /// xAI Responses API through native OAuth or API key.
    grok,
    /// Anthropic Messages API through native Claude OAuth or API key.
    claude,

    pub fn fromStr(s: []const u8) ?ProviderKind {
        return std.meta.stringToEnum(ProviderKind, s);
    }

    /// Every accepted `kind` spelling, comma-separated, for the diagnostic
    /// when a config names one this binary does not know (commonly a stale
    /// binary reading a config written for a newer one).
    pub const known_names: []const u8 = enumSpellingList(ProviderKind, false);
};

/// Reasoning effort for models that expose it on the OpenAI-compatible wire
/// (`/v1/chat/completions`): Ollama, DeepSeek, OpenAI, OpenRouter, ... Sent as
/// the `reasoning_effort` request field. `null` (unconfigured) omits the field
/// entirely; `none` explicitly disables reasoning on providers that accept it.
pub const ReasoningEffort = enum {
    none,
    low,
    medium,
    high,
    max,

    pub fn fromStr(s: []const u8) ?ReasoningEffort {
        return std.meta.stringToEnum(ReasoningEffort, s);
    }
};

/// How tool definitions are encoded on the wire. Most OpenAI-compatible
/// endpoints take the standard `tools` array; a few reject it outright, and
/// `none` keeps the request clean for those (the agent then runs without
/// tool calling on that model).
pub const ToolSchema = enum {
    openai,
    none,

    pub fn fromStr(s: []const u8) ?ToolSchema {
        return std.meta.stringToEnum(ToolSchema, s);
    }
};

/// How the reasoning knob is encoded on the wire. `reasoning_effort` is the
/// flat OpenAI field (the OpenAI-compatible wire's default); `reasoning`
/// nests it OpenRouter style (`"reasoning":{"effort":...}`); `thinking` sends
/// the GLM/Zhipu toggle (`"thinking":{"type":"enabled"}`);
/// `anthropic_thinking` is the Anthropic Messages shape,
/// `"thinking":{"type":"adaptive"}` with the level in
/// `"output_config":{"effort":...}`; `none` omits every reasoning field for
/// endpoints that 400 on unknown keys.
///
/// There is no single default: which shape an endpoint accepts is a property
/// of the wire, so the provider codec supplies the bottom of the chain via
/// `thinkingSchemaOr`. One shared default is what put OpenAI's flat field on
/// `POST /v1/messages`
/// ([bug](../docs/reports/bugs/2026-08-23-anthropic-wire-gets-openai-reasoning-effort.md)).
pub const ThinkingSchema = enum {
    reasoning_effort,
    reasoning,
    thinking,
    anthropic_thinking,
    none,

    pub fn fromStr(s: []const u8) ?ThinkingSchema {
        return std.meta.stringToEnum(ThinkingSchema, s);
    }

    /// Every accepted spelling, comma-separated, for the load diagnostic when
    /// a config names one this binary does not know. Derived from the enum so
    /// a new arm cannot leave the message stale.
    pub const known_names: []const u8 = enumSpellingList(ThinkingSchema, true);
};

/// How reasoning is read OUT of a response. The request side is
/// `ThinkingSchema`; this is the parse side, because the same model can
/// differ by host: the DeepSeek API returns a `reasoning_content` field
/// while a local vLLM serving the same weights inlines `<think>...</think>`
/// into the content.
pub const ReasoningFormat = enum {
    /// The provider's native reasoning field, as parsed today.
    auto,
    /// Extract a leading `<think>...</think>` block from the content into
    /// the response's reasoning; the content keeps only what follows.
    think_tag,
    /// Discard reasoning entirely.
    none,

    pub fn fromStr(s: []const u8) ?ReasoningFormat {
        return std.meta.stringToEnum(ReasoningFormat, s);
    }
};

/// How a provider's credential is acquired, a separate axis from the wire
/// kind, because one wire format can accept several (docs/adrs/0005). Left
/// unset, each kind auto-detects from the credential's shape where the two
/// are distinguishable, which is what keeps Anthropic zero-config.
pub const AuthStrategy = enum {
    /// Read `api_key_env` and present it the way the wire kind wants.
    api_key,
    /// A pasted OAuth access token (env var), presented as a bearer token.
    oauth_static,
    /// A token minted and renewed in-process. `vertex` / `vertex_anthropic`
    /// mint a GCP token (service-account JWT or gcloud ADC); `codex`, `grok`
    /// and `claude` run the native OAuth flow `clanker auth login` drives.
    /// Every other kind rejects the value rather than downgrade silently.
    oauth_refresh,

    pub fn fromStr(s: []const u8) ?AuthStrategy {
        return std.meta.stringToEnum(AuthStrategy, s);
    }
};

pub const Model = struct {
    /// Whether model pickers offer this configured model. Disabled models
    /// remain configured so an operator can restore them without rebuilding
    /// their sampling, pricing, and capability metadata.
    enabled: bool = true,
    /// SKU sent as the API `model` field. Empty means the table-key name
    /// (the part after `provider/`) is the SKU. Set this to give one SKU
    /// two local names with different sampling settings
    /// (`grok4.6-coding` and `grok4.6-general` both `id = "grok-4.6"`).
    id: []const u8 = "",
    /// Total model context window in tokens (input + output). Used to size
    /// conversation compaction and the improve context budget. Unset in the
    /// file is filled from the models.dev snapshot when one exists.
    context_window: u32 = 131072,
    /// True when the file named `context_window`. Catalog fill skips those.
    context_window_set: bool = false,
    /// Per-request max output tokens (completion cap). Unset in the file is
    /// filled from the models.dev `limit.output` when one exists.
    max_tokens: u32 = 1024,
    /// True when the file named `max_tokens`. Catalog fill skips those.
    max_tokens_set: bool = false,
    temperature: ?f64 = null,
    /// Nucleus sampling cutoff. Left null by default and generally best set
    /// *instead of* temperature rather than alongside it: both narrow the same
    /// distribution, and Anthropic's API documents adjusting only one.
    top_p: ?f64 = null,
    /// Keeps reasoning models' chain-of-thought short so `content` stays
    /// populated (e.g. DeepSeek v4: "low" | "medium"). Sent as the
    /// `reasoning_effort` field on the OpenAI-compatible wire (Ollama,
    /// DeepSeek, OpenAI, ...). One of "none" | "low" | "medium" | "high" |
    /// "max"; null omits the field entirely.
    reasoning_effort: ?ReasoningEffort = null,
    /// What to call this model in the UI, when the wire id is not what a
    /// person calls it. `kimi-k3` on api.moonshot.ai is sent bare because that
    /// is what the vendor's own API accepts, but it is read as
    /// `moonshotai/kimi-k3`, the way an OpenRouter-routed model is written.
    /// Display only: never sent.
    display: ?[]const u8 = null,
    /// Estimated USD per 1M input tokens (for run cost accounting).
    cost_per_1m_input: ?f64 = null,
    /// Estimated USD per 1M output tokens (for run cost accounting).
    cost_per_1m_output: ?f64 = null,
    /// What the model supports, e.g. "tool_use", "image_in", "video_in",
    /// "audio_in", "thinking", "always_thinking" (models.dev's own
    /// modalities/reasoning/tool_call fields, `clanker providers fill`
    /// derives these; see cmdProvidersFill in cli.zig). Informational: lets a
    /// model entry self-document what it supports without a second lookup.
    capabilities: []const []const u8 = &.{},
    /// Free-form grouping ("flagship", "fast", "reasoning", "cheap", ...),
    /// used to sort/group the model list in the webui picker, the TUI's
    /// /model picker, and the CLI. Purely presentational: never sent to a
    /// provider. Empty sorts last within its provider.
    category: []const u8 = "",
    /// Self-imposed requests per minute for this local name. Null or 0 is
    /// unlimited. Independent of the provider's own `rpm` (both apply).
    rpm: ?u32 = null,
    /// Wire encoding overrides for this model. Null falls back to the
    /// provider's setting, then the kind default.
    tool_schema: ?ToolSchema = null,
    thinking_schema: ?ThinkingSchema = null,
    reasoning_format: ?ReasoningFormat = null,
    /// Endpoint override for this model alone: a different host serving the
    /// same provider entry (empty keeps the provider's `base_url`) and a
    /// different endpoint path (null keeps the provider's `path`/default).
    base_url: []const u8 = "",
    path: ?[]const u8 = null,

    /// The name the provider API wants. `key` is the table-key name.
    pub fn wireName(self: Model, key: []const u8) []const u8 {
        return if (self.id.len > 0) self.id else key;
    }

    /// Whether this model can be handed `image_url` content blocks. A model
    /// that declares its capabilities (non-empty) but omits `image_in` is
    /// telling us it is not vision-capable: DeepSeek v4-flash's endpoint, for
    /// example, only accepts `content` as a plain string and rejects the typed
    /// block array with an opaque JSON-deserialize 400 ("unknown variant
    /// `image_url`, expected `text`"). A model with no capabilities declared
    /// leaves it unknown, so the attachment is attempted as before and a
    /// failure still surfaces the vision hint.
    ///
    /// Lives here rather than beside either caller because both the HTTP run
    /// gate (`imageAttachmentsSupported` in cli.zig) and the REPL's `/attach`
    /// gate need it, and cli.zig imports tui/repl.zig, so the TUI cannot
    /// reach into it.
    pub fn supportsImageInput(self: Model) bool {
        if (self.capabilities.len == 0) return true;
        for (self.capabilities) |cap| {
            if (std.mem.eql(u8, cap, "image_in")) return true;
        }
        return false;
    }
};

pub const Provider = struct {
    name: []const u8,
    kind: ProviderKind = .openai_compat,
    base_url: []const u8,
    api_key_env: ?[]const u8 = null,
    /// Explicit credential-acquisition strategy, overriding the wire kind's
    /// auto-detection. Needed where a provider's API keys and OAuth tokens
    /// are not distinguishable by shape, since guessing wrong sends the
    /// secret on the wrong header.
    auth: ?AuthStrategy = null,
    /// Native OAuth plugin used when `auth = "oauth_refresh"`. The plugin
    /// supplies public protocol metadata; clanker's native auth core owns the
    /// browser/device flow, token refresh, and secret store.
    oauth_plugin: []const u8 = "",
    /// vertex / vertex_anthropic only: the GCP project and region that serve
    /// the model, and an optional service account JSON. When the file is
    /// omitted, minting falls through to gcloud ADC.
    project: []const u8 = "",
    location: []const u8 = "",
    service_account_file: []const u8 = "",
    /// Per-model settings keyed by model name. `default_model` selects the
    /// active one. The legacy flat spellings (`model`, `max_tokens`,
    /// `context_window`, `temperature`, `top_p`, `reasoning_effort`, and a
    /// nested `models` table) are rejected at load with
    /// `ProviderLegacyModelFields`, not ignored.
    models: std.array_hash_map.String(Model) = .empty,
    /// Default model name within `models`. Loading rejects a name with no
    /// matching entry.
    default_model: []const u8 = "",

    /// Endpoint path override; defaults per kind (`/chat/completions`,
    /// `/v1/messages`).
    path: ?[]const u8 = null,

    /// azure_openai only: the `api-version` query. Empty uses the kind default.
    api_version: []const u8 = "",

    /// Self-imposed requests per minute shared by every model on this
    /// provider. Null or 0 is unlimited. A model's own `rpm` is a separate
    /// cap on that name, not an override of this one.
    rpm: ?u32 = null,

    /// Endpoint-wide wire encoding defaults; a model's own setting wins.
    tool_schema: ?ToolSchema = null,
    thinking_schema: ?ThinkingSchema = null,
    reasoning_format: ?ReasoningFormat = null,

    /// How long `providers check` waits for this endpoint before giving up on
    /// it, overriding `agent.provider_check_timeout_seconds` for this provider
    /// alone (seconds). Null takes that global default; 0 means no ceiling.
    /// Exists because one config mixes a LAN endpoint that either answers in a
    /// blink or is switched off with hosted ones that legitimately take a few
    /// seconds, and a single number cannot be short for both.
    check_timeout_seconds: ?u32 = null,

    /// JSON object merged last into openai_compat / azure chat bodies
    /// (ADR 0034). Empty means none. Stored as canonical JSON text.
    extra_body: []const u8 = "",

    /// Prompt-cache idle warning TTL in milliseconds. Null uses the wire
    /// kind's default (300s on Anthropic Messages kinds, 0 = off elsewhere).
    /// 0 disables the warning for this provider (local llama.cpp, ollama).
    cache_ttl_ms: ?u64 = null,

    /// Builds a provider with one model. JSON loading normalizes into exactly
    /// this shape, so programmatic callers (tests, ad-hoc providers) do not
    /// have to assemble the map by hand.
    pub fn single(
        arena: std.mem.Allocator,
        name: []const u8,
        base_url: []const u8,
        kind: ProviderKind,
        model_name: []const u8,
        settings: Model,
    ) !Provider {
        var p = Provider{ .name = name, .base_url = base_url, .kind = kind, .default_model = model_name };
        try p.models.put(arena, model_name, settings);
        return p;
    }

    /// The active model's local name (table key / picker id). Loading
    /// guarantees `default_model` is set and present in `models`.
    pub fn activeModelName(self: *const Provider) []const u8 {
        return self.default_model;
    }

    /// The active model's settings.
    pub fn activeModel(self: *const Provider) Model {
        return self.models.get(self.default_model) orelse .{};
    }

    /// The SKU sent on the wire for the active model. Differs from
    /// `activeModelName` when that entry is a local alias (`id` set).
    pub fn wireModelName(self: *const Provider) []const u8 {
        return self.activeModel().wireName(self.default_model);
    }

    /// The SKU for a named entry, or `key` itself when that entry is
    /// missing or has no `id`.
    pub fn modelSku(self: *const Provider, key: []const u8) []const u8 {
        if (self.models.get(key)) |m| return m.wireName(key);
        return key;
    }

    /// Wire encoding for the active model's tools: model, then provider,
    /// then the standard OpenAI array.
    pub fn effectiveToolSchema(self: *const Provider) ToolSchema {
        return self.activeModel().tool_schema orelse self.tool_schema orelse .openai;
    }

    /// Wire encoding for the active model's reasoning knob: model, then
    /// provider, then the flat `reasoning_effort` field. The OpenAI-compatible
    /// wire's spelling of `thinkingSchemaOr`, kept for callers that are only
    /// ever on that wire.
    pub fn effectiveThinkingSchema(self: *const Provider) ThinkingSchema {
        return self.thinkingSchemaOr(.reasoning_effort);
    }

    /// The same model-then-provider chain with the wire kind's own shape at
    /// the bottom. The provider codec passes it, because which reasoning field
    /// an endpoint accepts is a property of the wire and not of config, and
    /// [ADR 0004](../docs/adrs/0004-providers-are-a-native-vtable-not-wasm.md)
    /// keeps kind knowledge inside `src/llm/providers/`. One shared default
    /// here is what sent OpenAI's flat `reasoning_effort` to Anthropic.
    pub fn thinkingSchemaOr(self: *const Provider, wire_default: ThinkingSchema) ThinkingSchema {
        return self.activeModel().thinking_schema orelse self.thinking_schema orelse wire_default;
    }

    /// How the active model's reasoning is read out of a response: model,
    /// then provider, then the provider kind's native field.
    pub fn effectiveReasoningFormat(self: *const Provider) ReasoningFormat {
        return self.activeModel().reasoning_format orelse self.reasoning_format orelse .auto;
    }

    /// Prompt-cache idle TTL: config override, else the wire kind's default.
    pub fn cacheTtlMs(self: *const Provider, wire_default: u64) u64 {
        return self.cache_ttl_ms orelse wire_default;
    }

    /// This provider with the active model's endpoint overrides folded in,
    /// for URL building only — auth and everything else stay the provider's.
    pub fn wireProvider(self: *const Provider) Provider {
        var p = self.*;
        const m = self.activeModel();
        if (m.base_url.len > 0) p.base_url = m.base_url;
        if (m.path) |mp| p.path = mp;
        return p;
    }
};

/// A named extra sandbox root for a multi-root workspace (RFC 0001). Runtime
/// only — set by the run entry points from the workspace's `roots`, never read
/// from a config file. `name` is the operator's component label; `path` is an
/// absolute directory. The primary root stays `agent.sandbox_root`.
pub const SandboxRoot = struct {
    name: []const u8,
    path: []const u8,
};

pub const Agent = struct {
    /// A review or audit task spends most of its turns reading before it can
    /// answer anything. At 12 those runs ended at the ceiling with no answer
    /// and the whole run wasted; 24 still bit interactive REPL sessions on
    /// ordinary multi-file work, and hitting the ceiling discards the whole
    /// turn (error.MaxIterationsExceeded), so the wasted cost is the full run.
    /// 50 matches what agentic coding CLIs (grok, kimi) allow per turn.
    max_iterations: u32 = 50,
    /// Completed agent turns a continuing `/goal` loop may start before it
    /// reports a blocked budget outcome. This is distinct from
    /// `max_iterations`, which limits tool/model rounds *inside* one turn.
    max_goal_turns: u32 = 50,
    compact_threshold_bytes: usize = 24000,
    tool_result_prune_bytes: usize = 8192,
    tool_result_prune_head_bytes: usize = 4096,
    tool_result_prune_tail_bytes: usize = 1024,
    repeat_tool_thresholds: []const u32 = &.{ 3, 5, 8 },
    repeat_tool_exclude: []const []const u8 = &.{ "todo_add", "todo_close", "todo_list" },
    /// Consecutive canonical-equivalent tool calls after which the turn fails
    /// with `error.RepeatedToolCalls` instead of being reminded again.
    ///
    /// `repeat_tool_thresholds` only injects advice, so a model that ignores
    /// it repeats until `max_iterations`, spending a completion per round. This
    /// is the terminal counterpart, matching what `max_consecutive_compactions`
    /// does for compaction. 0 disables it and leaves the reminders alone.
    repeat_tool_abort_threshold: u32 = 0,
    /// Wall-clock ceiling on one non-streaming completion, and on the wait for
    /// the *first* bytes of a streaming one. 0 leaves both unbounded.
    ///
    /// This is the only thing standing between a run and an indefinite hang:
    /// `std.http.Client` has no read timeout (`ConnectTcpOptions.timeout` is
    /// declared and never referenced) and `Io.Future.cancel` cannot rescue a
    /// thread blocked on an established connection, so a provider that accepts
    /// the connection and then says nothing blocks the agent loop forever with
    /// no error to retry. See `client.Abort` for the `shutdown(2)` lever that
    /// makes the blocked read return.
    ///
    /// Bounded by default, because the unbounded case has no error to recover
    /// from: a config that omits the key is what an isolated run, an improve
    /// worktree, and a fresh checkout all load, and 0 there means the run never
    /// ends rather than the deadline being "off". 15 minutes sits above the
    /// slowest legitimate non-streaming answer (a reasoning model generates its
    /// whole trace before responding); `= 0` still opts out explicitly.
    request_timeout_ms: u32 = 900_000,
    /// Longest gap between two reads of a streaming response before it is
    /// abandoned. 0 leaves it unbounded. Separate from `request_timeout_ms`
    /// because a healthy stream can legitimately run far past any whole-call
    /// ceiling; what a healthy stream does not do is go quiet mid-answer.
    /// Bounded by default for the same reason as `request_timeout_ms`.
    stream_idle_timeout_ms: u32 = 120_000,
    max_total_tokens: ?u32 = null,
    /// Per-turn cap on input tokens; conversation is compacted before a turn
    /// whose content would exceed it.
    max_tokens_per_turn: u32 = 4096,
    /// Total history token budget; when accumulated conversation history goes
    /// beyond this, older messages are compacted away.
    max_history_tokens: u32 = 16000,
    /// Output tokens one sandboxed tool call may spend on `ck_llm` /
    /// `ck_llm_many` in total. The per-call `max_tokens` grant in a tool
    /// descriptor bounds one completion, not how many completions the guest
    /// makes, so a guest that loops on `ck_llm` is bounded by this instead.
    /// Charged before the request is issued, against the call's own grant, so
    /// a refused call costs nothing.
    llm_token_budget: u32 = 100_000,
    /// Send full schemas only for the tools this clanker actually uses,
    /// and let the model ask for the rest by name. With forty-odd tools the
    /// schemas are several thousand tokens in every single request, and most
    /// of them are not wanted on most turns.
    tool_catalog: bool = true,
    /// How many of the most-used tools keep their schemas loaded without
    /// being asked for. Measured, not configured: see toolhost/usage.zig.
    hot_tools: u32 = 10,
    /// Directories of `*.tool.json` manifests, scanned in order. A later
    /// directory wins on a tool `name` collision. Config accepts a string
    /// (normalized to one entry) or an array, so existing `config.toml`
    /// files keep working.
    tools_dir: []const []const u8 = &.{"tools/manifests"},
    skills_dir: []const u8 = "skills",
    system_prompt_file: []const u8 = "skills/SYSTEM.md",
    learnings_file: []const u8 = "state/learnings.md",
    /// Device-global operator instructions file. Empty (default) means
    /// `$HOME/.agents/AGENTS.md` when HOME is set; missing/empty files are
    /// skipped at prompt build time. Project-root `AGENTS.md` stays separate.
    global_instructions_file: []const u8 = "",
    /// Directory (relative to the process cwd) holding harness state:
    /// chatroom logs, run records, cursors.
    state_dir: []const u8 = "state",
    sandbox_root: []const u8 = ".",
    /// Allow a component of an already-granted sandbox path to be a symlink
    /// (ADR 0017). Off by default, which is what keeps a link planted inside a
    /// granted prefix from reaching the rest of the filesystem. Turn it on for
    /// a checkout that deliberately keeps a granted prefix in external storage
    /// -- a `state/` symlinked into a backed-up directory is the case this
    /// exists for; without it every guest write under `state/` is refused.
    /// It never changes which prefixes a tool is granted.
    sandbox_follow_symlinks: bool = false,

    /// Whether `clanker worktree prepare` (and `worktree add`) may link the
    /// checkout's `.env` and `config.local.toml` into a hand-made worktree.
    /// On by default: without them every verb in that worktree resolves the
    /// committed `config.toml` default with no key behind it, which is the
    /// defect the verb exists to fix.
    ///
    /// Read from the MAIN CHECKOUT's config, never the worktree's -- the
    /// worktree cannot see `config.local.toml` yet, so asking it would answer
    /// from the committed defaults every time. Turn it off for a checkout
    /// whose worktrees must not reach the main tree's credentials; `prepare`
    /// then reports each name as skipped rather than quietly doing nothing.
    worktree_link_local_config: bool = true,

    /// Absolute path of the checkout an isolated run was started from, set at
    /// runtime by `run --worktree` (see cmdRun) and deliberately NOT readable
    /// from a config file: it describes how this process was invoked, not a
    /// preference, and a stale value in config.local.toml would point a normal
    /// run's untracked paths at some other directory. Empty everywhere else.
    /// Consumed by sandbox.host's `shared_prefixes` routing.
    shared_root: []const u8 = "",
    /// Named extra sandbox roots for a multi-root workspace, set at runtime by
    /// the run entry points (RFC 0001). The primary root stays `sandbox_root`;
    /// these are the remaining components a guest reaches by prefixing its
    /// relative path with the component name. Empty everywhere else.
    sandbox_roots: []const SandboxRoot = &.{},
    /// Workspace (project) id the current run belongs to, set at runtime by the
    /// run entry points (RFC 0001). "" is the default workspace. Used to name
    /// the project's `#general` board room (`ws:<id>`), so a goal loop's card
    /// actions land in the project feed rather than the global `board` room.
    workspace_id: []const u8 = "",
    /// Directory holding reusable prompt templates ("workflows", Cursor-style).
    workflows_dir: []const u8 = "workflows",
    /// Directory of one-file TUI slash-command plugin manifests (PRD 0012):
    /// {command, help, tool, args}.json entries append slash commands to the
    /// REPL, each dispatching to a sandboxed tool. Enabled via
    /// state/tui_plugins.json (enabled-list, default off).
    tui_plugins_dir: []const u8 = "tui-plugins",
    /// Directory of one-file CLI plugin manifests (PRD 0012 Tier 1):
    /// {command, description, tool}.json entries become `clanker <command>`
    /// subcommands dispatching to a sandboxed tool with the remaining argv.
    /// Tier 2 (clanker-<name> on PATH) needs no directory. Enabled via
    /// state/cli_plugins.json (enabled-list, default off).
    cli_plugins_dir: []const u8 = "cli-plugins",
    /// Directory for shared chain pipelines (tool-level, not prompt-level).
    /// When equal to workflows_dir, chains are stored as workflows/*.json
    /// alongside the prompt templates for a single place to manage them.
    chains_dir: []const u8 = "chains",
    /// Commit promoted improvements with git (git_commit_after_improve).
    git_commit: bool = true,
    /// Whether the `git` tool may run the PR-lifecycle verbs it otherwise
    /// cannot: `push`, `merge`, and `checkout`. Scoped to the command being
    /// `git` in ck_exec, so no other tool inherits the widening; the rest of
    /// the deny list (`reset`, `rebase`, `clean`, `rm`, `fetch`, `-f`, ...)
    /// still applies to git and to everything else. Default false = today's
    /// hardcoded denies.
    git_remote_ops: bool = false,
    /// Whole-command-line glob patterns a tool may run through ck_exec, e.g.
    /// "gh pr create*" or "gh pr merge*". When a pattern names a command,
    /// that command becomes strict: only an argv that matches one of its
    /// patterns runs, and the match also overrides the deny tokens for the
    /// args it grants ("gh pr merge" legitimately contains "merge"). Commands
    /// with no pattern stay under the deny-list check, so a pattern for `gh`
    /// does not widen `git` or anything else. `*` matches any run of
    /// characters, including across spaces and empty.
    exec_pattern_allow: []const []const u8 = &.{},
    /// Extra commands the REPL's `!` shell escape may run, on top of the union
    /// of every registered tool's `exec_allow`. Empty (the default) means `!`
    /// runs exactly the commands clanker's own tools may run and nothing more;
    /// listing `["ls", "cat"]` here widens the escape without widening any
    /// tool, since nothing reads this field except `src/tui/repl.zig`.
    /// The rest of the ck_exec policy (the deny tokens, git's verb allowlist,
    /// `exec_pattern_allow`) still applies to whatever is named here.
    repl_exec_allow: []const []const u8 = &.{},
    seed: u64 = 0,
    /// How long a serve-side ask_user question waits for the browser before
    /// giving up (seconds). The wait holds one of the server's connection
    /// threads, so it must be bounded: on timeout the tool gets the same
    /// "nobody attached" answer a headless run gets and the run proceeds.
    ask_timeout_seconds: u32 = 120,
    /// How long `providers check` waits for one provider before reporting it
    /// as timed out and moving on (seconds). Unbounded, a single unreachable
    /// endpoint costs the whole sweep the OS's connect timeout (~75s on macOS)
    /// with nothing else on screen, which reads as a hang and gets Ctrl-C'd
    /// before the providers below it are ever reached. 10 leaves headroom for
    /// a cold TLS handshake plus a first token from a hosted provider, so a
    /// healthy one is not misreported. 0 disables the ceiling;
    /// `[providers.<name>] check_timeout_seconds` overrides it per provider.
    provider_check_timeout_seconds: u32 = 10,
    /// Gate write-capable tool calls (a descriptor with exec or filesystem
    /// access, or `"confirm": true`) on a human's allow/deny. `never` is
    /// today's behaviour; `browser` gates streaming web runs, where the
    /// question travels the run's own stream like ask_user; `always` also
    /// gates interactive REPL sessions, where the question is the same modal
    /// as ask_user (src/tui/repl.zig wires `confirm_fn` to `tuiConfirm`).
    /// Runs with no human channel — headless one-shots, the improve loop,
    /// nested sub-agents — are never gated, whatever this says: a confirm
    /// nobody can answer would deny every write instead of protecting
    /// anything.
    confirm_writes: ConfirmWrites = .never,
    /// Ordered fallback providers, tried after the selected provider cannot
    /// serve a request. Config accepts `fallback_provider` (string or array)
    /// or `fallback_providers` (array); a bare string becomes one entry so
    /// existing configs keep working. Empty means no reactive chain.
    fallback_providers: []const []const u8 = &.{},
    /// Pin every agent turn's reasoning effort: "none", "low", "medium",
    /// "high" or "max". Beats the `auto_thinking` classifier, the per-model
    /// `reasoning_effort`, and the sampling-profile default; `none`
    /// explicitly disables reasoning on providers that accept it. Null (the
    /// default) leaves those lower layers in charge. The CLI's
    /// `--reasoning-effort` (repl/run/goal) sets this for one invocation.
    reasoning_effort: ?ReasoningEffort = null,
    /// Coding-agent backend: `grok`, `claude`, or `codex`. Empty keeps the
    /// in-process LLM loop. `--backend` on run/repl/goal is the same key
    /// for one invocation (ADR 0032 / PRD 0043).
    backend: []const u8 = "",
    /// Optional full argv for the selected backend's ACP spawn. Empty uses
    /// the vendor default (`grok agent stdio`, or the published adapter).
    backend_acp_argv: []const []const u8 = &.{},
    /// How long an ACP handshake/prompt may block before the client cancels
    /// the child, records a failed ACP node, and falls through to headless.
    backend_timeout_ms: u32 = 120_000,
    /// Opt-in per-turn classifier that selects a sampling-profile
    /// `reasoning_effort` row. Off until a calibration eval justifies it.
    auto_thinking: bool = false,
    /// `provider` or `provider/model`. Empty means cheapest configured
    /// provider by `cost_per_1m_input`, then first alphabetically.
    thinking_classifier_model: []const u8 = "",
    thinking_classifier_timeout_ms: u32 = 3000,
    /// Default worktree isolation for a plain typed `clanker run` (not
    /// goal-driven, not scheduled). `auto` keeps the historical behaviour:
    /// off for a run at the terminal. `yes`/`no` force the default without an
    /// explicit `--worktree`/`--no-worktree`; an explicit flag still wins.
    worktree: WorktreeDefault = .auto,
    /// Same, but for `--goal` runs and scheduled (`unattended`) runs, which
    /// have historically isolated by default. `auto` keeps that; `yes`/`no`
    /// force a default.
    goal_worktree: WorktreeDefault = .auto,
    /// Per-mode opt-in to worktree isolation. Each mode named here isolates
    /// by default (as if that mode's `worktree`/`goal_worktree` were `yes`);
    /// a mode left out keeps its historical default, and an empty list keeps
    /// every mode on those defaults. An explicit `--worktree`/`--no-worktree`
    /// still wins over the list. Modes: `run`, `goal`, `tui`, `webui`.
    git_worktree_on: []const WorktreeMode = &.{},
    /// Start plain `clanker run` calls as isolated work instead of attaching
    /// the newest active goal. Isolation also defaults the run to a git
    /// worktree; an explicit --goal/--no-worktree remains authoritative.
    isolated_cli: bool = false,
    /// Start the terminal REPL in its own worktree. A REPL has one live
    /// conversation, so this protects every turn in that session.
    isolated_tui: bool = false,
    /// Start Web UI chat runs isolated by default: no implicit active-goal
    /// steering and a private worktree. The checkbox can still opt a run out.
    isolated_webui: bool = false,

    /// Whether `git_worktree_on` names `mode`.
    pub fn worktreeOn(self: Agent, mode: WorktreeMode) bool {
        return std.mem.findScalar(WorktreeMode, self.git_worktree_on, mode) != null;
    }
};

/// Persistent eval kernels (PRD 0016). Off by default. Python cells run
/// NOT sandboxed on the path that ships, whatever the keys below suggest.
/// `ck_kernel` reaches `src/sandbox/kernel.zig`'s persistent supervisor, a plain
/// host `python3` subprocess. The WASI-confined `runPythonCell` these keys
/// configure has no production caller; it is reachable only from its own test.
/// See docs/reports/bugs/2026-08-23-kernel-persist-path-is-unsandboxed.md.
pub const Kernel = struct {
    enabled: bool = false,
    max_output_bytes: u32 = 65536,
    cleanup_delay_ms: u32 = 5000,
    /// WASI-sandboxed CPython, from `scripts/setup-python-wasi.sh`. Read only
    /// by `runPythonCell`, which nothing in production calls, so setting this
    /// (and every `python_wasi_*` key under it) does not confine a kernel cell
    /// today. Kept because the confinement work will need them; do not read
    /// them as describing the running posture.
    python_wasi_binary: []const u8 = "vendor/python-wasi/bin/python-3.12.0.wasm",
    python_wasi_stdlib: []const u8 = "vendor/python-wasi/usr/local/lib",
    /// Instruction budget for the WASI engine, not wall-clock. Engine-specific
    /// units (interp: instructions; JIT: poll-site crossings); the default is
    /// generous enough for real stdlib imports (see the JIT smoke test).
    python_wasi_fuel: u64 = 5_000_000_000,
    python_wasi_timeout_ms: u32 = 30_000,
    python_wasi_max_memory_bytes: u64 = 256 * 1024 * 1024,
};

/// One DAP adapter command line (PRD 0017). The name is the table key
/// (`[debug.adapters.lldb]`).
pub const DebugAdapter = struct {
    name: []const u8 = "",
    command: []const []const u8 = &.{},
};

/// Debug Adapter Protocol client (PRD 0017). Off by default: an adapter is
/// an unsandboxed subprocess, same carve-out as `[kernel]`.
pub const Debug = struct {
    enabled: bool = false,
    disconnect_timeout_ms: u32 = 3000,
    launch_timeout_ms: u32 = 15_000,
    /// Wall cap on every post-launch DAP request (continue, stackTrace,
    /// variables, ...). 0 disables the bound.
    request_timeout_ms: u32 = 15_000,
    adapters: []const DebugAdapter = &.{},
};

/// First configured fallback, used by the pre-emptive vision router. Empty
/// when no chain is configured.
pub fn firstFallbackProvider(dirs: []const []const u8) []const u8 {
    return if (dirs.len > 0) dirs[0] else "";
}

/// The integer part of `f`, or null when it does not fit an i64 (nan and
/// inf never do). Shared by every JSON-float-to-i64 read in src/: the raw
/// narrowing conversion traps on those values, and callers want a value they
/// can reject by name rather than a dead process.
pub fn intFromFloatChecked(f: f64) ?i64 {
    if (!std.math.isFinite(f)) return null;
    const t = @trunc(f);
    // -2^63 is exactly representable; 2^63 is the first value past maxInt.
    if (!(t >= -9223372036854775808.0 and t < 9223372036854775808.0)) return null;
    return @trunc(t);
}

/// First configured manifest directory, used by `plugins new` and similar
/// "write into one place" surfaces. An empty list is treated as the in-tree
/// default so a malformed config cannot strand the scaffolder.
pub fn firstToolsDir(dirs: []const []const u8) []const u8 {
    return if (dirs.len > 0) dirs[0] else "tools/manifests";
}

/// A config key that names a secret's source holds an *environment variable
/// name*, so it has to be one a shell can actually export. `environ_map.get`
/// answers null for a name that cannot exist, and this file's consumers treat
/// null as "no secret configured" rather than as a bad config, so a typo like
/// `proxy_token_env = "CLANKER PROXY TOKEN"` silently turns a token-protected
/// proxy into an unauthenticated one. The rule itself lives in `util` because
/// the `.env` loader, which *defines* those names, has to apply the same one.
pub const isEnvVarName = env_names.isEnvVarName;

/// True when `host` is an IP literal a listener can bind: exactly what
/// `parseIp4`/`parseIp6` accept, and nothing else. Both bind keys answer on
/// one rule, so `[serve].host` and `[mesh].listen_host` cannot disagree about
/// the same string. A hostname is deliberately not a bind address: the
/// listeners parse an IP literal, and a name is a DNS answer the config does
/// not pin, which is what let an unparseable `listen_host` bind loopback
/// while the startup log named the configured host. An unspecified address
/// (`0.0.0.0`, `::`) is a legitimate bind, so it is accepted.
pub fn isBindHost(host: []const u8) bool {
    if (host.len == 0) return false;
    if (std.mem.findScalar(u8, host, ':') != null) {
        _ = std.Io.net.IpAddress.parseIp6(host, 0) catch return false;
        return true;
    }
    _ = std.Io.net.IpAddress.parseIp4(host, 0) catch return false;
    return true;
}

/// Comma-separated `tools_dir` list for diagnostics. One entry is returned
/// as-is so existing single-directory messages stay unchanged.
pub fn toolsDirDisplay(arena: std.mem.Allocator, dirs: []const []const u8) ![]const u8 {
    if (dirs.len == 0) return "(empty)";
    if (dirs.len == 1) return dirs[0];
    return std.mem.join(arena, ", ", dirs);
}

/// Which agent keys a config file actually set. Used so a partial
/// `config.local.toml` `"agent"` object does not replace the whole agent
/// struct (and reset `tools_dir` etc. to struct defaults).
pub const AgentFields = struct {
    max_iterations: bool = false,
    max_goal_turns: bool = false,
    compact_threshold_bytes: bool = false,
    tool_result_prune_bytes: bool = false,
    tool_result_prune_head_bytes: bool = false,
    tool_result_prune_tail_bytes: bool = false,
    repeat_tool_thresholds: bool = false,
    repeat_tool_exclude: bool = false,
    repeat_tool_abort_threshold: bool = false,
    request_timeout_ms: bool = false,
    stream_idle_timeout_ms: bool = false,
    max_total_tokens: bool = false,
    max_tokens_per_turn: bool = false,
    max_history_tokens: bool = false,
    llm_token_budget: bool = false,
    tool_catalog: bool = false,
    hot_tools: bool = false,
    tools_dir: bool = false,
    skills_dir: bool = false,
    system_prompt_file: bool = false,
    learnings_file: bool = false,
    global_instructions_file: bool = false,
    state_dir: bool = false,
    sandbox_root: bool = false,
    sandbox_follow_symlinks: bool = false,
    worktree_link_local_config: bool = false,
    workflows_dir: bool = false,
    chains_dir: bool = false,
    tui_plugins_dir: bool = false,
    cli_plugins_dir: bool = false,
    git_commit: bool = false,
    git_remote_ops: bool = false,
    exec_pattern_allow: bool = false,
    repl_exec_allow: bool = false,
    seed: bool = false,
    ask_timeout_seconds: bool = false,
    provider_check_timeout_seconds: bool = false,
    confirm_writes: bool = false,
    fallback_provider: bool = false,
    reasoning_effort: bool = false,
    backend: bool = false,
    backend_acp_argv: bool = false,
    backend_timeout_ms: bool = false,
    auto_thinking: bool = false,
    thinking_classifier_model: bool = false,
    thinking_classifier_timeout_ms: bool = false,
    worktree: bool = false,
    goal_worktree: bool = false,
    git_worktree_on: bool = false,
    isolated_cli: bool = false,
    isolated_tui: bool = false,
    isolated_webui: bool = false,
};

/// Who must approve a write-capable tool call before it runs.
pub const ConfirmWrites = enum { never, browser, always };

/// Default worktree isolation when the CLI flag is not given. `auto` keeps
/// each command kind's historical default (off for a plain run, on for
/// goal/scheduled runs); `yes`/`no` force a default for that kind.
pub const WorktreeDefault = enum { auto, yes, no };
/// A session kind a `git_worktree_on` entry can name.
pub const WorktreeMode = enum { run, goal, tui, webui };

pub const Improve = struct {
    /// null (or 0 in the file) means the engine sizes the context from the
    /// model's own window. A fixed number here overrides that, and a stale one
    /// silently keeps a 1M-window model on a 64 KiB diet.
    max_context_bytes: ?usize = null,
    /// Run the staged tree's task evals before promoting. They cost one agent
    /// run each, which is the price of noticing a patch that compiles, passes
    /// every unit test, and breaks a tool an agent depends on.
    capability_gate: bool = true,
    /// Run an advisory Arena match ("promote this proposal" vs "reject this
    /// proposal") before the capability evals, as a cheap early read.
    ///
    /// Advisory only, and deliberately so: the verdict is logged and can ride
    /// along with a real gate failure's feedback, but nothing consults it and it
    /// can never reject a proposal on its own. Making it a gate would hand a
    /// self-authored proposal a judge it could learn to persuade instead of a
    /// check it has to pass, which is the shortest path
    /// docs/prompts/self-improve-safety-review.md exists to catch. Off by
    /// default: it is several model calls per attempt.
    arena_advisory: bool = false,
    /// Ceiling on the local zig build cache, checked before each attempt.
    /// The cache only ever grows (zig never prunes it) and each gate run adds
    /// to it; unbounded, it reached 72 GB here and filled the disk, which
    /// stops self-improvement completely. Dropping it costs about a second,
    /// because the artifacts themselves live in zig's global cache. 0 disables.
    max_cache_bytes: u64 = 4 << 30,
    /// How many times in one improve run the model may answer with a request
    /// for files it was not shown instead of a patch. The context is a slice
    /// of the tree, so this is the loop's only way to look anything up; each
    /// one costs a call that produces no patch. 0 disables it.
    max_context_requests: u32 = 3,
    /// Reject a proposal whose only effect is to add code nothing can reach.
    /// Every other gate asks whether a change is safe; a change that does
    /// nothing is maximally safe, so without this the loop is rewarded for
    /// producing it.
    inert_gate: bool = true,
    /// How many accepted improvements in a row may be test-only before the
    /// next test-only proposal is refused. Tests are worth promoting; a run
    /// that promotes nothing else has stopped improving the program and is
    /// only improving its own acceptance rate. 0 disables the check.
    max_consecutive_test_only: u32 = 3,
    /// Seed the plan phase from the repository's own records before asking
    /// the model for ideas: open or reopened bug reports, PRD known issues
    /// and unchecked requirements, planned ROADMAP items — scored in that
    /// order and read fresh from the tree each run. The seeded ideas pass
    /// the same tried/writable-target dedup as model-proposed ones, and the
    /// planning call remains the fallback once the backlog runs dry. Only
    /// consulted when `plan_phase` is on.
    backlog: bool = true,
    /// Plan before patching: one model call per batch lists candidate
    /// improvements, the engine dedups them against history, picks the first
    /// novel one, pins its files into the context and asks the patch call to
    /// implement exactly that. Off, the patch call picks its own idea and
    /// writes an exact-match patch blind in the same breath, the shape every
    /// stuck-idea loop this repo has seen grew out of.
    plan_phase: bool = true,
    /// Provider the capability gate runs the staged eval suite on. The evals
    /// are mechanical capability checks (call a tool, read a field of its
    /// result), not reasoning work, so a fast cheap model grades them the
    /// same as a frontier one -- measured, the eval phase was ~334s of a
    /// ~368s gate on the proposal provider. null keeps the staged tree's own
    /// default provider.
    eval_provider: ?[]const u8 = null,
};

/// A peer clanker instance that may be notified about events.
pub const Peer = struct {
    name: []const u8,
    url: []const u8,
    /// Optional mesh allowlist key (PRD 0011). Empty = match JOIN by name.
    id: []const u8 = "",
};

/// Clanker mesh (PRD 0011). Off via `modules.mesh = false`. Listen lives
/// only in `clanker serve`.
pub const Mesh = struct {
    listen_host: []const u8 = "127.0.0.1",
    listen_port: u16 = 7420,
    ping_interval_seconds: u32 = 15,
    admission: []const u8 = "allowlist",
    max_members: u16 = 32,
    max_pending_joins: u16 = 8,
    prompt_timeout_seconds: u32 = 120,
    max_frame_bytes: u32 = 1 << 20,
    max_file_bytes: u32 = 32 << 20,
    file_chunk_bytes: u32 = 32 << 10,
};

/// Identity of this clanker instance.
pub const Instance = struct {
    name: []const u8 = "",
    id: []const u8 = "",
};

/// Futurama-robot flavored, so a fresh instance reads like it just clocked in
/// at the Robot Arms Conglomerate. Shared by `defaultInstName` here and
/// `friendlyInstanceName` in cli.zig, so a bare fallback name and a name
/// `clanker init` writes read as the same kind of thing.
pub const instance_name_nouns = [_][]const u8{ "bender", "clamps", "calculon", "flexo", "crushinator", "hedonismbot", "roberto", "donbot", "preacherbot", "cogsworth", "servo", "gearbot", "rustbucket", "widget", "clunker", "tinman", "sparky", "rustbolt", "boltface", "mechbot" };

/// What `clanker serve` binds, for deployments that cannot pass flags on the
/// invocation (a systemd unit, a container image).
///
/// Every field is optional because absent has to stay distinguishable from
/// "set to the default": these are the weakest layer, and `CLANKER_HOST` /
/// `CLANKER_WEBUI_PORT` and then `--host` / `--webui-port` are each allowed to
/// override whatever this said. A non-optional field with a default would look
/// identical to one the operator wrote by hand and would win over the env.
pub const Serve = struct {
    /// The interface every listener binds. Shared rather than per-surface:
    /// the process binds one address, and a future second surface (an API
    /// port split out from the web UI) is expected to add its own *port* key
    /// next to `webui_port`, not its own host.
    host: ?[]const u8 = null,
    /// The port the web UI and its same-origin API answer on. Named for the
    /// surface, not the process, so another surface can be given its own
    /// port later without either key being ambiguous.
    webui_port: ?u16 = null,
    /// Hostnames the server may present itself as, the config-file spelling
    /// of the repeatable `--serve-as`. A TOML array, not a comma-separated
    /// string, so no name ever has to be escaped.
    serve_as: []const []const u8 = &.{},
    /// Mount the OpenAI/Anthropic compatibility proxy. Off by default so a
    /// stock `clanker serve` does not grow `/proxy/v1`. See PRD 0026.
    proxy: bool = false,
    /// Optional distinct listen port. Unset or equal to `webui_port`: the
    /// proxy shares the web UI socket at `/proxy/v1/*`. A different usable
    /// port: a second listener with `/v1/*` at the root.
    proxy_port: ?u16 = null,
    /// Name of the env var holding the optional local proxy token. Never a
    /// secret value in toml.
    proxy_token_env: ?[]const u8 = null,
    /// `client_facing_name = "provider/id"` map so a Cursor-style model
    /// string can hit a configured provider without a third catalog.
    /// json.ArrayHashMap rather than the raw map: harnessConfigJSON
    /// stringifies the whole Serve struct, and only the wrapper knows how.
    proxy_aliases: std.json.ArrayHashMap([]const u8) = .{},
    /// Seconds to wait for the first upstream body byte. Null means the
    /// 300s default. 0 means no ceiling.
    proxy_first_byte_timeout_s: ?u32 = null,
    /// Seconds of silence after the first byte. Null means the 60s default.
    /// 0 means no ceiling.
    proxy_idle_timeout_s: ?u32 = null,
};

/// Which `[serve]` keys a config file actually set. `proxy` is a real bool
/// defaulting to false, so absent and false look identical after parse;
/// merge copies it only when this bit is set (same as `ModulesFields`).
pub const ServeFields = struct {
    host: bool = false,
    webui_port: bool = false,
    serve_as: bool = false,
    proxy: bool = false,
    proxy_port: bool = false,
    proxy_token_env: bool = false,
    proxy_aliases: bool = false,
    proxy_first_byte_timeout_s: bool = false,
    proxy_idle_timeout_s: bool = false,
};

/// Peer notification settings.
pub const Notify = struct {
    on: bool = true,
    topic: []const u8 = "clanker",
};

/// Clanker chatrooms: named group channels that peer clankers subscribe to
/// and exchange messages over. Messages are fanned out to every configured
/// peer via POST /api/chat/message; each peer keeps its own log of the rooms
/// it subscribes to (state/chatrooms.jsonl).
pub const Chatrooms = struct {
    on: bool = true,
    /// Rooms this instance subscribes to by default. `chat_subscribe` may
    /// add/remove rooms at runtime (state/chatrooms-sub.json).
    rooms: []const []const u8 = &.{},
    /// How many messages the log is trimmed to on write.
    max_history: u32 = 500,
};

pub const Memory = struct {
    backend: []const u8 = "hybrid",
    vector_top_k: u32 = 5,
    vector_threshold: f32 = 0.35,
};

pub const Modules = struct {
    mcp: bool = true,
    /// Consume external MCP servers' tools (`[mcp_servers.*]`). Off by default:
    /// an MCP server runs outside the WASM sandbox with the same trust as a
    /// line in `exec_allow` — PRD 0032 stays behind this flag until the bridge
    /// lands.
    mcp_client: bool = false,
    /// Agent Client Protocol stdio server (`clanker acp`). Opt-in because it
    /// exposes a full agent, unlike MCP's tool-only surface.
    acp: bool = false,
    peers: bool = true,
    a2a: bool = true,
    webui: bool = true,
    graphs: bool = true,
    sessions: bool = true,
    goal: bool = true,
    /// Attach the newest active goal to a run automatically when no explicit
    /// `--goal <id>` is given. Set to false to run with the goal module on
    /// (explicit goals, `/goal`, tracking all still work) but without runs
    /// steering themselves toward the newest active goal.
    goal_auto_steer: bool = true,
    token_budget: bool = true,
    streaming: bool = true,
    dotenv: bool = true,
    /// REPL self-restart when the binary is rebuilt.
    hot_reload: bool = true,
    /// Record usage patterns / missing tools and feed them into the roadmap.
    autolearn: bool = true,
    /// Allow the agent to delegate tasks to nested sub-agent runs.
    subagents: bool = true,
    /// Persist reasoning traces and expose them to the agent (Reasoning &
    /// Learning module).
    rlm: bool = true,
    /// Multimodal: attach images to messages (image tool + image_url blocks).
    multimodal: bool = true,
    /// Chatrooms: group channels between peer clankers (chat_* tools, the
    /// /api/chat/* endpoints, and inbox injection on run).
    chatrooms: bool = true,
    /// Global token usage stats: every chat completion is recorded to
    /// state/token_stats.jsonl and aggregated per provider/model
    /// (model_stats tool, `clanker stats`, GET /api/stats).
    token_stats: bool = true,
    /// Per-session append-only event store (SQLite): system prompts, tool
    /// calls/results, reasoning, subagent launches and context injections as
    /// an INSERT-only event stream per session, replicable to mesh peers.
    session_events: bool = true,
    /// TCP peer mesh (PRD 0011). Off by default: serve binds a socket.
    mesh: bool = false,
};

/// Which keys inside `"modules"` were set when this Config was parsed. Used so
/// a partial `config.local.toml` `"modules"` object does not replace the whole
/// modules struct (and reset all flags to struct defaults).
pub const ModulesFields = struct {
    mcp: bool = false,
    mcp_client: bool = false,
    acp: bool = false,
    peers: bool = false,
    a2a: bool = false,
    webui: bool = false,
    graphs: bool = false,
    sessions: bool = false,
    goal: bool = false,
    goal_auto_steer: bool = false,
    token_budget: bool = false,
    streaming: bool = false,
    dotenv: bool = false,
    hot_reload: bool = false,
    autolearn: bool = false,
    subagents: bool = false,
    rlm: bool = false,
    multimodal: bool = false,
    chatrooms: bool = false,
    token_stats: bool = false,
    /// Per-session append-only event store (SQLite): system prompts, tool
    /// calls/results, reasoning, subagent launches and context injections as
    /// an INSERT-only event stream per session, replicable to mesh peers.
    session_events: bool = false,
    mesh: bool = false,
};

/// Online-research web access. The sandbox denies network to a tool by
/// default: a tool reaches a host only when its descriptor names it
/// (`network_allow`) or the harness adds it from config (`network_from_config`).
/// This section is the config side of that second channel for the web/research
/// tools: every host listed here is added to `web_fetch` and `web_search`'s
/// allowlists at load, so granting a research site is a config edit, not a
/// manifest edit.
pub const Web = struct {
    /// Hostnames (no scheme, no path, matched against the URL's host) the
    /// research tools may reach. Default empty: out of the box the sandbox
    /// still lets a tool reach only its own `network_allow` hosts, which for
    /// `web_fetch` is a small static set. Adding a host here widens research
    /// without touching any manifest.
    allow: []const []const u8 = &.{},
};

/// REPL appearance. Only the mascot for now, which is why there is no
/// `theme` key here: the theme is still an env var (`CLANKER_THEME`) plus the
/// session-scoped `/theme`, and moving it would change behaviour rather than
/// just add a key.
pub const Tui = struct {
    /// `off`, `type`, `loop`, `place` or `input`. Kept as the raw string
    /// rather than the `tui/mascot.zig` enum so config.zig owes nothing to the
    /// TUI: an unparseable value is reported where the flag is resolved, next
    /// to the identical failure from `--mascot=<junk>`, instead of failing
    /// config load for every non-REPL subcommand.
    mascot: []const u8 = "off",
    /// `mini`, `xsmall`, `small`, `medium` or `large`. Empty means "not set",
    /// so the flag and then the built-in default decide -- and that default is
    /// per mode, so an empty value is not the same as writing "medium":
    /// `mascot = "input"` with no size gets `mini`, which is the size that
    /// fits the composer. Same raw-string reasoning as above.
    mascot_size: []const u8 = "",
    /// `default` or `inverted`. Empty means "not set", which is the same as
    /// `default`: the mode's natural pose. `inverted` mirrors it in every mode.
    mascot_facing: []const u8 = "",
    /// `0..10`. Null means "not set", which is the same as `5` (the regular
    /// pace). `0` never moves, `10` is the fastest.
    mascot_speed: ?u8 = null,
};

pub const TtsrRule = struct {
    name: []const u8 = "",
    pattern: []const u8 = "",
    inject: []const u8 = "",
    max_fires: u32 = 1,
};

/// Upper bound on the streamed TTSR rolling window. The window is allocated
/// once per LLM turn from the run arena; a u32-wide `buffer_bytes` with no
/// cap would let a config grow that allocation without bound.
pub const ttsr_buffer_bytes_max: u32 = 64 * 1024;

/// Window size the field falls back to when a config sets 0, which is
/// otherwise a size no window can be.
pub const ttsr_buffer_bytes_default: u32 = 4096;

pub const Ttsr = struct {
    max_retries_per_turn: u32 = 3,
    buffer_bytes: u32 = ttsr_buffer_bytes_default,
    rules: []const TtsrRule = &.{},
};

/// Post-turn second-model critique. Off by default; fails open. Distinct
/// from `improve.arena_advisory`, which is a per-proposal Arena verdict
/// inside the improve engine.
pub const Advisor = struct {
    enabled: bool = false,
    provider: []const u8 = "",
    model: []const u8 = "",
    scope: []const u8 = "turn",
    context_turns: u32 = 3,
    timeout_ms: u32 = 5000,
};

pub const Hooks = struct {
    enabled: bool = false,
    config_path: []const u8 = "hooks.json",
    default_timeout_ms: u32 = 60_000,
};

/// One external MCP server this clanker may consume tools from
/// (`[mcp_servers.<name>]`). Parsed and validated now so the web UI and
/// the agent can manage integrations; the client bridge that actually
/// connects is PRD 0032 and stays behind `modules.mcp_client` until it
/// lands. Shape matches that PRD exactly, so nothing re-migrates later.
pub const McpServer = struct {
    /// "stdio" (spawn `command`) or "http" (streamable-HTTP at `url`).
    transport: []const u8 = "stdio",
    command: []const u8 = "",
    args: []const []const u8 = &.{},
    env: []const []const u8 = &.{},
    cwd: []const u8 = "",
    url: []const u8 = "",
    headers: []const []const u8 = &.{},
    tool_call_timeout_ms: u32 = 60_000,
};

pub const Config = struct {
    agent_present: bool = false,
    /// Which keys inside `"agent"` were set when this Config was parsed.
    agent_fields: AgentFields = .{},
    improve_present: bool = false,
    /// Which keys inside each of the flat sections were set when this Config
    /// was parsed, as field names of the section struct. Same bookkeeping as
    /// `agent_fields`, kept as names rather than a bool-per-field struct so a
    /// section with fifty keys needs no hand-written mirror of itself.
    improve_keys: []const []const u8 = &.{},
    instance_keys: []const []const u8 = &.{},
    web_keys: []const []const u8 = &.{},
    notify_keys: []const []const u8 = &.{},
    tui_keys: []const []const u8 = &.{},
    advisor_keys: []const []const u8 = &.{},
    hooks_keys: []const []const u8 = &.{},
    ttsr_keys: []const []const u8 = &.{},
    kernel_keys: []const []const u8 = &.{},
    debug_keys: []const []const u8 = &.{},
    mesh_keys: []const []const u8 = &.{},
    chatrooms_keys: []const []const u8 = &.{},
    memory_keys: []const []const u8 = &.{},
    default_provider: []const u8 = "deepseek",
    providers: std.array_hash_map.String(Provider) = .empty,
    mcp_servers: std.array_hash_map.String(McpServer) = .empty,
    agent: Agent = .{},
    improve: Improve = .{},
    peers: []const Peer = &.{},
    web: Web = .{},
    instance: Instance = .{},
    serve: Serve = .{},
    serve_fields: ServeFields = .{},
    notify: Notify = .{},
    tui: Tui = .{},
    advisor: Advisor = .{},
    hooks: Hooks = .{},
    ttsr: Ttsr = .{},
    kernel: Kernel = .{},
    debug: Debug = .{},
    mesh: Mesh = .{},
    chatrooms: Chatrooms = .{},
    memory: Memory = .{},
    modules: Modules = .{},
    modules_fields: ModulesFields = .{},
    modules_present: bool = false,
    chatrooms_present: bool = false,
    memory_present: bool = false,
    instance_present: bool = false,
    serve_present: bool = false,
    default_provider_present: bool = false,
    peers_present: bool = false,
    web_present: bool = false,
    notify_present: bool = false,
    tui_present: bool = false,
    advisor_present: bool = false,
    hooks_present: bool = false,
    ttsr_present: bool = false,
    kernel_present: bool = false,
    debug_present: bool = false,
    mesh_present: bool = false,
    /// Path of the file that set `default_provider`, as actually read. Null
    /// means no config named one and the struct fallback above is in force.
    /// Reported by `providers check`: "the default is X" is not much use
    /// without "because Y says so", since the base file and the local override
    /// disagree by design.
    default_provider_from: ?[]const u8 = null,

    pub fn provider(self: *const Config, name: ?[]const u8) !*const Provider {
        const want = name orelse self.default_provider;
        return self.providers.getPtr(want) orelse error.UnknownProvider;
    }

    /// The provider named by `--provider` (or the config default), with
    /// `--model` applied as a one-off override of its `default_model`.
    ///
    /// `--model <provider>/<model>` picks both at once, so `--model
    /// moonshotai/kimi-k3` needs no separate `--provider`. The prefix is
    /// only read as a provider when config actually has one by that name
    /// and `--provider` was not given: a model id can contain a slash of
    /// its own (`zai/glm-5.2` on a router), and splitting those would send
    /// a request for a model that does not exist to a provider that does
    /// not either.
    pub fn resolveProvider(self: *const Config, provider_name: ?[]const u8, model_name: ?[]const u8) !Provider {
        var want_provider = provider_name;
        var want_model = model_name;
        if (want_provider == null) {
            if (want_model) |m| {
                if (std.mem.findScalar(u8, m, '/')) |slash| {
                    const head = m[0..slash];
                    const tail = m[slash + 1 ..];
                    if (head.len > 0 and tail.len > 0 and self.providers.getPtr(head) != null) {
                        want_provider = head;
                        want_model = tail;
                    }
                }
            }
        }
        var p = (try self.provider(want_provider)).*;
        if (want_model) |m| p.default_model = m;
        return p;
    }

    /// `--dump-config`, as JSON.
    ///
    /// `{any}` on a `Config` is Zig's struct-literal debug form: a
    /// `[]const u8` prints as a list of byte integers, a hash map prints as
    /// its internal `.bytes = u8@7fdfe1466150` pointer, and the whole config
    /// lands on one unbroken line. That is unreadable by a person, unparsable
    /// by a script, and it puts host addresses on stdout, so the one flag
    /// whose whole job is "show me what you actually loaded" answered in the
    /// one shape nothing can use.
    pub fn writeJson(self: *const Config, w: *std.Io.Writer, alloc: std.mem.Allocator) !void {
        var s = std.json.Stringify{ .writer = w, .options = .{ .whitespace = .indent_2 } };
        try writeJsonValue(alloc, &s, self.*);
        try w.writeByte('\n');
    }

    /// True for a field that records *how the config was parsed* rather than
    /// what it says: `agent_present` is "did the file have an `[agent]`
    /// table", `agent_fields` is "which of its keys were set". Both matter to
    /// the merge, neither is a setting, and together they are most of the
    /// struct.
    fn isParseBookkeeping(comptime name: []const u8) bool {
        return std.mem.endsWith(u8, name, "_present") or std.mem.endsWith(u8, name, "_fields") or std.mem.endsWith(u8, name, "_keys");
    }

    /// `mcp_servers.*.env` entries are `"KEY=value"` and `headers` entries
    /// `"Name: value"`; the value half carries a token. The web API already
    /// withholds those values (`handleMcpServers` in cli.zig lists names
    /// only), so the full-config dump must too: `--dump-config` prints
    /// stdout, which lands in terminals, logs, and bug reports. Only the
    /// names are written, so the dump still shows which env var / header
    /// each server gets.
    ///
    /// `sep` comes from the caller because only the caller knows which field
    /// it is dumping, and the two separators are not interchangeable: this
    /// used to try `=` first and fall back to `:` for both shapes, so any `=`
    /// *inside* a header value won and the cut landed past the secret. A
    /// base64 `Basic` credential is `=`-padded, so
    /// `Authorization: Basic dXNlcjpwYXNzd29yZA==` dumped as
    /// `Authorization: Basic dXNlcjpwYXNzd29yZA` -- the whole credential, one
    /// padding character short.
    fn writeKvNames(alloc: std.mem.Allocator, s: *std.json.Stringify, items: []const []const u8, sep: u8) !void {
        try s.beginArray();
        for (items) |item| {
            const cut = std.mem.findScalar(u8, item, sep) orelse item.len;
            try utf8.writeJsonString(alloc, s, item[0..cut]);
        }
        try s.endArray();
    }

    /// An object key is a value too: a provider or model id read from the
    /// operator's TOML can hold bytes that are not UTF-8, and those have to
    /// reach the dump as a key rather than as an array of byte numbers.
    fn objectFieldString(alloc: std.mem.Allocator, s: *std.json.Stringify, key: []const u8) !void {
        if (std.unicode.utf8ValidateSlice(key)) return s.objectField(key);
        const clean = try utf8.sanitize(alloc, key);
        defer alloc.free(clean);
        return s.objectField(clean);
    }

    fn writeJsonValue(alloc: std.mem.Allocator, s: *std.json.Stringify, value: anytype) !void {
        const T = @TypeOf(value);
        switch (@typeInfo(T)) {
            .optional => {
                if (value) |inner| try writeJsonValue(alloc, s, inner) else try s.write(null);
            },
            .pointer => |ptr| {
                // A `[]const u8` is a string; every other slice is a list. A
                // config value carries whatever bytes the operator's file
                // held, and `Stringify.write` serializes a slice that is not
                // valid UTF-8 as an *array of byte numbers* — so one latin-1
                // byte in a base_url turned every reader of this dump
                // (`jq`, the web UI) into a shape error.
                if (ptr.size != .slice or ptr.child == u8) return utf8.writeJsonString(alloc, s, value);
                try s.beginArray();
                for (value) |item| try writeJsonValue(alloc, s, item);
                try s.endArray();
            },
            .@"struct" => |st| {
                // `std.array_hash_map.String` is the shape `providers`,
                // `mcp_servers` and `models` take; it is a JSON object keyed
                // by its own keys, not a struct of internal buffers.
                if (@hasDecl(T, "getEntry") and @hasField(T, "entries")) {
                    try s.beginObject();
                    var it = value.iterator();
                    while (it.next()) |kv| {
                        try objectFieldString(alloc, s, kv.key_ptr.*);
                        try writeJsonValue(alloc, s, kv.value_ptr.*);
                    }
                    return s.endObject();
                }
                if (T == McpServer) {
                    // env/headers hold `"KEY=value"`/`"Name: value"` pairs whose
                    // value half is a token; write names only (see writeKvNames).
                    try s.beginObject();
                    inline for (st.fields) |f| {
                        if (comptime !isParseBookkeeping(f.name)) {
                            try s.objectField(f.name);
                            if (comptime std.mem.eql(u8, f.name, "env")) {
                                try writeKvNames(alloc, s, @field(value, f.name), '=');
                            } else if (comptime std.mem.eql(u8, f.name, "headers")) {
                                try writeKvNames(alloc, s, @field(value, f.name), ':');
                            } else {
                                try writeJsonValue(alloc, s, @field(value, f.name));
                            }
                        }
                    }
                    return s.endObject();
                }
                try s.beginObject();
                inline for (st.fields) |f| {
                    if (comptime !isParseBookkeeping(f.name)) {
                        try s.objectField(f.name);
                        try writeJsonValue(alloc, s, @field(value, f.name));
                    }
                }
                try s.endObject();
            },
            else => try s.write(value),
        }
    }

    test "writeJson renders the merged config as parsable JSON, not Zig debug syntax" {
        const gpa = std.testing.allocator;
        var cfg: Config = .{ .default_provider = "deepseek" };
        try cfg.providers.put(gpa, "deepseek", .{
            .name = "deepseek",
            .base_url = "https://api.deepseek.com",
            .api_key_env = "DEEPSEEK_API_KEY",
            .default_model = "deepseek-chat",
        });
        defer cfg.providers.deinit(gpa);

        var out: std.Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        try cfg.writeJson(&out.writer, gpa);

        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), out.written(), .{});

        // A string is a string, not a list of byte integers.
        try std.testing.expectEqualStrings("deepseek", parsed.object.get("default_provider").?.string);
        // A hash map is an object keyed by its own keys, not an internal
        // buffer pointer.
        const row = parsed.object.get("providers").?.object.get("deepseek").?.object;
        try std.testing.expectEqualStrings("https://api.deepseek.com", row.get("base_url").?.string);
        try std.testing.expectEqualStrings("openai_compat", row.get("kind").?.string);
        // Parse bookkeeping is not configuration and stays out.
        try std.testing.expect(parsed.object.get("agent_present") == null);
        try std.testing.expect(parsed.object.get("agent_fields") == null);
        // No `u8@...` host address anywhere in the dump.
        try std.testing.expect(std.mem.find(u8, out.written(), "u8@") == null);
    }

    test "writeJson writes a non-UTF-8 config value as a string, not as byte numbers" {
        // A latin-1 byte is legal in a config file and reaches the dump as
        // itself. `Stringify.write` turns such a slice into an array of byte
        // numbers, which every reader of the dump then fails to parse.
        const gpa = std.testing.allocator;
        var cfg: Config = .{ .default_provider = "caf\xe9-provider" };
        defer cfg.providers.deinit(gpa);
        try cfg.providers.put(gpa, "caf\xe9", .{ .name = "caf\xe9", .base_url = "https://ex\xe9ample.test" });

        var out: std.Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        try cfg.writeJson(&out.writer, gpa);
        try std.testing.expect(std.mem.find(u8, out.written(), "default_provider\": \"caf") != null);

        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), out.written(), .{});
        try std.testing.expectEqualStrings("caf\u{FFFD}-provider", parsed.object.get("default_provider").?.string);
        // The key of a provider table came from the same file.
        const row = parsed.object.get("providers").?.object.get("caf\u{FFFD}").?.object;
        try std.testing.expectEqualStrings("https://ex\u{FFFD}ample.test", row.get("base_url").?.string);
    }

    test "writeJson redacts mcp_servers env and header values, keeping names" {
        const gpa = std.testing.allocator;
        var cfg: Config = .{ .default_provider = "deepseek" };
        defer cfg.providers.deinit(gpa);
        defer cfg.mcp_servers.deinit(gpa);
        try cfg.providers.put(gpa, "deepseek", .{
            .name = "deepseek",
            .base_url = "https://api.deepseek.com",
            .api_key_env = "DEEPSEEK_API_KEY",
            .default_model = "deepseek-chat",
        });
        try cfg.mcp_servers.put(gpa, "github", .{
            .transport = "stdio",
            .command = "github-mcp-server",
            // Third env entry: a `:`-bearing *value* under an `=` separator,
            // the mirror of the header case below. `=` must win there.
            .env = &.{ "GITHUB_TOKEN=ghp_super_secret_abc123", "PLAIN", "PROXY_URL=http://u:p_secret_pass@host" },
            // Third header entry: a base64 `Basic` credential, so the value
            // half ends in `=` padding. Preferring `=` over `:` cut past the
            // whole credential and printed it one character short.
            .headers = &.{ "Authorization: Bearer tok_very_secret", "X-No-Value", "Proxy-Authorization: Basic dXNlcjpwYXNzd29yZA==" },
        });

        var out: std.Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        try cfg.writeJson(&out.writer, gpa);

        // Token values never reach the dump at all...
        try std.testing.expect(std.mem.find(u8, out.written(), "ghp_super_secret_abc123") == null);
        try std.testing.expect(std.mem.find(u8, out.written(), "tok_very_secret") == null);
        try std.testing.expect(std.mem.find(u8, out.written(), "p_secret_pass") == null);
        try std.testing.expect(std.mem.find(u8, out.written(), "dXNlcjpwYXNzd29yZA") == null);
        try std.testing.expect(std.mem.find(u8, out.written(), "Basic") == null);
        // ...and the field keeps its shape: names only, separators cut.
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), out.written(), .{});
        const row = parsed.object.get("mcp_servers").?.object.get("github").?.object;
        const env = row.get("env").?.array;
        try std.testing.expectEqual(@as(usize, 3), env.items.len);
        try std.testing.expectEqualStrings("GITHUB_TOKEN", env.items[0].string);
        try std.testing.expectEqualStrings("PLAIN", env.items[1].string);
        try std.testing.expectEqualStrings("PROXY_URL", env.items[2].string);
        const headers = row.get("headers").?.array;
        try std.testing.expectEqual(@as(usize, 3), headers.items.len);
        try std.testing.expectEqualStrings("Authorization", headers.items[0].string);
        try std.testing.expectEqualStrings("X-No-Value", headers.items[1].string);
        try std.testing.expectEqualStrings("Proxy-Authorization", headers.items[2].string);
    }

    /// Loads `file_name` (TOML) plus `local_file_name` (if present) from
    /// `dir`. All returned strings are allocated in `arena`.
    pub fn load(io: std.Io, arena: std.mem.Allocator, dir: std.Io.Dir, file_name: []const u8, local_file_name: []const u8) !Config {
        return loadWithProfile(io, arena, dir, file_name, local_file_name, null);
    }

    pub fn loadWithProfile(io: std.Io, arena: std.mem.Allocator, dir: std.Io.Dir, file_name: []const u8, local_file_name: []const u8, profile: ?[]const u8) !Config {
        return loadInner(io, arena, dir, file_name, local_file_name, profile, true);
    }

    /// `apply_catalog` false skips `applyCatalogSpecs`, which reads and scans
    /// the ~4 MB models.dev snapshot. Only `loadQuiet` passes false: it wants
    /// one `[modules]` flag, and the catalog fills nothing outside `[models]`.
    fn loadInner(io: std.Io, arena: std.mem.Allocator, dir: std.Io.Dir, file_name: []const u8, local_file_name: []const u8, profile: ?[]const u8, apply_catalog: bool) !Config {
        if (!diagnostics_suppressed) last_load_diagnostic = false;
        const base = (try loadFile(io, arena, dir, file_name, .required)).?;
        var cfg = base.cfg;
        if (cfg.default_provider_present) cfg.default_provider_from = base.path;
        if (try loadFile(io, arena, dir, local_file_name, .optional)) |local| {
            try merge(&cfg, local.cfg, arena);
            // Applied after merge so a local `[models."..."]` entry can override
            // or add models even when `[providers.<name>]` replaced the base entry.
            if (local.models_table) |models| try distributeModels(arena, &cfg, models);
            // merge() only takes default_provider when the local file named
            // one, so the provenance has to move on exactly the same condition.
            if (local.cfg.default_provider_present) cfg.default_provider_from = local.path;
        }
        // Named profile overlay: `profiles/<name>.toml` between local and env/flags.
        // The startup-set overlay (setProfileOverlay, from --profile) applies to
        // every load; an explicit `profile` argument wins over it.
        const named_profile = if (profile) |p| p else overlay_profile;
        if (named_profile) |prof| if (prof.len > 0) {
            const prof_path = try std.fmt.allocPrint(arena, "profiles/{s}.toml", .{prof});
            if (try loadFile(io, arena, dir, prof_path, .overlay)) |loaded| {
                try merge(&cfg, loaded.cfg, arena);
                // Deferred like the local file's: read against the merged
                // config, so a profile can add a model to a provider only the
                // base file declares without redeclaring the provider.
                if (loaded.models_table) |models| try distributeModels(arena, &cfg, models);
                if (loaded.cfg.default_provider_present) cfg.default_provider_from = loaded.path;
            }
            // `profiles/<name>.local.toml`: the checkout-private half of a
            // named profile, exactly as `config.local.toml` is of the base
            // file, and `.optional` for the same reason. PRD 0042 Goal 1
            // names it; only `profiles/<name>.toml` was ever built as a path,
            // so the file was silently ignored.
            const prof_local_path = try std.fmt.allocPrint(arena, "profiles/{s}.local.toml", .{prof});
            if (try loadFile(io, arena, dir, prof_local_path, .optional)) |loaded| {
                try merge(&cfg, loaded.cfg, arena);
                if (loaded.models_table) |models| try distributeModels(arena, &cfg, models);
                if (loaded.cfg.default_provider_present) cfg.default_provider_from = loaded.path;
            }
        };
        // Checked on the merged result rather than per file. A local override
        // that only sets, say, `default_provider` has no "providers" section by
        // design, and warning about it points at a config that is in fact fine.
        if (cfg.providers.count() > 0) try validateProviderModels(&cfg);
        if (apply_catalog) applyCatalogSpecs(io, arena, dir, &cfg);
        if (cfg.providers.count() == 0) {
            cfgLog(.warn, "config {s}: no providers defined", .{base.path});
        } else if (cfg.providers.get(cfg.default_provider) == null) {
            // Otherwise a typo'd default_provider loads clean and only fails
            // on the first chat request, far from the config that caused it.
            cfgLog(.error_, "default_provider '{s}' is not in \"providers\"", .{cfg.default_provider});
            return error.DefaultProviderUnknown;
        }
        try validateToolResultPrune(cfg.agent);
        try validateRepeatToolThresholds(cfg.agent.repeat_tool_thresholds);
        validateAdvisorProvider(&cfg);
        // First boot: neither file named an instance, so `cfg.instance.name`
        // is the Io-seeded fallback from `defaultInstName`, which would pick
        // a *different* name next launch. Persist it once so the instance
        // keeps a stable identity (mesh, chat, run logs) across restarts.
        // Best-effort: a read-only checkout keeps working off the in-memory
        // fallback, it just re-rolls the name every launch.
        if (!cfg.instance_present) {
            persistInstanceName(io, arena, dir, local_file_name, cfg.instance.name);
        }
        return cfg;
    }

    /// Appends an `[instance]` table naming `name` to `local_file_name`,
    /// creating the file if absent. Swallows errors: this only runs on the
    /// happy path of "no instance configured yet", never something a caller
    /// should have to handle to get a working `Config`.
    fn persistInstanceName(io: std.Io, arena: std.mem.Allocator, dir: std.Io.Dir, local_file_name: []const u8, name: []const u8) void {
        const existing = dir.readFileAlloc(io, local_file_name, arena, .limited(1 << 20)) catch |err| switch (err) {
            error.FileNotFound => "",
            else => return,
        };
        const sep = if (existing.len == 0 or std.mem.endsWith(u8, existing, "\n\n"))
            ""
        else if (std.mem.endsWith(u8, existing, "\n"))
            "\n"
        else
            "\n\n";
        const content = std.fmt.allocPrint(arena, "{s}{s}[instance]\nname = \"{s}\"\n", .{
            existing,
            sep,
            name,
        }) catch return;
        atomic_write.writeFile(io, dir, local_file_name, content) catch |err| {
            cfgLog(.warn, "config: could not persist instance name to {s}: {s}", .{ local_file_name, @errorName(err) });
        };
    }

    /// The startup dotenv probe needs to know whether `[modules] dotenv` is
    /// enabled, but the command that follows owns the operator-facing error.
    /// Suppressing this speculative read prevents printing every diagnostic
    /// twice when configuration is invalid.
    pub fn loadQuiet(io: std.Io, arena: std.mem.Allocator, dir: std.Io.Dir, file_name: []const u8, local_file_name: []const u8) !Config {
        const prior = diagnostics_suppressed;
        diagnostics_suppressed = true;
        defer diagnostics_suppressed = prior;
        // No catalog: the caller reads `modules.dotenv` and throws the rest
        // away, and the command behind it loads again in full moments later.
        // Applying specs here read and walked the whole models.dev snapshot a
        // second time on every single invocation.
        return loadInner(io, arena, dir, file_name, local_file_name, null, false);
    }

    /// Returns and clears the operator-facing diagnostic emitted by the most
    /// recent load on this thread. The CLI uses this to avoid appending a bare
    /// implementation error name after an actionable configuration report.
    pub fn takeLoadDiagnostic() bool {
        const had_diagnostic = last_load_diagnostic;
        last_load_diagnostic = false;
        return had_diagnostic;
    }

    /// `[advisor].provider` naming a provider the config does not declare.
    /// A warning, not an error: the advisor is off by default and its own
    /// review path already skips cleanly, so a config that does not enable it
    /// has nothing to be wrong about. What it must not be is silent, since the
    /// only other sign is a `.debug` line on the first turn of every run.
    fn validateAdvisorProvider(cfg: *const Config) void {
        const name = cfg.advisor.provider;
        if (name.len == 0) return;
        if (cfg.providers.get(name) == null) {
            cfgLog(.warn, "[advisor].provider \"{s}\" is not in \"providers\"; the post-turn review is skipped", .{name});
        }
    }

    fn validateToolResultPrune(agent: Agent) !void {
        if (agent.tool_result_prune_bytes == 0) return;
        const kept = agent.tool_result_prune_head_bytes + @import("util/tool_out.zig").prune_marker.len + agent.tool_result_prune_tail_bytes;
        if (kept < agent.tool_result_prune_bytes) return;
        cfgLog(.error_, "agent tool-result pruning keeps {d} bytes but threshold is {d}", .{ kept, agent.tool_result_prune_bytes });
        return error.InvalidToolResultPruneConfig;
    }

    fn validateRepeatToolThresholds(thresholds: []const u32) !void {
        if (thresholds.len == 0) {
            cfgLog(.error_, "agent.repeat_tool_thresholds must not be empty", .{});
            return error.InvalidRepeatToolThresholds;
        }
        for (thresholds, 0..) |threshold, i| {
            if (threshold < 2) {
                cfgLog(.error_, "agent.repeat_tool_thresholds value {d} must be at least 2", .{threshold});
                return error.InvalidRepeatToolThresholds;
            }
            for (thresholds[0..i]) |previous| if (previous == threshold) {
                cfgLog(.error_, "agent.repeat_tool_thresholds contains duplicate value {d}", .{threshold});
                return error.InvalidRepeatToolThresholds;
            };
        }
    }

    /// How one file in the overlay stack is read. `required` is the base
    /// file: it must exist, and its `[models."..."]` table is distributed
    /// against its own `[providers]` right away. `optional` (the local
    /// override) and `overlay` (a named profile) both defer that table to
    /// `loadInner`, so either file can add a model to a provider only the
    /// base declares; they differ in whether a missing file is an error and,
    /// when it is, in which error: `required` gives `error.MissingConfig`,
    /// `overlay` gives `error.MissingProfile` so the report can name the
    /// profile instead of the base config.
    const LoadMode = enum { required, optional, overlay };

    /// A parsed config file plus the path it came from, kept so
    /// default_provider provenance can name its source file. For the optional
    /// local file, `models_table` is deferred: entries are applied onto the
    /// merged base config in `load()` so a checkout-private file can add models
    /// without repeating every `[providers.<name>]` stanza.
    const Loaded = struct {
        cfg: Config,
        path: []const u8,
        models_table: ?json.Value = null,
    };

    /// TOML only: the requested file is read and parsed as TOML, full stop.
    /// A `.json` sibling fallback existed briefly during the JSON->TOML
    /// migration and was removed on purpose -- TOML is canonical, and a
    /// half-supported legacy format that only sometimes applies is worse
    /// than an error telling the user to convert the file.
    fn loadFile(io: std.Io, arena: std.mem.Allocator, dir: std.Io.Dir, file_name: []const u8, mode: LoadMode) !?Loaded {
        const raw = dir.readFileAlloc(io, file_name, arena, .limited(1 << 20)) catch |err| switch (err) {
            error.FileNotFound => switch (mode) {
                .required => return error.MissingConfig,
                // A distinct error, and a line naming the file: `.overlay`
                // used to reuse `.required`'s `error.MissingConfig`, so a
                // typo'd `--profile` was reported as "config.toml not found;
                // run `clanker setup` to create one" -- a file that exists,
                // and a remedy that cannot help.
                .overlay => {
                    // `last_load_diagnostic` stays unset on purpose --
                    // setting it would replace main.zig's MissingProfile
                    // hint with the generic "correct the setting reported
                    // above", and there is no setting to correct.
                    cfgLog(.error_, "config: --profile names {s}, which does not exist", .{file_name});
                    return error.MissingProfile;
                },
                .optional => return null,
            },
            else => return err,
        };
        var parse_line: ?usize = null;
        const root = toml_bridge.parseToJsonValueAtLine(arena, raw, &parse_line) catch |err| {
            logTomlSyntaxError(file_name, parse_line, err);
            return err;
        };
        const obj = switch (root) {
            .object => |o| o,
            else => return error.ConfigNotObject,
        };
        const prior_source = diagnostic_source;
        const prior_scope = diagnostic_scope;
        const prior_emitted = diagnostic_emitted;
        diagnostic_source = .{ .file_name = file_name, .raw = raw };
        diagnostic_scope = "";
        diagnostic_emitted = false;
        defer {
            diagnostic_source = prior_source;
            diagnostic_scope = prior_scope;
            diagnostic_emitted = prior_emitted;
        }
        var cfg = parseConfig(io, arena, root) catch |err| {
            // Every helper below emits a detailed error at the field that
            // rejected the value. This fallback protects a new validation
            // path from regressing to an opaque error while it is being added.
            if (!diagnostic_emitted) logUndiagnosedError(err);
            return err;
        };
        const models_table = obj.get("models");
        if (mode == .required) {
            if (models_table) |models| try distributeModels(arena, &cfg, models);
        }
        return .{
            .cfg = cfg,
            .path = file_name,
            .models_table = if (mode == .required) null else models_table,
        };
    }

    fn parseConfig(io: std.Io, arena: std.mem.Allocator, root: json.Value) !Config {
        var cfg = Config{};
        const obj = switch (root) {
            .object => |o| o,
            else => return error.ConfigNotObject,
        };
        warnUnknownKeys(obj, &.{
            "default_provider", "agent",    "improve", "providers",
            "models",           "instance", "peers",   "notify",
            "chatrooms",        "modules",  "web",     "memory",
            "serve",            "tui",      "advisor", "hooks",
            "ttsr",             "kernel",   "debug",   "mesh",
            "mcp_servers",
        }, "config");

        if (obj.get("default_provider")) |v| {
            const name = try jsonStr(v, "default_provider");
            // "Set to empty" is not "unset": an empty name matches no
            // provider, and the load would go on to report it as a missing
            // provider rather than as the typo'd value it is.
            if (name.len == 0) {
                cfgLog(.error_, "\"default_provider\" must name a provider, or be omitted to take the built-in default", .{});
                return error.DefaultProviderEmpty;
            }
            cfg.default_provider = name;
            cfg.default_provider_present = true;
        }
        if (obj.get("agent")) |v| {
            const parsed = try parseAgent(arena, v);
            cfg.agent = parsed.agent;
            cfg.agent_fields = parsed.fields;
            cfg.agent_present = true;
        }
        if (obj.get("improve")) |v| {
            cfg.improve = try parseImprove(arena, v);
            cfg.improve_present = true;
        }
        if (obj.get("advisor")) |v| {
            cfg.advisor = try parseAdvisor(v);
            cfg.advisor_present = true;
        }
        if (obj.get("hooks")) |v| {
            cfg.hooks = try parseHooks(v);
            cfg.hooks_present = true;
        }
        if (obj.get("ttsr")) |v| {
            cfg.ttsr = try parseTtsr(arena, v);
            cfg.ttsr_present = true;
        }
        if (obj.get("kernel")) |v| {
            cfg.kernel = try parseKernel(v);
            cfg.kernel_present = true;
        }
        if (obj.get("debug")) |v| {
            cfg.debug = try parseDebug(arena, v);
            cfg.debug_present = true;
        }
        if (obj.get("mesh")) |v| {
            cfg.mesh = try parseMesh(v);
            cfg.mesh_present = true;
        }
        if (obj.get("mcp_servers")) |v| {
            const mobj = switch (v) {
                .object => |o| o,
                else => return error.McpServersNotObject,
            };
            var it = mobj.iterator();
            while (it.next()) |kv| {
                const s = try parseMcpServer(arena, kv.key_ptr.*, kv.value_ptr.*);
                try cfg.mcp_servers.put(arena, kv.key_ptr.*, s);
            }
        }
        if (obj.get("providers")) |v| {
            const pobj = switch (v) {
                .object => |o| o,
                else => return error.ProvidersNotObject,
            };
            var it = pobj.iterator();
            while (it.next()) |kv| {
                const p = try parseProvider(arena, kv.key_ptr.*, kv.value_ptr.*);
                try cfg.providers.put(arena, kv.key_ptr.*, p);
            }
        }
        if (obj.get("instance")) |v| {
            cfg.instance = try parseInstance(io, arena, v);
            cfg.instance_present = true;
        } else {
            // Only a fallback when nothing parsed one yet: a later local file
            // without an "instance" section must not clobber a named instance
            // with a default rolled from the Io seam (merge() checks
            // instance_present).
            if (!cfg.instance_present) cfg.instance.name = try defaultInstName(io, arena);
        }
        if (obj.get("serve")) |v| {
            const parsed = try parseServe(arena, v);
            cfg.serve = parsed.serve;
            cfg.serve_fields = parsed.fields;
            cfg.serve_present = true;
        }
        if (obj.get("peers")) |v| {
            cfg.peers = try parsePeers(arena, v);
            cfg.peers_present = true;
        }
        if (obj.get("web")) |v| {
            cfg.web = try parseWeb(arena, v);
            cfg.web_present = true;
        }
        if (obj.get("notify")) |v| {
            cfg.notify = try parseNotify(arena, v);
            cfg.notify_present = true;
        }
        if (obj.get("tui")) |v| {
            cfg.tui = try parseTui(arena, v);
            cfg.tui_present = true;
        }
        if (obj.get("chatrooms")) |v| {
            cfg.chatrooms = try parseChatrooms(arena, v);
            cfg.chatrooms_present = true;
        }
        if (obj.get("memory")) |v| {
            cfg.memory = try parseMemory(arena, v);
            cfg.memory_present = true;
        }
        if (obj.get("modules")) |v| {
            const parsed = try parseModules(arena, v);
            cfg.modules = parsed.modules;
            cfg.modules_fields = parsed.fields;
            cfg.modules_present = true;
        }
        // Which keys each flat section actually carried, recorded from the
        // file itself so merge() can copy field by field. Read here, at one
        // place, rather than as a bool-per-field mirror inside each parse
        // function: a section with fifty keys would need fifty hand-written
        // lines that silently rot when a key is added to the struct and not
        // to the mirror.
        inline for (.{
            .{ "improve", Improve },
            .{ "instance", Instance },
            .{ "web", Web },
            .{ "notify", Notify },
            .{ "tui", Tui },
            .{ "advisor", Advisor },
            .{ "hooks", Hooks },
            .{ "ttsr", Ttsr },
            .{ "kernel", Kernel },
            .{ "debug", Debug },
            .{ "mesh", Mesh },
            .{ "chatrooms", Chatrooms },
        }) |section| {
            if (obj.get(section[0])) |v| {
                @field(cfg, section[0] ++ "_keys") = try presentSectionKeys(arena, section[1], v);
            }
        }
        if (obj.get("memory")) |v| {
            cfg.memory_keys = try presentMemoryKeys(arena, v);
        }
        return cfg;
    }

    /// The section keys present in `v`, named as the fields of `T`. Every
    /// flat section's TOML key is its field name, which is what makes this
    /// one generic walk correct for all of them.
    fn presentSectionKeys(arena: std.mem.Allocator, comptime T: type, v: json.Value) ![]const []const u8 {
        const obj = switch (v) {
            .object => |o| o,
            else => return error.SectionNotObject,
        };
        var keys: std.ArrayList([]const u8) = .empty;
        inline for (@typeInfo(T).@"struct".fields) |f| {
            if (obj.get(f.name) != null) try keys.append(arena, f.name);
        }
        return keys.toOwnedSlice(arena);
    }

    /// `memory` is the one section whose key is not its field name: a
    /// `[memory.vector]` sub-table carries `vector_top_k` and
    /// `vector_threshold` together, so the sub-table's presence is what
    /// decides both.
    fn presentMemoryKeys(arena: std.mem.Allocator, v: json.Value) ![]const []const u8 {
        const obj = switch (v) {
            .object => |o| o,
            else => return error.SectionNotObject,
        };
        var keys: std.ArrayList([]const u8) = .empty;
        if (obj.get("backend") != null) try keys.append(arena, "backend");
        if (obj.get("vector") != null) try keys.append(arena, "vector");
        return keys.toOwnedSlice(arena);
    }

    /// Copy from `src` into `dst` exactly the fields `keys` names.
    fn applySectionFields(comptime T: type, dst: *T, src: T, keys: []const []const u8) void {
        if (keys.len == 0) return;
        inline for (@typeInfo(T).@"struct".fields) |f| {
            for (keys) |k| {
                if (std.mem.eql(u8, k, f.name)) @field(dst, f.name) = @field(src, f.name);
            }
        }
    }

    /// `applySectionKeys` for `memory`'s `vector` sub-table, which sets two
    /// fields under one key.
    fn applyMemoryKeys(dst: *Memory, src: Memory, keys: []const []const u8) void {
        for (keys) |k| {
            if (std.mem.eql(u8, k, "backend")) dst.backend = src.backend;
            if (std.mem.eql(u8, k, "vector")) {
                dst.vector_top_k = src.vector_top_k;
                dst.vector_threshold = src.vector_threshold;
            }
        }
    }

    fn parseProvider(arena: std.mem.Allocator, name: []const u8, v: json.Value) !Provider {
        const prior_scope = diagnostic_scope;
        diagnostic_scope = "providers";
        defer diagnostic_scope = prior_scope;
        const obj = switch (v) {
            .object => |o| o,
            else => return error.ProviderNotObject,
        };
        var p = Provider{
            .name = name,
            .base_url = try jsonStr(try required(obj, "base_url", "providers.<name>.base_url", "base_url = \"https://api.example.com\""), "providers.<name>.base_url"),
        };
        warnUnknownKeys(obj, &.{
            "base_url",
            "kind",
            "project",
            "location",
            "api_key_env",
            "auth",
            "oauth_plugin",
            "service_account_file",
            "path",
            "api_version",
            "default_model",
            "rpm",
            "tool_schema",
            "thinking_schema",
            "reasoning_format",
            "check_timeout_seconds",
            "extra_body",
            "cache_ttl_ms",
            // Legacy names: flagged with a dedicated error below, not a warning.
            "model",
            "models",
            "max_tokens",
            "context_window",
            "temperature",
            "top_p",
            "reasoning_effort",
        }, name);
        // Settings that belong to a model are rejected on the provider: they
        // differ per model on the same endpoint, and silently accepting them
        // here is how a config ends up meaning something other than it reads.
        if (obj.get("model") != null) {
            cfgLog(.error_, "provider '{s}': \"model\" was replaced by the top-level \"models\" table. Add [models.\"{s}/<name>\"] with \"provider\": \"{s}\", and set \"default_model\": \"<name>\" if there is more than one", .{ name, name, name });
            return error.ProviderLegacyModelFields;
        }
        if (obj.get("models") != null) {
            cfgLog(.error_, "provider '{s}': \"models\" moved out of the provider. Use the top-level [models.\"{s}/<name>\"] table with \"provider\": \"{s}\"", .{ name, name, name });
            return error.ProviderLegacyModelFields;
        }
        for ([_][]const u8{ "max_tokens", "context_window", "temperature", "top_p", "reasoning_effort" }) |legacy| {
            if (obj.get(legacy) != null) {
                cfgLog(.error_, "provider '{s}': \"{s}\" belongs to a model, not the provider. Move it into the top-level [models.\"{s}/<name>\"] table", .{ name, legacy, name });
                return error.ProviderLegacyModelFields;
            }
        }
        if (obj.get("kind")) |k| {
            const kind_str = try jsonStr(k, "kind");
            p.kind = ProviderKind.fromStr(kind_str) orelse {
                // The generic load-failure line promises "the setting named
                // by the preceding diagnostic", so name it: which provider,
                // which spelling, and what this binary accepts. The classic
                // way to hit this is a stale binary reading a config.toml
                // written for a newer one.
                cfgLog(.error_, "provider '{s}': unknown kind \"{s}\" (this binary accepts: {s})", .{ name, kind_str, ProviderKind.known_names });
                return error.UnknownProviderKind;
            };
        }
        if (obj.get("project")) |k| {
            p.project = try jsonStr(k, "project");
        }
        if (obj.get("location")) |k| {
            p.location = try jsonStr(k, "location");
        }
        if (obj.get("service_account_file")) |k| {
            p.service_account_file = try jsonStr(k, "service_account_file");
        }
        if (obj.get("api_key_env")) |k| {
            const env_name = try jsonStr(k, "api_key_env");
            // Same rule as [serve].proxy_token_env: a name no shell can
            // export reads as a provider with no credential, and the first
            // sign is a 401 from the upstream provider on the first chat
            // request rather than anything naming this line.
            if (!isEnvVarName(env_name)) {
                cfgLog(.error_, "provider '{s}': \"api_key_env\" must name an environment variable (letters, digits, '_', '.' and '-' only)", .{name});
                return error.ApiKeyEnvEmpty;
            }
            p.api_key_env = env_name;
        }
        if (obj.get("auth")) |k| {
            const s = try jsonStr(k, "auth");
            p.auth = AuthStrategy.fromStr(s) orelse {
                cfgLog(.error_, "provider '{s}': unknown auth \"{s}\" (expected \"api_key\", \"oauth_static\" or \"oauth_refresh\")", .{ name, s });
                return error.UnknownAuthStrategy;
            };
        }
        if (obj.get("oauth_plugin")) |k| {
            const name_value = try jsonStr(k, "oauth_plugin");
            if (name_value.len == 0) return error.OAuthPluginEmpty;
            p.oauth_plugin = name_value;
        }
        if (obj.get("path")) |k| {
            p.path = try jsonStr(k, "path");
        }
        if (obj.get("api_version")) |k| {
            p.api_version = try jsonStr(k, "api_version");
        }
        if (obj.get("default_model")) |k| {
            p.default_model = try jsonStr(k, "default_model");
        }
        if (obj.get("rpm")) |k| {
            p.rpm = try jsonUnsigned(u32, k, "rpm");
        }
        if (obj.get("tool_schema")) |k| {
            const s = try jsonStr(k, "tool_schema");
            p.tool_schema = ToolSchema.fromStr(s) orelse {
                cfgLog(.error_, "provider '{s}': tool_schema \"{s}\" is not one of \"openai\", \"none\"", .{ name, s });
                return error.UnknownToolSchema;
            };
        }
        if (obj.get("thinking_schema")) |k| {
            const s = try jsonStr(k, "thinking_schema");
            p.thinking_schema = ThinkingSchema.fromStr(s) orelse {
                cfgLog(.error_, "provider '{s}': thinking_schema \"{s}\" is not one of {s}", .{ name, s, ThinkingSchema.known_names });
                return error.UnknownThinkingSchema;
            };
        }
        if (obj.get("reasoning_format")) |k| {
            const s = try jsonStr(k, "reasoning_format");
            p.reasoning_format = ReasoningFormat.fromStr(s) orelse {
                cfgLog(.error_, "provider '{s}': reasoning_format \"{s}\" is not one of \"auto\", \"think_tag\", \"none\"", .{ name, s });
                return error.UnknownReasoningFormat;
            };
        }
        if (obj.get("check_timeout_seconds")) |k| {
            // 0 = no ceiling. A negative used to @intCast into a 4G hang.
            p.check_timeout_seconds = try jsonUnsigned(u32, k, "check_timeout_seconds");
        }
        if (obj.get("extra_body")) |eb| {
            p.extra_body = try parseExtraBody(arena, name, eb);
        }
        if (obj.get("cache_ttl_ms")) |k| {
            p.cache_ttl_ms = try jsonUnsigned(u64, k, "cache_ttl_ms");
        }

        // Some kinds address the model by project/location in the URL
        // (Vertex). Missing those only surfaces as error.VertexProjectMissing
        // on the first request, far from the config that caused it. A
        // credential file is optional at load: minting also reads gcloud ADC.
        // Which kinds that is lives on the provider vtable, not a kind check
        // here (config cannot name the kinds; the registry owns them).
        if (llm_registry.forKind(p.kind).auth.needs_project_location) {
            if (p.project.len == 0 or p.location.len == 0) {
                cfgLog(.error_, "provider '{s}': kind \"{s}\" requires \"project\" and \"location\"", .{ name, @tagName(p.kind) });
                return error.VertexProjectMissing;
            }
        } else if (!hasHttpScheme(p.base_url)) {
            // Same rule as `[[peers]].url` above, and the same one
            // `unconfiguredReason` applies, moved to load. A `base_url` with no
            // scheme (or empty) is not a provider that happens to be down:
            // `joinBaseAndPath` concatenates it with the wire path, so the
            // request goes out as a schemeless target and the first sign is an
            // opaque transport failure on the first chat request. Vertex kinds
            // are exempt above: their adapter builds the host from
            // project/location and legitimately carries an empty `base_url`.
            cfgLog(.error_, "provider '{s}': \"base_url\" must start with http:// or https://", .{name});
            return error.ProviderBaseUrlSchemeInvalid;
        }

        // Models are validated after the top-level "models" table is
        // distributed into each provider (distributeModels /
        // validateProviderModels below): at this point `p.models` is always
        // empty.
        return p;
    }

    fn writeJsonValueRaw(s: *std.json.Stringify, v: json.Value) std.Io.Writer.Error!void {
        switch (v) {
            .null => try s.write(null),
            .bool => |b| try s.write(b),
            .integer => |n| try s.write(n),
            .float => |n| try s.write(n),
            .number_string => |t| try s.write(t),
            .string => |t| try s.write(t),
            .array => |arr| {
                try s.beginArray();
                for (arr.items) |item| try writeJsonValueRaw(s, item);
                try s.endArray();
            },
            .object => |map| {
                try s.beginObject();
                var it = map.iterator();
                while (it.next()) |kv| {
                    try s.objectField(kv.key_ptr.*);
                    try writeJsonValueRaw(s, kv.value_ptr.*);
                }
                try s.endObject();
            },
        }
    }

    fn parseExtraBody(arena: std.mem.Allocator, name: []const u8, eb: json.Value) ![]const u8 {
        switch (eb) {
            .object => {
                var w: std.Io.Writer.Allocating = .init(arena);
                var s = std.json.Stringify{ .writer = &w.writer, .options = .{} };
                writeJsonValueRaw(&s, eb) catch {
                    cfgLog(.error_, "provider '{s}': extra_body could not be serialized", .{name});
                    return error.ExtraBodyNotObject;
                };
                return w.toOwnedSlice();
            },
            .string => |str| {
                const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, str, .{}) catch {
                    cfgLog(.error_, "provider '{s}': extra_body string is not JSON", .{name});
                    return error.ExtraBodyNotObject;
                };
                if (parsed != .object) {
                    cfgLog(.error_, "provider '{s}': extra_body must be a JSON object", .{name});
                    return error.ExtraBodyNotObject;
                }
                return str;
            },
            else => {
                cfgLog(.error_, "provider '{s}': extra_body must be a JSON object", .{name});
                return error.ExtraBodyNotObject;
            },
        }
    }

    /// Reads the top-level "models" table (keyed `"<provider>/<model>"`, each
    /// entry naming its own `"provider"`) and distributes each entry into
    /// that provider's `Provider.models` map. Kept separate from
    /// `parseProvider` because a model's home provider must already exist in
    /// `cfg.providers` before it can be filed there.
    fn distributeModels(arena: std.mem.Allocator, cfg: *Config, v: json.Value) !void {
        const models_obj = switch (v) {
            .object => |o| o,
            else => return error.ModelsNotObject,
        };
        var it = models_obj.iterator();
        while (it.next()) |kv| {
            const key = kv.key_ptr.*;
            const entry_obj = switch (kv.value_ptr.*) {
                .object => |o| o,
                else => return error.ModelNotObject,
            };
            const provider_name = try jsonStr(try required(entry_obj, "provider", "models.<name>.provider", "provider = \"provider-name\""), "models.<name>.provider");
            const p = cfg.providers.getPtr(provider_name) orelse {
                cfgLog(.error_, "models[\"{s}\"]: provider '{s}' is not declared under \"providers\"", .{ key, provider_name });
                return error.ModelUnknownProvider;
            };
            const prefix_len = provider_name.len + 1; // "<provider>/"
            if (key.len <= prefix_len or !std.mem.startsWith(u8, key, provider_name) or key[provider_name.len] != '/') {
                cfgLog(.error_, "models[\"{s}\"]: key must be \"{s}/<model-name>\" to match \"provider\": \"{s}\"", .{ key, provider_name, provider_name });
                return error.ModelKeyProviderMismatch;
            }
            const model_name = key[prefix_len..];
            const m = try parseModel(arena, model_name, kv.value_ptr.*);
            try p.models.put(arena, model_name, m);
        }
    }

    /// One shape, checked at startup: a provider names its models and picks
    /// one. Both failures below would otherwise surface as a confusing error
    /// on the first request instead of at load.
    fn validateProviderModels(cfg: *Config) !void {
        var it = cfg.providers.iterator();
        while (it.next()) |kv| {
            const name = kv.key_ptr.*;
            const p = kv.value_ptr;
            if (p.models.count() == 0) {
                cfgLog(.error_, "provider '{s}': no models declared (add a [models.\"{s}/<name>\"] entry)", .{ name, name });
                return error.ProviderMissingModel;
            }
            if (p.default_model.len == 0) {
                // One model is unambiguous, so naming it twice is noise.
                // With several, the loader must not guess: `keys()[0]` is
                // hash-bucket order (the TOML bridge parses tables into a
                // StringHashMap), not document order or author intent, so a
                // provider with two models silently served whichever one the
                // map happened to see first.
                if (p.models.count() == 1) {
                    p.default_model = p.models.keys()[0];
                } else {
                    cfgLog(.error_, "provider '{s}': several models declared but no \"default_model\" set; set \"default_model\" on [providers.{s}] to pick the active one", .{ name, name });
                    return error.ProviderDefaultModelMissing;
                }
            }
            if (p.models.get(p.default_model) == null) {
                cfgLog(.error_, "provider '{s}': default_model '{s}' is not in its models", .{ name, p.default_model });
                return error.ProviderDefaultModelUnknown;
            }
            var model_it = p.models.iterator();
            while (model_it.next()) |mkv| {
                try validateModelParams(name, mkv.key_ptr.*, mkv.value_ptr.*);
            }
        }
    }

    /// Fill unset model specs from the models.dev snapshot in `dir`. A
    /// written `context_window` / `max_tokens` / cost / capabilities /
    /// display wins. Missing snapshot is a no-op: load never downloads.
    fn applyCatalogSpecs(io: std.Io, arena: std.mem.Allocator, dir: std.Io.Dir, cfg: *Config) void {
        const body = models_dev.readLocal(io, dir, arena) orelse return;
        // The snapshot is ~4 MB and this runs on every `Config.load`, so it is
        // split into raw top-level spans in one byte pass and only the spans
        // that match a configured provider reach `std.json`. Parsing the whole
        // file into a `std.json.Value` tree cost ~350 ms of CPU per CLI
        // invocation for the few kilobytes of it any config actually reads.
        const members = models_dev.topLevelMembers(arena, body);
        if (members.len == 0) return;
        // Built once for the whole provider loop: the per-member `api`/`env`
        // extraction it replaces used to run once per configured provider.
        const index = models_dev.indexProviders(arena, members);
        var it = cfg.providers.iterator();
        while (it.next()) |pkv| {
            const p = pkv.value_ptr;
            const span = models_dev.findProviderSpan(arena, index, p.name, p.base_url, p.api_key_env) orelse continue;
            // Scanned, not parsed. The matched provider's `models` object is
            // nearly all of its bytes -- for an aggregator like OpenRouter
            // that is hundreds of models -- and a config names two or three
            // of them. Parsing the provider into a `std.json.Value` tree
            // materialised the whole subtree on every `Config.load`; only the
            // configured models' spans reach `std.json` now.
            const models_raw = models_dev.modelsSpan(span) orelse continue;
            var mit = p.models.iterator();
            while (mit.next()) |mkv| {
                const key = mkv.key_ptr.*;
                const m = mkv.value_ptr;
                const sku = m.wireName(key);
                const model_span = models_dev.findModelSpan(models_raw, sku) orelse
                    models_dev.findModelSpan(models_raw, key) orelse continue;
                const cat_m = std.json.parseFromSliceLeaky(std.json.Value, arena, model_span, .{ .ignore_unknown_fields = true }) catch continue;
                const spec = models_dev.specs(arena, cat_m) catch continue;
                if (!m.context_window_set) {
                    if (spec.context_window) |c| m.context_window = c;
                }
                if (!m.max_tokens_set) {
                    if (spec.max_tokens) |t| m.max_tokens = t;
                }
                // Negative catalog prices are refused here too: the snapshot
                // is fetched data, and `validateModelParams` ran before it
                // was applied, so a negative rate would otherwise reach the
                // ledger unvalidated (see `sanitizedCost`).
                if (m.cost_per_1m_input == null) if (spec.cost_per_1m_input) |c| {
                    if (std.math.isFinite(c) and c >= 0) m.cost_per_1m_input = c;
                };
                if (m.cost_per_1m_output == null) if (spec.cost_per_1m_output) |c| {
                    if (std.math.isFinite(c) and c >= 0) m.cost_per_1m_output = c;
                };
                if (m.display == null) m.display = spec.display;
                if (m.capabilities.len == 0 and spec.capabilities.len > 0) m.capabilities = spec.capabilities;
            }
        }
    }

    fn validateModelParams(provider_name: []const u8, model_name: []const u8, m: Model) !void {
        // `isFinite` first in each range test: every `<`/`>` on NaN is false,
        // so a NaN temperature/cost passed every range check below (inf
        // costs passed `>= 0` too) and reached sampling params / the cost
        // ledger, where it was only caught downstream or not at all.
        if (m.temperature) |t| {
            if (!std.math.isFinite(t) or t < 0 or t > 2) {
                cfgLog(.error_, "models[\"{s}/{s}\"]: temperature {d} is outside 0..2", .{ provider_name, model_name, t });
                return error.ModelTemperatureOutOfRange;
            }
        }
        if (m.top_p) |p| {
            if (!std.math.isFinite(p) or p < 0 or p > 1) {
                cfgLog(.error_, "models[\"{s}/{s}\"]: top_p {d} is outside 0..1", .{ provider_name, model_name, p });
                return error.ModelTopPOutOfRange;
            }
        }
        if (m.cost_per_1m_input) |c| {
            if (!std.math.isFinite(c) or c < 0) {
                cfgLog(.error_, "models[\"{s}/{s}\"]: cost_per_1m_input must be a finite number >= 0", .{ provider_name, model_name });
                return error.ModelCostOutOfRange;
            }
        }
        if (m.cost_per_1m_output) |c| {
            if (!std.math.isFinite(c) or c < 0) {
                cfgLog(.error_, "models[\"{s}/{s}\"]: cost_per_1m_output must be a finite number >= 0", .{ provider_name, model_name });
                return error.ModelCostOutOfRange;
            }
        }
        // A model entry overrides its provider's base_url for URL building
        // (`wireProvider`), so the provider-level scheme check never sees this
        // string: a bare host here reaches the HTTP client as a schemeless
        // target and the only sign is a transport failure on the first request
        // through that model, with nothing naming the line that caused it.
        if (m.base_url.len > 0 and !hasHttpScheme(m.base_url)) {
            cfgLog(.error_, "models[\"{s}/{s}\"]: \"base_url\" must start with http:// or https://", .{ provider_name, model_name });
            return error.ModelBaseUrlSchemeInvalid;
        }
    }

    fn parseModel(arena: std.mem.Allocator, name: []const u8, v: json.Value) !Model {
        const prior_scope = diagnostic_scope;
        diagnostic_scope = "models";
        defer diagnostic_scope = prior_scope;
        const obj = switch (v) {
            .object => |o| o,
            else => return error.ModelNotObject,
        };
        var m = Model{};
        warnUnknownKeys(obj, &.{
            // "provider" is consumed by distributeModels (which provider this
            // entry belongs to, before the table-key prefix is stripped down
            // to the bare model name passed in here), accepted, not unknown.
            "provider",
            "enabled",
            "id",
            "context_window",
            "max_tokens",
            "temperature",
            "top_p",
            "reasoning_effort",
            "display",
            "cost_per_1m_input",
            "cost_per_1m_output",
            "capabilities",
            "category",
            "rpm",
            "tool_schema",
            "thinking_schema",
            "reasoning_format",
            "base_url",
            "path",
        }, name);
        if (obj.get("enabled")) |k| m.enabled = try jsonBool(k, "enabled");
        if (obj.get("id")) |k| m.id = try jsonStr(k, "id");
        if (obj.get("context_window")) |k| {
            m.context_window = try jsonUnsigned(u32, k, "context_window");
            m.context_window_set = true;
        }
        if (obj.get("max_tokens")) |k| {
            m.max_tokens = try jsonUnsigned(u32, k, "max_tokens");
            m.max_tokens_set = true;
        }
        if (obj.get("temperature")) |k| m.temperature = try jsonFloat(k, "temperature");
        if (obj.get("top_p")) |k| m.top_p = try jsonFloat(k, "top_p");
        if (obj.get("reasoning_effort")) |k| {
            const s = try jsonStr(k, "reasoning_effort");
            m.reasoning_effort = ReasoningEffort.fromStr(s) orelse {
                cfgLog(.error_, "models[\"{s}\"]: reasoning_effort \"{s}\" is not one of \"none\", \"low\", \"medium\", \"high\", \"max\"", .{ name, s });
                return error.UnknownReasoningEffort;
            };
        }
        if (obj.get("tool_schema")) |k| {
            const s = try jsonStr(k, "tool_schema");
            m.tool_schema = ToolSchema.fromStr(s) orelse {
                cfgLog(.error_, "models[\"{s}\"]: tool_schema \"{s}\" is not one of \"openai\", \"none\"", .{ name, s });
                return error.UnknownToolSchema;
            };
        }
        if (obj.get("thinking_schema")) |k| {
            const s = try jsonStr(k, "thinking_schema");
            m.thinking_schema = ThinkingSchema.fromStr(s) orelse {
                cfgLog(.error_, "models[\"{s}\"]: thinking_schema \"{s}\" is not one of {s}", .{ name, s, ThinkingSchema.known_names });
                return error.UnknownThinkingSchema;
            };
        }
        if (obj.get("reasoning_format")) |k| {
            const s = try jsonStr(k, "reasoning_format");
            m.reasoning_format = ReasoningFormat.fromStr(s) orelse {
                cfgLog(.error_, "models[\"{s}\"]: reasoning_format \"{s}\" is not one of \"auto\", \"think_tag\", \"none\"", .{ name, s });
                return error.UnknownReasoningFormat;
            };
        }
        if (obj.get("base_url")) |k| m.base_url = try jsonStr(k, "base_url");
        if (obj.get("path")) |k| m.path = try jsonStr(k, "path");
        if (obj.get("display")) |k| m.display = try jsonStr(k, "display");
        if (obj.get("cost_per_1m_input")) |k| m.cost_per_1m_input = try jsonFloat(k, "cost_per_1m_input");
        if (obj.get("cost_per_1m_output")) |k| m.cost_per_1m_output = try jsonFloat(k, "cost_per_1m_output");
        if (obj.get("capabilities")) |k| {
            const arr = switch (k) {
                .array => |a| a,
                else => return error.CapabilitiesNotArray,
            };
            var caps: std.ArrayList([]const u8) = .empty;
            for (arr.items) |item| try caps.append(arena, try jsonStr(item, "capabilities[]"));
            m.capabilities = try caps.toOwnedSlice(arena);
        }
        if (obj.get("category")) |k| m.category = try jsonStr(k, "category");
        if (obj.get("rpm")) |k| m.rpm = try jsonUnsigned(u32, k, "rpm");
        return m;
    }

    fn parseInstance(io: std.Io, arena: std.mem.Allocator, v: json.Value) !Instance {
        const prior_scope = diagnostic_scope;
        diagnostic_scope = "instance";
        defer diagnostic_scope = prior_scope;
        const obj = switch (v) {
            .object => |o| o,
            else => return error.InstanceNotObject,
        };
        var inst = Instance{};
        warnUnknownKeys(obj, &.{ "name", "id" }, "instance");
        if (obj.get("name")) |k| {
            inst.name = try jsonStr(k, "name");
        } else {
            inst.name = try defaultInstName(io, arena);
        }
        if (obj.get("id")) |k| {
            inst.id = try jsonStr(k, "id");
        }
        return inst;
    }

    fn parseServe(arena: std.mem.Allocator, v: json.Value) !struct { serve: Serve, fields: ServeFields } {
        const prior_scope = diagnostic_scope;
        diagnostic_scope = "serve";
        defer diagnostic_scope = prior_scope;
        const obj = switch (v) {
            .object => |o| o,
            else => return error.ServeNotObject,
        };
        var s = Serve{};
        var f = ServeFields{};
        warnUnknownKeys(obj, &.{
            "host",
            "webui_port",
            "serve_as",
            "proxy",
            "proxy_port",
            "proxy_token_env",
            "proxy_aliases",
            "proxy_first_byte_timeout_s",
            "proxy_idle_timeout_s",
        }, "serve");
        if (obj.get("host")) |k| {
            // An empty host overrides the loopback default with a value that
            // cannot be bound, and it is not read as "unset" the way
            // CLANKER_HOST="" is (cli.zig skips that one), so the two layers
            // would disagree about what the same empty means.
            const host = try jsonStr(k, "host");
            if (host.len == 0) {
                cfgLog(.error_, "[serve].host must be a bind address, or be omitted to take the loopback default", .{});
                return error.ServeHostEmpty;
            }
            // Same rule `[mesh].listen_host` answers on. `parseBindAddr`
            // already refused an unparseable value at bind time, so this
            // does not change which values bind: it moves the message from
            // "serve failed to start" to one naming the key, and stops the
            // two bind keys from disagreeing about the same string.
            if (!isBindHost(host)) {
                cfgLog(.error_, "[serve].host '{s}' is not a bindable IP address (an IPv4 literal, an IPv6 literal, or 0.0.0.0 / :: to bind all interfaces); a hostname or a host:port pair is not a bind address", .{host});
                return error.ServeHostInvalid;
            }
            s.host = host;
            f.host = true;
        }
        if (obj.get("webui_port")) |k| {
            const n = try jsonInt(k, "webui_port");
            // Caught here rather than at bind time: a config that cannot be
            // honoured should say so while it is being read, naming the key.
            if (n < 1 or n > 65535) return error.ServePortOutOfRange;
            s.webui_port = @intCast(n);
            f.webui_port = true;
        }
        if (obj.get("serve_as")) |k| {
            const arr = switch (k) {
                .array => |a| a,
                else => return error.ServeAsNotArray,
            };
            var names: std.ArrayList([]const u8) = .empty;
            for (arr.items) |item| {
                const name = std.mem.trim(u8, try jsonStr(item, "serve_as[]"), " \t");
                if (name.len > 0) try names.append(arena, name);
            }
            s.serve_as = try names.toOwnedSlice(arena);
            f.serve_as = true;
        }
        if (obj.get("proxy")) |k| {
            s.proxy = try jsonBool(k, "proxy");
            f.proxy = true;
        }
        if (obj.get("proxy_port")) |k| {
            const n = try jsonInt(k, "proxy_port");
            if (n < 1 or n > 65535) return error.ServePortOutOfRange;
            s.proxy_port = @intCast(n);
            f.proxy_port = true;
        }
        if (obj.get("proxy_token_env")) |k| {
            const env_name = try jsonStr(k, "proxy_token_env");
            // A name nothing can export is the one spelling of this key that
            // does not protect anything: `proxy.token` resolves it, finds
            // nothing, and the request site serves the proxy unauthenticated
            // while the startup warning reports a *variable* that is unset.
            // Refused here, beside the empty-`host` check, so the failure is
            // a config error naming the key rather than an open proxy.
            if (!isEnvVarName(env_name)) {
                cfgLog(.error_, "[serve].proxy_token_env '{s}' is not an environment variable name (letters, digits, '_', '.' and '-' only); a name nothing can export leaves the proxy unauthenticated", .{env_name});
                return error.ServeProxyTokenEnvInvalid;
            }
            s.proxy_token_env = env_name;
            f.proxy_token_env = true;
        }
        if (obj.get("proxy_aliases")) |k| {
            const o = switch (k) {
                .object => |m| m,
                else => return error.ProxyAliasesNotObject,
            };
            var map: std.json.ArrayHashMap([]const u8) = .{};
            var it = o.iterator();
            while (it.next()) |kv| {
                try map.map.put(arena, kv.key_ptr.*, try jsonStr(kv.value_ptr.*, "proxy_aliases"));
            }
            s.proxy_aliases = map;
            f.proxy_aliases = true;
        }
        if (obj.get("proxy_first_byte_timeout_s")) |k| {
            s.proxy_first_byte_timeout_s = try jsonUnsigned(u32, k, "proxy_first_byte_timeout_s");
            f.proxy_first_byte_timeout_s = true;
        }
        if (obj.get("proxy_idle_timeout_s")) |k| {
            s.proxy_idle_timeout_s = try jsonUnsigned(u32, k, "proxy_idle_timeout_s");
            f.proxy_idle_timeout_s = true;
        }
        return .{ .serve = s, .fields = f };
    }

    fn applyServeFields(dst: *Serve, src: Serve, fields: ServeFields) void {
        if (fields.host) dst.host = src.host;
        if (fields.webui_port) dst.webui_port = src.webui_port;
        if (fields.serve_as) dst.serve_as = src.serve_as;
        if (fields.proxy) dst.proxy = src.proxy;
        if (fields.proxy_port) dst.proxy_port = src.proxy_port;
        if (fields.proxy_token_env) dst.proxy_token_env = src.proxy_token_env;
        if (fields.proxy_aliases) dst.proxy_aliases = src.proxy_aliases;
        if (fields.proxy_first_byte_timeout_s) dst.proxy_first_byte_timeout_s = src.proxy_first_byte_timeout_s;
        if (fields.proxy_idle_timeout_s) dst.proxy_idle_timeout_s = src.proxy_idle_timeout_s;
    }

    fn parsePeers(arena: std.mem.Allocator, v: json.Value) ![]const Peer {
        const prior_scope = diagnostic_scope;
        diagnostic_scope = "peers[]";
        defer diagnostic_scope = prior_scope;
        const arr = switch (v) {
            .array => |a| a,
            else => return error.PeersNotArray,
        };
        var out: std.ArrayList(Peer) = .empty;
        for (arr.items) |item| {
            const obj = switch (item) {
                .object => |o| o,
                else => return error.PeerNotObject,
            };
            warnUnknownKeys(obj, &.{ "name", "url", "id" }, "peers[]");
            const name = try jsonStr(try required(obj, "name", "peers[].name", "name = \"peer-name\""), "peers[].name");
            // An empty name is the key every failure is reported under
            // (fanout counters, the phonebook's first column, the peer allow-
            // list), so a blank one makes the misconfiguration untraceable.
            if (name.len == 0) {
                cfgLog(.error_, "[[peers]] entry: name must not be empty", .{});
                return error.PeerNameEmpty;
            }
            const url = try jsonStr(try required(obj, "url", "peers[].url", "url = \"https://peer.example.com\""), "peers[].url");
            // A peer url is concatenated onto request paths (`<url>/api/...`)
            // and handed to the HTTP client, so a bare host or a typo'd scheme
            // is not a peer that is down: it is a config that can never
            // connect, and the first sign of it is a failed chat fan-out at
            // run time, long from the line that caused it. Same rule as
            // `unconfiguredReason`'s base_url scheme check, at load instead.
            if (!hasHttpScheme(url)) {
                cfgLog(.error_, "[[peers]] \"{s}\": url must start with http:// or https://, or be the address of an http(s) peer", .{name});
                return error.PeerUrlSchemeInvalid;
            }
            try out.append(arena, .{
                .name = name,
                .url = url,
                .id = if (obj.get("id")) |iv| try jsonStr(iv, "peers[].id") else "",
            });
        }
        return out.toOwnedSlice(arena);
    }

    fn parseWeb(arena: std.mem.Allocator, v: json.Value) !Web {
        const prior_scope = diagnostic_scope;
        diagnostic_scope = "web";
        defer diagnostic_scope = prior_scope;
        const obj = switch (v) {
            .object => |o| o,
            else => return error.WebNotObject,
        };
        var web = Web{};
        warnUnknownKeys(obj, &.{"allow"}, "web");
        if (obj.get("allow")) |k| {
            const arr = switch (k) {
                .array => |a| a,
                else => return error.WebAllowNotArray,
            };
            var allow: std.ArrayList([]const u8) = .empty;
            for (arr.items) |item| {
                const host = try jsonStr(item, "web.allow[]");
                if (!isBareHost(host)) {
                    cfgLog(.error_, "web.allow entry \"{s}\" must be a bare hostname or glob (no scheme, path, port, or spaces)", .{host});
                    return error.WebAllowHostInvalid;
                }
                try allow.append(arena, host);
            }
            web.allow = try allow.toOwnedSlice(arena);
        }
        return web;
    }

    /// `ck_http` compares this string (possibly a glob pattern) with the
    /// parsed URL hostname, so a URL, path, or host:port entry would never
    /// grant the intended access. `*` and `?` are wildcards (any run / single
    /// character), so patterns like `*.example.com` and the catch-all `*` are
    /// valid.
    fn isBareHost(host: []const u8) bool {
        return host.len > 0 and std.mem.findAny(u8, host, ":/#@% \t\r\n") == null;
    }

    /// Whether `url` names an http(s) endpoint. One rule for the two config
    /// keys that concatenate onto a request path (`providers.<name>.base_url`
    /// and `[[peers]].url`), so a bare host is refused the same way in both
    /// places rather than in whichever one remembered the check.
    fn hasHttpScheme(url: []const u8) bool {
        return std.mem.startsWith(u8, url, "http://") or std.mem.startsWith(u8, url, "https://");
    }

    fn parseNotify(arena: std.mem.Allocator, v: json.Value) !Notify {
        const prior_scope = diagnostic_scope;
        diagnostic_scope = "notify";
        defer diagnostic_scope = prior_scope;
        _ = arena;
        const obj = switch (v) {
            .object => |o| o,
            else => return error.NotifyNotObject,
        };
        var n = Notify{};
        warnUnknownKeys(obj, &.{ "on", "topic" }, "notify");
        if (obj.get("on")) |k| n.on = try jsonBool(k, "on");
        if (obj.get("topic")) |k| n.topic = try jsonStr(k, "topic");
        return n;
    }

    fn parseTui(arena: std.mem.Allocator, v: json.Value) !Tui {
        const prior_scope = diagnostic_scope;
        diagnostic_scope = "tui";
        defer diagnostic_scope = prior_scope;
        _ = arena;
        const obj = switch (v) {
            .object => |o| o,
            else => return error.TuiNotObject,
        };
        var t = Tui{};
        warnUnknownKeys(obj, &.{ "mascot", "mascot_size", "mascot_facing", "mascot_speed" }, "tui");
        if (obj.get("mascot")) |k| t.mascot = try jsonStr(k, "mascot");
        if (obj.get("mascot_size")) |k| t.mascot_size = try jsonStr(k, "mascot_size");
        if (obj.get("mascot_facing")) |k| t.mascot_facing = try jsonStr(k, "mascot_facing");
        if (obj.get("mascot_speed")) |k| {
            const speed = try jsonUnsigned(u8, k, "mascot_speed");
            if (speed > 10) return error.MascotSpeedOutOfRange;
            t.mascot_speed = speed;
        }
        return t;
    }

    fn parseChatrooms(arena: std.mem.Allocator, v: json.Value) !Chatrooms {
        const prior_scope = diagnostic_scope;
        diagnostic_scope = "chatrooms";
        defer diagnostic_scope = prior_scope;
        const obj = switch (v) {
            .object => |o| o,
            else => return error.ChatroomsNotObject,
        };
        var c = Chatrooms{};
        warnUnknownKeys(obj, &.{ "on", "rooms", "max_history" }, "chatrooms");
        if (obj.get("on")) |k| c.on = try jsonBool(k, "on");
        if (obj.get("rooms")) |k| {
            const arr = switch (k) {
                .array => |a| a,
                else => return error.ChatroomsRoomsNotArray,
            };
            var rooms: std.ArrayList([]const u8) = .empty;
            for (arr.items) |item| {
                try rooms.append(arena, try jsonStr(item, "rooms[]"));
            }
            c.rooms = try rooms.toOwnedSlice(arena);
        }
        if (obj.get("max_history")) |k| {
            // Local append trims to this cap, so 0 keeps no history at
            // all: every message lands and the room reads empty. No
            // consumer spells "unbounded" with 0; a large number does.
            c.max_history = try jsonUnsigned(u32, k, "max_history");
            if (c.max_history == 0) {
                cfgLog(.error_, "[chatrooms].max_history must be at least 1; omit it for the 500 default", .{});
                return error.ChatroomsMaxHistoryOutOfRange;
            }
        }
        return c;
    }

    /// Entropy comes from the Io seam (io.random), not the pid or hostname,
    /// so a simulated Io with a seeded RNG yields a reproducible instance
    /// identity instead of a machine- and process-dependent one. The name is
    /// persisted on first boot, so this only ever rolls for the rare
    /// read-only checkout that cannot write it.
    fn defaultInstName(io: std.Io, arena: std.mem.Allocator) ![]const u8 {
        var seed: [8]u8 = undefined;
        std.Io.random(io, &seed);
        var prng = std.Random.DefaultPrng.init(std.mem.bytesToValue(u64, &seed));
        const n = prng.random().intRangeAtMost(u16, 100, 999);
        const bot = instance_name_nouns[prng.random().intRangeAtMost(usize, 0, instance_name_nouns.len - 1)];
        return std.fmt.allocPrint(arena, "clanker-{s}-{d}", .{ bot, n });
    }

    const ParsedAgent = struct {
        agent: Agent,
        fields: AgentFields,
    };

    fn parseAgent(arena: std.mem.Allocator, v: json.Value) !ParsedAgent {
        const prior_scope = diagnostic_scope;
        diagnostic_scope = "agent";
        defer diagnostic_scope = prior_scope;
        const obj = switch (v) {
            .object => |o| o,
            else => return error.AgentNotObject,
        };
        var a = Agent{};
        var f = AgentFields{};
        warnUnknownKeys(obj, &.{
            "max_iterations",               "max_goal_turns",                 "compact_threshold_bytes",        "tool_result_prune_bytes",
            "tool_result_prune_head_bytes", "tool_result_prune_tail_bytes",   "repeat_tool_thresholds",         "repeat_tool_exclude",
            "max_total_tokens",             "max_tokens_per_turn",            "max_history_tokens",             "llm_token_budget",
            "tool_catalog",                 "hot_tools",                      "tools_dir",                      "skills_dir",
            "system_prompt_file",           "learnings_file",                 "global_instructions_file",       "state_dir",
            "sandbox_root",                 "sandbox_follow_symlinks",        "workflows_dir",                  "chains_dir",
            "tui_plugins_dir",              "cli_plugins_dir",                "git_commit",                     "git_remote_ops",
            "exec_pattern_allow",           "repl_exec_allow",                "seed",                           "ask_timeout_seconds",
            "confirm_writes",               "provider_check_timeout_seconds", "fallback_provider",              "fallback_providers",
            "auto_thinking",                "thinking_classifier_model",      "thinking_classifier_timeout_ms", "worktree",
            "goal_worktree",                "git_worktree_on",                "isolated_cli",                   "isolated_tui",
            "isolated_webui",               "reasoning_effort",               "repeat_tool_abort_threshold",    "request_timeout_ms",
            "stream_idle_timeout_ms",       "backend",                        "backend_acp_argv",               "backend_timeout_ms",
            "worktree_link_local_config",
        }, "agent");
        if (obj.get("max_iterations")) |k| {
            a.max_iterations = try jsonUnsigned(u32, k, "max_iterations");
            f.max_iterations = true;
        }
        if (obj.get("max_goal_turns")) |k| {
            a.max_goal_turns = try jsonUnsigned(u32, k, "max_goal_turns");
            f.max_goal_turns = true;
        }
        if (obj.get("compact_threshold_bytes")) |k| {
            a.compact_threshold_bytes = try jsonUnsigned(usize, k, "compact_threshold_bytes");
            f.compact_threshold_bytes = true;
        }
        if (obj.get("tool_result_prune_bytes")) |k| {
            a.tool_result_prune_bytes = try jsonUnsigned(usize, k, "tool_result_prune_bytes");
            f.tool_result_prune_bytes = true;
        }
        if (obj.get("tool_result_prune_head_bytes")) |k| {
            a.tool_result_prune_head_bytes = try jsonUnsigned(usize, k, "tool_result_prune_head_bytes");
            f.tool_result_prune_head_bytes = true;
        }
        if (obj.get("tool_result_prune_tail_bytes")) |k| {
            a.tool_result_prune_tail_bytes = try jsonUnsigned(usize, k, "tool_result_prune_tail_bytes");
            f.tool_result_prune_tail_bytes = true;
        }
        if (obj.get("repeat_tool_thresholds")) |k| {
            const values = switch (k) {
                .array => |items| items,
                else => return error.RepeatToolThresholdsNotArray,
            };
            var thresholds: std.ArrayList(u32) = .empty;
            for (values.items) |item| {
                const n = switch (item) {
                    .integer => |value| value,
                    .number_string => |value| std.fmt.parseInt(i64, value, 10) catch return error.RepeatToolThresholdNotInteger,
                    else => return error.RepeatToolThresholdNotInteger,
                };
                if (n < 0 or n > std.math.maxInt(u32)) return error.RepeatToolThresholdNotInteger;
                try thresholds.append(arena, @intCast(n));
            }
            a.repeat_tool_thresholds = try thresholds.toOwnedSlice(arena);
            f.repeat_tool_thresholds = true;
        }
        if (obj.get("repeat_tool_abort_threshold")) |k| {
            a.repeat_tool_abort_threshold = try jsonUnsigned(u32, k, "repeat_tool_abort_threshold");
            f.repeat_tool_abort_threshold = true;
        }
        if (obj.get("request_timeout_ms")) |k| {
            a.request_timeout_ms = try jsonUnsigned(u32, k, "request_timeout_ms");
            f.request_timeout_ms = true;
        }
        if (obj.get("stream_idle_timeout_ms")) |k| {
            a.stream_idle_timeout_ms = try jsonUnsigned(u32, k, "stream_idle_timeout_ms");
            f.stream_idle_timeout_ms = true;
        }
        if (obj.get("repeat_tool_exclude")) |k| {
            a.repeat_tool_exclude = try jsonNameList(arena, k, "repeat_tool_exclude");
            f.repeat_tool_exclude = true;
        }
        if (obj.get("max_total_tokens")) |k| {
            a.max_total_tokens = try jsonUnsigned(u32, k, "max_total_tokens");
            f.max_total_tokens = true;
        }
        if (obj.get("max_tokens_per_turn")) |k| {
            a.max_tokens_per_turn = try jsonUnsigned(u32, k, "max_tokens_per_turn");
            f.max_tokens_per_turn = true;
        }
        if (obj.get("max_history_tokens")) |k| {
            a.max_history_tokens = try jsonUnsigned(u32, k, "max_history_tokens");
            f.max_history_tokens = true;
        }
        if (obj.get("llm_token_budget")) |k| {
            a.llm_token_budget = try jsonUnsigned(u32, k, "llm_token_budget");
            f.llm_token_budget = true;
        }
        if (obj.get("tools_dir")) |k| {
            a.tools_dir = try jsonToolsDir(arena, k);
            f.tools_dir = true;
        }
        if (obj.get("skills_dir")) |k| {
            a.skills_dir = try jsonStr(k, "skills_dir");
            f.skills_dir = true;
        }
        if (obj.get("system_prompt_file")) |k| {
            a.system_prompt_file = try jsonStr(k, "system_prompt_file");
            f.system_prompt_file = true;
        }
        if (obj.get("learnings_file")) |k| {
            a.learnings_file = try jsonStr(k, "learnings_file");
            f.learnings_file = true;
        }
        if (obj.get("global_instructions_file")) |k| {
            a.global_instructions_file = try jsonStr(k, "global_instructions_file");
            f.global_instructions_file = true;
        }
        if (obj.get("state_dir")) |k| {
            a.state_dir = try jsonStr(k, "state_dir");
            f.state_dir = true;
        }
        if (obj.get("sandbox_root")) |k| {
            a.sandbox_root = try jsonStr(k, "sandbox_root");
            f.sandbox_root = true;
        }
        if (obj.get("sandbox_follow_symlinks")) |k| {
            a.sandbox_follow_symlinks = try jsonBool(k, "sandbox_follow_symlinks");
            f.sandbox_follow_symlinks = true;
        }
        if (obj.get("worktree_link_local_config")) |k| {
            a.worktree_link_local_config = try jsonBool(k, "worktree_link_local_config");
            f.worktree_link_local_config = true;
        }
        if (obj.get("workflows_dir")) |k| {
            a.workflows_dir = try jsonStr(k, "workflows_dir");
            f.workflows_dir = true;
        }
        if (obj.get("chains_dir")) |k| {
            a.chains_dir = try jsonStr(k, "chains_dir");
            f.chains_dir = true;
        }
        if (obj.get("tui_plugins_dir")) |k| {
            a.tui_plugins_dir = try jsonStr(k, "tui_plugins_dir");
            f.tui_plugins_dir = true;
        }
        if (obj.get("cli_plugins_dir")) |k| {
            a.cli_plugins_dir = try jsonStr(k, "cli_plugins_dir");
            f.cli_plugins_dir = true;
        }
        if (obj.get("git_commit")) |k| {
            a.git_commit = try jsonBool(k, "git_commit");
            f.git_commit = true;
        }
        if (obj.get("git_remote_ops")) |k| {
            a.git_remote_ops = try jsonBool(k, "git_remote_ops");
            f.git_remote_ops = true;
        }
        if (obj.get("exec_pattern_allow")) |k| {
            const arr = switch (k) {
                .array => |ar| ar,
                else => return error.ExecPatternAllowNotArray,
            };
            var patterns: std.ArrayList([]const u8) = .empty;
            for (arr.items) |item| {
                const pat = try jsonStr(item, "exec_pattern_allow[]");
                if (pat.len == 0) return error.ExecPatternAllowEmpty;
                // The git tool's deny list (which refuses checkout, reset, etc.)
                // must never be overridable through exec_pattern_allow. If a
                // config names a git command here it silently grants a verb the
                // sandbox is supposed to refuse, breaking git_deny. Destructive
                // git verbs are meant to be enabled via git_remote_ops instead.
                if (std.mem.startsWith(u8, pat, "git") and
                    (pat.len == 3 or (pat.len > 3 and (pat[3] == ' ' or pat[3] == '\t'))))
                {
                    cfgLog(.error_, "agent: exec_pattern_allow must not name git commands (use git_remote_ops instead)", .{});
                    return error.ExecPatternAllowGitForbidden;
                }
                try patterns.append(arena, pat);
            }
            a.exec_pattern_allow = try patterns.toOwnedSlice(arena);
            f.exec_pattern_allow = true;
        }
        if (obj.get("repl_exec_allow")) |k| {
            const arr = switch (k) {
                .array => |ar| ar,
                else => return error.ReplExecAllowNotArray,
            };
            var cmds: std.ArrayList([]const u8) = .empty;
            for (arr.items) |item| {
                const cmd = try jsonStr(item, "repl_exec_allow[]");
                if (cmd.len == 0) return error.ReplExecAllowEmpty;
                try cmds.append(arena, cmd);
            }
            a.repl_exec_allow = try cmds.toOwnedSlice(arena);
            f.repl_exec_allow = true;
        }
        if (obj.get("tool_catalog")) |k| {
            a.tool_catalog = try jsonBool(k, "tool_catalog");
            f.tool_catalog = true;
        }
        if (obj.get("hot_tools")) |k| {
            a.hot_tools = try jsonUnsigned(u32, k, "hot_tools");
            f.hot_tools = true;
        }
        if (obj.get("seed")) |k| {
            a.seed = try jsonUnsigned(u64, k, "seed");
            f.seed = true;
        }
        if (obj.get("ask_timeout_seconds")) |k| {
            a.ask_timeout_seconds = try jsonUnsigned(u32, k, "ask_timeout_seconds");
            f.ask_timeout_seconds = true;
        }
        if (obj.get("provider_check_timeout_seconds")) |k| {
            a.provider_check_timeout_seconds = try jsonUnsigned(u32, k, "provider_check_timeout_seconds");
            f.provider_check_timeout_seconds = true;
        }
        if (obj.get("confirm_writes")) |k| {
            const s = try jsonStr(k, "confirm_writes");
            a.confirm_writes = std.meta.stringToEnum(ConfirmWrites, s) orelse
                return error.ConfirmWritesInvalid;
            f.confirm_writes = true;
        }
        if (obj.get("fallback_providers") orelse obj.get("fallback_provider")) |k| {
            a.fallback_providers = try jsonNameList(arena, k, "fallback_provider");
            f.fallback_provider = true;
        }
        if (obj.get("reasoning_effort")) |k| {
            const s = try jsonStr(k, "reasoning_effort");
            a.reasoning_effort = ReasoningEffort.fromStr(s) orelse {
                cfgLog(.error_, "agent: reasoning_effort \"{s}\" is not one of \"none\", \"low\", \"medium\", \"high\", \"max\"", .{s});
                return error.UnknownReasoningEffort;
            };
            f.reasoning_effort = true;
        }
        if (obj.get("backend")) |k| {
            const s = try jsonStr(k, "backend");
            // The name set is `acp_vendor.Name`, not a literal spelled again
            // here: a second copy of the closed set drifts the moment a
            // backend lands.
            if (s.len > 0 and acp_vendor.Name.parse(s) == null) {
                const known = comptime enumSpellingList(acp_vendor.Name, true);
                cfgLog(.error_, "agent: backend \"{s}\" is not one of {s}", .{ s, known });
                return error.UnknownBackend;
            }
            a.backend = s;
            f.backend = true;
        }
        if (obj.get("backend_acp_argv")) |k| {
            a.backend_acp_argv = try jsonNameList(arena, k, "backend_acp_argv");
            f.backend_acp_argv = true;
        }
        if (obj.get("backend_timeout_ms")) |k| {
            a.backend_timeout_ms = try jsonUnsigned(u32, k, "backend_timeout_ms");
            f.backend_timeout_ms = true;
        }
        if (obj.get("auto_thinking")) |k| {
            a.auto_thinking = try jsonBool(k, "auto_thinking");
            f.auto_thinking = true;
        }
        if (obj.get("thinking_classifier_model")) |k| {
            a.thinking_classifier_model = try jsonStr(k, "thinking_classifier_model");
            f.thinking_classifier_model = true;
        }
        if (obj.get("thinking_classifier_timeout_ms")) |k| {
            a.thinking_classifier_timeout_ms = try jsonUnsigned(u32, k, "thinking_classifier_timeout_ms");
            f.thinking_classifier_timeout_ms = true;
        }
        if (obj.get("worktree")) |k| {
            const s = try jsonStr(k, "worktree");
            a.worktree = std.meta.stringToEnum(WorktreeDefault, s) orelse
                return error.WorktreeDefaultInvalid;
            f.worktree = true;
        }
        if (obj.get("goal_worktree")) |k| {
            const s = try jsonStr(k, "goal_worktree");
            a.goal_worktree = std.meta.stringToEnum(WorktreeDefault, s) orelse
                return error.GoalWorktreeDefaultInvalid;
            f.goal_worktree = true;
        }
        if (obj.get("git_worktree_on")) |k| {
            const names = try jsonNameList(arena, k, "git_worktree_on");
            const modes = try arena.alloc(WorktreeMode, names.len);
            for (names, 0..) |s, i| {
                modes[i] = std.meta.stringToEnum(WorktreeMode, s) orelse
                    return error.WorktreeModeInvalid;
            }
            a.git_worktree_on = modes;
            f.git_worktree_on = true;
        }
        if (obj.get("isolated_cli")) |k| {
            a.isolated_cli = try jsonBool(k, "isolated_cli");
            f.isolated_cli = true;
        }
        if (obj.get("isolated_tui")) |k| {
            a.isolated_tui = try jsonBool(k, "isolated_tui");
            f.isolated_tui = true;
        }
        if (obj.get("isolated_webui")) |k| {
            a.isolated_webui = try jsonBool(k, "isolated_webui");
            f.isolated_webui = true;
        }
        return .{ .agent = a, .fields = f };
    }

    fn applyAgentFields(dst: *Agent, src: Agent, fields: AgentFields) void {
        if (fields.max_iterations) dst.max_iterations = src.max_iterations;
        if (fields.max_goal_turns) dst.max_goal_turns = src.max_goal_turns;
        if (fields.compact_threshold_bytes) dst.compact_threshold_bytes = src.compact_threshold_bytes;
        if (fields.tool_result_prune_bytes) dst.tool_result_prune_bytes = src.tool_result_prune_bytes;
        if (fields.tool_result_prune_head_bytes) dst.tool_result_prune_head_bytes = src.tool_result_prune_head_bytes;
        if (fields.tool_result_prune_tail_bytes) dst.tool_result_prune_tail_bytes = src.tool_result_prune_tail_bytes;
        if (fields.repeat_tool_thresholds) dst.repeat_tool_thresholds = src.repeat_tool_thresholds;
        if (fields.repeat_tool_exclude) dst.repeat_tool_exclude = src.repeat_tool_exclude;
        if (fields.repeat_tool_abort_threshold) dst.repeat_tool_abort_threshold = src.repeat_tool_abort_threshold;
        if (fields.request_timeout_ms) dst.request_timeout_ms = src.request_timeout_ms;
        if (fields.stream_idle_timeout_ms) dst.stream_idle_timeout_ms = src.stream_idle_timeout_ms;
        if (fields.max_total_tokens) dst.max_total_tokens = src.max_total_tokens;
        if (fields.max_tokens_per_turn) dst.max_tokens_per_turn = src.max_tokens_per_turn;
        if (fields.max_history_tokens) dst.max_history_tokens = src.max_history_tokens;
        if (fields.llm_token_budget) dst.llm_token_budget = src.llm_token_budget;
        if (fields.tool_catalog) dst.tool_catalog = src.tool_catalog;
        if (fields.hot_tools) dst.hot_tools = src.hot_tools;
        if (fields.tools_dir) dst.tools_dir = src.tools_dir;
        if (fields.skills_dir) dst.skills_dir = src.skills_dir;
        if (fields.system_prompt_file) dst.system_prompt_file = src.system_prompt_file;
        if (fields.learnings_file) dst.learnings_file = src.learnings_file;
        if (fields.global_instructions_file) dst.global_instructions_file = src.global_instructions_file;
        if (fields.state_dir) dst.state_dir = src.state_dir;
        if (fields.sandbox_root) dst.sandbox_root = src.sandbox_root;
        if (fields.sandbox_follow_symlinks) dst.sandbox_follow_symlinks = src.sandbox_follow_symlinks;
        if (fields.worktree_link_local_config) dst.worktree_link_local_config = src.worktree_link_local_config;
        if (fields.workflows_dir) dst.workflows_dir = src.workflows_dir;
        if (fields.chains_dir) dst.chains_dir = src.chains_dir;
        if (fields.tui_plugins_dir) dst.tui_plugins_dir = src.tui_plugins_dir;
        if (fields.cli_plugins_dir) dst.cli_plugins_dir = src.cli_plugins_dir;
        if (fields.git_commit) dst.git_commit = src.git_commit;
        if (fields.git_remote_ops) dst.git_remote_ops = src.git_remote_ops;
        if (fields.exec_pattern_allow) dst.exec_pattern_allow = src.exec_pattern_allow;
        if (fields.repl_exec_allow) dst.repl_exec_allow = src.repl_exec_allow;
        if (fields.seed) dst.seed = src.seed;
        if (fields.ask_timeout_seconds) dst.ask_timeout_seconds = src.ask_timeout_seconds;
        if (fields.provider_check_timeout_seconds) dst.provider_check_timeout_seconds = src.provider_check_timeout_seconds;
        if (fields.confirm_writes) dst.confirm_writes = src.confirm_writes;
        if (fields.fallback_provider) dst.fallback_providers = src.fallback_providers;
        if (fields.reasoning_effort) dst.reasoning_effort = src.reasoning_effort;
        if (fields.backend) dst.backend = src.backend;
        if (fields.backend_acp_argv) dst.backend_acp_argv = src.backend_acp_argv;
        if (fields.backend_timeout_ms) dst.backend_timeout_ms = src.backend_timeout_ms;
        if (fields.auto_thinking) dst.auto_thinking = src.auto_thinking;
        if (fields.thinking_classifier_model) dst.thinking_classifier_model = src.thinking_classifier_model;
        if (fields.thinking_classifier_timeout_ms) dst.thinking_classifier_timeout_ms = src.thinking_classifier_timeout_ms;
        if (fields.worktree) dst.worktree = src.worktree;
        if (fields.goal_worktree) dst.goal_worktree = src.goal_worktree;
        if (fields.git_worktree_on) dst.git_worktree_on = src.git_worktree_on;
        if (fields.isolated_cli) dst.isolated_cli = src.isolated_cli;
        if (fields.isolated_tui) dst.isolated_tui = src.isolated_tui;
        if (fields.isolated_webui) dst.isolated_webui = src.isolated_webui;
    }

    fn applyModulesFields(dst: *Modules, src: Modules, fields: ModulesFields) void {
        if (fields.mcp) dst.mcp = src.mcp;
        if (fields.mcp_client) dst.mcp_client = src.mcp_client;
        if (fields.acp) dst.acp = src.acp;
        if (fields.peers) dst.peers = src.peers;
        if (fields.a2a) dst.a2a = src.a2a;
        if (fields.webui) dst.webui = src.webui;
        if (fields.graphs) dst.graphs = src.graphs;
        if (fields.sessions) dst.sessions = src.sessions;
        if (fields.goal) dst.goal = src.goal;
        if (fields.goal_auto_steer) dst.goal_auto_steer = src.goal_auto_steer;
        if (fields.token_budget) dst.token_budget = src.token_budget;
        if (fields.streaming) dst.streaming = src.streaming;
        if (fields.dotenv) dst.dotenv = src.dotenv;
        if (fields.hot_reload) dst.hot_reload = src.hot_reload;
        if (fields.autolearn) dst.autolearn = src.autolearn;
        if (fields.subagents) dst.subagents = src.subagents;
        if (fields.rlm) dst.rlm = src.rlm;
        if (fields.multimodal) dst.multimodal = src.multimodal;
        if (fields.chatrooms) dst.chatrooms = src.chatrooms;
        if (fields.token_stats) dst.token_stats = src.token_stats;
        if (fields.session_events) dst.session_events = src.session_events;
        if (fields.mesh) dst.mesh = src.mesh;
    }

    fn parseKernel(v: json.Value) !Kernel {
        const prior_scope = diagnostic_scope;
        diagnostic_scope = "kernel";
        defer diagnostic_scope = prior_scope;
        const obj = switch (v) {
            .object => |o| o,
            else => return error.KernelNotObject,
        };
        var k = Kernel{};
        warnUnknownKeys(obj, &.{
            "enabled",                "max_output_bytes",             "cleanup_delay_ms",
            "python_wasi_binary",     "python_wasi_stdlib",           "python_wasi_fuel",
            "python_wasi_timeout_ms", "python_wasi_max_memory_bytes",
        }, "kernel");
        if (obj.get("enabled")) |e| k.enabled = try jsonBool(e, "enabled");
        if (obj.get("max_output_bytes")) |n| k.max_output_bytes = try jsonUnsigned(u32, n, "kernel.max_output_bytes");
        if (obj.get("cleanup_delay_ms")) |n| k.cleanup_delay_ms = try jsonUnsigned(u32, n, "kernel.cleanup_delay_ms");
        if (obj.get("python_wasi_binary")) |s| k.python_wasi_binary = try jsonStr(s, "kernel.python_wasi_binary");
        if (obj.get("python_wasi_stdlib")) |s| k.python_wasi_stdlib = try jsonStr(s, "kernel.python_wasi_stdlib");
        if (obj.get("python_wasi_fuel")) |n| k.python_wasi_fuel = try jsonUnsigned(u64, n, "kernel.python_wasi_fuel");
        if (obj.get("python_wasi_timeout_ms")) |n| k.python_wasi_timeout_ms = try jsonUnsigned(u32, n, "kernel.python_wasi_timeout_ms");
        if (obj.get("python_wasi_max_memory_bytes")) |n| k.python_wasi_max_memory_bytes = try jsonUnsigned(u64, n, "kernel.python_wasi_max_memory_bytes");
        return k;
    }

    fn parseDebug(arena: std.mem.Allocator, v: json.Value) !Debug {
        const prior_scope = diagnostic_scope;
        diagnostic_scope = "debug";
        defer diagnostic_scope = prior_scope;
        const obj = switch (v) {
            .object => |o| o,
            else => return error.DebugNotObject,
        };
        var d = Debug{};
        warnUnknownKeys(obj, &.{
            "enabled", "disconnect_timeout_ms", "launch_timeout_ms", "request_timeout_ms", "adapters",
        }, "debug");
        if (obj.get("enabled")) |e| d.enabled = try jsonBool(e, "enabled");
        if (obj.get("disconnect_timeout_ms")) |n| d.disconnect_timeout_ms = try jsonUnsigned(u32, n, "debug.disconnect_timeout_ms");
        if (obj.get("launch_timeout_ms")) |n| d.launch_timeout_ms = try jsonUnsigned(u32, n, "debug.launch_timeout_ms");
        if (obj.get("request_timeout_ms")) |n| d.request_timeout_ms = try jsonUnsigned(u32, n, "debug.request_timeout_ms");
        if (obj.get("adapters")) |av| {
            const aobj = switch (av) {
                .object => |o| o,
                else => return error.DebugAdaptersNotObject,
            };
            var list: std.ArrayList(DebugAdapter) = .empty;
            var it = aobj.iterator();
            while (it.next()) |kv| {
                const entry = switch (kv.value_ptr.*) {
                    .object => |o| o,
                    else => return error.DebugAdapterNotObject,
                };
                warnUnknownKeys(entry, &.{"command"}, "debug.adapters");
                var adapter = DebugAdapter{ .name = kv.key_ptr.* };
                if (entry.get("command")) |c| adapter.command = try jsonNameList(arena, c, "debug.adapters.command");
                if (adapter.command.len == 0) return error.DebugAdapterEmptyCommand;
                try list.append(arena, adapter);
            }
            d.adapters = try list.toOwnedSlice(arena);
        }
        return d;
    }

    fn parseMcpServer(arena: std.mem.Allocator, name: []const u8, v: json.Value) !McpServer {
        const obj = switch (v) {
            .object => |o| o,
            else => return error.McpServerNotObject,
        };
        warnUnknownKeys(obj, &.{
            "transport", "command", "args", "env", "cwd", "url", "headers", "tool_call_timeout_ms",
        }, name);
        var s = McpServer{};
        if (obj.get("transport")) |k| s.transport = try jsonStr(k, "transport");
        if (obj.get("command")) |k| s.command = try jsonStr(k, "command");
        if (obj.get("cwd")) |k| s.cwd = try jsonStr(k, "cwd");
        if (obj.get("url")) |k| s.url = try jsonStr(k, "url");
        if (obj.get("tool_call_timeout_ms")) |k| s.tool_call_timeout_ms = try jsonUnsigned(u32, k, "tool_call_timeout_ms");
        inline for (.{ "args", "env", "headers" }) |field| {
            if (obj.get(field)) |k| {
                const arr = switch (k) {
                    .array => |a| a,
                    else => return error.McpServerFieldNotArray,
                };
                var list: std.ArrayList([]const u8) = .empty;
                for (arr.items) |item| try list.append(arena, try jsonStr(item, field ++ "[]"));
                @field(s, field) = try list.toOwnedSlice(arena);
            }
        }
        // Misconfiguration surfaces at load, next to the file, not on the
        // first tool call after the client bridge lands.
        if (std.mem.eql(u8, s.transport, "stdio")) {
            if (s.command.len == 0) {
                cfgLog(.error_, "mcp_servers '{s}': transport \"stdio\" requires \"command\"", .{name});
                return error.McpServerCommandMissing;
            }
        } else if (std.mem.eql(u8, s.transport, "http")) {
            if (s.url.len == 0 or (!std.mem.startsWith(u8, s.url, "http://") and !std.mem.startsWith(u8, s.url, "https://"))) {
                cfgLog(.error_, "mcp_servers '{s}': transport \"http\" requires an http(s) \"url\"", .{name});
                return error.McpServerUrlMissing;
            }
        } else {
            cfgLog(.error_, "mcp_servers '{s}': transport \"{s}\" is not one of \"stdio\", \"http\"", .{ name, s.transport });
            return error.UnknownMcpTransport;
        }
        return s;
    }

    fn parseMesh(v: json.Value) !Mesh {
        const obj = switch (v) {
            .object => |o| o,
            else => return error.MeshNotObject,
        };
        var m = Mesh{};
        warnUnknownKeys(obj, &.{
            "listen_host",            "listen_port",     "ping_interval_seconds",
            "admission",              "max_members",     "max_pending_joins",
            "prompt_timeout_seconds", "max_frame_bytes", "max_file_bytes",
            "file_chunk_bytes",
        }, "mesh");
        if (obj.get("listen_host")) |s| {
            m.listen_host = try jsonStr(s, "mesh.listen_host");
            // The same rule `[serve].host` answers on, and for the same
            // reason: this string is parsed as an IP literal at bind time,
            // and a value that will not parse is the one input the
            // listener used to answer by binding loopback and logging the
            // *configured* host. Refused here so the failure names the key
            // while it is being read.
            if (!isBindHost(m.listen_host)) {
                cfgLog(.error_, "[mesh].listen_host '{s}' is not a bindable IP address (an IPv4 literal, an IPv6 literal, or 0.0.0.0 / :: to bind all interfaces); a hostname or a host:port pair is not a bind address", .{m.listen_host});
                return error.MeshListenHostInvalid;
            }
        }
        if (obj.get("listen_port")) |n| {
            // Port 0 is an ephemeral bind: the process listens somewhere
            // peers cannot reach, while the startup log names the
            // configured port. `[serve]` ports refuse it the same way.
            m.listen_port = try jsonUnsigned(u16, n, "mesh.listen_port");
            if (m.listen_port == 0) {
                cfgLog(.error_, "[mesh].listen_port must be in 1..65535 (0 binds an ephemeral port peers cannot reach); omit it for the 7420 default", .{});
                return error.MeshListenPortOutOfRange;
            }
        }
        if (obj.get("ping_interval_seconds")) |n| {
            // 0 turns the liveness ping into a busy loop against every
            // peer; there is no consumer spelling of "off" here.
            m.ping_interval_seconds = try jsonUnsigned(u32, n, "mesh.ping_interval_seconds");
            if (m.ping_interval_seconds == 0) {
                cfgLog(.error_, "[mesh].ping_interval_seconds must be at least 1; omit it for the 15s default", .{});
                return error.MeshPingIntervalOutOfRange;
            }
        }
        if (obj.get("admission")) |s| {
            m.admission = try jsonStr(s, "mesh.admission");
            if (!std.mem.eql(u8, m.admission, "allowlist") and
                !std.mem.eql(u8, m.admission, "prompt") and
                !std.mem.eql(u8, m.admission, "open"))
                return error.MeshAdmissionInvalid;
        }
        if (obj.get("max_members")) |n| {
            // The member table is a fixed array (`mesh.max_members` =
            // 32), so the configured ceiling is clamped to it at use
            // (serve's `start`) like `max_pending_joins`: anything
            // above it was silently ignored. 0 admits nobody: every
            // JOIN is refused for a full table. Checked here, on the
            // merged value, so a partial overlay to 0 is refused too.
            m.max_members = try jsonUnsigned(u16, n, "mesh.max_members");
            if (m.max_members == 0) {
                cfgLog(.error_, "[mesh].max_members must be at least 1; omit it for the 32 default", .{});
                return error.MeshMaxMembersOutOfRange;
            }
        }
        if (obj.get("max_pending_joins")) |n| {
            // 0 admits nobody in prompt mode: every JOIN queues into a
            // table that holds nothing and is refused unread.
            m.max_pending_joins = try jsonUnsigned(u16, n, "mesh.max_pending_joins");
            if (m.max_pending_joins == 0) {
                cfgLog(.error_, "[mesh].max_pending_joins must be at least 1; omit it for the 8 default", .{});
                return error.MeshMaxPendingOutOfRange;
            }
        }
        if (obj.get("prompt_timeout_seconds")) |n| {
            // `pendingTimedOut` is `now - arrived >= timeout`, so 0
            // refuses every pending JOIN on the first sweep, operator
            // prompt never seen. No code path spells "no timeout" with 0.
            m.prompt_timeout_seconds = try jsonUnsigned(u32, n, "mesh.prompt_timeout_seconds");
            if (m.prompt_timeout_seconds == 0) {
                cfgLog(.error_, "[mesh].prompt_timeout_seconds must be at least 1; omit it for the 120s default", .{});
                return error.MeshPromptTimeoutOutOfRange;
            }
        }
        if (obj.get("max_frame_bytes")) |n| {
            // `decodeFrame` refuses any frame larger than this cap, so 0
            // refuses every frame a peer sends.
            m.max_frame_bytes = try jsonUnsigned(u32, n, "mesh.max_frame_bytes");
            if (m.max_frame_bytes == 0) {
                cfgLog(.error_, "[mesh].max_frame_bytes must be at least 1; omit it for the 1 MiB default", .{});
                return error.MeshMaxFrameOutOfRange;
            }
        }
        if (obj.get("max_file_bytes")) |n| m.max_file_bytes = try jsonUnsigned(u32, n, "mesh.max_file_bytes");
        if (obj.get("file_chunk_bytes")) |n| m.file_chunk_bytes = try jsonUnsigned(u32, n, "mesh.file_chunk_bytes");
        // Dependent-pair check, beside the reads: a chunk larger than the
        // file cap it feeds can never make progress, and a zero file cap
        // refuses every file. Checked on the merged pair, so a partial
        // overlay that shrinks one side is refused too.
        if (m.max_file_bytes == 0) {
            cfgLog(.error_, "[mesh].max_file_bytes must be at least 1; omit it for the 32 MiB default", .{});
            return error.MeshMaxFileOutOfRange;
        }
        if (m.file_chunk_bytes == 0 or m.file_chunk_bytes > m.max_file_bytes) {
            cfgLog(.error_, "[mesh].file_chunk_bytes must be in 1..[mesh].max_file_bytes ({d}); omit it for the 32 KiB default", .{m.max_file_bytes});
            return error.MeshFileChunkOutOfRange;
        }
        return m;
    }

    fn parseTtsr(arena: std.mem.Allocator, v: json.Value) !Ttsr {
        const prior_scope = diagnostic_scope;
        diagnostic_scope = "ttsr";
        defer diagnostic_scope = prior_scope;
        const obj = switch (v) {
            .object => |o| o,
            else => return error.TtsrNotObject,
        };
        var t = Ttsr{};
        warnUnknownKeys(obj, &.{ "max_retries_per_turn", "buffer_bytes", "rules" }, "ttsr");
        if (obj.get("max_retries_per_turn")) |k| {
            t.max_retries_per_turn = try jsonUnsigned(u32, k, "ttsr.max_retries_per_turn");
        }
        if (obj.get("buffer_bytes")) |k| {
            t.buffer_bytes = try jsonUnsigned(u32, k, "ttsr.buffer_bytes");
            // A value that cannot be honoured is reported rather than
            // silently replaced: an operator who set 8 MiB and got 4 MiB
            // would otherwise read the dump back and believe the cap is theirs.
            if (t.buffer_bytes == 0) {
                cfgLog(.warn, "[ttsr].buffer_bytes = 0 has no meaning; using {d}", .{ttsr_buffer_bytes_default});
                t.buffer_bytes = ttsr_buffer_bytes_default;
            }
            if (t.buffer_bytes > ttsr_buffer_bytes_max) {
                cfgLog(.warn, "[ttsr].buffer_bytes = {d} exceeds the {d} ceiling; using the ceiling", .{ t.buffer_bytes, ttsr_buffer_bytes_max });
                t.buffer_bytes = ttsr_buffer_bytes_max;
            }
        }
        if (obj.get("rules")) |k| {
            const arr = switch (k) {
                .array => |a| a,
                else => return error.TtsrRulesNotArray,
            };
            var out: std.ArrayList(TtsrRule) = .empty;
            for (arr.items) |item| {
                const ro = switch (item) {
                    .object => |o| o,
                    else => return error.TtsrRuleNotObject,
                };
                warnUnknownKeys(ro, &.{ "name", "pattern", "inject", "max_fires" }, "ttsr.rules[]");
                var rule = TtsrRule{};
                if (ro.get("name")) |n| rule.name = try jsonStr(n, "rules[].name");
                if (ro.get("pattern")) |p| rule.pattern = try jsonStr(p, "rules[].pattern");
                if (ro.get("inject")) |inj| rule.inject = try jsonStr(inj, "rules[].inject");
                if (ro.get("max_fires")) |mf| {
                    const n = try jsonUnsigned(u32, mf, "rules[].max_fires");
                    if (n == 0) return error.TtsrMaxFiresZero;
                    rule.max_fires = n;
                }
                if (rule.name.len == 0) return error.TtsrRuleNameEmpty;
                if (rule.pattern.len == 0) return error.TtsrRulePatternEmpty;
                try out.append(arena, rule);
            }
            t.rules = try out.toOwnedSlice(arena);
        }
        return t;
    }

    fn parseAdvisor(v: json.Value) !Advisor {
        const prior_scope = diagnostic_scope;
        diagnostic_scope = "advisor";
        defer diagnostic_scope = prior_scope;
        const obj = switch (v) {
            .object => |o| o,
            else => return error.AdvisorNotObject,
        };
        var a = Advisor{};
        warnUnknownKeys(obj, &.{ "enabled", "provider", "model", "scope", "context_turns", "timeout_ms" }, "advisor");
        if (obj.get("enabled")) |k| a.enabled = try jsonBool(k, "enabled");
        if (obj.get("provider")) |k| a.provider = try jsonStr(k, "advisor.provider");
        if (obj.get("model")) |k| a.model = try jsonStr(k, "advisor.model");
        if (obj.get("scope")) |k| {
            const scope = try jsonStr(k, "advisor.scope");
            // The one reader is `std.mem.eql(u8, cfg.advisor.scope, "session")`:
            // every other spelling, including a typo of it, silently reviews
            // only the last turn, so `context_turns` stops mattering without
            // a word about it.
            if (!std.mem.eql(u8, scope, "turn") and !std.mem.eql(u8, scope, "session")) {
                cfgLog(.error_, "[advisor].scope \"{s}\" is not one of \"turn\", \"session\"", .{scope});
                return error.AdvisorScopeUnknown;
            }
            a.scope = scope;
        }
        if (obj.get("context_turns")) |k| {
            const n = try jsonUnsigned(u32, k, "advisor.context_turns");
            a.context_turns = if (n == 0) 1 else n;
        }
        if (obj.get("timeout_ms")) |k| {
            a.timeout_ms = try jsonUnsigned(u32, k, "advisor.timeout_ms");
        }
        return a;
    }

    fn parseHooks(v: json.Value) !Hooks {
        const prior_scope = diagnostic_scope;
        diagnostic_scope = "hooks";
        defer diagnostic_scope = prior_scope;
        const obj = switch (v) {
            .object => |o| o,
            else => return error.HooksNotObject,
        };
        var hooks = Hooks{};
        warnUnknownKeys(obj, &.{ "enabled", "config_path", "default_timeout_ms" }, "hooks");
        if (obj.get("enabled")) |value| hooks.enabled = try jsonBool(value, "enabled");
        if (obj.get("config_path")) |value| hooks.config_path = try jsonStr(value, "hooks.config_path");
        if (obj.get("default_timeout_ms")) |value| hooks.default_timeout_ms = try jsonUnsigned(u32, value, "hooks.default_timeout_ms");
        return hooks;
    }

    fn parseImprove(arena: std.mem.Allocator, v: json.Value) !Improve {
        const prior_scope = diagnostic_scope;
        diagnostic_scope = "improve";
        defer diagnostic_scope = prior_scope;
        _ = arena;
        const obj = switch (v) {
            .object => |o| o,
            else => return error.ImproveNotObject,
        };
        var im = Improve{};
        warnUnknownKeys(obj, &.{ "max_context_bytes", "capability_gate", "arena_advisory", "max_cache_bytes", "max_context_requests", "inert_gate", "max_consecutive_test_only", "eval_provider", "plan_phase", "backlog" }, "improve");
        if (obj.get("max_context_bytes")) |k| {
            const n = try jsonUnsigned(usize, k, "max_context_bytes");
            im.max_context_bytes = if (n == 0) null else n;
        }
        if (obj.get("capability_gate")) |k| im.capability_gate = switch (k) {
            .bool => |b| b,
            else => return error.FieldNotBool,
        };
        if (obj.get("arena_advisory")) |k| im.arena_advisory = try jsonBool(k, "arena_advisory");
        if (obj.get("max_cache_bytes")) |k| im.max_cache_bytes = try jsonUnsigned(u64, k, "max_cache_bytes");
        if (obj.get("max_context_requests")) |k| {
            im.max_context_requests = try jsonUnsigned(u32, k, "max_context_requests");
        }
        if (obj.get("inert_gate")) |k| im.inert_gate = switch (k) {
            .bool => |b| b,
            else => return error.FieldNotBool,
        };
        if (obj.get("max_consecutive_test_only")) |k| {
            im.max_consecutive_test_only = try jsonUnsigned(u32, k, "max_consecutive_test_only");
        }
        if (obj.get("backlog")) |k| im.backlog = try jsonBool(k, "backlog");
        if (obj.get("eval_provider")) |k| im.eval_provider = try jsonStr(k, "eval_provider");
        if (obj.get("plan_phase")) |k| im.plan_phase = switch (k) {
            .bool => |b| b,
            else => return error.FieldNotBool,
        };
        return im;
    }

    fn merge(dst: *Config, src: Config, arena: std.mem.Allocator) !void {
        // Only override the default provider when the local file actually
        // named one; otherwise a bare config.local.toml would clobber the
        // global default with the struct fallback ("deepseek").
        if (src.default_provider_present) dst.default_provider = src.default_provider;
        var it = src.providers.iterator();
        while (it.next()) |kv| {
            try dst.providers.put(arena, kv.key_ptr.*, kv.value_ptr.*);
        }
        // Same table-by-table overlay as providers: a local
        // [mcp_servers.<name>] adds or replaces that one server.
        var mcp_it = src.mcp_servers.iterator();
        while (mcp_it.next()) |kv| {
            try dst.mcp_servers.put(arena, kv.key_ptr.*, kv.value_ptr.*);
        }
        // Agent is field-merged: a local file that only sets e.g. sandbox_root
        // must not reset tools_dir (and the rest) to Agent{} defaults, that
        // made every tool disappear when tools_dir fell back to the struct
        // default instead of config.toml's "tools/manifests".
        if (src.agent_present) applyAgentFields(&dst.agent, src.agent, src.agent_fields);
        // Every other section is field-merged, not whole-section. Replacing
        // the struct meant a local file that moved one key (`[tui]
        // mascot_size`) silently reset every other key in that section to its
        // struct default, so the base file's setting vanished with no warning
        // and the merged config still loaded clean. `config set` reaches this
        // from the model side: it writes exactly one key into
        // config.local.toml, so every whole-section table it touched lost the
        // rest of the section.
        if (src.improve_present) applySectionFields(Improve, &dst.improve, src.improve, src.improve_keys);
        if (src.peers_present) dst.peers = src.peers;
        applySectionFields(Web, &dst.web, src.web, src.web_keys);
        // The present flag is OR-ed too: load()'s persist-on-first-boot path
        // keys off it, so a local-only [instance] must count as "named" or
        // every boot appends a duplicate table to the local file.
        if (src.instance_present) {
            applySectionFields(Instance, &dst.instance, src.instance, src.instance_keys);
            dst.instance_present = true;
        }
        // Field-merged rather than whole-section: every field is optional, so
        // a local file that only moves the port must leave a host set by the
        // base file alone instead of resetting it to "unset".
        if (src.serve_present) applyServeFields(&dst.serve, src.serve, src.serve_fields);
        applySectionFields(Notify, &dst.notify, src.notify, src.notify_keys);
        applySectionFields(Tui, &dst.tui, src.tui, src.tui_keys);
        applySectionFields(Chatrooms, &dst.chatrooms, src.chatrooms, src.chatrooms_keys);
        applyMemoryKeys(&dst.memory, src.memory, src.memory_keys);
        applySectionFields(Advisor, &dst.advisor, src.advisor, src.advisor_keys);
        applySectionFields(Hooks, &dst.hooks, src.hooks, src.hooks_keys);
        applySectionFields(Ttsr, &dst.ttsr, src.ttsr, src.ttsr_keys);
        applySectionFields(Kernel, &dst.kernel, src.kernel, src.kernel_keys);
        applySectionFields(Debug, &dst.debug, src.debug, src.debug_keys);
        applySectionFields(Mesh, &dst.mesh, src.mesh, src.mesh_keys);
        if (src.modules_present) applyModulesFields(&dst.modules, src.modules, src.modules_fields);
    }

    fn parseModules(arena: std.mem.Allocator, v: json.Value) !struct { modules: Modules, fields: ModulesFields } {
        const prior_scope = diagnostic_scope;
        diagnostic_scope = "modules";
        defer diagnostic_scope = prior_scope;
        _ = arena;
        const obj = switch (v) {
            .object => |o| o,
            else => return error.ModulesNotObject,
        };
        var m = Modules{};
        var mf = ModulesFields{};
        const fields = [_]struct { key: []const u8, ptr: *bool, present: *bool }{
            .{ .key = "mcp", .ptr = &m.mcp, .present = &mf.mcp },
            .{ .key = "mcp_client", .ptr = &m.mcp_client, .present = &mf.mcp_client },
            .{ .key = "acp", .ptr = &m.acp, .present = &mf.acp },
            .{ .key = "peers", .ptr = &m.peers, .present = &mf.peers },
            .{ .key = "a2a", .ptr = &m.a2a, .present = &mf.a2a },
            .{ .key = "webui", .ptr = &m.webui, .present = &mf.webui },
            .{ .key = "graphs", .ptr = &m.graphs, .present = &mf.graphs },
            .{ .key = "sessions", .ptr = &m.sessions, .present = &mf.sessions },
            .{ .key = "goal", .ptr = &m.goal, .present = &mf.goal },
            .{ .key = "goal_auto_steer", .ptr = &m.goal_auto_steer, .present = &mf.goal_auto_steer },
            .{ .key = "token_budget", .ptr = &m.token_budget, .present = &mf.token_budget },
            .{ .key = "streaming", .ptr = &m.streaming, .present = &mf.streaming },
            .{ .key = "dotenv", .ptr = &m.dotenv, .present = &mf.dotenv },
            .{ .key = "hot_reload", .ptr = &m.hot_reload, .present = &mf.hot_reload },
            .{ .key = "autolearn", .ptr = &m.autolearn, .present = &mf.autolearn },
            .{ .key = "subagents", .ptr = &m.subagents, .present = &mf.subagents },
            .{ .key = "rlm", .ptr = &m.rlm, .present = &mf.rlm },
            .{ .key = "multimodal", .ptr = &m.multimodal, .present = &mf.multimodal },
            .{ .key = "chatrooms", .ptr = &m.chatrooms, .present = &mf.chatrooms },
            .{ .key = "token_stats", .ptr = &m.token_stats, .present = &mf.token_stats },
            .{ .key = "session_events", .ptr = &m.session_events, .present = &mf.session_events },
            .{ .key = "mesh", .ptr = &m.mesh, .present = &mf.mesh },
        };
        warnUnknownKeys(obj, &.{
            "mcp",       "mcp_client", "acp",             "peers",        "a2a",       "webui",       "graphs",
            "sessions",  "goal",       "goal_auto_steer", "token_budget", "streaming", "dotenv",      "hot_reload",
            "autolearn", "subagents",  "rlm",             "multimodal",   "chatrooms", "token_stats", "session_events",
            "mesh",
        }, "modules");
        for (fields) |f| {
            if (obj.get(f.key)) |val| {
                f.ptr.* = try jsonBool(val, f.key);
                f.present.* = true;
            }
        }
        return .{ .modules = m, .fields = mf };
    }

    fn parseMemory(arena: std.mem.Allocator, v: json.Value) !Memory {
        const prior_scope = diagnostic_scope;
        diagnostic_scope = "memory";
        defer diagnostic_scope = prior_scope;
        _ = arena;
        const obj = switch (v) {
            .object => |o| o,
            else => return error.MemoryNotObject,
        };
        var m = Memory{};
        warnUnknownKeys(obj, &.{ "backend", "vector" }, "memory");
        if (obj.get("backend")) |k| {
            const backend = try jsonStr(k, "backend");
            // Every consumer gates on the exact spelling (`hybrid`/`vector`/
            // `keyword`), so an unrecognized value is not a degraded backend
            // but memory injection switched off with no message: the run
            // simply stops recalling. Empty is the documented "off".
            if (backend.len > 0 and
                !std.mem.eql(u8, backend, "hybrid") and
                !std.mem.eql(u8, backend, "vector") and
                !std.mem.eql(u8, backend, "keyword"))
            {
                cfgLog(.error_, "[memory].backend \"{s}\" is not one of \"hybrid\", \"vector\", \"keyword\"; empty disables memory", .{backend});
                return error.MemoryBackendUnknown;
            }
            m.backend = backend;
        }
        if (obj.get("vector")) |k| {
            const vo = switch (k) {
                .object => |o| o,
                else => return error.MemoryNotObject,
            };
            warnUnknownKeys(vo, &.{ "top_k", "threshold" }, "memory.vector");
            if (vo.get("top_k")) |x| m.vector_top_k = try jsonUnsigned(u32, x, "vector.top_k");
            if (vo.get("threshold")) |x| {
                const t = try jsonFloat(x, "vector.threshold");
                // A cosine similarity cut-off: above 1 nothing ever clears it
                // and below 0 every chunk does, and both look like a memory
                // store that answers nothing rather than like a bad number.
                if (t < 0 or t > 1) {
                    cfgLog(.error_, "[memory.vector].threshold {d} is out of range; it is a similarity between 0 and 1", .{t});
                    return error.MemoryThresholdOutOfRange;
                }
                m.vector_threshold = @floatCast(t);
            }
        }
        return m;
    }

    // --- helpers -----------------------------------------------------------

    fn logTomlSyntaxError(file_name: []const u8, line: ?usize, err: anyerror) void {
        if (diagnostics_suppressed) return;
        last_load_diagnostic = true;
        if (line) |n| {
            cfgLog(.error_, "{s}:{d}: invalid TOML syntax ({s}); correct the statement on this line", .{ file_name, n, @errorName(err) });
        } else {
            cfgLog(.error_, "{s}: invalid TOML syntax ({s}); correct the TOML statement", .{ file_name, @errorName(err) });
        }
    }

    fn lineForSetting(raw: []const u8, path: []const u8) usize {
        const leaf_start = if (std.mem.findScalarLast(u8, path, '.')) |index| index + 1 else 0;
        var leaf = path[leaf_start..];
        if (std.mem.findScalar(u8, leaf, '[')) |index| leaf = leaf[0..index];
        var lines = std.mem.splitScalar(u8, raw, '\n');
        var line: usize = 1;
        while (lines.next()) |source_line| : (line += 1) {
            const trimmed = std.mem.trimStart(u8, source_line, " \t");
            if (!std.mem.startsWith(u8, trimmed, leaf)) continue;
            const rest = trimmed[leaf.len..];
            if (rest.len > 0 and (rest[0] == ' ' or rest[0] == '\t' or rest[0] == '=')) return line;
        }
        return 1;
    }

    fn logDiagnostic(path: []const u8, expected: []const u8, actual: ?json.Value, example: []const u8) void {
        if (diagnostics_suppressed) return;
        const source = diagnostic_source orelse return;
        last_load_diagnostic = true;
        var full_path_buf: [512]u8 = undefined;
        const full_path = if (diagnostic_scope.len > 0 and !std.mem.startsWith(u8, path, diagnostic_scope))
            std.fmt.bufPrint(&full_path_buf, "{s}.{s}", .{ diagnostic_scope, path }) catch path
        else
            path;
        diagnostic_emitted = true;
        const line = lineForSetting(source.raw, full_path);
        var corrected_example_buf: [512]u8 = undefined;
        const corrected_example = if (std.mem.startsWith(u8, example, "setting =")) blk: {
            const leaf_start: usize = if (std.mem.findScalarLast(u8, full_path, '.')) |index| index + 1 else 0;
            var leaf = full_path[leaf_start..];
            if (std.mem.findScalar(u8, leaf, '[')) |index| leaf = leaf[0..index];
            break :blk std.fmt.bufPrint(&corrected_example_buf, "{s}{s}", .{ leaf, example["setting".len..] }) catch example;
        } else example;
        if (actual) |value| switch (value) {
            .string => |text| {
                const sensitive = std.mem.find(u8, full_path, "key") != null or std.mem.find(u8, full_path, "token") != null or std.mem.find(u8, full_path, "secret") != null;
                if (sensitive) {
                    cfgLog(.error_, "{s}:{d}: configuration setting {s}: expected {s}; got string (value redacted); correct it with {s}", .{ source.file_name, line, full_path, expected, corrected_example });
                } else {
                    cfgLog(.error_, "{s}:{d}: configuration setting {s}: expected {s}; got string \"{s}\"; correct it with {s}", .{ source.file_name, line, full_path, expected, text, corrected_example });
                }
            },
            .integer => |n| cfgLog(.error_, "{s}:{d}: configuration setting {s}: expected {s}; got integer {d}; correct it with {s}", .{ source.file_name, line, full_path, expected, n, corrected_example }),
            .float => |n| cfgLog(.error_, "{s}:{d}: configuration setting {s}: expected {s}; got float {d}; correct it with {s}", .{ source.file_name, line, full_path, expected, n, corrected_example }),
            .bool => |b| cfgLog(.error_, "{s}:{d}: configuration setting {s}: expected {s}; got boolean {}; correct it with {s}", .{ source.file_name, line, full_path, expected, b, corrected_example }),
            .array => |items| cfgLog(.error_, "{s}:{d}: configuration setting {s}: expected {s}; got array with {d} items; correct it with {s}", .{ source.file_name, line, full_path, expected, items.items.len, corrected_example }),
            .object => cfgLog(.error_, "{s}:{d}: configuration setting {s}: expected {s}; got table; correct it with {s}", .{ source.file_name, line, full_path, expected, corrected_example }),
            .number_string => |text| cfgLog(.error_, "{s}:{d}: configuration setting {s}: expected {s}; got number string \"{s}\"; correct it with {s}", .{ source.file_name, line, full_path, expected, text, corrected_example }),
            .null => cfgLog(.error_, "{s}:{d}: configuration setting {s}: expected {s}; got null; correct it with {s}", .{ source.file_name, line, full_path, expected, corrected_example }),
        };
    }

    fn invalid(path: []const u8, expected: []const u8, actual: ?json.Value, example: []const u8, err: anyerror) anyerror {
        logDiagnostic(path, expected, actual, example);
        return err;
    }

    fn logUndiagnosedError(err: anyerror) void {
        if (diagnostics_suppressed) return;
        // `invalid` has already printed an actionable report.  This catches
        // future direct returns so they cannot silently reintroduce bare
        // errors such as FieldNotString.
        if (diagnostic_source) |source| {
            last_load_diagnostic = true;
            cfgLog(.error_, "{s}: configuration validation failed ({s}); inspect the setting named by the preceding diagnostic", .{ source.file_name, @errorName(err) });
        }
    }

    fn required(obj: json.ObjectMap, key: []const u8, path: []const u8, example: []const u8) !json.Value {
        return obj.get(key) orelse invalid(path, "a required value", null, example, error.MissingField);
    }

    /// Warns (never fails the load) about a key in `obj` that isn't in
    /// `known`. `.ignore_unknown_fields` lets the JSON parser accept
    /// anything, so a misspelled key like `mx_iterations` would otherwise
    /// load clean and silently fall back to its default with no signal.
    fn warnUnknownKeys(obj: json.ObjectMap, known: []const []const u8, context: []const u8) void {
        var it = obj.iterator();
        while (it.next()) |kv| {
            const key = kv.key_ptr.*;
            for (known) |name| {
                if (std.mem.eql(u8, key, name)) break;
            } else {
                cfgLog(.warn, "config: unknown key '{s}' in {s} (ignored, check spelling)", .{ key, context });
            }
        }
    }

    fn jsonStr(v: json.Value, key: []const u8) ![]const u8 {
        return switch (v) {
            .string => |s| s,
            else => invalid(key, "a string", v, "setting = \"value\"", error.FieldNotString),
        };
    }

    fn jsonBool(v: json.Value, key: []const u8) !bool {
        return switch (v) {
            .bool => |b| b,
            else => invalid(key, "a boolean", v, "setting = true", error.FieldNotBool),
        };
    }

    /// A string or an array of strings. A bare string becomes a one-element
    /// slice so every consumer only ever sees a list.
    fn jsonNameList(arena: std.mem.Allocator, v: json.Value, key: []const u8) ![]const []const u8 {
        switch (v) {
            .string => |s| {
                if (s.len == 0) return &.{};
                const one = try arena.alloc([]const u8, 1);
                one[0] = s;
                return one;
            },
            .array => |arr| {
                var out: std.ArrayList([]const u8) = .empty;
                for (arr.items) |item| {
                    const s = try jsonStr(item, key);
                    if (s.len == 0) continue;
                    try out.append(arena, s);
                }
                return try out.toOwnedSlice(arena);
            },
            else => return invalid(key, "a string or array of strings", v, "setting = [\"value\"]", error.NameListInvalid),
        }
    }

    /// `agent.tools_dir` is a string or an array of strings. A bare string
    /// becomes a one-element slice so every consumer only ever sees a list.
    fn jsonToolsDir(arena: std.mem.Allocator, v: json.Value) ![]const []const u8 {
        return jsonNameList(arena, v, "tools_dir") catch |err| switch (err) {
            error.FieldNotString, error.NameListInvalid => error.ToolsDirInvalid,
            else => err,
        };
    }

    /// A TOML/JSON number as i64. Integral floats are accepted (`60.0`), but
    /// anything whose integer part does not fit — or nan/inf, both legal TOML
    /// floats — is rejected by name: the raw narrowing conversion traps on
    /// those, and a config that cannot be honoured must fail its load, not
    /// kill startup with a panic naming no key.
    fn jsonInt(v: json.Value, key: []const u8) !i64 {
        return switch (v) {
            .integer => |i| i,
            .float => |f| if (@trunc(f) == f)
                intFromFloatChecked(f) orelse invalid(key, "an integer", v, "setting = 1", error.FieldNotInt)
            else
                invalid(key, "an integer", v, "setting = 1", error.FieldNotInt),
            .number_string => |s| std.fmt.parseInt(i64, s, 10) catch return invalid(key, "an integer", v, "setting = 1", error.FieldNotInt),
            else => invalid(key, "an integer", v, "setting = 1", error.FieldNotInt),
        };
    }

    /// Unsigned config integers. `@intCast` of a negative `jsonInt` wraps
    /// into a huge value in ReleaseFast (a `max_tokens = -1` became a 4G
    /// completion cap) and panics in Debug; reject it by name instead.
    fn jsonUnsigned(comptime T: type, v: json.Value, key: []const u8) !T {
        const n = try jsonInt(v, key);
        if (n < 0 or n > std.math.maxInt(T)) {
            return invalid(key, "an unsigned integer in 0..", v, "setting = 1", error.FieldNotUint);
        }
        return @intCast(n);
    }

    fn jsonFloat(v: json.Value, key: []const u8) !f64 {
        const value: f64 = switch (v) {
            .integer => |i| @floatFromInt(i),
            .float => |f| f,
            .number_string => |s| std.fmt.parseFloat(f64, s) catch return invalid(key, "a finite number", v, "setting = 0.5", error.FieldNotNumber),
            else => return invalid(key, "a finite number", v, "setting = 0.5", error.FieldNotNumber),
        };
        if (!std.math.isFinite(value)) return invalid(key, "a finite number", v, "setting = 0.5", error.FieldNotNumber);
        return value;
    }
};

// ---------------------------------------------------------------------------
// tests
// ---------------------------------------------------------------------------

/// Writes the minimum config a `Config.load` test needs, with `agent_keys`
/// spliced under `[agent]`. The provider and model stanzas are required for the
/// load to succeed and are the same in every such test, so repeating them at
/// each call site only buries the one line the test is about.
fn writeAgentConfig(io: std.Io, dir: std.Io.Dir, sub_path: []const u8, agent_keys: []const u8) !void {
    var buf: [1024]u8 = undefined;
    const data = try std.fmt.bufPrint(&buf,
        \\default_provider = "ollama"
        \\
        \\[providers.ollama]
        \\base_url = "http://127.0.0.1:11434/v1"
        \\
        \\[models."ollama/llama3.1"]
        \\provider = "ollama"
        \\
        \\[agent]
        \\{s}
        \\
    , .{agent_keys});
    try dir.writeFile(io, .{ .sub_path = sub_path, .data = data });
}

test "agent.global_instructions_file parses and defaults empty" {
    var env: test_env.Env = .init();
    defer env.deinit();
    const arena = env.arena();

    const dir = env.tmp.dir;

    const io = env.io();

    try writeAgentConfig(io, dir, "config.toml",
        \\global_instructions_file = "/home/op/.agents/AGENTS.md"
    );
    const cfg = try Config.load(io, arena, dir, "config.toml", "config.local.toml");
    try std.testing.expectEqualStrings("/home/op/.agents/AGENTS.md", cfg.agent.global_instructions_file);
    try std.testing.expectEqualStrings("", (Agent{}).global_instructions_file);
}

test "repeat tool thresholds reject empty low duplicate and non-integer values" {
    try std.testing.expectError(error.InvalidRepeatToolThresholds, Config.validateRepeatToolThresholds(&.{}));
    try std.testing.expectError(error.InvalidRepeatToolThresholds, Config.validateRepeatToolThresholds(&.{ 1, 3 }));
    try std.testing.expectError(error.InvalidRepeatToolThresholds, Config.validateRepeatToolThresholds(&.{ 3, 3 }));

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const value = try std.json.parseFromSliceLeaky(std.json.Value, arena, "{\"repeat_tool_thresholds\":[3,5.5]}", .{});
    try std.testing.expectError(error.RepeatToolThresholdNotInteger, Config.parseAgent(arena, value));
}

test "tui mascot speed is an integer from zero through ten" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var io_state = std.Io.Threaded.init(std.testing.allocator, .{});
    defer io_state.deinit();
    const io = io_state.io();

    const valid = try std.json.parseFromSliceLeaky(std.json.Value, arena,
        \\{"tui":{"mascot_speed":3}}
    , .{});
    const cfg = try Config.parseConfig(io, arena, valid);
    try std.testing.expectEqual(@as(?u8, 3), cfg.tui.mascot_speed);

    const quoted = try std.json.parseFromSliceLeaky(std.json.Value, arena,
        \\{"tui":{"mascot_speed":"3"}}
    , .{});
    try std.testing.expectError(error.FieldNotInt, Config.parseConfig(io, arena, quoted));

    const out_of_range = try std.json.parseFromSliceLeaky(std.json.Value, arena,
        \\{"tui":{"mascot_speed":11}}
    , .{});
    try std.testing.expectError(error.MascotSpeedOutOfRange, Config.parseConfig(io, arena, out_of_range));
}

test "numeric config rejects fractional integer settings at load" {
    var env: test_env.Env = .init();
    defer env.deinit();
    const io = env.io();
    const arena = env.arena();
    const dir = env.tmp.dir;

    for ([_][]const u8{ "0.5", "-0.5", "10.9" }) |value| {
        const setting = try std.fmt.allocPrint(arena, "request_timeout_ms = {s}", .{value});
        try writeAgentConfig(io, dir, "config.toml", setting);
        try std.testing.expectError(error.FieldNotInt, Config.load(io, arena, dir, "config.toml", "config.local.toml"));
        try std.testing.expect(Config.takeLoadDiagnostic());
    }

    try writeAgentConfig(io, dir, "config.toml", "request_timeout_ms = 60.0");
    const cfg = try Config.load(io, arena, dir, "config.toml", "config.local.toml");
    try std.testing.expectEqual(@as(u32, 60), cfg.agent.request_timeout_ms);
}

test "numeric config rejects non-finite model settings at load" {
    var env: test_env.Env = .init();
    defer env.deinit();
    const io = env.io();
    const arena = env.arena();
    const dir = env.tmp.dir;
    try writeAgentConfig(io, dir, "config.toml", "");

    for ([_][]const u8{ "temperature", "top_p", "cost_per_1m_input", "cost_per_1m_output" }) |key| {
        for ([_][]const u8{ "nan", "+nan", "-nan", "inf", "+inf", "-inf", "1e999" }) |value| {
            const data = try std.fmt.allocPrint(
                arena,
                "[models.\"ollama/llama3.1\"]\nprovider = \"ollama\"\n{s} = {s}\n",
                .{ key, value },
            );
            try dir.writeFile(io, .{ .sub_path = "config.local.toml", .data = data });
            try std.testing.expectError(error.FieldNotNumber, Config.load(io, arena, dir, "config.toml", "config.local.toml"));
        }
    }
}

test "an integer setting given as a float is range-checked, not trapped" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var io_state = std.Io.Threaded.init(std.testing.allocator, .{});
    defer io_state.deinit();
    const io = io_state.io();

    // TOML floats reach jsonInt as json.Value floats (`webui_port = 1e19`,
    // `nan`, `inf` are all legal TOML). The narrowing conversion traps on a
    // value past i64, which killed every startup; it must be a named error.
    const huge = try std.json.parseFromSliceLeaky(std.json.Value, arena,
        \\{"serve":{"webui_port":1e19}}
    , .{});
    try std.testing.expectError(error.FieldNotInt, Config.parseConfig(io, arena, huge));

    // An integral float in range still parses (`60.0`), including the
    // representable extremes.
    const integral = try std.json.parseFromSliceLeaky(std.json.Value, arena,
        \\{"serve":{"webui_port":8080.0}}
    , .{});
    const cfg = try Config.parseConfig(io, arena, integral);
    try std.testing.expectEqual(@as(u16, 8080), cfg.serve.webui_port);
}

test "intFromFloatChecked accepts integral floats in range and rejects the rest" {
    try std.testing.expectEqual(@as(?i64, 60), intFromFloatChecked(60.0));
    try std.testing.expectEqual(@as(?i64, -3), intFromFloatChecked(-3.9));
    try std.testing.expectEqual(@as(?i64, 0), intFromFloatChecked(-0.9));
    try std.testing.expectEqual(@as(?i64, std.math.minInt(i64)), intFromFloatChecked(-9223372036854775808.0));
    try std.testing.expectEqual(@as(?i64, null), intFromFloatChecked(9223372036854775808.0));
    try std.testing.expectEqual(@as(?i64, null), intFromFloatChecked(1e19));
    try std.testing.expectEqual(@as(?i64, null), intFromFloatChecked(std.math.nan(f64)));
    try std.testing.expectEqual(@as(?i64, null), intFromFloatChecked(std.math.inf(f64)));
    try std.testing.expectEqual(@as(?i64, null), intFromFloatChecked(-std.math.inf(f64)));
}

test "config errors retain base and local TOML source paths" {
    var env: test_env.Env = .init();
    defer env.deinit();
    const arena = env.arena();
    const io = env.io();

    // A nested base-table setting is rejected at its exact TOML line rather
    // than becoming the old context-free FieldNotString startup error.
    const base_bad =
        \\default_provider = "test"
        \\
        \\[providers.test]
        \\base_url = "http://127.0.0.1:1"
        \\
        \\[models."test/model"]
        \\provider = "test"
        \\
        \\[agent]
        \\max_iterations = "many"
        \\
    ;
    try env.tmp.dir.writeFile(io, .{ .sub_path = "config.toml", .data = base_bad });
    try std.testing.expectEqual(@as(usize, 10), Config.lineForSetting(base_bad, "agent.max_iterations"));
    try std.testing.expectError(error.FieldNotInt, Config.load(io, arena, env.tmp.dir, "config.toml", "config.local.toml"));
    try std.testing.expect(Config.takeLoadDiagnostic());

    // The local layer is parsed independently. An invalid array item there
    // must identify config.local.toml instead of attributing it to the base.
    const base_ok =
        \\default_provider = "test"
        \\
        \\[providers.test]
        \\base_url = "http://127.0.0.1:1"
        \\
        \\[models."test/model"]
        \\provider = "test"
        \\
    ;
    const local_bad =
        \\[[ttsr.rules]]
        \\name = "retry"
        \\pattern = 7
        \\inject = "retry"
        \\
    ;
    try env.tmp.dir.writeFile(io, .{ .sub_path = "config.toml", .data = base_ok });
    try env.tmp.dir.writeFile(io, .{ .sub_path = "config.local.toml", .data = local_bad });
    try std.testing.expectEqual(@as(usize, 3), Config.lineForSetting(local_bad, "ttsr.rules[].pattern"));
    try std.testing.expectError(error.FieldNotString, Config.load(io, arena, env.tmp.dir, "config.toml", "config.local.toml"));
    try std.testing.expect(Config.takeLoadDiagnostic());
}

test "hooks default off and parse explicit lifecycle settings" {
    try std.testing.expect(!(Hooks{}).enabled);
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var io_state = std.Io.Threaded.init(std.testing.allocator, .{});
    defer io_state.deinit();
    const io = io_state.io();
    const root = try std.json.parseFromSliceLeaky(std.json.Value, arena,
        \\{"hooks":{"enabled":true,"config_path":".claude/settings.json","default_timeout_ms":2500}}
    , .{});
    const cfg = try Config.parseConfig(io, arena, root);
    try std.testing.expect(cfg.hooks.enabled);
    try std.testing.expectEqualStrings(".claude/settings.json", cfg.hooks.config_path);
    try std.testing.expectEqual(@as(u32, 2500), cfg.hooks.default_timeout_ms);
}

test "improve backlog loads explicit booleans through local overrides" {
    var env: test_env.Env = .init();
    defer env.deinit();
    const arena = env.arena();
    const io = env.io();
    const dir = env.tmp.dir;

    try writeAgentConfig(io, dir, "config.toml", "");
    const default_cfg = try Config.load(io, arena, dir, "config.toml", "config.local.toml");
    try std.testing.expect(default_cfg.improve.backlog);

    try dir.writeFile(io, .{ .sub_path = "config.local.toml", .data = "[improve]\nbacklog = false\n" });
    const disabled = try Config.load(io, arena, dir, "config.toml", "config.local.toml");
    try std.testing.expect(!disabled.improve.backlog);
    try std.testing.expect(disabled.improve.plan_phase);
    try std.testing.expect(disabled.improve.capability_gate);

    try dir.writeFile(io, .{ .sub_path = "config.local.toml", .data = "[improve]\nbacklog = true\n" });
    const enabled = try Config.load(io, arena, dir, "config.toml", "config.local.toml");
    try std.testing.expect(enabled.improve.backlog);

    try dir.writeFile(io, .{ .sub_path = "config.local.toml", .data = "[improve]\nbacklog = \"false\"\n" });
    try std.testing.expectError(error.FieldNotBool, Config.load(io, arena, dir, "config.toml", "config.local.toml"));
    try std.testing.expect(Config.takeLoadDiagnostic());
}

test "config load and merge" {
    var env: test_env.Env = .init();
    defer env.deinit();
    const arena = env.arena();

    const dir = env.tmp.dir;

    const io = env.io();

    try dir.writeFile(io, .{
        .sub_path = "config.toml",
        .data =
        \\default_provider = "deepseek"
        \\
        \\[providers.deepseek]
        \\kind = "openai_compat"
        \\base_url = "https://api.deepseek.com"
        \\api_key_env = "DEEPSEEK_API_KEY"
        \\
        \\[providers.ollama]
        \\base_url = "http://127.0.0.1:11434/v1"
        \\
        \\[models."deepseek/deepseek-chat"]
        \\provider = "deepseek"
        \\max_tokens = 2048
        \\
        \\[models."ollama/llama3.1"]
        \\provider = "ollama"
        \\
        \\[agent]
        \\max_iterations = 5
        \\
        ,
    });
    const cfg = try Config.load(io, arena, dir, "config.toml", "config.local.toml");
    try std.testing.expectEqualStrings("deepseek", cfg.default_provider);
    const ds = cfg.providers.getPtr("deepseek").?;
    try std.testing.expectEqual(ProviderKind.openai_compat, ds.kind);
    try std.testing.expectEqualStrings("https://api.deepseek.com", ds.base_url);
    try std.testing.expectEqualStrings("DEEPSEEK_API_KEY", ds.api_key_env.?);
    // A single flat models entry is normalized into a one-entry models map.
    try std.testing.expectEqualStrings("deepseek-chat", ds.activeModelName());
    try std.testing.expectEqual(@as(u32, 2048), ds.activeModel().max_tokens);
    try std.testing.expectEqual(@as(usize, 1), ds.models.count());
    const ollama = cfg.providers.getPtr("ollama").?;
    try std.testing.expect(ollama.api_key_env == null);
    try std.testing.expectEqual(@as(u32, 5), cfg.agent.max_iterations);
    // provider lookup
    const found = try cfg.provider(null);
    try std.testing.expectEqualStrings("deepseek", found.name);
}

test "config.local.toml can add a model without repeating providers" {
    var env: test_env.Env = .init();
    defer env.deinit();
    const arena = env.arena();

    const dir = env.tmp.dir;

    const io = env.io();

    try dir.writeFile(io, .{
        .sub_path = "config.toml",
        .data =
        \\default_provider = "deepseek"
        \\
        \\[providers.deepseek]
        \\base_url = "https://api.deepseek.com"
        \\api_key_env = "DEEPSEEK_API_KEY"
        \\default_model = "deepseek-v4-flash"
        \\
        \\[models."deepseek/deepseek-v4-flash"]
        \\provider = "deepseek"
        \\
        ,
    });
    try dir.writeFile(io, .{
        .sub_path = "config.local.toml",
        .data =
        \\[models."deepseek/deepseek-chat"]
        \\provider = "deepseek"
        \\max_tokens = 2048
        \\
        ,
    });
    const cfg = try Config.load(io, arena, dir, "config.toml", "config.local.toml");
    const ds = cfg.providers.getPtr("deepseek").?;
    try std.testing.expectEqual(@as(usize, 2), ds.models.count());
    try std.testing.expect(ds.models.get("deepseek-chat") != null);
    try std.testing.expect(ds.models.get("deepseek-v4-flash") != null);
    try std.testing.expectEqual(@as(u32, 2048), ds.models.get("deepseek-chat").?.max_tokens);
}

test "a --profile overlay can add a model without repeating providers" {
    // The profile is the third file in the overlay stack and must read like
    // the local override: its [models."..."] table is applied to the *merged*
    // config, not to the profile's own (empty) provider map. Distributing it
    // against the profile alone rejected every such entry with
    // ModelUnknownProvider, so a profile could only add a model by repeating
    // the whole [providers.<name>] stanza.
    var env: test_env.Env = .init();
    defer env.deinit();
    const arena = env.arena();
    const dir = env.tmp.dir;
    const io = env.io();

    try dir.writeFile(io, .{
        .sub_path = "config.toml",
        .data =
        \\default_provider = "deepseek"
        \\
        \\[providers.deepseek]
        \\base_url = "https://api.deepseek.com"
        \\api_key_env = "DEEPSEEK_API_KEY"
        \\default_model = "deepseek-chat"
        \\
        \\[models."deepseek/deepseek-chat"]
        \\provider = "deepseek"
        \\
        ,
    });
    try dir.createDirPath(io, "profiles");
    try dir.writeFile(io, .{
        .sub_path = "profiles/fast.toml",
        .data =
        \\[models."deepseek/deepseek-v4-flash"]
        \\provider = "deepseek"
        \\max_tokens = 4096
        \\
        ,
    });

    const cfg = try Config.loadWithProfile(io, arena, dir, "config.toml", "config.local.toml", "fast");
    const ds = cfg.providers.getPtr("deepseek").?;
    try std.testing.expectEqual(@as(usize, 2), ds.models.count());
    try std.testing.expectEqual(@as(u32, 4096), ds.models.get("deepseek-v4-flash").?.max_tokens);
    // The base file still names the default, so the provenance stays on it.
    try std.testing.expectEqualStrings("config.toml", cfg.default_provider_from.?);
}

test "the startup --profile overlay reaches plain Config.load" {
    // setProfileOverlay is how the CLI arms `--profile <name>` once at
    // startup; every load in the process must apply it, not only the caller
    // that passes the name as an argument. Without this, `clanker run
    // --profile fast` logged the request and then ran base+local anyway.
    var env: test_env.Env = .init();
    defer env.deinit();
    const arena = env.arena();
    const io = env.io();

    try env.tmp.dir.writeFile(io, .{
        .sub_path = "config.toml",
        .data =
        \\default_provider = "a"
        \\providers = { a = { base_url = "https://a.test" }, b = { base_url = "https://b.test" } }
        \\models = { "a/m" = { provider = "a" }, "b/m" = { provider = "b" } }
        \\
        ,
    });
    try env.tmp.dir.createDirPath(io, "profiles");
    try env.tmp.dir.writeFile(io, .{
        .sub_path = "profiles/pinned.toml",
        .data =
        \\default_provider = "b"
        \\
        ,
    });

    setProfileOverlay("pinned");
    defer setProfileOverlay(null);
    const cfg = try Config.load(io, arena, env.tmp.dir, "config.toml", "config.local.toml");
    try std.testing.expectEqualStrings("b", cfg.default_provider);
    try std.testing.expectEqualStrings("profiles/pinned.toml", cfg.default_provider_from.?);
}

test "a --profile overlay that names a default_provider owns the provenance" {
    var env: test_env.Env = .init();
    defer env.deinit();
    const arena = env.arena();
    const dir = env.tmp.dir;
    const io = env.io();

    try dir.writeFile(io, .{
        .sub_path = "config.toml",
        .data =
        \\default_provider = "deepseek"
        \\
        \\[providers.deepseek]
        \\base_url = "https://api.deepseek.com"
        \\
        \\[providers.local]
        \\base_url = "http://127.0.0.1:11434"
        \\
        \\[models."deepseek/deepseek-chat"]
        \\provider = "deepseek"
        \\
        \\[models."local/qwen"]
        \\provider = "local"
        \\
        ,
    });
    try dir.createDirPath(io, "profiles");
    try dir.writeFile(io, .{
        .sub_path = "profiles/offline.toml",
        .data =
        \\default_provider = "local"
        \\
        ,
    });

    const cfg = try Config.loadWithProfile(io, arena, dir, "config.toml", "config.local.toml", "offline");
    try std.testing.expectEqualStrings("local", cfg.default_provider);
    try std.testing.expectEqualStrings("profiles/offline.toml", cfg.default_provider_from.?);
}

test "a --profile name with no file is error.MissingProfile, not MissingConfig" {
    // The `.overlay` FileNotFound arm used to reuse `.required`'s
    // error.MissingConfig, and main.zig's hint table renders that as
    // "config.toml not found; run `clanker setup` to create one" -- naming a
    // file that exists and is fine, and prescribing a remedy that cannot
    // help. PRD 0042's failure table requires the error to name the missing
    // profiles/<name>.toml.
    var env: test_env.Env = .init();
    defer env.deinit();
    const arena = env.arena();
    const dir = env.tmp.dir;
    const io = env.io();

    try dir.writeFile(io, .{
        .sub_path = "config.toml",
        .data =
        \\default_provider = "deepseek"
        \\
        \\[providers.deepseek]
        \\base_url = "https://api.deepseek.com"
        \\
        \\[models."deepseek/deepseek-chat"]
        \\provider = "deepseek"
        \\
        ,
    });

    // The base config loads fine on its own, so nothing but the profile can
    // be the failure.
    _ = try Config.load(io, arena, dir, "config.toml", "config.local.toml");
    try std.testing.expectError(
        error.MissingProfile,
        Config.loadWithProfile(io, arena, dir, "config.toml", "config.local.toml", "definitely-not-a-profile"),
    );
}

test "profiles/<name>.local.toml overlays profiles/<name>.toml" {
    // PRD 0042 Goal 1 names the `.local` variant and is marked shipped, but
    // Config.load only ever built `profiles/{s}.toml`, so the file beside it
    // had no effect at all. It is the checkout-private half of a named
    // profile, so it merges last: base < config.local.toml <
    // profiles/<name>.toml < profiles/<name>.local.toml.
    var env: test_env.Env = .init();
    defer env.deinit();
    const arena = env.arena();
    const dir = env.tmp.dir;
    const io = env.io();

    try dir.writeFile(io, .{
        .sub_path = "config.toml",
        .data =
        \\default_provider = "a"
        \\providers = { a = { base_url = "https://a.test" }, b = { base_url = "https://b.test" }, c = { base_url = "https://c.test" } }
        \\models = { "a/m" = { provider = "a" }, "b/m" = { provider = "b" }, "c/m" = { provider = "c" } }
        \\
        ,
    });
    try dir.createDirPath(io, "profiles");
    try dir.writeFile(io, .{
        .sub_path = "profiles/web.toml",
        .data =
        \\default_provider = "b"
        \\
        \\[agent]
        \\max_iterations = 7
        \\
        ,
    });
    try dir.writeFile(io, .{
        .sub_path = "profiles/web.local.toml",
        .data =
        \\default_provider = "c"
        \\
        ,
    });

    const cfg = try Config.loadWithProfile(io, arena, dir, "config.toml", "config.local.toml", "web");
    // The .local half wins over the profile it sits beside...
    try std.testing.expectEqualStrings("c", cfg.default_provider);
    try std.testing.expectEqualStrings("profiles/web.local.toml", cfg.default_provider_from.?);
    // ...and what it does not name still comes from the profile.
    try std.testing.expectEqual(@as(u32, 7), cfg.agent.max_iterations);
}

test "a .local profile half with no profiles/<name>.toml is still an error" {
    // `.local` is optional, the profile it belongs to is not: a typo'd
    // --profile must not be rescued into silence by a matching .local file.
    var env: test_env.Env = .init();
    defer env.deinit();
    const arena = env.arena();
    const dir = env.tmp.dir;
    const io = env.io();

    try dir.writeFile(io, .{
        .sub_path = "config.toml",
        .data =
        \\default_provider = "a"
        \\providers = { a = { base_url = "https://a.test" } }
        \\models = { "a/m" = { provider = "a" } }
        \\
        ,
    });
    try dir.createDirPath(io, "profiles");
    try dir.writeFile(io, .{
        .sub_path = "profiles/web.local.toml",
        .data =
        \\default_provider = "a"
        \\
        ,
    });

    try std.testing.expectError(
        error.MissingProfile,
        Config.loadWithProfile(io, arena, dir, "config.toml", "config.local.toml", "web"),
    );
}

test "config.local.toml [instance] is not re-persisted when base lacks one" {
    // merge() copies the local instance value but must also mark it present;
    // otherwise load()'s persist-on-first-boot path appends a second
    // [instance] table to config.local.toml on every startup (the vendored
    // TOML parser tolerates the duplicate, so the only symptom is a file
    // that grows an [instance] block per boot).
    var env: test_env.Env = .init();
    defer env.deinit();
    const arena = env.arena();

    const dir = env.tmp.dir;

    const io = env.io();

    try dir.writeFile(io, .{
        .sub_path = "config.toml",
        .data =
        \\default_provider = "deepseek"
        \\
        \\[providers.deepseek]
        \\base_url = "https://api.deepseek.com"
        \\
        \\[models."deepseek/deepseek-chat"]
        \\provider = "deepseek"
        \\
        ,
    });
    try dir.writeFile(io, .{
        .sub_path = "config.local.toml",
        .data =
        \\[instance]
        \\name = "clanker-robot-arms"
        \\id = "robot-arms"
        \\
        ,
    });
    const cfg = try Config.load(io, arena, dir, "config.toml", "config.local.toml");
    try std.testing.expectEqualStrings("clanker-robot-arms", cfg.instance.name);
    const written = try dir.readFileAlloc(io, "config.local.toml", arena, .limited(1 << 20));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, written, "[instance]"));
}

test "model temperature outside 0..2 fails at load" {
    var env: test_env.Env = .init();
    defer env.deinit();
    const arena = env.arena();

    const dir = env.tmp.dir;

    const io = env.io();

    try dir.writeFile(io, .{
        .sub_path = "config.toml",
        .data =
        \\default_provider = "deepseek"
        \\
        \\[providers.deepseek]
        \\base_url = "https://api.deepseek.com"
        \\api_key_env = "DEEPSEEK_API_KEY"
        \\
        \\[models."deepseek/deepseek-chat"]
        \\provider = "deepseek"
        \\temperature = 3.0
        \\
        ,
    });
    try std.testing.expectError(error.ModelTemperatureOutOfRange, Config.load(io, arena, dir, "config.toml", "config.local.toml"));
}

test "model NaN or infinite params fail at load, not in sampling math" {
    var env: test_env.Env = .init();
    defer env.deinit();
    const arena = env.arena();
    const dir = env.tmp.dir;
    const io = env.io();

    // `jsonFloat` already refuses a non-finite TOML/JSON float at parse
    // time, so the load fails with FieldNotNumber before validation ever
    // runs. The `validateModelParams` finite checks cover values set any
    // other way (a catalog fill, a programmatic Model); this pins the
    // parse-layer half, which is the path `config.toml` actually takes.
    for ([_]struct { line: []const u8, err: anyerror }{
        .{ .line = "temperature = nan", .err = error.FieldNotNumber },
        .{ .line = "cost_per_1m_input = inf", .err = error.FieldNotNumber },
        .{ .line = "cost_per_1m_output = nan", .err = error.FieldNotNumber },
    }) |c| {
        const data = try std.fmt.allocPrint(arena,
            \\default_provider = "deepseek"
            \\
            \\[providers.deepseek]
            \\base_url = "https://api.deepseek.com"
            \\api_key_env = "DEEPSEEK_API_KEY"
            \\
            \\[models."deepseek/deepseek-chat"]
            \\provider = "deepseek"
            \\{s}
            \\
        , .{c.line});
        try dir.writeFile(io, .{ .sub_path = "config.toml", .data = data });
        try std.testing.expectError(c.err, Config.load(io, arena, dir, "config.toml", "config.local.toml"));
    }
}

test "web.allow parses hostname entries onto Config" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();

    const arena = arena_state.allocator();
    var io_state = std.Io.Threaded.init(std.testing.allocator, .{});
    defer io_state.deinit();
    const io = io_state.io();
    const root = try json.parseFromSliceLeaky(json.Value, arena,
        \\{"web":{"allow":["example.org","docs.example"]}}
    , .{ .ignore_unknown_fields = true });
    const cfg = try Config.parseConfig(io, arena, root);
    try std.testing.expectEqual(@as(usize, 2), cfg.web.allow.len);
    try std.testing.expectEqualStrings("example.org", cfg.web.allow[0]);
    try std.testing.expectEqualStrings("docs.example", cfg.web.allow[1]);
}

test "web.allow accepts glob patterns and the catch-all" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var io_state = std.Io.Threaded.init(std.testing.allocator, .{});
    defer io_state.deinit();
    const io = io_state.io();
    const root = try json.parseFromSliceLeaky(json.Value, arena,
        \\{"web":{"allow":["*.example.org","sub?.example","*"]}}
    , .{ .ignore_unknown_fields = true });
    const cfg = try Config.parseConfig(io, arena, root);
    try std.testing.expectEqual(@as(usize, 3), cfg.web.allow.len);
    try std.testing.expectEqualStrings("*.example.org", cfg.web.allow[0]);
    try std.testing.expectEqualStrings("sub?.example", cfg.web.allow[1]);
    try std.testing.expectEqualStrings("*", cfg.web.allow[2]);
}

test "config.local.toml web.allow replaces the global web allowlist" {
    var env: test_env.Env = .init();
    defer env.deinit();
    const arena = env.arena();

    const io = env.io();

    try env.tmp.dir.writeFile(io, .{ .sub_path = "config.toml", .data =
        \\web.allow = ["global.example", "keep.example"]
    });
    try env.tmp.dir.writeFile(io, .{ .sub_path = "config.local.toml", .data =
        \\web.allow = ["local.example"]
    });
    const cfg = try Config.load(io, arena, env.tmp.dir, "config.toml", "config.local.toml");
    try std.testing.expectEqual(@as(usize, 1), cfg.web.allow.len);
    try std.testing.expectEqualStrings("local.example", cfg.web.allow[0]);
}

test "config.local.toml sandbox_follow_symlinks reaches the merged config" {
    // Agent is field-merged, so a key that is parsed into the local Agent but
    // not copied by applyAgentFields is read from the file, recorded as set,
    // and then silently dropped. That is what happened here: the sandbox kept
    // refusing a symlinked `state/` while config.local.toml plainly said to
    // allow it, and nothing reported an unknown key because the key was known.
    var env: test_env.Env = .init();
    defer env.deinit();
    const arena = env.arena();

    const io = env.io();

    try env.tmp.dir.writeFile(io, .{ .sub_path = "config.toml", .data =
        \\[agent]
        \\max_iterations = 10
    });
    try env.tmp.dir.writeFile(io, .{ .sub_path = "config.local.toml", .data =
        \\[agent]
        \\sandbox_follow_symlinks = true
    });
    const cfg = try Config.load(io, arena, env.tmp.dir, "config.toml", "config.local.toml");
    try std.testing.expect(cfg.agent.sandbox_follow_symlinks);
    // The local file set one key; the base value must survive.
    try std.testing.expectEqual(@as(u32, 10), cfg.agent.max_iterations);
}

test "sandbox_follow_symlinks defaults to false with no config saying otherwise" {
    var env: test_env.Env = .init();
    defer env.deinit();
    const arena = env.arena();

    const io = env.io();

    try env.tmp.dir.writeFile(io, .{ .sub_path = "config.toml", .data =
        \\[agent]
        \\max_iterations = 10
    });
    const cfg = try Config.load(io, arena, env.tmp.dir, "config.toml", "config.local.toml");
    // ADR 0017: following a link out of the sandbox root is a security risk,
    // so it is off unless the operator asked for it.
    try std.testing.expect(!cfg.agent.sandbox_follow_symlinks);
}

test "config.local.toml can clear serve_as" {
    var env: test_env.Env = .init();
    defer env.deinit();
    const arena = env.arena();

    const io = env.io();

    try env.tmp.dir.writeFile(io, .{ .sub_path = "config.toml", .data =
        \\serve = { host = "127.0.0.1", serve_as = ["base.example"] }
    });
    try env.tmp.dir.writeFile(io, .{ .sub_path = "config.local.toml", .data =
        \\serve = { serve_as = [] }
    });
    const cfg = try Config.load(io, arena, env.tmp.dir, "config.toml", "config.local.toml");
    try std.testing.expectEqualStrings("127.0.0.1", cfg.serve.host.?);
    try std.testing.expectEqual(@as(usize, 0), cfg.serve.serve_as.len);
}

test "config.local.toml that only sets host does not clear a base proxy = true" {
    var env: test_env.Env = .init();
    defer env.deinit();
    const arena = env.arena();

    const io = env.io();

    try env.tmp.dir.writeFile(io, .{ .sub_path = "config.toml", .data =
        \\serve = { host = "127.0.0.1", proxy = true }
    });
    try env.tmp.dir.writeFile(io, .{ .sub_path = "config.local.toml", .data =
        \\serve = { host = "0.0.0.0" }
    });
    const cfg = try Config.load(io, arena, env.tmp.dir, "config.toml", "config.local.toml");
    try std.testing.expectEqualStrings("0.0.0.0", cfg.serve.host.?);
    try std.testing.expect(cfg.serve.proxy);

    try env.tmp.dir.writeFile(io, .{ .sub_path = "config.local.toml", .data =
        \\serve = { proxy = false }
    });
    const off = try Config.load(io, arena, env.tmp.dir, "config.toml", "config.local.toml");
    try std.testing.expect(!off.serve.proxy);
}

test "confirm_writes parses its three values and rejects anything else" {
    var env: test_env.Env = .init();
    defer env.deinit();
    const arena = env.arena();

    const dir = env.tmp.dir;

    const io = env.io();

    try writeAgentConfig(io, dir, "config.toml",
        \\confirm_writes = "browser"
    );
    const cfg = try Config.load(io, arena, dir, "config.toml", "config.local.toml");
    try std.testing.expectEqual(ConfirmWrites.browser, cfg.agent.confirm_writes);

    // Left out, the default keeps headless runs and the improve loop ungated.
    try std.testing.expectEqual(ConfirmWrites.never, (Agent{}).confirm_writes);

    // A typo must fail the load, not silently run without the gate the
    // config asked for.
    try writeAgentConfig(io, dir, "bad.toml",
        \\confirm_writes = "sometimes"
    );
    try std.testing.expectError(error.ConfirmWritesInvalid, Config.load(io, arena, dir, "bad.toml", "config.local.toml"));
}

test "worktree and goal_worktree parse and default to auto" {
    var env: test_env.Env = .init();
    defer env.deinit();
    const arena = env.arena();

    const dir = env.tmp.dir;

    const io = env.io();

    try writeAgentConfig(io, dir, "config.toml",
        \\worktree = "yes"
        \\goal_worktree = "no"
    );
    const cfg = try Config.load(io, arena, dir, "config.toml", "config.local.toml");
    try std.testing.expectEqual(WorktreeDefault.yes, cfg.agent.worktree);
    try std.testing.expectEqual(WorktreeDefault.no, cfg.agent.goal_worktree);

    // Left out, both default to auto (the historical per-run-kind behaviour).
    try std.testing.expectEqual(WorktreeDefault.auto, (Agent{}).worktree);
    try std.testing.expectEqual(WorktreeDefault.auto, (Agent{}).goal_worktree);

    // A typo must fail the load rather than silently isolate differently.
    try writeAgentConfig(io, dir, "bad.toml",
        \\worktree = "sometimes"
    );
    try std.testing.expectError(error.WorktreeDefaultInvalid, Config.load(io, arena, dir, "bad.toml", "config.local.toml"));
}

test "agent.git_worktree_on and isolated defaults parse" {
    var env: test_env.Env = .init();
    defer env.deinit();
    const arena = env.arena();

    const dir = env.tmp.dir;

    const io = env.io();

    try writeAgentConfig(io, dir, "config.toml",
        \\git_worktree_on = ["goal", "webui"]
        \\isolated_cli = true
        \\isolated_tui = false
        \\isolated_webui = true
    );
    const cfg = try Config.load(io, arena, dir, "config.toml", "config.local.toml");
    try std.testing.expectEqualSlices(WorktreeMode, &.{ .goal, .webui }, cfg.agent.git_worktree_on);
    try std.testing.expect(cfg.agent.isolated_cli);
    try std.testing.expect(!cfg.agent.isolated_tui);
    try std.testing.expect(cfg.agent.isolated_webui);

    // Left out, the list defaults to empty (the historical per-run-kind behaviour).
    try std.testing.expectEqualSlices(WorktreeMode, &.{}, (Agent{}).git_worktree_on);
    try std.testing.expect(!(Agent{}).isolated_cli);

    // An unknown mode fails the load rather than being silently ignored.
    try writeAgentConfig(io, dir, "bad.toml",
        \\git_worktree_on = ["goal", "nope"]
    );
    try std.testing.expectError(error.WorktreeModeInvalid, Config.load(io, arena, dir, "bad.toml", "config.local.toml"));
}

test "agent.fallback_provider parses and is not reset by a partial local override" {
    var env: test_env.Env = .init();
    defer env.deinit();
    const arena = env.arena();

    const dir = env.tmp.dir;

    const io = env.io();

    try dir.writeFile(io, .{ .sub_path = "config.toml", .data =
        \\default_provider = "deepseek"
        \\
        \\[providers.deepseek]
        \\base_url = "https://api.deepseek.com"
        \\default_model = "deepseek-v4-flash"
        \\
        \\[models."deepseek/deepseek-v4-flash"]
        \\provider = "deepseek"
        \\capabilities = ["thinking", "tool_use"]
        \\
        \\[agent]
        \\fallback_provider = "ollama"
        \\
    });
    const cfg = try Config.load(io, arena, dir, "config.toml", "config.local.toml");
    try std.testing.expectEqual(@as(usize, 1), cfg.agent.fallback_providers.len);
    try std.testing.expectEqualStrings("ollama", cfg.agent.fallback_providers[0]);
    try std.testing.expectEqualStrings("ollama", firstFallbackProvider(cfg.agent.fallback_providers));
}

test "agent.fallback_providers accepts an array" {
    var env: test_env.Env = .init();
    defer env.deinit();
    const arena = env.arena();

    const dir = env.tmp.dir;

    const io = env.io();

    try dir.writeFile(io, .{ .sub_path = "config.toml", .data =
        \\default_provider = "deepseek"
        \\
        \\[providers.deepseek]
        \\base_url = "https://api.deepseek.com"
        \\default_model = "deepseek-v4-flash"
        \\
        \\[models."deepseek/deepseek-v4-flash"]
        \\provider = "deepseek"
        \\capabilities = ["thinking", "tool_use"]
        \\
        \\[agent]
        \\fallback_providers = ["ollama", "kimi-k3"]
        \\
    });
    const cfg = try Config.load(io, arena, dir, "config.toml", "config.local.toml");
    try std.testing.expectEqual(@as(usize, 2), cfg.agent.fallback_providers.len);
    try std.testing.expectEqualStrings("ollama", cfg.agent.fallback_providers[0]);
    try std.testing.expectEqualStrings("kimi-k3", cfg.agent.fallback_providers[1]);
}

test "a config.local.json sibling is ignored: TOML is canonical" {
    var env: test_env.Env = .init();
    defer env.deinit();
    const arena = env.arena();
    const io = env.io();

    try env.tmp.dir.writeFile(io, .{
        .sub_path = "config.toml",
        .data =
        \\default_provider = "committed"
        \\providers = { committed = { base_url = "https://a.test" }, from_json = { base_url = "https://c.test" } }
        \\models = { "committed/m" = { provider = "committed" }, "from_json/m" = { provider = "from_json" } }
        ,
    });
    // A leftover pre-migration file: it must have no effect at all, not even
    // as a fallback when no config.local.toml exists. A legacy format that
    // only sometimes applies is worse than requiring the file be converted.
    try env.tmp.dir.writeFile(io, .{
        .sub_path = "config.local.json",
        .data =
        \\{ "default_provider": "from_json" }
        ,
    });
    const cfg = try Config.load(io, arena, env.tmp.dir, "config.toml", "config.local.toml");
    try std.testing.expectEqualStrings("committed", cfg.default_provider);
    try std.testing.expectEqualStrings("config.toml", cfg.default_provider_from.?);
}

test "a local provider override drops the base file's models with it" {
    var env: test_env.Env = .init();
    defer env.deinit();
    const arena = env.arena();
    const io = env.io();

    try env.tmp.dir.writeFile(io, .{
        .sub_path = "config.toml",
        .data =
        \\default_provider = "lan"
        \\providers = { lan = { base_url = "http://lan.test:8000/v1" } }
        \\models = { "lan/m" = { provider = "lan" } }
        ,
    });

    // Models that are not redeclared here.
    try env.tmp.dir.writeFile(io, .{
        .sub_path = "config.local.toml",
        .data =
        \\[providers.lan]
        \\base_url = "http://192.168.0.211:8000/v1"
        ,
    });
    // A [providers.<name>] stanza is a new endpoint, not a patch over the
    // committed one, so it replaces the provider whole and the base file's
    // [models."lan/m"] goes with it. The provider is then left with none, and
    // that has to be a load-time error: the alternative is a provider the
    // operator redirected to their own box being served a model it never
    // declared. config.local.toml.example spells the same trap out.
    try std.testing.expectError(error.ProviderMissingModel, Config.load(io, arena, env.tmp.dir, "config.toml", "config.local.toml"));

    // The same override carrying its own model loads, and the model is there.
    try env.tmp.dir.writeFile(io, .{
        .sub_path = "config.local.toml",
        .data =
        \\[providers.lan]
        \\base_url = "http://192.168.0.211:8000/v1"
        \\
        \\[models."lan/m"]
        \\provider = "lan"
        ,
    });
    const cfg = try Config.load(io, arena, env.tmp.dir, "config.toml", "config.local.toml");
    const p = cfg.providers.getPtr("lan").?;
    try std.testing.expect(p.models.get("m") != null);
    try std.testing.expectEqualStrings("m", p.default_model);
    // The base file no longer owns the endpoint.
    try std.testing.expectEqualStrings("http://192.168.0.211:8000/v1", p.base_url);
}

test "a local model entry reaches a provider only the base file declares" {
    var env: test_env.Env = .init();
    defer env.deinit();
    const arena = env.arena();
    const io = env.io();

    try env.tmp.dir.writeFile(io, .{
        .sub_path = "config.toml",
        .data =
        \\default_provider = "lan"
        \\providers = { lan = { base_url = "http://lan.test:8000/v1", default_model = "m" } }
        \\models = { "lan/m" = { provider = "lan" } }
        ,
    });

    // The local file's [models] table is distributed after the provider merge,
    // against the merged config, so a checkout-private file can add a model
    // without repeating a [providers.<name>] stanza it has no reason to restate.
    // Parsed on its own this file names a provider it does not declare, which
    // is why the ordering is the whole point.
    try env.tmp.dir.writeFile(io, .{
        .sub_path = "config.local.toml",
        .data =
        \\[models."lan/extra"]
        \\provider = "lan"
        \\max_tokens = 4096
        ,
    });
    const cfg = try Config.load(io, arena, env.tmp.dir, "config.toml", "config.local.toml");
    const p = cfg.providers.getPtr("lan").?;
    try std.testing.expect(p.models.get("m") != null);
    const extra = p.models.get("extra").?;
    try std.testing.expectEqual(@as(u32, 4096), extra.max_tokens);
    // The base file's own choice still decides which one is active: an added
    // model is added, not promoted.
    try std.testing.expectEqualStrings("m", p.default_model);
}

test "default_provider provenance names the file that set it" {
    var env: test_env.Env = .init();
    defer env.deinit();
    const arena = env.arena();
    const io = env.io();

    // The base file sets it and no local override exists: the base owns it.
    try env.tmp.dir.writeFile(io, .{
        .sub_path = "config.toml",
        .data =
        \\default_provider = "a"
        \\providers = { a = { base_url = "https://a.test" } }
        \\models = { "a/m" = { provider = "a" } }
        ,
    });
    const named = try Config.load(io, arena, env.tmp.dir, "config.toml", "missing.toml");
    try std.testing.expectEqualStrings("config.toml", named.default_provider_from.?);

    // Nothing sets it, so the struct fallback is in force and provenance is
    // null, which is what tells `providers check` to say so out loud.
    var bare = std.testing.tmpDir(.{});
    defer bare.cleanup();
    try bare.dir.writeFile(io, .{
        .sub_path = "config.toml",
        .data =
        \\providers = { deepseek = { base_url = "https://a.test" } }
        \\models = { "deepseek/m" = { provider = "deepseek" } }
        ,
    });
    const fallback = try Config.load(io, arena, bare.dir, "config.toml", "missing.toml");
    try std.testing.expectEqualStrings("deepseek", fallback.default_provider);
    try std.testing.expectEqual(@as(?[]const u8, null), fallback.default_provider_from);
}

test "a local override that does not name a default leaves provenance on the base" {
    var env: test_env.Env = .init();
    defer env.deinit();
    const arena = env.arena();
    const io = env.io();

    try env.tmp.dir.writeFile(io, .{
        .sub_path = "config.toml",
        .data =
        \\default_provider = "a"
        \\providers = { a = { base_url = "https://a.test" } }
        \\models = { "a/m" = { provider = "a" } }
        ,
    });
    try env.tmp.dir.writeFile(io, .{
        .sub_path = "config.local.toml",
        .data =
        // A local file that redefines a provider repeats its models: merge
        // replaces the whole provider entry, so anything left out is gone.
        \\providers = { a = { base_url = "https://override.test" } }
        \\models = { "a/m" = { provider = "a" } }
        ,
    });
    const cfg = try Config.load(io, arena, env.tmp.dir, "config.toml", "config.local.toml");
    // merge() only takes default_provider when the local file named one, so
    // provenance must not drift to the local file just because it was read.
    try std.testing.expectEqualStrings("a", cfg.default_provider);
    try std.testing.expectEqualStrings("config.toml", cfg.default_provider_from.?);
    try std.testing.expectEqualStrings("https://override.test", cfg.providers.getPtr("a").?.base_url);
}

/// Hosts a tool may reach when its descriptor sets `network_from_config`.
/// `"peers"` yields every configured peer host, `"providers"` every provider
/// base_url host. Descriptors cannot know these: they come from config, and
/// change whenever a peer or provider is added.
pub fn configuredHosts(self: *const Config, arena: std.mem.Allocator, which: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    if (std.mem.eql(u8, which, "peers")) {
        for (self.peers) |p| {
            if (hostOf(p.url)) |h| try out.append(arena, h);
        }
    } else if (std.mem.eql(u8, which, "providers")) {
        var it = self.providers.iterator();
        while (it.next()) |kv| {
            if (hostOf(kv.value_ptr.base_url)) |h| try out.append(arena, h);
        }
    }
    return out.toOwnedSlice(arena);
}

/// The hostname of a URL, without the port: `ck_http` matches against
/// `std.Uri.host`, which excludes it, so keeping `:17932` here would deny every
/// peer that runs on a non-default port.
pub fn hostOf(url: []const u8) ?[]const u8 {
    const scheme_end = std.mem.find(u8, url, "://") orelse return null;
    const rest = url[scheme_end + 3 ..];
    const end = std.mem.findAny(u8, rest, "/?#") orelse rest.len;
    var host = rest[0..end];
    if (std.mem.findScalar(u8, host, '@')) |at| host = host[at + 1 ..];
    if (host.len > 0 and host[0] == '[') {
        // IPv6 literal: the port sits after the closing bracket. std.Uri.host
        // excludes the brackets, so return the raw address or the granted host
        // could never match ck_http's comparison against a peer/providers URL
        // on IPv6.
        const close = std.mem.findScalar(u8, host, ']') orelse return null;
        host = host[1..close];
    } else if (std.mem.findScalar(u8, host, ':')) |colon| {
        host = host[0..colon];
    }
    return if (host.len == 0) null else host;
}

test "configuredHosts extracts peer and provider hosts" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var cfg = Config{};
    cfg.peers = &.{
        .{ .name = "a", .url = "http://127.0.0.1:17932" },
        .{ .name = "b", .url = "https://rig.lan:8080/agent" },
    };
    const peer_hosts = try configuredHosts(&cfg, arena, "peers");
    try std.testing.expectEqual(@as(usize, 2), peer_hosts.len);
    try std.testing.expectEqualStrings("127.0.0.1", peer_hosts[0]);
    try std.testing.expectEqualStrings("rig.lan", peer_hosts[1]);

    try std.testing.expectEqual(@as(usize, 0), (try configuredHosts(&cfg, arena, "nothing")).len);
    try std.testing.expect(hostOf("not-a-url") == null);
}

test "hostOf strips IPv6 brackets, userinfo, and ports" {
    // An IPv6 literal: std.Uri.host excludes the brackets, so the granted
    // host must too, or an IPv6 peer/provierd could never be reached by a
    // network_from_config tool.
    try std.testing.expectEqualStrings("::1", hostOf("http://[::1]:8080/agent").?);
    try std.testing.expectEqualStrings("::1", hostOf("http://[::1]").?);
    // Userinfo and port are stripped before the host comparison.
    try std.testing.expectEqualStrings("rig.lan", hostOf("https://user:pass@rig.lan:8443").?);
    // A URL with no scheme yields nothing rather than a bogus host.
    try std.testing.expect(hostOf("not-a-url") == null);
}

test "legacy flat provider fields are rejected with a pointer to the fix" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{
        .sub_path = "config.toml",
        .data =
        \\default_provider = "flat"
        \\providers = { flat = { base_url = "https://example.test", model = "m1", context_window = 4096 } }
        ,
    });
    try std.testing.expectError(
        error.ProviderLegacyModelFields,
        Config.load(io, arena_state.allocator(), tmp.dir, "config.toml", "missing.toml"),
    );
}

test "an unknown provider kind is rejected at load" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // The classic occurrence: a stale binary reading a config.toml that names
    // a kind added after it was built. It must fail loudly with the provider
    // and the spelling named, not fall back to a guessed wire format.
    try tmp.dir.writeFile(io, .{
        .sub_path = "config.toml",
        .data =
        \\default_provider = "p"
        \\providers = { p = { base_url = "https://example.test", kind = "flux_capacitor" } }
        \\models = { "p/m" = { provider = "p" } }
        ,
    });
    try std.testing.expectError(
        error.UnknownProviderKind,
        Config.load(io, arena_state.allocator(), tmp.dir, "config.toml", "missing.toml"),
    );
    // The diagnostic's list of accepted spellings is generated from the enum,
    // so it can never drift from what fromStr accepts.
    try std.testing.expect(std.mem.find(u8, ProviderKind.known_names, "openai_compat") != null);
    try std.testing.expect(std.mem.find(u8, ProviderKind.known_names, "claude") != null);
    try std.testing.expect(ProviderKind.fromStr("flux_capacitor") == null);
}

test "a base_url with no http scheme is refused at load" {
    var env: test_env.Env = .init();
    defer env.deinit();
    const arena = env.arena();
    const io = env.io();

    // `joinBaseAndPath` concatenates base_url with the wire path, so a bare
    // host goes out as "/chat/completions" and the first sign is a transport
    // failure on the first chat request, far from the line that caused it.
    // Same rule `[[peers]].url` already refuses at load.
    try env.tmp.dir.writeFile(io, .{
        .sub_path = "config.toml",
        .data =
        \\default_provider = "p"
        \\providers = { p = { base_url = "api.example.test/v1" } }
        \\models = { "p/m" = { provider = "p" } }
        ,
    });
    try std.testing.expectError(
        error.ProviderBaseUrlSchemeInvalid,
        Config.load(io, arena, env.tmp.dir, "config.toml", "missing.toml"),
    );

    // An empty base_url is the same mistake with the host deleted, and is
    // refused the same way: `unconfiguredReason` calls it "base_url is empty"
    // only when a provider is selected, which is later than the load.
    try env.tmp.dir.writeFile(io, .{
        .sub_path = "config.toml",
        .data =
        \\default_provider = "p"
        \\providers = { p = { base_url = "" } }
        \\models = { "p/m" = { provider = "p" } }
        ,
    });
    try std.testing.expectError(
        error.ProviderBaseUrlSchemeInvalid,
        Config.load(io, arena, env.tmp.dir, "config.toml", "missing.toml"),
    );

    // Both schemes load, so the check refuses the typo and not the endpoint.
    try env.tmp.dir.writeFile(io, .{
        .sub_path = "config.toml",
        .data =
        \\default_provider = "p"
        \\providers = { p = { base_url = "http://127.0.0.1:11434/v1" }, q = { base_url = "https://api.example.test" } }
        \\models = { "p/m" = { provider = "p" }, "q/m" = { provider = "q" } }
        ,
    });
    const cfg = try Config.load(io, arena, env.tmp.dir, "config.toml", "missing.toml");
    try std.testing.expectEqualStrings("http://127.0.0.1:11434/v1", cfg.providers.get("p").?.base_url);
    try std.testing.expectEqualStrings("https://api.example.test", cfg.providers.get("q").?.base_url);

    // A model entry overrides its provider base_url for URL building, so the
    // provider-level check never sees this string. Same refusal here.
    try env.tmp.dir.writeFile(io, .{
        .sub_path = "config.toml",
        .data =
        \\default_provider = "p"
        \\providers = { p = { base_url = "https://api.example.test" } }
        \\models = { "p/m" = { provider = "p", base_url = "api.example.test/v2" } }
        ,
    });
    try std.testing.expectError(
        error.ModelBaseUrlSchemeInvalid,
        Config.load(io, arena, env.tmp.dir, "config.toml", "missing.toml"),
    );

    // The override still works when it names a scheme.
    try env.tmp.dir.writeFile(io, .{
        .sub_path = "config.toml",
        .data =
        \\default_provider = "p"
        \\providers = { p = { base_url = "https://api.example.test" } }
        \\models = { "p/m" = { provider = "p", base_url = "https://eu.example.test/v2" } }
        ,
    });
    const routed = try Config.load(io, arena, env.tmp.dir, "config.toml", "missing.toml");
    try std.testing.expectEqualStrings(
        "https://eu.example.test/v2",
        routed.providers.get("p").?.wireProvider().base_url,
    );

    // Vertex builds its host from project/location, so an empty base_url is
    // correct there and must keep loading.
    try env.tmp.dir.writeFile(io, .{
        .sub_path = "config.toml",
        .data =
        \\default_provider = "v"
        \\providers = { v = { kind = "vertex", base_url = "", project = "p", location = "us-east5" } }
        \\models = { "v/m" = { provider = "v" } }
        ,
    });
    const vertex = try Config.load(io, arena, env.tmp.dir, "config.toml", "missing.toml");
    try std.testing.expectEqualStrings("", vertex.providers.get("v").?.base_url);
}

test "a single model needs no default_model" {
    var env: test_env.Env = .init();
    defer env.deinit();
    const arena = env.arena();
    const io = env.io();

    try env.tmp.dir.writeFile(io, .{
        .sub_path = "config.toml",
        .data =
        \\default_provider = "solo"
        \\providers = { solo = { base_url = "https://example.test" } }
        \\models = { "solo/only" = { provider = "solo", max_tokens = 128 } }
        ,
    });
    const cfg = try Config.load(io, arena, env.tmp.dir, "config.toml", "missing.toml");
    const solo = cfg.providers.getPtr("solo").?;
    try std.testing.expectEqualStrings("only", solo.activeModelName());
    try std.testing.expectEqual(@as(u32, 128), solo.activeModel().max_tokens);
}

test "a model id is the wire SKU; the table key is the local name" {
    var env: test_env.Env = .init();
    defer env.deinit();
    const arena = env.arena();
    const io = env.io();

    try env.tmp.dir.writeFile(io, .{
        .sub_path = "config.toml",
        .data =
        \\default_provider = "xai"
        \\providers = { xai = { base_url = "https://api.x.ai/v1", default_model = "grok4.6-coding" } }
        \\[models."xai/grok4.6-coding"]
        \\provider = "xai"
        \\id = "grok-4.6"
        \\temperature = 0.2
        \\[models."xai/grok4.6-general"]
        \\provider = "xai"
        \\id = "grok-4.6"
        \\temperature = 0.7
        ,
    });
    const cfg = try Config.load(io, arena, env.tmp.dir, "config.toml", "missing.toml");
    const xai = cfg.providers.getPtr("xai").?;
    try std.testing.expectEqual(@as(usize, 2), xai.models.count());
    try std.testing.expectEqualStrings("grok4.6-coding", xai.activeModelName());
    try std.testing.expectEqualStrings("grok-4.6", xai.wireModelName());
    try std.testing.expectEqual(@as(f64, 0.2), xai.activeModel().temperature.?);
    try std.testing.expectEqual(@as(f64, 0.7), xai.models.get("grok4.6-general").?.temperature.?);
    try std.testing.expectEqualStrings("grok-4.6", xai.modelSku("grok4.6-general"));
    // No id: the table key is what goes on the wire.
    try std.testing.expectEqualStrings("only", (Model{}).wireName("only"));

    const picked = try cfg.resolveProvider(null, "xai/grok4.6-general");
    try std.testing.expectEqualStrings("grok4.6-general", picked.activeModelName());
    try std.testing.expectEqualStrings("grok-4.6", picked.wireModelName());
    try std.testing.expectEqual(@as(f64, 0.7), picked.activeModel().temperature.?);
}

test "unset model specs fill from the models.dev snapshot; written values win" {
    var env: test_env.Env = .init();
    defer env.deinit();
    const arena = env.arena();
    const io = env.io();

    try env.tmp.dir.createDirPath(io, "state");
    try env.tmp.dir.writeFile(io, .{
        .sub_path = "state/models-dev.json",
        .data =
        \\{
        \\  "xai": {
        \\    "api": "https://api.x.ai/v1",
        \\    "models": {
        \\      "grok-4.6": {
        \\        "name": "Grok 4.6",
        \\        "limit": {"context": 500000, "output": 250000},
        \\        "cost": {"input": 2, "output": 6},
        \\        "reasoning": true,
        \\        "tool_call": true
        \\      }
        \\    }
        \\  }
        \\}
        ,
    });
    try env.tmp.dir.writeFile(io, .{
        .sub_path = "config.toml",
        .data =
        \\default_provider = "xai"
        \\[providers.xai]
        \\base_url = "https://api.x.ai/v1"
        \\default_model = "grok4.6-coding"
        \\[models."xai/grok4.6-coding"]
        \\provider = "xai"
        \\id = "grok-4.6"
        \\temperature = 0.2
        \\[models."xai/grok4.6-capped"]
        \\provider = "xai"
        \\id = "grok-4.6"
        \\max_tokens = 8192
        ,
    });
    const cfg = try Config.load(io, arena, env.tmp.dir, "config.toml", "missing.toml");
    const coding = cfg.providers.getPtr("xai").?.models.get("grok4.6-coding").?;
    try std.testing.expectEqual(@as(u32, 500000), coding.context_window);
    try std.testing.expectEqual(@as(u32, 250000), coding.max_tokens);
    try std.testing.expectEqual(@as(f64, 2), coding.cost_per_1m_input.?);
    try std.testing.expectEqual(@as(f64, 6), coding.cost_per_1m_output.?);
    try std.testing.expectEqualStrings("Grok 4.6", coding.display.?);
    try std.testing.expectEqual(@as(usize, 2), coding.capabilities.len);
    try std.testing.expectEqual(@as(f64, 0.2), coding.temperature.?);

    const capped = cfg.providers.getPtr("xai").?.models.get("grok4.6-capped").?;
    try std.testing.expectEqual(@as(u32, 500000), capped.context_window);
    try std.testing.expectEqual(@as(u32, 8192), capped.max_tokens);
    try std.testing.expect(capped.max_tokens_set);
}

test "loadQuiet answers the modules flag without applying catalog specs" {
    var env: test_env.Env = .init();
    defer env.deinit();
    const arena = env.arena();
    const io = env.io();

    try env.tmp.dir.createDirPath(io, "state");
    try env.tmp.dir.writeFile(io, .{
        .sub_path = "state/models-dev.json",
        .data =
        \\{"xai": {"api": "https://api.x.ai/v1", "models": {"grok-4.6": {"limit": {"context": 500000}}}}}
        ,
    });
    try env.tmp.dir.writeFile(io, .{
        .sub_path = "config.toml",
        .data =
        \\default_provider = "xai"
        \\[modules]
        \\dotenv = false
        \\[providers.xai]
        \\base_url = "https://api.x.ai/v1"
        \\[models."xai/grok-4.6"]
        \\provider = "xai"
        ,
    });

    // The flag the startup dotenv probe reads is what loadQuiet must answer.
    const quiet = try Config.loadQuiet(io, arena, env.tmp.dir, "config.toml", "missing.toml");
    try std.testing.expect(!quiet.modules.dotenv);
    // ... and it must not pay for the snapshot walk to do it.
    try std.testing.expectEqual((Model{}).context_window, quiet.providers.getPtr("xai").?.models.get("grok-4.6").?.context_window);

    // The command behind the probe still gets the filled spec.
    const full = try Config.load(io, arena, env.tmp.dir, "config.toml", "missing.toml");
    try std.testing.expectEqual(@as(u32, 500000), full.providers.getPtr("xai").?.models.get("grok-4.6").?.context_window);
}

test "loadQuiet prints no diagnostics while load prints each once" {
    var env: test_env.Env = .init();
    defer env.deinit();
    const arena = env.arena();
    const io = env.io();

    // A provider-less default_provider is the report's repro: validation
    // fails through the direct cfgLog call in loadInner, not one of the
    // helpers that always consulted the flag themselves.
    try env.tmp.dir.writeFile(io, .{
        .sub_path = "config.toml",
        .data =
        \\default_provider = "nope"
        \\[providers.a]
        \\base_url = "https://a.test"
        \\[models."a/m"]
        \\provider = "a"
        ,
    });

    var captured: usize = 0;
    log.setSink(.{ .ctx = &captured, .write = &countCapturedLines });
    defer log.setSink(null);

    // The speculative dotenv probe stays silent.
    try std.testing.expectError(error.DefaultProviderUnknown, Config.loadQuiet(io, arena, env.tmp.dir, "config.toml", "missing.toml"));
    try std.testing.expectEqual(@as(usize, 0), captured);

    // The command's own load prints exactly one copy.
    try std.testing.expectError(error.DefaultProviderUnknown, Config.load(io, arena, env.tmp.dir, "config.toml", "missing.toml"));
    try std.testing.expectEqual(@as(usize, 1), captured);
}

fn countCapturedLines(ctx: *const anyopaque, line: []const u8) void {
    _ = line;
    const count: *usize = @ptrCast(@alignCast(@constCast(ctx)));
    count.* += 1;
}

test "rpm is accepted on a provider and on a model" {
    var env: test_env.Env = .init();
    defer env.deinit();
    const arena = env.arena();
    const io = env.io();

    try env.tmp.dir.writeFile(io, .{
        .sub_path = "config.toml",
        .data =
        \\default_provider = "n"
        \\[providers.n]
        \\base_url = "https://n.test/v1"
        \\rpm = 40
        \\default_model = "fast"
        \\[models."n/fast"]
        \\provider = "n"
        \\rpm = 10
        \\[models."n/slow"]
        \\provider = "n"
        ,
    });
    const cfg = try Config.load(io, arena, env.tmp.dir, "config.toml", "missing.toml");
    const n = cfg.providers.getPtr("n").?;
    try std.testing.expectEqual(@as(u32, 40), n.rpm.?);
    try std.testing.expectEqual(@as(u32, 10), n.models.get("fast").?.rpm.?);
    try std.testing.expect(n.models.get("slow").?.rpm == null);
}

test "tool_schema and thinking_schema parse on providers and models, model wins" {
    var env: test_env.Env = .init();
    defer env.deinit();
    const arena = env.arena();
    const io = env.io();

    try env.tmp.dir.writeFile(io, .{
        .sub_path = "config.toml",
        .data =
        \\default_provider = "n"
        \\[providers.n]
        \\base_url = "https://n.test/v1"
        \\thinking_schema = "thinking"
        \\default_model = "plain"
        \\[models."n/plain"]
        \\provider = "n"
        \\[models."n/bare"]
        \\provider = "n"
        \\tool_schema = "none"
        \\thinking_schema = "none"
        ,
    });
    const cfg = try Config.load(io, arena, env.tmp.dir, "config.toml", "missing.toml");
    var n = cfg.providers.get("n").?;
    n.default_model = "plain";
    try std.testing.expectEqual(ToolSchema.openai, n.effectiveToolSchema());
    try std.testing.expectEqual(ThinkingSchema.thinking, n.effectiveThinkingSchema());
    n.default_model = "bare";
    try std.testing.expectEqual(ToolSchema.none, n.effectiveToolSchema());
    try std.testing.expectEqual(ThinkingSchema.none, n.effectiveThinkingSchema());
}

test "an unknown thinking_schema is rejected at load" {
    var env: test_env.Env = .init();
    defer env.deinit();
    const arena = env.arena();
    const io = env.io();

    try env.tmp.dir.writeFile(io, .{
        .sub_path = "config.toml",
        .data =
        \\default_provider = "n"
        \\providers = { n = { base_url = "https://n.test/v1", thinking_schema = "cot" } }
        \\models = { "n/m" = { provider = "n" } }
        ,
    });
    try std.testing.expectError(
        error.UnknownThinkingSchema,
        Config.load(io, arena, env.tmp.dir, "config.toml", "missing.toml"),
    );
}

test "mcp_servers stanzas parse and validate per transport" {
    var env: test_env.Env = .init();
    defer env.deinit();
    const arena = env.arena();
    const io = env.io();

    try env.tmp.dir.writeFile(io, .{
        .sub_path = "config.toml",
        .data =
        \\default_provider = "n"
        \\providers = { n = { base_url = "https://n.test/v1" } }
        \\models = { "n/m" = { provider = "n" } }
        \\[mcp_servers.github]
        \\transport = "stdio"
        \\command = "github-mcp-server"
        \\args = ["stdio"]
        \\env = ["GITHUB_TOKEN=x"]
        \\[mcp_servers.remote]
        \\transport = "http"
        \\url = "https://mcp.example.com/stream"
        \\headers = ["Authorization: Bearer x"]
        ,
    });
    // Loaded as the LOCAL overlay too: merge() must carry mcp_servers
    // through, or a stanza in config.local.toml validates and then vanishes.
    try env.tmp.dir.writeFile(io, .{ .sub_path = "base.toml", .data =
        \\default_provider = "n"
        \\providers = { n = { base_url = "https://n.test/v1" } }
        \\models = { "n/m" = { provider = "n" } }
    });
    const merged = try Config.load(io, arena, env.tmp.dir, "base.toml", "config.toml");
    try std.testing.expect(merged.mcp_servers.get("github") != null);
    const cfg = try Config.load(io, arena, env.tmp.dir, "config.toml", "missing.toml");
    const gh = cfg.mcp_servers.get("github").?;
    try std.testing.expectEqualStrings("github-mcp-server", gh.command);
    try std.testing.expectEqual(@as(usize, 1), gh.args.len);
    const remote = cfg.mcp_servers.get("remote").?;
    try std.testing.expectEqualStrings("https://mcp.example.com/stream", remote.url);
    try std.testing.expectEqual(@as(u32, 60_000), remote.tool_call_timeout_ms);
}

test "an mcp server with a bad transport or missing endpoint is rejected" {
    var env: test_env.Env = .init();
    defer env.deinit();
    const arena = env.arena();
    const io = env.io();

    try env.tmp.dir.writeFile(io, .{
        .sub_path = "config.toml",
        .data =
        \\default_provider = "n"
        \\providers = { n = { base_url = "https://n.test/v1" } }
        \\models = { "n/m" = { provider = "n" } }
        \\mcp_servers = { bad = { transport = "stdio" } }
        ,
    });
    try std.testing.expectError(
        error.McpServerCommandMissing,
        Config.load(io, arena, env.tmp.dir, "config.toml", "missing.toml"),
    );
}

test "a local override with only default_provider keeps the base providers" {
    var env: test_env.Env = .init();
    defer env.deinit();
    const arena = env.arena();
    const io = env.io();

    try env.tmp.dir.writeFile(io, .{
        .sub_path = "config.toml",
        .data =
        \\default_provider = "a"
        \\providers = { a = { base_url = "https://a.test" }, b = { base_url = "https://b.test" } }
        \\models = { "a/m" = { provider = "a" }, "b/m" = { provider = "b" } }
        ,
    });
    try env.tmp.dir.writeFile(io, .{
        .sub_path = "config.local.toml",
        .data =
        \\default_provider = "b"
        ,
    });
    const cfg = try Config.load(io, arena, env.tmp.dir, "config.toml", "config.local.toml");
    // The point of the test: switching the default provider from a local file
    // must not look like a config that defines no providers.
    try std.testing.expectEqual(@as(usize, 2), cfg.providers.count());
    try std.testing.expectEqualStrings("b", cfg.default_provider);
    try std.testing.expectEqualStrings("https://b.test", (try cfg.provider(null)).base_url);
}

test "tool-result pruning config rejects retained bytes at the threshold" {
    try Config.validateToolResultPrune(.{});
    try Config.validateToolResultPrune(.{ .tool_result_prune_bytes = 0, .tool_result_prune_head_bytes = 999999 });
    try std.testing.expectError(error.InvalidToolResultPruneConfig, Config.validateToolResultPrune(.{
        .tool_result_prune_bytes = 100,
        .tool_result_prune_head_bytes = 60,
        .tool_result_prune_tail_bytes = 10,
    }));
}

test "advisor section parses and stays off by default" {
    var env: test_env.Env = .init();
    defer env.deinit();
    const arena = env.arena();
    const io = env.io();

    try env.tmp.dir.writeFile(io, .{
        .sub_path = "config.toml",
        .data =
        \\default_provider = "a"
        \\providers = { a = { base_url = "https://a.test" } }
        \\models = { "a/m" = { provider = "a" } }
        \\[advisor]
        \\enabled = true
        \\provider = "a"
        \\model = "m"
        \\scope = "session"
        \\timeout_ms = 2500
        ,
    });
    const cfg = try Config.load(io, arena, env.tmp.dir, "config.toml", "config.local.toml");
    try std.testing.expect(cfg.advisor.enabled);
    try std.testing.expectEqualStrings("a", cfg.advisor.provider);
    try std.testing.expectEqualStrings("session", cfg.advisor.scope);
    try std.testing.expectEqual(@as(u32, 2500), cfg.advisor.timeout_ms);
    try std.testing.expect(!(Advisor{}).enabled);
}

test "config.local.toml replaces advisor, ttsr, and kernel wholesale" {
    var env: test_env.Env = .init();
    defer env.deinit();
    const arena = env.arena();
    const io = env.io();

    try env.tmp.dir.writeFile(io, .{
        .sub_path = "config.toml",
        .data =
        \\default_provider = "a"
        \\providers = { a = { base_url = "https://a.test" } }
        \\models = { "a/m" = { provider = "a" } }
        \\[advisor]
        \\enabled = false
        \\[ttsr]
        \\max_retries_per_turn = 1
        \\[kernel]
        \\enabled = false
        ,
    });
    try env.tmp.dir.writeFile(io, .{
        .sub_path = "config.local.toml",
        .data =
        \\[advisor]
        \\enabled = true
        \\provider = "a"
        \\model = "m"
        \\[ttsr]
        \\max_retries_per_turn = 5
        \\[kernel]
        \\enabled = true
        ,
    });
    const cfg = try Config.load(io, arena, env.tmp.dir, "config.toml", "config.local.toml");
    try std.testing.expect(cfg.advisor.enabled);
    try std.testing.expectEqualStrings("a", cfg.advisor.provider);
    try std.testing.expectEqual(@as(u32, 5), cfg.ttsr.max_retries_per_turn);
    try std.testing.expect(cfg.kernel.enabled);
}

test "debug adapters parse from nested tables" {
    var env: test_env.Env = .init();
    defer env.deinit();
    const arena = env.arena();
    const io = env.io();

    try env.tmp.dir.writeFile(io, .{
        .sub_path = "config.toml",
        .data =
        \\default_provider = "a"
        \\providers = { a = { base_url = "https://a.test" } }
        \\models = { "a/m" = { provider = "a" } }
        \\[debug]
        \\enabled = true
        \\disconnect_timeout_ms = 1000
        \\[debug.adapters.lldb]
        \\command = ["lldb-dap"]
        \\[debug.adapters.python]
        \\command = ["python3", "-m", "debugpy.adapter"]
        ,
    });
    const cfg = try Config.load(io, arena, env.tmp.dir, "config.toml", "config.local.toml");
    try std.testing.expect(cfg.debug.enabled);
    try std.testing.expectEqual(@as(u32, 1000), cfg.debug.disconnect_timeout_ms);
    try std.testing.expectEqual(@as(usize, 2), cfg.debug.adapters.len);
    var saw_lldb = false;
    for (cfg.debug.adapters) |a| {
        if (std.mem.eql(u8, a.name, "lldb")) {
            saw_lldb = true;
            try std.testing.expectEqualStrings("lldb-dap", a.command[0]);
        }
    }
    try std.testing.expect(saw_lldb);
    try std.testing.expect(!(Debug{}).enabled);
}

test "first boot with no [instance] anywhere persists a name to the local file" {
    var env: test_env.Env = .init();
    defer env.deinit();
    const arena = env.arena();
    const io = env.io();

    try env.tmp.dir.writeFile(io, .{
        .sub_path = "config.toml",
        .data =
        \\default_provider = "a"
        \\providers = { a = { base_url = "https://a.test" } }
        \\models = { "a/m" = { provider = "a" } }
        ,
    });

    const cfg = try Config.load(io, arena, env.tmp.dir, "config.toml", "config.local.toml");
    try std.testing.expect(cfg.instance.name.len > 0);

    const written = try env.tmp.dir.readFileAlloc(io, "config.local.toml", std.testing.allocator, .limited(1 << 16));
    defer std.testing.allocator.free(written);
    try std.testing.expect(std.mem.find(u8, written, "[instance]") != null);
    try std.testing.expect(std.mem.find(u8, written, cfg.instance.name) != null);

    // Second boot: the persisted name must survive unchanged rather than
    // being re-rolled on every launch.
    const cfg2 = try Config.load(io, arena, env.tmp.dir, "config.toml", "config.local.toml");
    try std.testing.expectEqualStrings(cfg.instance.name, cfg2.instance.name);
}

test "persisting an instance name appends to an existing local file without clobbering it" {
    var env: test_env.Env = .init();
    defer env.deinit();
    const arena = env.arena();
    const io = env.io();

    try env.tmp.dir.writeFile(io, .{
        .sub_path = "config.toml",
        .data =
        \\default_provider = "a"
        \\providers = { a = { base_url = "https://a.test" } }
        \\models = { "a/m" = { provider = "a" } }
        ,
    });
    try env.tmp.dir.writeFile(io, .{
        .sub_path = "config.local.toml",
        .data =
        \\[agent]
        \\max_iterations = 7
        ,
    });

    const cfg = try Config.load(io, arena, env.tmp.dir, "config.toml", "config.local.toml");
    try std.testing.expectEqual(@as(u32, 7), cfg.agent.max_iterations);

    const written = try env.tmp.dir.readFileAlloc(io, "config.local.toml", std.testing.allocator, .limited(1 << 16));
    defer std.testing.allocator.free(written);
    try std.testing.expect(std.mem.find(u8, written, "max_iterations = 7") != null);
    try std.testing.expect(std.mem.find(u8, written, "[instance]") != null);
}

test "mesh section and peer id parse" {
    var env: test_env.Env = .init();
    defer env.deinit();
    const arena = env.arena();
    const io = env.io();

    try env.tmp.dir.writeFile(io, .{
        .sub_path = "config.toml",
        .data =
        \\default_provider = "a"
        \\providers = { a = { base_url = "https://a.test" } }
        \\models = { "a/m" = { provider = "a" } }
        \\[[peers]]
        \\name = "alice"
        \\url = "http://127.0.0.1:1"
        \\id = "aaa"
        \\[modules]
        \\mesh = true
        \\[mesh]
        \\listen_port = 7421
        \\admission = "open"
        ,
    });
    const cfg = try Config.load(io, arena, env.tmp.dir, "config.toml", "config.local.toml");
    try std.testing.expect(cfg.modules.mesh);
    try std.testing.expectEqual(@as(u16, 7421), cfg.mesh.listen_port);
    try std.testing.expectEqualStrings("open", cfg.mesh.admission);
    try std.testing.expectEqual(@as(usize, 1), cfg.peers.len);
    try std.testing.expectEqualStrings("aaa", cfg.peers[0].id);
    try std.testing.expect(!(Modules{}).mesh);
}

test "mesh.admission prompt is a valid load" {
    var env: test_env.Env = .init();
    defer env.deinit();
    const arena = env.arena();
    const io = env.io();
    try env.tmp.dir.writeFile(io, .{
        .sub_path = "config.toml",
        .data =
        \\default_provider = "a"
        \\providers = { a = { base_url = "https://a.test" } }
        \\models = { "a/m" = { provider = "a" } }
        \\[modules]
        \\mesh = true
        \\[instance]
        \\id = "main"
        \\[mesh]
        \\admission = "prompt"
        ,
    });
    const cfg = try Config.load(io, arena, env.tmp.dir, "config.toml", "config.local.toml");
    try std.testing.expectEqualStrings("prompt", cfg.mesh.admission);
}

test "a mesh.listen_host that cannot be bound is rejected at load" {
    var env: test_env.Env = .init();
    defer env.deinit();
    const arena = env.arena();
    const io = env.io();
    // Every shape a bind address legitimately takes loads. A hostname is
    // not one: the listener parses an IP literal, and a name whose
    // resolution the config does not pin is a bind it cannot describe, so
    // it is refused beside the misspelling rather than silently answered
    // with loopback at start.
    for ([_][]const u8{ "0.0.0.0", "127.0.0.1", "::", "::1", "fe80::1" }) |host| {
        env.tmp.dir.writeFile(io, .{
            .sub_path = "config.toml",
            .data = try std.fmt.allocPrint(arena,
                \\default_provider = "a"
                \\providers = {{ a = {{ base_url = "https://a.test" }} }}
                \\models = {{ "a/m" = {{ provider = "a" }} }}
                \\[modules]
                \\mesh = true
                \\[mesh]
                \\listen_host = "{s}"
            , .{host}),
        }) catch return error.SkipZigTest;
        const cfg = try Config.load(io, arena, env.tmp.dir, "config.toml", "config.local.toml");
        try std.testing.expectEqualStrings(host, cfg.mesh.listen_host);
    }

    // The misspelling, the empty value and a host:port pair are the three
    // that used to load clean: `listen_host` took any string, and an
    // unparseable one bound loopback while the startup log named the
    // configured host.
    for ([_][]const u8{ "", "0.0.0.999", "localhost", "10.0.0.4:7420" }) |host| {
        env.tmp.dir.writeFile(io, .{
            .sub_path = "config.toml",
            .data = try std.fmt.allocPrint(arena,
                \\default_provider = "a"
                \\providers = {{ a = {{ base_url = "https://a.test" }} }}
                \\models = {{ "a/m" = {{ provider = "a" }} }}
                \\[modules]
                \\mesh = true
                \\[mesh]
                \\listen_host = "{s}"
            , .{host}),
        }) catch return error.SkipZigTest;
        try std.testing.expectError(error.MeshListenHostInvalid, Config.load(io, arena, env.tmp.dir, "config.toml", "config.local.toml"));
    }
}
test "mesh zero-valued listener and timeout knobs are rejected at load" {
    var env: test_env.Env = .init();
    defer env.deinit();
    const arena = env.arena();
    const io = env.io();

    // Each of these loads at face value today and then cannot do its job:
    // port 0 binds an ephemeral port peers cannot reach (and the startup
    // log names the configured one), a zero prompt timeout refuses every
    // pending JOIN on the first sweep, a zero frame cap refuses every
    // frame, and a zero ping interval makes liveness a busy loop. `[serve]`
    // ports already refuse 0 the same way (`ServePortOutOfRange`); half of
    // `[mesh]` did not, so the two listener sections disagreed about 0.
    const cases = [_]struct { key: []const u8, err: anyerror }{
        .{ .key = "listen_port", .err = error.MeshListenPortOutOfRange },
        .{ .key = "prompt_timeout_seconds", .err = error.MeshPromptTimeoutOutOfRange },
        .{ .key = "ping_interval_seconds", .err = error.MeshPingIntervalOutOfRange },
        .{ .key = "max_frame_bytes", .err = error.MeshMaxFrameOutOfRange },
        .{ .key = "max_file_bytes", .err = error.MeshMaxFileOutOfRange },
        .{ .key = "file_chunk_bytes", .err = error.MeshFileChunkOutOfRange },
        .{ .key = "max_pending_joins", .err = error.MeshMaxPendingOutOfRange },
        .{ .key = "max_members", .err = error.MeshMaxMembersOutOfRange },
    };
    for (cases) |case| {
        var buf: [512]u8 = undefined;
        const text = try std.fmt.bufPrint(
            &buf,
            "default_provider = \"a\"\n" ++
                "providers = {{ a = {{ base_url = \"https://a.test\" }} }}\n" ++
                "models = {{ \"a/m\" = {{ provider = \"a\" }} }}\n" ++
                "[mesh]\n" ++
                "{s} = 0\n",
            .{case.key},
        );
        try env.tmp.dir.writeFile(io, .{ .sub_path = "config.toml", .data = text });
        try std.testing.expectError(case.err, Config.load(io, arena, env.tmp.dir, "config.toml", "config.local.toml"));
    }

    // A chunk larger than the file cap it feeds is the same class: the
    // transfer can never make progress, and nothing said so at load.
    try env.tmp.dir.writeFile(io, .{
        .sub_path = "config.toml",
        .data =
        \\default_provider = "a"
        \\providers = { a = { base_url = "https://a.test" } }
        \\models = { "a/m" = { provider = "a" } }
        \\[mesh]
        \\max_file_bytes = 1024
        \\file_chunk_bytes = 2048
        ,
    });
    try std.testing.expectError(error.MeshFileChunkOutOfRange, Config.load(io, arena, env.tmp.dir, "config.toml", "config.local.toml"));

    // The shipped defaults still load, so the check refuses only the
    // values that cannot work, not the feature.
    try env.tmp.dir.writeFile(io, .{
        .sub_path = "config.toml",
        .data =
        \\default_provider = "a"
        \\providers = { a = { base_url = "https://a.test" } }
        \\models = { "a/m" = { provider = "a" } }
        \\[mesh]
        \\listen_port = 7420
        ,
    });
    const cfg = try Config.load(io, arena, env.tmp.dir, "config.toml", "config.local.toml");
    try std.testing.expectEqual(@as(u16, 7420), cfg.mesh.listen_port);
}

test "chatrooms max_history = 0 is rejected at load" {
    var env: test_env.Env = .init();
    defer env.deinit();
    const arena = env.arena();
    const io = env.io();

    // Local append trims to this cap while under it, so 0 keeps no history
    // at all: every message is written and the room reads empty, with no
    // diagnostic naming why. Unbounded is a large number, not 0.
    try env.tmp.dir.writeFile(io, .{
        .sub_path = "config.toml",
        .data =
        \\default_provider = "a"
        \\providers = { a = { base_url = "https://a.test" } }
        \\models = { "a/m" = { provider = "a" } }
        \\[chatrooms]
        \\max_history = 0
        ,
    });
    try std.testing.expectError(error.ChatroomsMaxHistoryOutOfRange, Config.load(io, arena, env.tmp.dir, "config.toml", "config.local.toml"));
}

test "partial local agent keeps base tools_dir" {
    var env: test_env.Env = .init();
    defer env.deinit();
    const arena = env.arena();
    const io = env.io();

    try env.tmp.dir.writeFile(io, .{
        .sub_path = "config.toml",
        .data =
        \\default_provider = "a"
        \\providers = { a = { base_url = "https://a.test" } }
        \\models = { "a/m" = { provider = "a" } }
        \\agent = { tools_dir = "tools/manifests", max_iterations = 30 }
        ,
    });
    try env.tmp.dir.writeFile(io, .{
        .sub_path = "config.local.toml",
        .data =
        \\agent = { sandbox_root = "." }
        ,
    });
    const cfg = try Config.load(io, arena, env.tmp.dir, "config.toml", "config.local.toml");
    try std.testing.expectEqual(@as(usize, 1), cfg.agent.tools_dir.len);
    try std.testing.expectEqualStrings("tools/manifests", cfg.agent.tools_dir[0]);
    try std.testing.expectEqualStrings(".", cfg.agent.sandbox_root);
    try std.testing.expectEqual(@as(u32, 30), cfg.agent.max_iterations);
}

test "agent llm_token_budget bounds a tool call's ck_llm spend and defaults on" {
    var env: test_env.Env = .init();
    defer env.deinit();
    const arena = env.arena();
    const io = env.io();

    try env.tmp.dir.writeFile(io, .{
        .sub_path = "config.toml",
        .data =
        \\default_provider = "a"
        \\providers = { a = { base_url = "https://a.test" } }
        \\models = { "a/m" = { provider = "a" } }
        \\agent = { max_iterations = 30 }
        ,
    });
    const base = try Config.load(io, arena, env.tmp.dir, "config.toml", "missing.local.toml");
    // A descriptor's max_tokens grant bounds one completion, not how many a
    // guest makes, so a default of "unlimited" leaves a looping guest with no
    // ceiling at all.
    try std.testing.expectEqual(@as(u32, 100_000), base.agent.llm_token_budget);

    try env.tmp.dir.writeFile(io, .{
        .sub_path = "config.local.toml",
        .data =
        \\agent = { llm_token_budget = 25000 }
        ,
    });
    const cfg = try Config.load(io, arena, env.tmp.dir, "config.toml", "config.local.toml");
    try std.testing.expectEqual(@as(u32, 25_000), cfg.agent.llm_token_budget);
    // A partial local agent object must not reset what the base file set.
    try std.testing.expectEqual(@as(u32, 30), cfg.agent.max_iterations);
}

test "agent request deadlines and the repeat abort threshold parse and default to off" {
    var env: test_env.Env = .init();
    defer env.deinit();
    const arena = env.arena();
    const io = env.io();

    try env.tmp.dir.writeFile(io, .{
        .sub_path = "config.toml",
        .data =
        \\default_provider = "a"
        \\providers = { a = { base_url = "https://a.test" } }
        \\models = { "a/m" = { provider = "a" } }
        \\agent = { max_iterations = 30 }
        ,
    });
    const base = try Config.load(io, arena, env.tmp.dir, "config.toml", "missing.local.toml");
    // Bounded unless opted out of: a hang has no error to retry, so the
    // deadline a config omits is the one a fresh checkout most needs.
    try std.testing.expectEqual(@as(u32, 900_000), base.agent.request_timeout_ms);
    try std.testing.expectEqual(@as(u32, 120_000), base.agent.stream_idle_timeout_ms);
    try std.testing.expectEqual(@as(u32, 0), base.agent.repeat_tool_abort_threshold);

    try env.tmp.dir.writeFile(io, .{
        .sub_path = "config.local.toml",
        .data =
        \\agent = { request_timeout_ms = 300000, stream_idle_timeout_ms = 120000, repeat_tool_abort_threshold = 12 }
        ,
    });
    const cfg = try Config.load(io, arena, env.tmp.dir, "config.toml", "config.local.toml");
    try std.testing.expectEqual(@as(u32, 300000), cfg.agent.request_timeout_ms);
    try std.testing.expectEqual(@as(u32, 120000), cfg.agent.stream_idle_timeout_ms);
    try std.testing.expectEqual(@as(u32, 12), cfg.agent.repeat_tool_abort_threshold);
    // A partial local agent object must not reset what the base file set.
    try std.testing.expectEqual(@as(u32, 30), cfg.agent.max_iterations);

    // 0 is still the explicit opt-out, and now that it is no longer the
    // default it is the only way to ask for an unbounded clock.
    try env.tmp.dir.writeFile(io, .{
        .sub_path = "config.local.toml",
        .data =
        \\agent = { request_timeout_ms = 0, stream_idle_timeout_ms = 0 }
        ,
    });
    const unbounded = try Config.load(io, arena, env.tmp.dir, "config.toml", "config.local.toml");
    try std.testing.expectEqual(@as(u32, 0), unbounded.agent.request_timeout_ms);
    try std.testing.expectEqual(@as(u32, 0), unbounded.agent.stream_idle_timeout_ms);
}

test "agent.tools_dir accepts a string or an array" {
    var env: test_env.Env = .init();
    defer env.deinit();
    const arena = env.arena();
    const io = env.io();

    try env.tmp.dir.writeFile(io, .{
        .sub_path = "config.toml",
        .data =
        \\default_provider = "a"
        \\providers = { a = { base_url = "https://a.test" } }
        \\models = { "a/m" = { provider = "a" } }
        \\agent = { tools_dir = ["tools/manifests", "/home/user/.config/clanker/plugins"] }
        ,
    });
    const cfg = try Config.load(io, arena, env.tmp.dir, "config.toml", "config.local.toml");
    try std.testing.expectEqual(@as(usize, 2), cfg.agent.tools_dir.len);
    try std.testing.expectEqualStrings("tools/manifests", cfg.agent.tools_dir[0]);
    try std.testing.expectEqualStrings("/home/user/.config/clanker/plugins", cfg.agent.tools_dir[1]);

    try std.testing.expectEqual(@as(usize, 1), (Agent{}).tools_dir.len);
    try std.testing.expectEqualStrings("tools/manifests", (Agent{}).tools_dir[0]);
    try std.testing.expectEqualStrings("tools/manifests", firstToolsDir(&.{}));
    try std.testing.expectEqualStrings("a", firstToolsDir(&.{ "a", "b" }));
    try std.testing.expectEqualStrings("(empty)", try toolsDirDisplay(arena, &.{}));
    try std.testing.expectEqualStrings("only", try toolsDirDisplay(arena, &.{"only"}));
    try std.testing.expectEqualStrings("a, b", try toolsDirDisplay(arena, &.{ "a", "b" }));
}

test "the providers-check timeout has a short default, a global key, and a per-provider override" {
    var env: test_env.Env = .init();
    defer env.deinit();
    const arena = env.arena();
    const io = env.io();

    // Default first: a config that says nothing about it still bounds a sweep.
    try std.testing.expectEqual(@as(u32, 10), (Agent{}).provider_check_timeout_seconds);

    try env.tmp.dir.writeFile(io, .{
        .sub_path = "config.toml",
        .data =
        \\default_provider = "hosted"
        \\providers = { hosted = { base_url = "https://a.test" }, lan = { base_url = "http://10.0.0.5:8000/v1", check_timeout_seconds = 2 } }
        \\models = { "hosted/m" = { provider = "hosted" }, "lan/m" = { provider = "lan" } }
        \\agent = { provider_check_timeout_seconds = 30 }
        ,
    });
    const cfg = try Config.load(io, arena, env.tmp.dir, "config.toml", "config.local.toml");
    try std.testing.expectEqual(@as(u32, 30), cfg.agent.provider_check_timeout_seconds);
    // Null, not 30: the sweep reads the global default itself, so "unset" stays
    // distinguishable from "set to the same number".
    try std.testing.expect(cfg.providers.getPtr("hosted").?.check_timeout_seconds == null);
    try std.testing.expectEqual(@as(u32, 2), cfg.providers.getPtr("lan").?.check_timeout_seconds.?);
}

test "cache_ttl_ms loads, 0 disables, unset stays null" {
    var env: test_env.Env = .init();
    defer env.deinit();
    const arena = env.arena();
    const io = env.io();

    try env.tmp.dir.writeFile(io, .{
        .sub_path = "config.toml",
        .data =
        \\default_provider = "local"
        \\providers = { local = { base_url = "http://127.0.0.1:8082/v1", cache_ttl_ms = 0 }, cloud = { base_url = "https://a.test", kind = "anthropic", cache_ttl_ms = 120000 }, plain = { base_url = "https://b.test" } }
        \\models = { "local/m" = { provider = "local" }, "cloud/m" = { provider = "cloud" }, "plain/m" = { provider = "plain" } }
        ,
    });
    const cfg = try Config.load(io, arena, env.tmp.dir, "config.toml", "config.local.toml");
    try std.testing.expectEqual(@as(u64, 0), cfg.providers.getPtr("local").?.cache_ttl_ms.?);
    try std.testing.expectEqual(@as(u64, 120_000), cfg.providers.getPtr("cloud").?.cache_ttl_ms.?);
    try std.testing.expect(cfg.providers.getPtr("plain").?.cache_ttl_ms == null);
}

test "a negative check timeout is rejected instead of wrapping into a huge one" {
    var env: test_env.Env = .init();
    defer env.deinit();
    const arena = env.arena();
    const io = env.io();

    try env.tmp.dir.writeFile(io, .{
        .sub_path = "config.toml",
        .data =
        \\default_provider = "a"
        \\providers = { a = { base_url = "https://a.test", check_timeout_seconds = -1 } }
        \\models = { "a/m" = { provider = "a" } }
        ,
    });
    try std.testing.expectError(error.FieldNotUint, Config.load(io, arena, env.tmp.dir, "config.toml", "config.local.toml"));
}

test "a set-to-empty provider name or bind host is refused, not read as unset" {
    var env: test_env.Env = .init();
    defer env.deinit();
    const arena = env.arena();
    const io = env.io();

    try env.tmp.dir.writeFile(io, .{
        .sub_path = "config.toml",
        .data =
        \\default_provider = ""
        \\providers = { a = { base_url = "https://a.test" } }
        \\models = { "a/m" = { provider = "a" } }
        ,
    });
    try std.testing.expectError(error.DefaultProviderEmpty, Config.load(io, arena, env.tmp.dir, "config.toml", "config.local.toml"));

    try env.tmp.dir.writeFile(io, .{
        .sub_path = "config.toml",
        .data =
        \\default_provider = "a"
        \\providers = { a = { base_url = "https://a.test" } }
        \\models = { "a/m" = { provider = "a" } }
        \\[serve]
        \\host = ""
        ,
    });
    try std.testing.expectError(error.ServeHostEmpty, Config.load(io, arena, env.tmp.dir, "config.toml", "config.local.toml"));
}

test "a serve.proxy_token_env that can never name an environment variable is rejected at load" {
    var env: test_env.Env = .init();
    defer env.deinit();
    const arena = env.arena();
    const io = env.io();

    // The request site resolves this name with `environ_map.get`, and the
    // startup warning reads the same resolver, so a name no shell can export
    // does not refuse the proxy: it silently answers null on every request
    // and the proxy serves unauthenticated. The operator who typed it was
    // told a *variable* was not set, naming one that cannot exist.
    for ([_][]const u8{ "", "CLANKER PROXY TOKEN", "CLANKER_PROXY_TOKEN=x", "CLANKER$PROXY" }) |bad_name| {
        var buf: [512]u8 = undefined;
        const text = try std.fmt.bufPrint(
            &buf,
            "default_provider = \"a\"\n" ++
                "providers = {{ a = {{ base_url = \"https://a.test\" }} }}\n" ++
                "models = {{ \"a/m\" = {{ provider = \"a\" }} }}\n" ++
                "[serve]\n" ++
                "proxy_token_env = \"{s}\"\n",
            .{bad_name},
        );
        try env.tmp.dir.writeFile(io, .{ .sub_path = "config.toml", .data = text });
        try std.testing.expectError(error.ServeProxyTokenEnvInvalid, Config.load(io, arena, env.tmp.dir, "config.toml", "config.local.toml"));
    }

    // The documented name still loads, so the check is about what can be
    // exported and not about refusing the feature.
    try env.tmp.dir.writeFile(io, .{
        .sub_path = "config.toml",
        .data =
        \\default_provider = "a"
        \\providers = { a = { base_url = "https://a.test" } }
        \\models = { "a/m" = { provider = "a" } }
        \\[serve]
        \\proxy_token_env = "CLANKER_PROXY_TOKEN"
        ,
    });
    const cfg = try Config.load(io, arena, env.tmp.dir, "config.toml", "config.local.toml");
    try std.testing.expectEqualStrings("CLANKER_PROXY_TOKEN", cfg.serve.proxy_token_env.?);
}

test "a negative max_tokens is rejected instead of wrapping into a huge cap" {
    var env: test_env.Env = .init();
    defer env.deinit();
    const arena = env.arena();
    const io = env.io();

    try env.tmp.dir.writeFile(io, .{
        .sub_path = "config.toml",
        .data =
        \\default_provider = "a"
        \\providers = { a = { base_url = "https://a.test" } }
        \\models = { "a/m" = { provider = "a", max_tokens = -1 } }
        ,
    });
    try std.testing.expectError(error.FieldNotUint, Config.load(io, arena, env.tmp.dir, "config.toml", "config.local.toml"));
}

test "advisor and improve unsigned fields reject negatives; ttsr buffer is capped" {
    var env: test_env.Env = .init();
    defer env.deinit();
    const arena = env.arena();
    const io = env.io();

    try env.tmp.dir.writeFile(io, .{
        .sub_path = "config.toml",
        .data =
        \\default_provider = "a"
        \\providers = { a = { base_url = "https://a.test" } }
        \\models = { "a/m" = { provider = "a" } }
        \\[advisor]
        \\context_turns = -1
        ,
    });
    try std.testing.expectError(error.FieldNotUint, Config.load(io, arena, env.tmp.dir, "config.toml", "config.local.toml"));

    try env.tmp.dir.writeFile(io, .{
        .sub_path = "config.toml",
        .data =
        \\default_provider = "a"
        \\providers = { a = { base_url = "https://a.test" } }
        \\models = { "a/m" = { provider = "a" } }
        \\[improve]
        \\max_context_bytes = -1
        ,
    });
    try std.testing.expectError(error.FieldNotUint, Config.load(io, arena, env.tmp.dir, "config.toml", "config.local.toml"));

    try env.tmp.dir.writeFile(io, .{
        .sub_path = "config.toml",
        .data =
        \\default_provider = "a"
        \\providers = { a = { base_url = "https://a.test" } }
        \\models = { "a/m" = { provider = "a" } }
        \\[ttsr]
        \\buffer_bytes = 4000000000
        \\[[ttsr.rules]]
        \\name = "x"
        \\pattern = "boom"
        \\max_fires = 2
        ,
    });
    const cfg = try Config.load(io, arena, env.tmp.dir, "config.toml", "config.local.toml");
    try std.testing.expectEqual(ttsr_buffer_bytes_max, cfg.ttsr.buffer_bytes);
    try std.testing.expectEqual(@as(usize, 1), cfg.ttsr.rules.len);
    try std.testing.expectEqual(@as(u32, 2), cfg.ttsr.rules[0].max_fires);
}

test "reasoning_effort parses supported values and null when absent" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const supported = [_]struct { toml: []const u8, want: ReasoningEffort }{
        .{ .toml = "none", .want = .none },
        .{ .toml = "low", .want = .low },
        .{ .toml = "medium", .want = .medium },
        .{ .toml = "high", .want = .high },
        .{ .toml = "max", .want = .max },
    };
    for (supported) |c| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try tmp.dir.writeFile(io, .{
            .sub_path = "config.toml",
            .data = try std.fmt.allocPrint(arena,
                \\default_provider = "a"
                \\providers = {{ a = {{ base_url = "https://a.test" }} }}
                \\models = {{ "a/m" = {{ provider = "a", reasoning_effort = "{s}" }} }}
            , .{c.toml}),
        });
        const cfg = try Config.load(io, arena, tmp.dir, "config.toml", "config.local.toml");
        try std.testing.expectEqual(c.want, cfg.providers.get("a").?.activeModel().reasoning_effort.?);
    }

    // Absent field stays null (wire omits it).
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{
        .sub_path = "config.toml",
        .data =
        \\default_provider = "a"
        \\providers = { a = { base_url = "https://a.test" } }
        \\models = { "a/m" = { provider = "a" } }
        ,
    });
    const cfg = try Config.load(io, arena, tmp.dir, "config.toml", "config.local.toml");
    try std.testing.expect(cfg.providers.get("a").?.activeModel().reasoning_effort == null);
}

test "an invalid reasoning_effort is rejected" {
    var env: test_env.Env = .init();
    defer env.deinit();
    const arena = env.arena();
    const io = env.io();

    try env.tmp.dir.writeFile(io, .{
        .sub_path = "config.toml",
        .data =
        \\default_provider = "a"
        \\providers = { a = { base_url = "https://a.test" } }
        \\models = { "a/m" = { provider = "a", reasoning_effort = "turbo" } }
        ,
    });
    try std.testing.expectError(error.UnknownReasoningEffort, Config.load(io, arena, env.tmp.dir, "config.toml", "config.local.toml"));
}

test "agent.reasoning_effort pins the per-turn effort and rejects unknown values" {
    var env: test_env.Env = .init();
    defer env.deinit();
    const arena = env.arena();
    const io = env.io();

    try env.tmp.dir.writeFile(io, .{
        .sub_path = "config.toml",
        .data =
        \\default_provider = "a"
        \\providers = { a = { base_url = "https://a.test" } }
        \\models = { "a/m" = { provider = "a" } }
        \\[agent]
        \\reasoning_effort = "high"
        ,
    });
    const cfg = try Config.load(io, arena, env.tmp.dir, "config.toml", "config.local.toml");
    try std.testing.expectEqual(ReasoningEffort.high, cfg.agent.reasoning_effort.?);

    // Absent, the per-model config and sampling profile stay in charge.
    var tmp2 = std.testing.tmpDir(.{});
    defer tmp2.cleanup();
    try tmp2.dir.writeFile(io, .{
        .sub_path = "config.toml",
        .data =
        \\default_provider = "a"
        \\providers = { a = { base_url = "https://a.test" } }
        \\models = { "a/m" = { provider = "a" } }
        ,
    });
    const bare = try Config.load(io, arena, tmp2.dir, "config.toml", "config.local.toml");
    try std.testing.expect(bare.agent.reasoning_effort == null);

    // Same validation as the per-model key: five levels, nothing else.
    var tmp3 = std.testing.tmpDir(.{});
    defer tmp3.cleanup();
    try tmp3.dir.writeFile(io, .{
        .sub_path = "config.toml",
        .data =
        \\default_provider = "a"
        \\providers = { a = { base_url = "https://a.test" } }
        \\models = { "a/m" = { provider = "a" } }
        \\[agent]
        \\reasoning_effort = "turbo"
        ,
    });
    try std.testing.expectError(error.UnknownReasoningEffort, Config.load(io, arena, tmp3.dir, "config.toml", "config.local.toml"));
}

test "agent.backend accepts grok/claude/codex and refuses unknown names" {
    var env: test_env.Env = .init();
    defer env.deinit();
    const arena = env.arena();
    const io = env.io();

    try env.tmp.dir.writeFile(io, .{
        .sub_path = "config.toml",
        .data =
        \\default_provider = "a"
        \\providers = { a = { base_url = "https://a.test" } }
        \\models = { "a/m" = { provider = "a" } }
        \\[agent]
        \\backend = "grok"
        \\backend_acp_argv = ["fake-acp"]
        \\backend_timeout_ms = 5000
        ,
    });
    const cfg = try Config.load(io, arena, env.tmp.dir, "config.toml", "config.local.toml");
    try std.testing.expectEqualStrings("grok", cfg.agent.backend);
    try std.testing.expectEqual(@as(usize, 1), cfg.agent.backend_acp_argv.len);
    try std.testing.expectEqualStrings("fake-acp", cfg.agent.backend_acp_argv[0]);
    try std.testing.expectEqual(@as(u32, 5000), cfg.agent.backend_timeout_ms);

    var tmp2 = std.testing.tmpDir(.{});
    defer tmp2.cleanup();
    try tmp2.dir.writeFile(io, .{
        .sub_path = "config.toml",
        .data =
        \\default_provider = "a"
        \\providers = { a = { base_url = "https://a.test" } }
        \\models = { "a/m" = { provider = "a" } }
        \\[agent]
        \\backend = "openai"
        ,
    });
    try std.testing.expectError(error.UnknownBackend, Config.load(io, arena, tmp2.dir, "config.toml", "config.local.toml"));
}

test "agent.backend accepts exactly the acp_vendor.Name set" {
    // The parser and the refusal message read the same enum, so a backend
    // added to `acp_vendor.Name` is accepted here with no second edit.
    for (std.enums.values(acp_vendor.Name)) |n| {
        try std.testing.expectEqual(n, acp_vendor.Name.parse(n.cliName()).?);
        try std.testing.expect(std.mem.indexOf(u8, comptime enumSpellingList(acp_vendor.Name, true), n.cliName()) != null);
    }
    try std.testing.expect(acp_vendor.Name.parse("openai") == null);
}

test "agent.git_remote_ops and exec_pattern_allow parse from config" {
    var env: test_env.Env = .init();
    defer env.deinit();
    const arena = env.arena();
    const io = env.io();

    try env.tmp.dir.writeFile(io, .{
        .sub_path = "config.toml",
        .data =
        \\default_provider = "a"
        \\providers = { a = { base_url = "https://a.test" } }
        \\models = { "a/m" = { provider = "a" } }
        \\agent = { git_remote_ops = true, exec_pattern_allow = ["gh pr create*", "gh pr merge*"] }
        ,
    });
    const cfg = try Config.load(io, arena, env.tmp.dir, "config.toml", "config.local.toml");
    try std.testing.expect(cfg.agent.git_remote_ops);
    try std.testing.expectEqual(@as(usize, 2), cfg.agent.exec_pattern_allow.len);
    try std.testing.expectEqualStrings("gh pr create*", cfg.agent.exec_pattern_allow[0]);
    try std.testing.expectEqualStrings("gh pr merge*", cfg.agent.exec_pattern_allow[1]);

    // Defaults stay false / empty when the keys are absent.
    var arena2 = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena2.deinit();
    var tmp2 = std.testing.tmpDir(.{});
    defer tmp2.cleanup();
    try tmp2.dir.writeFile(io, .{
        .sub_path = "config.toml",
        .data =
        \\default_provider = "a"
        \\providers = { a = { base_url = "https://a.test" } }
        \\models = { "a/m" = { provider = "a" } }
        ,
    });
    const cfg2 = try Config.load(io, arena2.allocator(), tmp2.dir, "config.toml", "config.local.toml");
    try std.testing.expect(!cfg2.agent.git_remote_ops);
    try std.testing.expectEqual(@as(usize, 0), cfg2.agent.exec_pattern_allow.len);
}

test "agent.repl_exec_allow parses, defaults empty, and rejects a non-array" {
    var env: test_env.Env = .init();
    defer env.deinit();
    const arena = env.arena();
    const io = env.io();

    try env.tmp.dir.writeFile(io, .{
        .sub_path = "config.toml",
        .data =
        \\default_provider = "a"
        \\providers = { a = { base_url = "https://a.test" } }
        \\models = { "a/m" = { provider = "a" } }
        \\agent = { repl_exec_allow = ["ls", "cat"] }
        ,
    });
    const cfg = try Config.load(io, arena, env.tmp.dir, "config.toml", "config.local.toml");
    try std.testing.expectEqual(@as(usize, 2), cfg.agent.repl_exec_allow.len);
    try std.testing.expectEqualStrings("ls", cfg.agent.repl_exec_allow[0]);
    try std.testing.expectEqualStrings("cat", cfg.agent.repl_exec_allow[1]);

    // Absent: the `!` escape is limited to what the tool registry already allows.
    var arena2 = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena2.deinit();
    var tmp2 = std.testing.tmpDir(.{});
    defer tmp2.cleanup();
    try tmp2.dir.writeFile(io, .{
        .sub_path = "config.toml",
        .data =
        \\default_provider = "a"
        \\providers = { a = { base_url = "https://a.test" } }
        \\models = { "a/m" = { provider = "a" } }
        ,
    });
    const cfg2 = try Config.load(io, arena2.allocator(), tmp2.dir, "config.toml", "config.local.toml");
    try std.testing.expectEqual(@as(usize, 0), cfg2.agent.repl_exec_allow.len);

    var arena3 = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena3.deinit();
    var tmp3 = std.testing.tmpDir(.{});
    defer tmp3.cleanup();
    try tmp3.dir.writeFile(io, .{
        .sub_path = "config.toml",
        .data =
        \\default_provider = "a"
        \\providers = { a = { base_url = "https://a.test" } }
        \\models = { "a/m" = { provider = "a" } }
        \\agent = { repl_exec_allow = "ls" }
        ,
    });
    try std.testing.expectError(
        error.ReplExecAllowNotArray,
        Config.load(io, arena3.allocator(), tmp3.dir, "config.toml", "config.local.toml"),
    );
}

test "agent.worktree and goal_worktree parse and reject bad values" {
    var env: test_env.Env = .init();
    defer env.deinit();
    const arena = env.arena();
    const io = env.io();

    try env.tmp.dir.writeFile(io, .{
        .sub_path = "config.toml",
        .data =
        \\default_provider = "a"
        \\providers = { a = { base_url = "https://a.test" } }
        \\models = { "a/m" = { provider = "a" } }
        \\agent = { worktree = "yes", goal_worktree = "no" }
        ,
    });
    const cfg = try Config.load(io, arena, env.tmp.dir, "config.toml", "config.local.toml");
    try std.testing.expectEqual(WorktreeDefault.yes, cfg.agent.worktree);
    try std.testing.expectEqual(WorktreeDefault.no, cfg.agent.goal_worktree);

    // Absent: both default to auto (run off, goal/scheduled on).
    var arena2 = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena2.deinit();
    var tmp2 = std.testing.tmpDir(.{});
    defer tmp2.cleanup();
    try tmp2.dir.writeFile(io, .{
        .sub_path = "config.toml",
        .data =
        \\default_provider = "a"
        \\providers = { a = { base_url = "https://a.test" } }
        \\models = { "a/m" = { provider = "a" } }
        ,
    });
    const cfg2 = try Config.load(
        io,
        arena2.allocator(),
        tmp2.dir,
        "config.toml",
        "config.local.toml",
    );
    try std.testing.expectEqual(WorktreeDefault.auto, cfg2.agent.goal_worktree);

    // A bad value fails loudly rather than silently falling back.
    var arena3 = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena3.deinit();
    var tmp3 = std.testing.tmpDir(.{});
    defer tmp3.cleanup();
    try tmp3.dir.writeFile(io, .{
        .sub_path = "config.toml",
        .data =
        \\default_provider = "a"
        \\providers = { a = { base_url = "https://a.test" } }
        \\models = { "a/m" = { provider = "a" } }
        \\agent = { worktree = "sometimes" }
        ,
    });
    try std.testing.expectError(
        error.WorktreeDefaultInvalid,
        Config.load(io, arena3.allocator(), tmp3.dir, "config.toml", "config.local.toml"),
    );
}

test "exec_pattern_allow rejects git patterns to protect the deny list" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{
        .sub_path = "config.toml",
        .data =
        \\default_provider = "a"
        \\providers = { a = { base_url = "https://a.test" } }
        \\models = { "a/m" = { provider = "a" } }
        \\agent = { exec_pattern_allow = ["git checkout*"] }
        ,
    });
    try std.testing.expectError(
        error.ExecPatternAllowGitForbidden,
        Config.load(io, arena_state.allocator(), tmp.dir, "config.toml", "config.local.toml"),
    );
}

test "the auth strategy is optional, parsed by name, and rejected when misspelt" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{
        .sub_path = "config.toml",
        .data =
        \\default_provider = "xai"
        \\providers = { xai = { base_url = "https://api.x.ai/v1", api_key_env = "XAI_TOKEN", auth = "oauth_static" }, plain = { base_url = "https://y.test" } }
        \\models = { "xai/m" = { provider = "xai" }, "plain/m" = { provider = "plain" } }
        ,
    });
    var cfg = try Config.load(io, arena_state.allocator(), tmp.dir, "config.toml", "missing.toml");
    try std.testing.expectEqual(AuthStrategy.oauth_static, cfg.providers.get("xai").?.auth.?);
    // Unset is the norm: the wire kind auto-detects, which is what keeps
    // every existing config working untouched.
    try std.testing.expect(cfg.providers.get("plain").?.auth == null);

    try tmp.dir.writeFile(io, .{
        .sub_path = "bad.toml",
        .data =
        \\default_provider = "p"
        \\providers = { p = { base_url = "https://y.test", auth = "oauth" } }
        \\models = { "p/m" = { provider = "p" } }
        ,
    });
    // A typo must fail loudly: silently falling back would send the secret on
    // whichever header the default happened to pick.
    try std.testing.expectError(
        error.UnknownAuthStrategy,
        Config.load(io, arena_state.allocator(), tmp.dir, "bad.toml", "missing.toml"),
    );
}

test "a provider preserves its native OAuth plugin selection beside API-key fallback" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(threaded.io(), .{
        .sub_path = "config.toml",
        .data =
        \\default_provider = "openai"
        \\providers = { openai = { base_url = "https://chatgpt.com/backend-api/codex", api_key_env = "OPENAI_API_KEY", auth = "oauth_refresh", oauth_plugin = "codex" } }
        \\models = { "openai/gpt" = { provider = "openai" } }
        ,
    });
    var cfg = try Config.load(threaded.io(), arena_state.allocator(), tmp.dir, "config.toml", "missing.toml");
    const provider = cfg.providers.get("openai").?;
    try std.testing.expectEqual(AuthStrategy.oauth_refresh, provider.auth.?);
    try std.testing.expectEqualStrings("codex", provider.oauth_plugin);
    try std.testing.expectEqualStrings("OPENAI_API_KEY", provider.api_key_env.?);
}

test "a model can be disabled without removing its configuration" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(threaded.io(), .{ .sub_path = "config.toml", .data =
        \\default_provider = "p"
        \\[providers.p]
        \\base_url = "https://example.test"
        \\default_model = "visible"
        \\[models."p/visible"]
        \\provider = "p"
        \\[models."p/hidden"]
        \\provider = "p"
        \\enabled = false
    });
    const cfg = try Config.load(threaded.io(), arena_state.allocator(), tmp.dir, "config.toml", "missing.local.toml");
    try std.testing.expect(cfg.providers.get("p").?.models.get("visible").?.enabled);
    try std.testing.expect(!cfg.providers.get("p").?.models.get("hidden").?.enabled);
}

test "a vertex_anthropic provider missing project/location is rejected at load" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{
        .sub_path = "config.toml",
        .data =
        \\default_provider = "v"
        \\providers = { v = { kind = "vertex_anthropic", base_url = "https://x.test", api_key_env = "TOK" } }
        \\models = { "v/m" = { provider = "v" } }
        ,
    });
    // Caught at startup rather than as error.VertexProjectMissing on the
    // first request, far from the config that caused it.
    try std.testing.expectError(
        error.VertexProjectMissing,
        Config.load(io, arena_state.allocator(), tmp.dir, "config.toml", "missing.toml"),
    );
}

test "a vertex_anthropic provider without a credential file still loads" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{
        .sub_path = "config.toml",
        .data =
        \\default_provider = "v"
        \\providers = { v = { kind = "vertex_anthropic", base_url = "https://x.test", project = "p", location = "us-central1" } }
        \\models = { "v/m" = { provider = "v" } }
        ,
    });
    // ADC / GAC are resolved at request time, not at load.
    const cfg = try Config.load(io, arena_state.allocator(), tmp.dir, "config.toml", "missing.toml");
    const p = cfg.providers.get("v").?;
    try std.testing.expectEqualStrings("", p.service_account_file);
    try std.testing.expect(p.api_key_env == null);
}

test "an azure_openai provider keeps api_version" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{
        .sub_path = "config.toml",
        .data =
        \\default_provider = "azure"
        \\providers = { azure = { kind = "azure_openai", base_url = "https://contoso.openai.azure.com", api_key_env = "AZURE_API_KEY", api_version = "2024-12-01-preview" } }
        \\models = { "azure/gpt-4o" = { provider = "azure" } }
        ,
    });
    const cfg = try Config.load(io, arena_state.allocator(), tmp.dir, "config.toml", "missing.toml");
    const p = cfg.providers.get("azure").?;
    try std.testing.expectEqual(ProviderKind.azure_openai, p.kind);
    try std.testing.expectEqualStrings("2024-12-01-preview", p.api_version);
}

test "a provider with no models is rejected at load" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{
        .sub_path = "config.toml",
        .data =
        \\default_provider = "empty"
        \\providers = { empty = { base_url = "https://example.test" } }
        ,
    });
    try std.testing.expectError(
        error.ProviderMissingModel,
        Config.load(io, arena_state.allocator(), tmp.dir, "config.toml", "missing.toml"),
    );
}

test "a default_model with no matching entry is rejected at load" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{
        .sub_path = "config.toml",
        .data =
        \\default_provider = "p"
        \\providers = { p = { base_url = "https://x.test", default_model = "absent" } }
        \\models = { "p/present" = { provider = "p" } }
        ,
    });
    // Caught at startup rather than at the first request.
    try std.testing.expectError(
        error.ProviderDefaultModelUnknown,
        Config.load(io, arena_state.allocator(), tmp.dir, "config.toml", "missing.toml"),
    );
}

test "several models with no default_model are rejected, not guessed" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{
        .sub_path = "config.toml",
        .data =
        \\default_provider = "p"
        \\providers = { p = { base_url = "https://x.test" } }
        \\models = { "p/alpha" = { provider = "p" }, "p/beta" = { provider = "p" } }
        ,
    });
    // With two models and no default_model the loader has nothing to pick:
    // a hash-order first key is not author intent, so it must fail at load
    // naming the fix, exactly like a missing or unresolvable default_model.
    try std.testing.expectError(
        error.ProviderDefaultModelMissing,
        Config.load(io, arena_state.allocator(), tmp.dir, "config.toml", "missing.toml"),
    );
}

test "a default_provider naming no provider is rejected at load" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{
        .sub_path = "config.toml",
        .data =
        \\default_provider = "typo"
        \\providers = { real = { base_url = "https://x.test" } }
        \\models = { "real/m" = { provider = "real" } }
        ,
    });
    // A typo'd default_provider must fail at startup, not on the first chat
    // request from whichever caller happens to run first.
    try std.testing.expectError(
        error.DefaultProviderUnknown,
        Config.load(io, arena_state.allocator(), tmp.dir, "config.toml", "missing.toml"),
    );
}

test "agent.tool_catalog and hot_tools load from config" {
    var env: test_env.Env = .init();
    defer env.deinit();
    const arena = env.arena();
    const io = env.io();

    try env.tmp.dir.writeFile(io, .{
        .sub_path = "config.toml",
        .data =
        \\default_provider = "p"
        \\providers = { p = { base_url = "https://x.test" } }
        \\models = { "p/m" = { provider = "p" } }
        \\agent = { tool_catalog = false, hot_tools = 3 }
        ,
    });
    const cfg = try Config.load(io, arena, env.tmp.dir, "config.toml", "missing.toml");
    try std.testing.expectEqual(false, cfg.agent.tool_catalog);
    try std.testing.expectEqual(@as(u32, 3), cfg.agent.hot_tools);
}

test "extra_body object loads and a non-object is refused" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var io_state = std.Io.Threaded.init(std.testing.allocator, .{});
    defer io_state.deinit();
    const io = io_state.io();

    const ok = try std.json.parseFromSliceLeaky(std.json.Value, arena,
        \\{"default_provider":"p","providers":{"p":{"base_url":"https://x.test","extra_body":"{\"chat_template_kwargs\":{\"thinking\":true}}"}},"models":{"p/m":{"provider":"p"}}}
    , .{});
    const cfg = try Config.parseConfig(io, arena, ok);
    const p = cfg.providers.get("p") orelse return error.MissingProvider;
    try std.testing.expect(std.mem.find(u8, p.extra_body, "chat_template_kwargs") != null);
    try std.testing.expect(std.mem.find(u8, p.extra_body, "thinking") != null);
}

test "an unknown key in a known section does not fail the load" {
    var env: test_env.Env = .init();
    defer env.deinit();
    const arena = env.arena();
    const io = env.io();

    try env.tmp.dir.writeFile(io, .{
        .sub_path = "config.toml",
        .data =
        \\default_provider = "p"
        \\providers = { p = { base_url = "https://x.test" } }
        \\models = { "p/m" = { provider = "p" } }
        \\agent = { mx_iterations = 5 }
        ,
    });
    // A misspelled key only warns (logged, not asserted here); the load must
    // still succeed with the real default rather than silently misbehaving.
    const cfg = try Config.load(io, arena, env.tmp.dir, "config.toml", "missing.toml");
    try std.testing.expectEqual(@as(u32, 50), cfg.agent.max_iterations);
}

test "resolveProvider splits provider/model and keeps opaque slash ids whole" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var cfg = Config{ .default_provider = "zai" };
    var zai = Provider{ .name = "zai", .base_url = "https://zai.test", .default_model = "glm-5.2" };
    try zai.models.put(arena, "glm-5.2", .{});
    try cfg.providers.put(arena, "zai", zai);
    var kimi = Provider{ .name = "kimi-k3", .base_url = "https://api.moonshot.ai/v1", .default_model = "kimi-k3" };
    try kimi.models.put(arena, "kimi-k3", .{});
    try cfg.providers.put(arena, "kimi-k3", kimi);

    // --model zai/glm-5.2 needs no separate --provider.
    const a = try cfg.resolveProvider(null, "zai/glm-5.2");
    try std.testing.expectEqualStrings("zai", a.name);
    try std.testing.expectEqualStrings("glm-5.2", a.default_model);

    // kimi-k3/kimi-k3 heads a provider that is actually configured, so it
    // routes there.
    const b = try cfg.resolveProvider(null, "kimi-k3/kimi-k3");
    try std.testing.expectEqualStrings("kimi-k3", b.name);
    try std.testing.expectEqualStrings("kimi-k3", b.default_model);

    // An opaque model id whose head names no provider is sent verbatim on the
    // default provider, never split into a provider (and model) that does not
    // exist.
    const c = try cfg.resolveProvider(null, "moonshotai/kimi-k3");
    try std.testing.expectEqualStrings("zai", c.name);
    try std.testing.expectEqualStrings("moonshotai/kimi-k3", c.default_model);

    // An explicit --provider wins over the --model prefix.
    const d = try cfg.resolveProvider("kimi-k3", "zai/glm-5.2");
    try std.testing.expectEqualStrings("kimi-k3", d.name);
    try std.testing.expectEqualStrings("zai/glm-5.2", d.default_model);
}

test "improve bool fields reject non-bool values instead of silently defaulting" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{
        .sub_path = "config.toml",
        .data =
        \\default_provider = "a"
        \\providers = { a = { base_url = "https://a.test" } }
        \\models = { "a/m" = { provider = "a" } }
        \\[improve]
        \\capability_gate = "yes"
        ,
    });
    try std.testing.expectError(
        error.FieldNotBool,
        Config.load(io, arena_state.allocator(), tmp.dir, "config.toml", "missing.toml"),
    );
}

test "a local [modules] session_events override survives the merge" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{
        .sub_path = "config.toml",
        .data =
        \\default_provider = "a"
        \\providers = { a = { base_url = "https://a.test" } }
        \\models = { "a/m" = { provider = "a" } }
        \\
        ,
    });
    // The flag parses and is recorded in ModulesFields; applyModulesFields
    // still has to copy it, or the override loads clean and does nothing.
    try tmp.dir.writeFile(io, .{
        .sub_path = "config.local.toml",
        .data =
        \\[modules]
        \\session_events = false
        \\
        ,
    });
    const cfg = try Config.load(io, arena_state.allocator(), tmp.dir, "config.toml", "config.local.toml");
    try std.testing.expect(!cfg.modules.session_events);

    // Field-merged, not whole-section: a local file touching one key leaves
    // the base file's value for another key alone.
    try tmp.dir.writeFile(io, .{
        .sub_path = "config.toml",
        .data =
        \\default_provider = "a"
        \\providers = { a = { base_url = "https://a.test" } }
        \\models = { "a/m" = { provider = "a" } }
        \\[modules]
        \\session_events = false
        \\
        ,
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "config.local.toml",
        .data =
        \\[modules]
        \\mesh = true
        \\
        ,
    });
    const merged = try Config.load(io, arena_state.allocator(), tmp.dir, "config.toml", "config.local.toml");
    try std.testing.expect(!merged.modules.session_events);
    try std.testing.expect(merged.modules.mesh);
}

test "a local override of one key in a flat section leaves its siblings alone" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // Every section a `config set` can write one key into: a whole-section
    // merge reset each of these to struct defaults, so the base file's value
    // disappeared and the merged config still loaded clean.
    try tmp.dir.writeFile(io, .{
        .sub_path = "config.toml",
        .data =
        \\default_provider = "a"
        \\providers = { a = { base_url = "https://a.test" } }
        \\models = { "a/m" = { provider = "a" } }
        \\[tui]
        \\mascot = "clanker"
        \\mascot_size = "large"
        \\[notify]
        \\on = true
        \\topic = "clanker"
        \\[memory]
        \\backend = "hybrid"
        \\[memory.vector]
        \\top_k = 7
        \\[chatrooms]
        \\on = true
        \\max_history = 900
        \\[mesh]
        \\listen_port = 7420
        \\admission = "allowlist"
        \\
        ,
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "config.local.toml",
        .data =
        \\[tui]
        \\mascot_size = "small"
        \\[notify]
        \\topic = "local-topic"
        \\[memory]
        \\[memory.vector]
        \\top_k = 3
        \\[chatrooms]
        \\max_history = 10
        \\[mesh]
        \\admission = "open"
        \\
        ,
    });
    const cfg = try Config.load(io, arena_state.allocator(), tmp.dir, "config.toml", "config.local.toml");

    try std.testing.expectEqualStrings("clanker", cfg.tui.mascot);
    try std.testing.expectEqualStrings("small", cfg.tui.mascot_size);
    try std.testing.expect(cfg.notify.on);
    try std.testing.expectEqualStrings("local-topic", cfg.notify.topic);
    try std.testing.expectEqualStrings("hybrid", cfg.memory.backend);
    try std.testing.expectEqual(@as(u32, 3), cfg.memory.vector_top_k);
    try std.testing.expectEqual(@as(f32, 0.35), cfg.memory.vector_threshold);
    try std.testing.expect(cfg.chatrooms.on);
    try std.testing.expectEqual(@as(u32, 10), cfg.chatrooms.max_history);
    try std.testing.expectEqual(@as(u16, 7420), cfg.mesh.listen_port);
    try std.testing.expectEqualStrings("open", cfg.mesh.admission);
}

test "modules flags reject non-bool values instead of silently defaulting" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{
        .sub_path = "config.toml",
        .data =
        \\default_provider = "a"
        \\providers = { a = { base_url = "https://a.test" } }
        \\models = { "a/m" = { provider = "a" } }
        \\[modules]
        \\streaming = "false"
        ,
    });
    try std.testing.expectError(
        error.FieldNotBool,
        Config.load(io, arena_state.allocator(), tmp.dir, "config.toml", "missing.toml"),
    );
}

/// Whether `config.toml` documents `key`: a line that sets it, live or
/// commented out, or a table header that names it (`[[ttsr.rules]]`).
///
/// Line-anchored rather than a substring search, or `allow` would be
/// "documented" by `exec_pattern_allow` and the whole check would pass on
/// coincidences.
fn documentsKey(text: []const u8, key: []const u8) bool {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        // `# # proxy_port = 17922`: a key commented out inside an
        // already-commented block is still documented, so strip every layer
        // rather than one.
        const line = std.mem.trim(u8, raw, " \t#");
        if (std.mem.startsWith(u8, line, key)) {
            const rest = std.mem.trimStart(u8, line[key.len..], " \t");
            if (rest.len > 0 and rest[0] == '=') return true;
        }
        // `[memory.vector]`, `[[ttsr.rules]]`: the key names a table.
        if (std.mem.startsWith(u8, line, "[")) {
            if (std.mem.find(u8, line, key)) |at| {
                const before = line[at - 1];
                const after = line[at + key.len ..];
                if ((before == '.' or before == '[') and (after.len > 0 and after[0] == ']')) return true;
            }
        }
    }
    return false;
}

test "config.toml documents every key the loader accepts" {
    // Grows with the schema; the full struct walk plus memory-key pass can
    // exceed Zig's default comptime branch quota when compiled with the
    // rest of the harness tests.
    @setEvalBranchQuota(200_000);
    // The committed config is the only place most of these keys are written
    // down at all: a key added to the schema and not to the file is one
    // nobody outside this source file will ever find. Reflection over the
    // structs rather than a hand-kept list, so the guard cannot go stale the
    // same way the file did. Embedded through the `config_toml` anonymous
    // import that build.zig hangs off the test module only, so the bytes stay
    // out of the harness exe: @embedFile of a repo-root *path* is refused by
    // Zig 0.16 as outside the package root, but a module name is not a path.
    const text = @embedFile("config_toml");

    // Fields that are not config keys. The `config` guest's mirror of the
    // three agent ones is `runtime_only_keys` in tools/zig/config_logic.zig,
    // which refuses to write them; the two lists cannot check each other
    // across the guest boundary. `shared_root` is set by `run
    // --worktree` at runtime and deliberately unreadable from a file; the
    // rest are the parsed *results* of keys rather than keys themselves.
    const not_keys = [_][]const u8{ "shared_root", "sandbox_roots", "workspace_id", "name", "models", "context_window_set", "max_tokens_set" };
    inline for (.{ Agent, Improve, Modules, Web, Notify, Chatrooms, Kernel, Debug, Mesh, Ttsr, TtsrRule, Advisor, Instance, Tui, Serve, Model, Provider, Hooks, McpServer, Peer }) |T| {
        inline for (@typeInfo(T).@"struct".fields) |f| {
            comptime var skip = false;
            inline for (not_keys) |n| {
                if (comptime std.mem.eql(u8, f.name, n)) skip = true;
            }
            // Provider.name and Instance.name are different things: the
            // instance really does take a `name =` key.
            if (comptime std.mem.eql(u8, f.name, "name") and (T == Instance or T == TtsrRule)) skip = false;
            if (!skip and !documentsKey(text, f.name)) {
                std.debug.print("config.toml does not document {s}.{s}\n", .{ @typeName(T), f.name });
                // Also on disk: the improve gate keeps the test runner's exit
                // code and drops its stderr, so the print alone never names
                // the key that failed a staged run.
                const probe = std.fmt.allocPrint(std.heap.page_allocator, "{s}.{s}\n", .{ @typeName(T), f.name }) catch "?";
                var threaded = std.Io.Threaded.init(std.heap.page_allocator, .{});
                defer threaded.deinit();
                std.Io.Dir.cwd().writeFile(threaded.io(), .{ .sub_path = "state/probe_undoc.txt", .data = probe }) catch {};
                return error.UndocumentedConfigKey;
            }
        }
    }

    // `[memory]`'s keys are nested tables, so its field names (vector_top_k,
    // ...) are not the spellings a file uses. Check those.
    inline for ([_][]const u8{ "memory", "vector", "top_k", "threshold", "backend" }) |key| {
        if (!documentsKey(text, key)) {
            std.debug.print("config.toml does not document memory key {s}\n", .{key});
            return error.UndocumentedConfigKey;
        }
    }

    // And the alternate spelling the loader accepts for one-entry chains.
    try std.testing.expect(documentsKey(text, "fallback_provider"));
}

test "documentsKey does not accept a coincidental substring" {
    const text =
        \\exec_pattern_allow = []
        \\# [memory.chunk]
        \\# size = 800
    ;
    try std.testing.expect(!documentsKey(text, "allow"));
    try std.testing.expect(documentsKey(text, "exec_pattern_allow"));
    try std.testing.expect(documentsKey(text, "size"));
    try std.testing.expect(documentsKey(text, "chunk"));
    try std.testing.expect(!documentsKey(text, "vector"));
}
