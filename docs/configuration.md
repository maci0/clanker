# Configuration: providers, models, and `config.toml`

Everything clanker needs to reach a model and run lives in the two TOML files
at the working directory root, plus the profile overlay below. This is the
complete reference for those keys; the authoritative schema is
`src/config.zig`, and if a claim here disagrees with that file, the code
wins. The Default columns are the struct defaults in that file; the committed
`config.toml` overrides several of them, so read it for what a given checkout
actually does.

## Where config lives

- **`config.toml`**: the committed configuration: providers, models, module
  toggles, agent settings.
- **`config.local.toml`**: checkout-private overrides (gitignored), merged on
  top of `config.toml` key by key: a section the local file touches is merged
  field by field, so naming one key in `[tui]`, `[notify]`, `[mesh]`,
  `[chatrooms]`, `[memory]`, `[web]`, `[advisor]`, `[hooks]`, `[ttsr]`,
  `[kernel]`, `[debug]`, `[improve]`, `[instance]`, `[agent]`, `[serve]` or
  `[modules]` leaves that section's other keys as the base file set them.
  `[[peers]]` is a list of its own and is replaced as a whole, while
  `[mcp_servers.<name>]` overlays server by server, so a local stanza adds or
  replaces just that one. Put machine-specific endpoints, a different
  `default_provider`, or a local vLLM URL here. See
  `config.local.toml.example`.

  `[providers.<name>]` is replaced as a whole too, models included: a local
  stanza is a new endpoint, not a patch over the committed one, so
  re-declaring `[providers.nvidia]` with only a `base_url` leaves it with no
  models and the load fails with `no models declared`. Copy the base file's
  `[models."<provider>/..."]` entries alongside it, or leave the provider in
  `config.toml` and override just `default_provider` here. A local
  `[models."<provider>/<model>"]` entry is applied after the provider merge,
  so it may add a model to a provider only `config.toml` declares, without
  repeating that `[providers.<name>]` stanza.
- **`profiles/<name>.toml` and `profiles/<name>.local.toml`**: the overlay
  `--profile <name>` selects, merged in that order after
  `config.local.toml` and before the environment and flags. Same merge rules
  as the local file. Use it for a whole posture (a provider set, module
  toggles) rather than one or two values.
- **`presets/<name>.toml`**: a named tool-and-persona bundle picked with
  `--preset`, not a config overlay. It selects and denies tools; the settings
  themselves still come from the layers above. See the `presets/` directory
  at the repository root.
- **`.env`**: API keys. clanker loads it at startup (the `dotenv` module) into
  the process environment; a provider names the variable to read with
  `api_key_env`. Keys never go in the TOML. A line that is neither a comment
  nor a `KEY=VALUE` assignment, one with an empty key, and one whose value
  opens a quote it never closes each warn and name their file and line,
  because a line dropped in silence surfaces later as "X_API_KEY not set" with
  nothing pointing at the line that caused it. The rest of the file still
  loads.

TOML is the only supported format (there is no JSON config). A missing key
takes its default; an unknown key logs a warning and is ignored (so a typo like
`mx_iterations` does not silently misbehave, it warns and uses the default).
A value that is present but empty is not a missing value: `default_provider =
""` and `[serve] host = ""` are both refused at load, naming the key, because
each would otherwise be read as a setting that resolves to nothing.

The two keys naming a bind address, `[serve] host` and `[mesh] listen_host`,
answer on one rule: the value is an IP literal (`0.0.0.0` and `::` bind every
interface). The listeners parse an IP literal and nothing else, so a hostname
is refused at load rather than resolved: a name is a DNS answer the config
does not pin, and a value that cannot parse used to be answered by binding
loopback while the startup log named the address the operator wrote. A
`host:port` pair is refused too: the port is `[serve] webui_port` /
`[mesh] listen_port`, and one string spelling both is where a typo'd port
silently became a different one.

Four places read the result, and each is redacted the same way:

- `clanker config dump` prints both files as the operator wrote them, with
  every secret value replaced by `<redacted>`: an `[mcp_servers.<name>]`
  `env`/`headers` value, and an assignment whose key names a secret
  (`api_key`, `token`, `password`, and the rest). The names, the layout and
  the comments survive, so the dump is still the file a human reads.
- `clanker config get <key>` goes through the merged config, which already
  withholds those values. (`clanker config dump` has no `--section` flag;
  filtering a dump to one top-level key is the `config` tool's
  `{"section": "<key>"}` argument, which an agent run can pass.)
- `--dump-config` on any command prints the merged config the same way.
- The `config` tool an agent run calls is the `clanker config dump` path, so
  a transcript never carries a credential the merged views would not show.

## Configuration errors

Numeric settings must be finite: `nan`, `inf`, and overflowing float literals
are rejected. Integer settings accept integral floats such as `60.0`, but reject
fractional values rather than truncating them; `request_timeout_ms = 0.5` is an
error, not an instruction to disable the deadline.

Configuration validation stops at the first bad setting. Its error names the
file and one-based TOML line, the fully qualified setting, what that setting
accepts, the TOML value type (and a non-sensitive value), and a corrected TOML
example. For example, a quoted integer in a local override reports
`config.local.toml:4`, `agent.max_iterations`, `expected an unsigned integer`,
`got string "50"`, and `correct it with max_iterations = 50`.

Use the line as the source of truth: `config.local.toml` is parsed separately
before it overrides `config.toml`, so a valid base setting cannot hide an
invalid local value. Values that could expose credentials, such as a key or
token setting, show their TOML type but redact the value.

Common corrections are to remove quotes from numeric and boolean values
(`max_tokens = 2048`, `enabled = true`), use a TOML array rather than a
comma-separated string (`serve_as = ["clanker.lan"]`), and move model settings
into `[models."<provider>/<model>"]` rather than `[providers.<name>]`.

## The two-part provider/model model

A provider is *an endpoint plus how to talk to it*. A model is *a set of
per-model settings* that names which provider serves it. They are configured in
two separate tables:

```toml
[providers.<name>]          # one endpoint
...

[models."<provider>/<model>"]   # one model, linked to a provider by the `provider` key
provider = "<name>"
...
```

`default_provider` (top-level) picks which provider is used when nothing else
is specified; each provider's `default_model` picks its active model. On the
command line, `--provider <name>` and `--model <name>` or
`--model <provider>/<model>` override both per run.

A configured provider is not the same thing as a reachable one: `config.toml`
ships stanzas for several backends and a given machine usually has a key for one
or two of them. `clanker providers check` is what tells the two apart, and
`clanker compare` puts their answers side by side once they do. `compare`'s own
`judge = "auto"` default resolves to `default_provider` for exactly this reason,
rather than hunting for a provider that is not an entrant and finding an
unconfigured one.

## `[providers.<name>]`

| Key | Type | Meaning |
|---|---|---|
| `kind` | string | Wire format: `openai_compat` (default), `anthropic`, `vertex_anthropic`, `vertex`, `azure_openai`, `gemini`, `codex` (OpenAI Responses), `grok` (xAI Responses), or `claude` (Anthropic Messages bound to clanker's own OAuth metadata). See below. |
| `base_url` | string | Endpoint base. Must start with `http://` or `https://`; a bare host or an empty value is refused at load, naming the provider, because the value is concatenated onto the wire path and the first sign otherwise is a transport failure on the first chat request. `vertex` / `vertex_anthropic` are exempt (their adapter builds the host from `project`/`location`, so an empty value is correct). `openai_compat` appends `/chat/completions`, `anthropic` appends `/v1/messages`, `azure_openai` builds `/openai/deployments/<model>/chat/completions`, `gemini` builds `/models/<model>:generateContent`, unless `path` overrides. |
| `api_key_env` | string | Name of the `.env` variable holding the credential. Omit for a keyless local endpoint (ollama, vLLM). |
| `auth` | string | Credential-acquisition strategy: `api_key`, `oauth_static` or `oauth_refresh`. Optional; each `kind` auto-detects where the credential types are distinguishable. See below. |
| `oauth_plugin` | string | Name of a native OAuth plugin (`codex`, `grok`, `claude`) whose `clanker auth login <name>` flow mints the credential. Names which plugin to drive when `api_key_env` is unset; an available key still wins. Empty is the default. |
| `default_model` | string | Which of this provider's models is active by default. |
| `path` | string | Override the endpoint path (rarely needed). |
| `check_timeout_seconds` | int | How long `providers check` waits for this endpoint before giving up, overriding the global `agent.provider_check_timeout_seconds`. `0` = no ceiling. |
| `extra_body` | object | JSON object merged last into `openai_compat` and `azure_openai` chat bodies so non-standard fields (for example NVIDIA NIM `chat_template_kwargs`) can be sent. Same-name keys overwrite generated fields. Refused at load if it is not an object. Ignored by Anthropic/Vertex/Gemini codecs. |
| `cache_ttl_ms` | int | Prompt-cache idle warning TTL in milliseconds. Unset uses the wire kind's default: 300000 on `anthropic` / `claude` / `vertex_anthropic`, **0 (off)** on `openai_compat` and every other kind, because a local llama.cpp/ollama endpoint that reports `cached_tokens` is not judged by Anthropic's five-minute cloud cache. `0` disables the warning for this provider. |
| `rpm` | int | Self-imposed requests per minute for every model on this provider. Omit or `0` = no cap. A model's own `rpm` is a separate cap on that name, not an override. |
| `tool_schema` | string | Wire shape for tool calls: `openai` (default) or `none` (endpoint with no tool support). A model entry can override. |
| `thinking_schema` | string | How the reasoning knob is encoded on the wire: `reasoning_effort` (the flat OpenAI field), `reasoning` (OpenRouter-style `{"reasoning":{"effort":...}}`), `thinking` (GLM/Zhipu `{"thinking":{"type":"enabled"}}`), `anthropic_thinking` (Anthropic Messages: `{"thinking":{"type":"adaptive"}}` plus `{"output_config":{"effort":...}}`, and no `temperature`/`top_p`, which current Claude models reject outright), or `none` (omit every reasoning field for endpoints that 400 on unknown keys). Unset takes the *wire kind's* own shape, not one global default: `reasoning_effort` on the OpenAI-compatible wire, `anthropic_thinking` for `anthropic`/`claude`/`vertex_anthropic` and `vertex` on a Claude SKU. Set it explicitly to run an older Claude SKU that still accepts the flat field and a temperature. A model entry can override. |
| `reasoning_format` | string | How reasoning is read *out* of a response: `auto` (default, the provider's native field), `think_tag` (extract a leading `<think>...</think>` block from the content), or `none` (discard). The same model can differ by host, so this is the parse-side counterpart of `thinking_schema`. A model entry can override. |
| `project`, `location`, `service_account_file` | string | `vertex` and `vertex_anthropic` (see below). `service_account_file` is optional when gcloud ADC is present. |
| `api_version` | string | `azure_openai` only. The `api-version` query. Empty uses `2024-10-21`. |

### `kind = "openai_compat"`

Any OpenAI-compatible `/chat/completions` endpoint: OpenAI, DeepSeek, Moonshot
(Kimi), OpenRouter, Together, a local ollama or vLLM, etc. The credential rides
`Authorization: Bearer <key>`.

```toml
[providers.deepseek]
kind = "openai_compat"
base_url = "https://api.deepseek.com"
api_key_env = "DEEPSEEK_API_KEY"
default_model = "deepseek-v4-pro"

[providers.ollama]                       # keyless local endpoint
kind = "openai_compat"
base_url = "http://127.0.0.1:11434/v1"
```

### `kind = "anthropic"`

Anthropic's native `/v1/messages` API. A plain API key goes on `x-api-key`; an
OAuth access token (one that starts `sk-ant-oat`, from `ant auth login`) is
auto-detected and sent as `Authorization: Bearer` with the OAuth beta header
instead. Same provider entry, either credential.

```toml
[providers.anthropic]
kind = "anthropic"
base_url = "https://api.anthropic.com"
api_key_env = "ANTHROPIC_API_KEY"
```

### `kind = "vertex_anthropic"`

Anthropic models served through Google Vertex AI. The model name goes in the
URL and auth is a GCP OAuth token, minted in-process and refreshed
automatically (no `gcloud` subprocess). Credential, first match:

1. `service_account_file` (service-account JSON or an ADC `authorized_user` file)
2. `GOOGLE_APPLICATION_CREDENTIALS`
3. `gcloud auth application-default login`
   (`$HOME/.config/gcloud/application_default_credentials.json`, or
   `$CLOUDSDK_CONFIG/...`)
4. a short-lived token in `api_key_env` (wins over minting when set)

User ADC sends `x-goog-user-project` from `project`.

```toml
[providers.vertex]
kind = "vertex_anthropic"
base_url = "https://<location>-aiplatform.googleapis.com"
project = "my-gcp-project"
location = "us-east5"
# service_account_file = "/path/to/service-account.json"
# or omit the file and use: gcloud auth application-default login
# or paste a short-lived token:
# api_key_env = "VERTEX_ACCESS_TOKEN"
default_model = "claude-opus-5"
```

### `kind = "vertex"`

Google Vertex AI. Same GCP auth as `vertex_anthropic` (service account, gcloud
ADC, or a pasted token). Gemini models use generateContent on
`publishers/google`. A model id that starts with `claude` (or names the
Anthropic publisher) uses the Anthropic Vertex wire instead, so one
`[providers.vertex]` table can hold both families.

```toml
[providers.vertex]
kind = "vertex"
project = "my-gcp-project"
location = "us-east5"
# service_account_file = "/path/to/service-account.json"
default_model = "gemini-3.6-flash"

[models."vertex/gemini-3.6-flash"]
provider = "vertex"

[models."vertex/claude-opus-5@default"]
provider = "vertex"
```

`vertex_anthropic` remains the Anthropic-only kind if you want a provider that
never routes to Gemini.

### `kind = "azure_openai"`

Azure OpenAI chat completions. Same body as `openai_compat`. The deployment is
the model name in the URL, and the credential rides `api-key` (not Bearer).
`base_url` is the resource host.

```toml
[providers.azure]
kind = "azure_openai"
base_url = "https://contoso.openai.azure.com"
api_key_env = "AZURE_API_KEY"
default_model = "gpt-5.6"
# api_version = "2024-12-01-preview"   # optional; default 2024-10-21
```

### `kind = "gemini"`

Google Gemini generateContent (AI Studio). The key rides `x-goog-api-key`.
`base_url` defaults in the adapter if you paste the public host.

```toml
[providers.google]
kind = "gemini"
base_url = "https://generativelanguage.googleapis.com/v1beta"
api_key_env = "GOOGLE_API_KEY"
default_model = "gemini-3.6-flash"
```

### `auth`: the credential axis

Auth is a separate axis from the wire format, so `kind` says how the request is
*shaped* and `auth` says where the credential *comes from*:

| Value | Meaning |
|---|---|
| `api_key` | Read `api_key_env` and present it the way the wire kind wants (`Bearer` for `openai_compat`/`vertex_anthropic`, `x-api-key` for `anthropic`, `api-key` for `azure_openai`, `x-goog-api-key` for `gemini`). |
| `oauth_static` | A pasted OAuth access token in `api_key_env`, presented as `Authorization: Bearer` plus any provider beta header. |
| `oauth_refresh` | A token minted and renewed in-process. `vertex` and `vertex_anthropic` mint a GCP token (service-account JWT or gcloud ADC refresh); `codex`, `grok` and `claude` run the native OAuth flow `clanker auth login <provider>` drives, which is what makes them `oauth_refresh` whenever `api_key_env` is unset. Every other kind rejects the value rather than downgrade silently. |

Leave it unset unless you need it. Each kind auto-detects: `anthropic` reads an
`sk-ant-oat` prefix as `oauth_static` and anything else as `api_key`;
`vertex` and `vertex_anthropic` pick `oauth_refresh` when no token is in
`api_key_env` (the credentials file is resolved at mint time);
`openai_compat` defaults to `api_key` and does *not* guess, because an API
key and an OAuth token are indistinguishable across the vendors it serves
(set `auth = "oauth_static"` explicitly there).

```toml
[providers.xai]
kind = "openai_compat"                   # the wire format
base_url = "https://api.x.ai/v1"
api_key_env = "XAI_TOKEN"
auth = "oauth_static"                    # ...and where the credential comes from
```

On `openai_compat` that line is documentation today rather than behaviour: an
API key and an OAuth token both ride `Authorization: Bearer` there, so the two
strategies produce the same request. It is the acquisition side (obtaining and
refreshing the token) that an OAuth provider will hang off it, which is
precisely the point of splitting the axes.

An unrecognised value is an error at load, not a fallback: guessing wrong sends
the secret on the wrong header. The design is
[ADR 0005](adrs/0005-auth-is-a-strategy-axis-separate-from-wire-kind.md); the
implementation is `src/llm/auth.zig` plus each provider's `authHeaders`.

## `[models."<provider>/<model>"]`

One table per model. The table key is `"<provider>/<name>"`; the `provider`
field inside links it to a `[providers.<name>]` entry. The name after the slash
is the local id (`--model xai/grok4.6-coding`, the picker). It is also the
API `model` field unless `id` names a different wire SKU. `display` only
changes how it is shown, never what is sent.

Context window, max output, cost, display, and capabilities are filled from
the local models.dev snapshot (`state/models-dev.json`) when omitted. Load
never downloads that file. A value written in the table always wins, so an
alias can keep its own `max_tokens` while inheriting the SKU's window.

| Key | Type | Default | Meaning |
|---|---|---|---|
| `provider` | string | required | Which provider serves this model. |
| `enabled` | bool | `true` | Whether model pickers offer this entry. `false` keeps the entry configured, and its sampling, pricing and capabilities intact, but hides it from the pickers; set it back rather than deleting the table. |
| `id` | string | unset | Wire SKU. Omit to send the table-key name. Set this to give one SKU two local names with different sampling (`grok4.6-coding` and `grok4.6-general` both `id = "grok-4.6"`). |
| `context_window` | int | models.dev `limit.context`, else 131072 | Total context in tokens; sizes compaction and the improve context budget. Omit to take the snapshot; a written value wins. |
| `max_tokens` | int | models.dev `limit.output`, else 1024 | Per-request output-token cap. Omit to take the snapshot; a written value wins. |
| `temperature` | float | unset | Sampling temperature. |
| `top_p` | float | unset | Nucleus cutoff; best set *instead of* temperature, not alongside. |
| `reasoning_effort` | string | unset | For reasoning models, sent as `reasoning_effort` on the OpenAI-compatible wire (Ollama, DeepSeek, OpenAI, …). One of `"none"`/`"low"`/`"medium"`/`"high"`/`"max"`; keeps chain-of-thought short so `content` stays populated. Unset omits the field; `"none"` disables reasoning explicitly. Invalid values are rejected at load. `[agent] reasoning_effort` (or the CLI's `--reasoning-effort`) overrides it. |
| `base_url` | string | unset | Endpoint override for this model only, replacing the provider's `base_url`, for URL building only, auth stays the provider's. Use it when one SKU is routed through a different host than its siblings. Must start with `http://` or `https://`, refused at load naming the model, same as the provider-level key. |
| `path` | string | unset | Endpoint path override for this model only, replacing the provider's `path`. |
| `tool_schema` | string | provider's, else `openai` | Wire shape for tool calls: `openai` or `none`. Overrides the provider's value for this model. |
| `thinking_schema` | string | provider's, else the wire kind's own shape | How the reasoning knob is encoded on the wire: `reasoning_effort`, `reasoning`, `thinking`, `anthropic_thinking`, or `none`. Overrides the provider's value for this model. |
| `reasoning_format` | string | provider's, else `auto` | How reasoning is read out of a response: `auto`, `think_tag`, or `none`. Overrides the provider's value for this model. |
| `display` | string | models.dev `name` | UI label when the wire id is not what a person calls it (e.g. `kimi-k3` shown as `moonshotai/kimi-k3`). Display only. Omit to take the snapshot. |
| `cost_per_1m_input` | float | models.dev `cost.input` | USD per 1M input tokens, for run cost accounting. Omit to take the snapshot. |
| `cost_per_1m_output` | float | models.dev `cost.output` | USD per 1M output tokens. Omit to take the snapshot. |
| `capabilities` | string[] | models.dev reasoning/tool_call/modalities | `"tool_use"`, `"image_in"`, `"video_in"`, `"audio_in"`, `"thinking"`, `"always_thinking"`. Self-documents what the model supports. A model that declares its capabilities but omits `image_in` is treated as non-vision: the webui refuses image attachments to it up front (instead of sending `image_url` blocks that a text-only endpoint such as DeepSeek v4-flash rejects), so declare `image_in` on any model that accepts images. An empty list is filled from the snapshot; a written list is kept as-is. |
| `category` | string | `""` | Free-form grouping (`"flagship"`, `"fast"`, `"reasoning"`, `"cheap"`, ...) used to sort/group the model list in the webui picker, the TUI's `/model` picker, and the CLI. Purely presentational, never sent to a provider. Empty sorts last within its provider. |
| `rpm` | int | unset | Self-imposed requests per minute for this local name. Omit or `0` = no cap. Independent of the provider's `rpm`; both apply when set. |

```toml
[models."deepseek/deepseek-v4-pro"]
provider = "deepseek"
context_window = 1000000
max_tokens = 16384
reasoning_effort = "medium"
cost_per_1m_input = 0.435
cost_per_1m_output = 0.87
capabilities = ["thinking", "tool_use"]

[models."moonshotai/kimi-k3"]
provider = "moonshotai"
context_window = 1048576
max_tokens = 16384
reasoning_effort = "high"
cost_per_1m_input = 3.0
cost_per_1m_output = 15.0
capabilities = ["thinking", "tool_use", "image_in", "video_in"]

[models."xai/grok4.6-coding"]
provider = "xai"
id = "grok-4.6"
temperature = 0.2
rpm = 40

[models."xai/grok4.6-general"]
provider = "xai"
id = "grok-4.6"
temperature = 0.7
```

### Auto-populating model specs

`clanker providers catalog <query>` searches a local snapshot of the
[models.dev](https://models.dev) directory (`state/models-dev.json`), and
`clanker providers fill <name>` prints ready-to-paste `[models."..."]`
tables (context window, costs, capabilities) for a configured provider's
models, so most of the model section can be generated rather than
hand-typed. The snapshot is downloaded the first time something needs it,
then only when `clanker providers refresh` (or Refresh catalog in the
Models view) is asked. Serve start does not contact models.dev.
Only providers whose API and auth clanker implements appear in catalog
search: OpenAI-compatible (Bearer API key), Anthropic Messages (API key
or OAuth by token shape), Vertex AI and Vertex Anthropic (GCP
`oauth_refresh`), Gemini
AI Studio (`x-goog-api-key`), and Azure OpenAI (`api-key` plus a
resource host). Amazon Bedrock is not in that map.
The table is `src/llm/catalog.zig`.
`clanker providers check` pings every configured provider and reports
latency/cost; `clanker providers models <name>` lists a provider's models.
The table goes to stdout and the sweep's progress and its recovery line to
stderr, and the exit status follows the `default_provider` row: a check that
cannot reach the provider every unqualified command reaches for exits 1, in
both the sweep and the named form, so `providers check && clanker run "..."`
gates on it.

## `[agent]`

Run-loop and path settings. The commonly-touched keys:

| Key | Default | Meaning |
|---|---|---|
| `max_iterations` | 50 | Tool-call rounds per turn before the run stops. Hitting it errors the turn, so keep it generous for multi-file work. |
| `max_goal_turns` | 50 | Completed agent turns a `/goal` loop may start before it reports a blocked budget outcome. This is separate from `max_iterations`, which applies inside each turn. |
| `provider_check_timeout_seconds` | 10 | Global ceiling for `providers check`; override per provider with `check_timeout_seconds`. |
| `ask_timeout_seconds` | 120 | How long a serve-side `ask_user`/confirm question waits for the browser before giving up. |
| `confirm_writes` | `never` | Gate write-capable tool calls on a human's allow/deny. `browser` asks streaming web runs; `always` also opens the REPL's allow/deny modal. Runs with no human channel are never gated. |
| `fallback_provider` / `fallback_providers` | (unset) | Ordered fallbacks after the selected provider cannot serve a request. A string or an array; later entries are tried in order. Also the preferred vision-routing target. Names that are not configured, or whose credentials are missing (`unconfiguredReason`, same offline gate as TUI `/model`), are skipped rather than attempted. |
| `reasoning_effort` | (unset) | Pin every agent turn's reasoning effort: `"none"`/`"low"`/`"medium"`/`"high"`/`"max"`. Beats the `auto_thinking` classifier, the per-model `reasoning_effort`, and the sampling-profile default; `"none"` disables reasoning on providers that accept it. Unset leaves those lower layers in charge. The CLI's `--reasoning-effort` (repl/run/goal) sets it for one invocation, and the web UI composer's Advanced fold sets it per run (`reasoning_effort` on `POST /api/run`). |
| `backend` | `""` | Drive a local coding-agent CLI (`grok`, `claude`, or `codex`) instead of the in-process LLM loop. Empty keeps today's in-process loop. The CLI's `--backend` and `POST /api/run` `backend` set it for one invocation. Listed in the model picker when that vendor's CLI is on PATH (or, for the one vendor `backend` already names above, when `backend_acp_argv[0]` is on PATH). No credential state affects it. |
| `backend_acp_argv` | `[]` | Optional full argv for the selected backend's ACP spawn. Empty uses the vendor default (`grok agent stdio`, or the published Claude/Codex adapter). |
| `backend_timeout_ms` | `120000` | How long an ACP handshake/prompt may block before the client cancels the child, records a failed ACP node, and falls through to headless (`claude -p` / `codex exec` / `grok -p`). |
| `auto_thinking` | `false` | Per-turn classifier that selects a sampling-profile `reasoning_effort` row. Opt-in, and moot while `reasoning_effort` above is set. |
| `thinking_classifier_model` | (unset) | `provider` or `provider/model`. Empty = cheapest configured provider. |
| `thinking_classifier_timeout_ms` | 3000 | Wall-clock classifier deadline; timeout aborts its HTTP connection and fails open. |
| `compact_threshold_bytes` | 24000 | Compact conversation history past this size (`0` uses the model window). |
| `tool_result_prune_bytes`, `tool_result_prune_head_bytes`, `tool_result_prune_tail_bytes` | 8192, 4096, 1024 | Request-only head/tail pruning for oversized tool results. Threshold `0` disables it; saved transcripts remain exact. |
| `repeat_tool_thresholds`, `repeat_tool_exclude` | `[3, 5, 8]`, todo tools | Advisory reminders for consecutive canonical-equivalent tool calls. Excluded name patterns (with optional `*`) neither increment nor reset a chain. |
| `repeat_tool_abort_threshold` | 0 | Consecutive identical tool calls after which the turn fails with `RepeatedToolCalls` instead of being reminded again. `0` disables it. The reminders above are advice; a model that ignores them repeats until `max_iterations`, buying a completion per round. |
| `request_timeout_ms` | 900000 | Deadline on one non-streaming completion end to end, and on the wait for a streaming one's *first* bytes. `0` opts out and is unbounded; see [Request deadlines](#request-deadlines). |
| `stream_idle_timeout_ms` | 120000 | Longest gap between reads of a streaming response before it is abandoned. `0` opts out and is unbounded. |
| `max_total_tokens`, `max_tokens_per_turn`, `max_history_tokens` | -, 4096, 16000 | Token budgets that drive compaction. `max_tokens_per_turn` is the per-turn *input* floor (compaction must never sit below it); the completion grant sent to the provider is the model's `max_tokens`. `max_history_tokens` is lifted for a run when it sits below what compaction cannot remove; see [History budget and compaction](#history-budget-and-compaction). |
| `llm_token_budget` | 100000 | Output tokens one tool call may spend on `ck_llm` / `ck_llm_many` in total. A tool descriptor's `max_tokens` grant bounds one completion, not how many a guest makes, so this is what bounds a guest that loops on the channel. Charged before the request is issued, against the call's own grant, so a refused call costs nothing; the tokens actually spent are charged afterwards, so the ceiling can be overshot by at most the one grant in flight. `0` opts out. `agent.max_total_tokens` covers the agent's own completions and does not cover guest `ck_llm` calls. |
| `tool_catalog` | true | Send full schemas only for hot tools; let the model request the rest by name (saves thousands of tokens/request with many tools). |
| `hot_tools` | 10 | How many most-used tools keep their schemas loaded unasked. |
| `tools_dir` | `tools/manifests` | One directory or a list. Later-listed wins on a tool `name` collision. |
| `skills_dir`, `workflows_dir`, `chains_dir`, `state_dir`, `sandbox_root` | see defaults | Where the harness reads skills/state. |
| `tui_plugins_dir` | `tui-plugins` | Directory of TUI slash-command plugin manifests (PRD 0012): `{command, help, tool, args}.json` entries become `/command` slash commands dispatching to a sandboxed tool. Enabled via `state/tui_plugins.json` (enabled-list, default off); the REPL's `/tui-plugins` lists and toggles. |
| `cli_plugins_dir` | `cli-plugins` | Directory of CLI plugin manifests (PRD 0012 Tier 1): `{command, description, tool}.json` entries become `clanker <command>` subcommands dispatching to a sandboxed tool with the remaining argv as `{"args":[...]}`. Enabled via `state/cli_plugins.json` (enabled-list, default off). Tier 2 (`clanker-<name>` on PATH / `~/.clanker/plugins/`) needs no directory. |
| `sandbox_follow_symlinks` | `false` | Allow a component of an already-granted sandbox path to be a symlink. Following a link out of the sandbox root is a known security risk, so it is off unless asked for; turn it on when a granted prefix deliberately lives elsewhere, such as a `state/` symlinked into backed-up storage, where leaving it off refuses every guest read and write under `state/`. It never widens which prefixes a tool is granted. Deliberate and opt-in: read [ADR 0017](adrs/0017-sandbox-symlink-traversal-is-opt-in.md) before treating its existence as a security finding: what to audit is the default, not the flag. |
| `worktree_link_local_config` | `true` | Whether `clanker worktree prepare` (and `worktree add`) may link the checkout's `.env` and `config.local.toml` into a worktree made by hand with `git worktree add`. Both are gitignored, so `git worktree add` never populates them and every verb in such a worktree otherwise resolves the committed `config.toml` `default_provider` with no key behind it. Set `false` for a checkout whose worktrees must not reach the main tree's credentials; `prepare` then reports both names as skipped rather than quietly doing nothing. Read from the **main checkout's** config, never the worktree's: the worktree cannot see `config.local.toml` yet, so asking it would answer from the committed defaults every time. |
| `system_prompt_file`, `learnings_file`, `global_instructions_file` | see defaults | Prompt-assembly inputs. |
| `git_remote_ops` | false | Whether the `git` tool may run `push`/`merge`/`checkout` (the rest of the deny list still applies). |
| `git_commit` | true | Commit promoted self-improvements with git. |
| `exec_pattern_allow` | `[]` | Extra `ck_exec` command patterns to permit. |
| `repl_exec_allow` | `[]` | Extra commands the REPL's `!cmd` escape may run, on top of the union of every tool's `exec_allow`. Widens the escape only, never a tool; the deny tokens and git's verb allowlist still apply. |
| `worktree` | `auto` | Default worktree isolation for a plain `clanker run` when neither `--worktree` nor `--no-worktree` is given. `yes`/`no` force a default for typed runs; `auto` keeps them unisolated. An explicit flag still wins. |
| `goal_worktree` | `auto` | Same, but for `--goal` runs and scheduled (`unattended`) runs. `auto` keeps those isolated by default; `yes`/`no` force a default. |
| `git_worktree_on` | `[]` | Session modes that default to a private worktree: any of `run`, `goal`, `tui`, or `webui`. An explicit `--worktree`/`--no-worktree` or Web UI checkbox still wins. |
| `isolated_cli` | `false` | Plain `clanker run` calls use a private worktree and do not implicitly attach the newest active goal. |
| `isolated_tui` | `false` | The terminal REPL starts in a private worktree for the whole session. |
| `isolated_webui` | `false` | Web UI chat runs use a private worktree and do not implicitly attach the newest active goal. |
| `seed` | 0 | RNG seed for reproducibility (`0` = time-seeded). |

### History budget and compaction

Compaction keeps the system message and the last six messages and replaces
everything between them with a summary. Those kept parts are immovable: no
setting makes compaction able to drop them.

That matters when the budget is set below what they cost. `max_history_tokens`
is an absolute number, not a share of the model's window, so a 16000-token
default applies unchanged to a model with a 1M-token window, and a system
prompt of 14000 tokens (a large `AGENTS.md` plus a grown `state/learnings.md`
will do it) leaves almost nothing for the conversation. Compaction would then be
demanded on every iteration and free nothing on any of them.

A run therefore lifts its own threshold when the configured one sits below that
floor, with headroom, and never past what the model's context window allows. It
says so once:

```
[WARN] history threshold 16000 is below the 20774 tokens compaction cannot remove
       (system prompt plus the 6 kept messages); using 31161 for this run
```

Treat that line as a prompt to set the budget properly: the lift keeps the run
alive, it does not make 16000 a sensible cap for a large-window model.

A run that still needs to compact on five consecutive iterations ends with
`error.CompactionStalled` rather than continuing to the iteration cap, and prints
both ceilings (the configured cap and what the model's window leaves compaction),
because raising the cap only helps when the model has the room. The recovery
is [the compaction thrash runbook](runbooks/agent-run-compaction-thrash.md).

### Request deadlines

A provider that accepts the TCP connection and then never answers does not make
a turn slow; it makes the run stop forever. `std.http.Client` has no read
timeout (`ConnectTcpOptions.timeout` is declared and never referenced), and
cancellation cannot reach a thread parked in a read on an established
connection, so nothing below the agent loop can end that wait. The retry
machinery does not help either: `chat` and `chatStream` retry every transport
error and retryable status, but a call that never returns never produces an
error to classify. The deadline is what gives the hang a name.

Two clocks, because a stream has two ways to stop:

| Clock | Bounds | Applies to |
|---|---|---|
| `request_timeout_ms` | silence before any sign of life | whole call (non-streaming), first bytes (streaming) |
| `stream_idle_timeout_ms` | gap between two reads | streaming only, once bytes are flowing |

Both are bounded by default (15 minutes and 2 minutes), because a config that
omits them is exactly the case with no error to recover from: a fresh checkout,
an isolated run, an improve worktree. Setting either to `0` is the explicit
opt-out.

Set both, not just the idle one. A streaming read completes only when its 8 KiB
buffer fills or the stream ends, so a provider that emits a few hundred bytes
and then falls silent never finishes a read at all. To the idle clock that is
indistinguishable from a provider that never answered, and only
`request_timeout_ms` bounds it.

They cannot be one number. On the non-streaming path `request_timeout_ms` caps
total generation time, so it has to sit above the slowest legitimate answer:
on a reasoning model the entire trace is generated before the response arrives.
A streaming answer can legitimately run past any such ceiling, so bounding its
total duration would abandon healthy work; what a healthy stream does not do is
go quiet mid-answer, which is what `stream_idle_timeout_ms` measures. Every read
that returns bytes counts as life, including SSE keepalives: a provider sending
keepalives is answering.

A lapsed deadline surfaces as `Timeout` and is **not** retried against the same
provider: the same silent endpoint would cost a second full deadline before any
recovery began. It goes straight to `agent.fallback_providers`, which is the
retry, and it retries somewhere else. A stream that already delivered tokens
fails outright rather than falling back, since the caller has seen part of an
answer.

Both default to bounded values (15 and 2 minutes, the same numbers the shipped
`config.toml` spells out); `0` is the explicit opt-out and is unbounded.

## `[hooks]`

Claude Code-compatible lifecycle hooks. Disabled by default; when disabled,
the hook file is not read. Commands receive the event payload as JSON on
stdin and run under the same scrubbed environment, command allowlist, argv
denials, and worktree root as the TUI's `!` escape.

| Key | Default | Meaning |
|---|---|---|
| `enabled` | `false` | Load and run lifecycle hooks for newly constructed agents. |
| `config_path` | `hooks.json` | Claude Code `hooks.json`, or a settings JSON object containing a `hooks` key. |
| `default_timeout_ms` | 60000 | One wall-clock deadline per command; a hook entry's `timeout` seconds overrides it. |

Supported events are `SessionStart`, `UserPromptSubmit`, `PreToolUse`,
`PostToolUse`, and `Stop`. Exit code 2 blocks with stderr as its reason;
Claude-style JSON decisions and `additionalContext` are also honored.

## `[advisor]`

Post-turn second-model critique. Off by default. Distinct from
`improve.arena_advisory`.

| Key | Default | Meaning |
|---|---|---|
| `enabled` | `false` | Review each completed tool batch and inject any note into the next agent iteration. |
| `provider` | (unset) | Provider name; falls back to `default_provider`. |
| `model` | (unset) | Model name on that provider. |
| `scope` | `turn` | `turn` = last user turn; `session` = last `context_turns` user turns. |
| `context_turns` | 3 | How many user turns `scope = "session"` sends. |
| `timeout_ms` | 5000 | Wall-clock review deadline; timeout aborts the request and fails open. |

## `[kernel]`

Python eval kernels. Off by default, and **not sandboxed on the path that
ships**. `ck_kernel` reaches the persistent supervisor in
`src/sandbox/kernel.zig`: a host `python3` subprocess that holds `__main__`
across cells and has the clanker process's own filesystem and network reach,
with `exec_allow` applied to neither `%%bash` nor `import subprocess`. Every
reply carries `"sandboxed": false` and starting a supervisor logs the
exposure.

The WASI-confined interpreter the `python_wasi_*` keys configure is read only
by `runPythonCell` (`src/sandbox/host.zig`), which has no production caller,
so running `./scripts/setup-python-wasi.sh` does not change what a `kernel`
call does. Open defect, with the candidate fixes:
[kernel cells run unsandboxed](reports/bugs/2026-08-23-kernel-persist-path-is-unsandboxed.md).
ADR 0010 records the same fact: its WASI-primary framing is the historical
2026-08-14 revision, kept for the record and marked not implemented as written
(corrected 2026-08-23). Do not flip `enabled` on in a recommended config:
cgroups quotas are a pre-default-on requirement (PRD 0016) and nothing bounds a
cell today.

A cell's environment is the `kernel` tool's `env_allow` set, built by the
same `execEnvironment` filter `ck_exec` and `ck_job` use, so no API key the
guest is denied through `ck_env` can reach a cell. With no `env_allow` that is
the default set (`PWD`, `HOME`, `PATH`, `LANG`, `LC_ALL`, `TERM`, `TZ`,
`USER`); naming any variable **replaces** those defaults rather than adding to
them, so re-list what a cell still needs.

| Key | Default | Meaning |
|---|---|---|
| `enabled` | `false` | Start kernels. Off = the tool returns a disabled error. |
| `max_output_bytes` | 65536 | Cap on returned stdout/stderr/result. |
| `cleanup_delay_ms` | 5000 | Delay before deleting `state/kernels/<session>/` after SIGTERM. |
| `python_wasi_binary` | `vendor/python-wasi/bin/python-3.12.0.wasm` | Vendored WASI interpreter path. Read only by the test-only `runPythonCell`; setting it confines nothing. |
| `python_wasi_stdlib` | `vendor/python-wasi/usr/local/lib` | Stdlib directory, preopened read-only into the guest at `/usr/local/lib`. Same caveat. |
| `python_wasi_fuel` | 5000000000 | Instruction budget (engine-specific units, not wall-clock). Same caveat. |
| `python_wasi_timeout_ms` | 30000 | Wall-clock deadline; a timeout traps the sandboxed cell. Same caveat. |
| `python_wasi_max_memory_bytes` | 268435456 | Guest linear-memory cap. Same caveat. |

## `[debug]`

Debug Adapter Protocol client. Off by default: an adapter is an
unsandboxed subprocess (ADR 0010 / 0011 carve-out). Do not flip
`enabled` on in a recommended config.

| Key | Default | Meaning |
|---|---|---|
| `enabled` | `false` | Start adapters. Off = the tool returns a disabled error. |
| `disconnect_timeout_ms` | 3000 | How long to wait after `disconnect`/`terminate` before SIGTERM. |
| `launch_timeout_ms` | 15000 | Wall cap on the whole launch handshake (initialize + launch/attach). A silent adapter is killed and reaped at the deadline. `0` disables the bound. |
| `request_timeout_ms` | 15000 | Wall cap on every post-launch request (`continue`, `stackTrace`, `variables`, ...). Same kill-and-reap on expiry. `0` disables the bound. |
| `adapters.<name>.command` | (unset) | argv to spawn. v1 requires an explicit `adapter` on `launch`. |

## `[modules]`

Feature toggles, all boolean. All default `true` except `acp`, `mesh`, and
`mcp_client`, which default `false`. Turning
one off removes its tools, endpoints, and prompt surface: `mcp`, `mcp_client`,
`peers`,
`a2a`, `webui`, `graphs`, `sessions`, `goal`, `goal_auto_steer`,
`token_budget`, `streaming`, `dotenv`, `hot_reload`, `autolearn`, `subagents`,
`rlm`, `multimodal`, `chatrooms`, `token_stats`, `session_events`, `acp`, `mesh`.
`mesh` is the TCP cluster (`clanker mesh`, `/api/mesh/*`); it is not the
HTTP `[[peers]]` list. Off until you turn it on and restart serve.

`goal_auto_steer` is the one that is not a whole subsystem: off, the goal module
stays on (explicit `--goal`, `goal`, `/goal`, `write-goal`, `add-goal`, and
tracking all still work), but a run
with no goal named stops attaching itself to whatever goal is newest.

`goal` and `/goal` start a multi-turn goal loop; `--goal <id>` starts that
same loop from a saved goal. They are not aliases for one ordinary agent turn.

```toml
[modules]
mcp = true
peers = false        # single-instance: no peer HTTP, no phonebook
chatrooms = false
mesh = false         # TCP cluster; clanker mesh talks to local serve
```

## `[mesh]`

TCP peer-to-peer cluster (PRD 0011). Serve owns the sockets.
`clanker mesh` is a loopback HTTP client of that serve. `--webui-port`
selects which local serve when several run on one host. Same-host
processes use the same join/leave/status as two machines; they need
distinct `instance.id`, `listen_port`, web UI port, and `agent.state_dir`.

Empty `instance.id` is a startup error for the listener. Default bind is
loopback so turning the module on is not a LAN socket.

| Key | Default | Meaning |
|---|---|---|
| `listen_host` | `"127.0.0.1"` | Mesh TCP bind, independent of `[serve].host`. An IP literal only: IPv4, IPv6, or `0.0.0.0` / `::` to bind every interface. A hostname, a `host:port` pair and an empty value are refused at load, naming the key |
| `listen_port` | `7420` | Mesh TCP port; `0` is refused at load (an ephemeral bind peers cannot reach) |
| `ping_interval_seconds` | `15` | Liveness ping; `0` is refused at load |
| `admission` | `"allowlist"` | `allowlist`, `prompt` (queue for `clanker mesh admit`/`deny`), or `open` |
| `max_members` | `32` | Cap on admitted members |
| `max_pending_joins` | `8` | Prompt-mode queue depth; `0` is refused at load |
| `prompt_timeout_seconds` | `120` | Pending JOIN timeout (refuse); `0` is refused at load |
| `max_frame_bytes` | `1048576` | Incoming frame cap; `0` refuses every frame and is refused at load |
| `max_file_bytes` | `33554432` | Phase 3 file-share cap; `0` is refused at load |
| `file_chunk_bytes` | `32768` | Phase 3 chunk size; must be in `1..max_file_bytes` |

```toml
[instance]
id = "main"

[modules]
mesh = true

[mesh]
listen_host = "127.0.0.1"
listen_port = 7420
admission = "allowlist"
```

A second process on the same host uses another `id`, `listen_port`,
`[serve].webui_port`, and `agent.state_dir`, then
`clanker mesh join 127.0.0.1:7420 --webui-port 17922`.

## Other sections

- **`[instance]`**: `name` and `id`. Mesh addresses members by `id`,
  not `name`. Empty `id` refuses to bind the mesh listener.
- **`[serve]`**: what `clanker serve` binds, for a deployment that cannot pass
  flags: `host` (interface, default `127.0.0.1`), `webui_port` (default
  `17921`), and `serve_as` (a TOML array of hostnames the server may present
  itself as). `proxy` (default false) mounts an OpenAI/Anthropic compatibility
  surface at `/proxy/v1` on the same socket; `proxy_port` is an optional second
  listener with `/v1` at the root. `proxy_token_env` names an env var holding
  a local token (never a secret in TOML); a variable that is unset *or set to
  empty* means no token, so the proxy serves unauthenticated and warns at
  startup when bound to a non-loopback host. A name that is not one a shell
  can export (empty, or holding anything but letters, digits, `_`, `.` and
  `-`) is refused at load instead, because it resolves to nothing and would
  leave the proxy open while the warning reported an unset variable; the same
  rule applies to a provider's `api_key_env`. `proxy_aliases` maps client-facing
  model names to configured `provider/model` ids. `proxy_first_byte_timeout_s`
  and `proxy_idle_timeout_s` default to 300 and 60 seconds respectively; `0`
  disables either ceiling. The weakest of three layers:
  `CLANKER_HOST` / `CLANKER_WEBUI_PORT` / `CLANKER_PROXY_PORT` override it, and
  `--host` / `--webui-port` / `--serve-as` / `--proxy` / `--no-proxy` /
  `--proxy-port` override those. A non-loopback `host` also puts `/api` off
  this machine, and that surface takes no token of its own: it is held back by
  the Host and Origin guards alone. `clanker doctor` says so in its
  **network exposure** section, along with a proxy mounted on a broad host
  without an effective `proxy_token_env` and a `web.allow` of `["*"]`. It
  resolves the same two layers `serve` binds from, so a `CLANKER_HOST` that
  widens the bind widens what doctor reports; only a `--host` flag is invisible
  to it, and each line names the layer it read.
  Field-merged, so a `config.local.toml` that
  only sets `host` keeps a base `proxy = true`. With no proxy enabled, the
  process opens exactly one socket; a distinct `proxy_port` opens the only
  second listener.

  ```toml
  [serve]
  host = "0.0.0.0"
  webui_port = 17921
  serve_as = ["clanker.lan"]
  proxy = true
  proxy_token_env = "CLANKER_PROXY_TOKEN"
  ```
- **`[[peers]]`**: repeated tables of `name` + `url`, other `clanker serve`
  instances this one can notify and share chatrooms/board with. Optional `id`
  is the mesh allowlist key (PRD 0011). Outbound only: a peer URL is
  something this process connects to, never a port it opens, so nothing
  here is exposed by binding `serve` more widely.
- **`[chatrooms]`**: `on`, `rooms` (default subscriptions), `max_history`
  (default `500`; `0` is refused at load, since it keeps no history).
- **`[memory]`**: RAG backend. One key at the top level, `backend`
  (`hybrid`/`vector`/`keyword`), and the retrieval cut-offs under
  `[memory.vector]`. Chunk size, chunk overlap and the embedder are inputs to
  the `memory` tool call, not config: the harness passes only `backend`,
  `vector.top_k` and `vector.threshold` (`src/cli.zig`).

  | Key | Default |
  | --- | --- |
  | `backend` | `"hybrid"` |
  | `vector.top_k` | `5` |
  | `vector.threshold` | `0.35` |

  ```toml
  [memory]
  backend = "hybrid"

  [memory.vector]
  top_k = 5
  threshold = 0.35
  ```
- **`[web]`**: `allow`: hostnames the research tools (`web_fetch`,
  `web_search`) may reach, added to their sandbox `network_allow` at load. A
  research site is a config edit, not a manifest edit. Entries may use `*` and
  `?` globs, and a bare `"*"` allows any host.
- **`[ttsr]`**: turn-time self-repair: watch the stream for a pattern and
  inject a correction instead of letting the turn fail on a known-shaped
  mistake. `max_retries_per_turn`, `buffer_bytes`, and repeated
  `[[ttsr.rules]]` tables of `name` / `pattern` / `inject` / `max_fires`. No
  rules by default, which leaves the whole thing inert.
- **`[improve]`**: self-improvement loop gates: `capability_gate`,
  `inert_gate`, `plan_phase`, `backlog` (seed the plan phase from open bug
  reports, PRD known issues/unchecked items and planned ROADMAP entries,
  scored in that order, before asking the model for ideas),
  `max_consecutive_test_only`, `eval_provider`, `max_cache_bytes`,
  `arena_advisory`, `max_context_bytes` (0 or absent sizes the context from
  the model's own window; a fixed number overrides that, so a stale one quietly
  keeps a 1M-window model on a 64 KiB diet), `max_context_requests` (how many
  times one run's model may ask to see files it was not shown instead of
  proposing a patch; each request costs a call that produces no patch, 0
  disables it), and more. See `src/config.zig` `Improve` and `AGENTS.md`.
- **`[tui]`**: REPL appearance. Only the mascot lives here so far; the colour
  theme is still `CLANKER_THEME` plus the session-scoped `/theme`, because
  moving it would change behaviour rather than just add a key.

  `mascot` is an opt-in easter egg: a small robot animated from an eleven-frame
  run cycle. The renderer is chosen from the terminal's own answer to a
  capability query (kitty graphics first, then sixel, then unicode
  half-blocks), and never from `$TERM` or a terminal name, because ssh and
  multiplexers change what reaches the process. There is no key to force one:
  a terminal that claims a protocol it cannot do would leave the mascot
  invisible.

  | Key | Default | Values |
  | --- | --- | --- |
  | `mascot` | `"off"` | `off`, `type`, `loop`, `place`, `input` |
  | `mascot_size` | `""` (= per mode) | `mini`, `xsmall`, `small`, `medium`, `large` |
  | `mascot_facing` | `""` (= per mode) | `default`, `inverted` |
  | `mascot_speed` | unset (= `5`) | Integer `0` through `10`; `0` never moves, `10` is fastest |

  The modes differ in where the robot lives and what moves it:

  - `type`: position tracks the composer, one column per byte typed. Stands
    still between keystrokes, and mirrors horizontally while you backspace.
  - `loop`: runs across the width, off the right edge, back in from the left,
    ignoring what you are doing.
  - `place`: runs on the spot, bottom right above the box, facing left by
    default.
  - `input`: runs on the spot *inside* the box, at its bottom right. At its
    default size the box keeps the three rows it has with no mascot at all; a
    larger size grows it. Either way the text field is narrowed by the robot's
    width, so a long line can never run underneath it. The only mode that costs
    no transcript rows.

  `mascot_size` picks a 6x1, 7x2, 8x4, 10x5 or 21x10 cell grid, needing a
  terminal of at least 8x9, 9x10, 10x12, 12x13 or 23x18 respectively; below
  that the mascot is skipped rather than clipped.

  Unset means "per mode", not "medium": `input` defaults to `mini`, the one
  size that fits the ordinary composer, and every other mode defaults to
  `medium`, where the rows come out of the transcript and shrinking the robot
  buys nothing. Below `small` the robot is a silhouette and its eye: the
  generator drops its emptiness threshold and leans harder on the eye to keep
  even that (`src/tui/mascot/gen_frames.py`).

  `mascot_facing` applies in every mode: `inverted` mirrors whatever the
  mode's natural orientation is, so it flips `type`'s travel, reverses `loop`,
  and faces `place` and `input` the other way.

  `mascot_speed` is an integer setting: write an unquoted value from `0`
  through `10`. Unset is the regular pace (`5`); `0` freezes movement, and
  `10` is the fastest. `--mascot-speed <0..10>` overrides it for one REPL
  session.

  `--mascot[=<mode>]`, `--mascot-size`, `--mascot-facing`, and
  `--mascot-speed` override these settings for one session; a bare `--mascot`
  means `loop`. An invalid command-line value, or an unparseable `mascot`,
  `mascot_size`, or `mascot_facing` from config, is reported on the transcript
  and falls back rather than refusing to start the REPL; only an out-of-range
  `mascot_speed` in config is rejected while loading the configuration.

  ```toml
  [tui]
  mascot = "input"
  mascot_size = "small"
  mascot_speed = 6
  ```
- **`[mcp_servers.<name>]`**: external MCP servers, parsed and validated at
  load and manageable from the web UI; the client bridge that actually
  connects to them is gated behind `modules.mcp_client` (off by default).
  `transport` is `"stdio"` (spawn `command`, with optional `args`/`env`/`cwd`)
  or `"http"` (streamable HTTP at `url`, with optional `headers`);
  `tool_call_timeout_ms` defaults to `60000`. `env` entries are
  `"NAME=value"` strings and `headers` entries `"Name: value"`; the value
  half carries a token, so the whole-file `config` dump (and
  `ck_harness_config`) redacts those values while keeping the names.
- **`[notify]`**: peer notifications from the improve loop: `on` (default
  `true`) and `topic` (default `"clanker"`). When a proposal is promoted, the
  engine sends a `notify` message with this topic to every `[[peers]]` entry
  via the sandboxed `peers` tool; each reachable peer records it in its own
  `state/notifications.jsonl` through `POST /api/notify`.

## `presets/<name>.toml`

Not part of `config.toml`: a preset is its own file, so several can exist and
`--preset <name>` (or `/preset <name>`) picks one. `clanker preset new <name>`
scaffolds it, `clanker preset show <name>` prints it. A preset filters the
already-loaded tool registry, so it costs no rebuild.

| Key | Type | Default | Meaning |
|---|---|---|---|
| `description` | string | `""` | one line, shown by `clanker preset list` |
| `system_prompt_append` | string | `""` | appended after clanker's own system prompt, never replacing it |
| `tools_allow` | array of glob | `[]` | empty means every tool; non-empty hides everything it does not name |
| `tools_deny` | array of glob | `[]` | applied first, so a name in both lists is denied |
| `default_provider` | string | `""` | parsed, **not applied** (warns at load); use `--provider` |
| `default_model` | string | `""` | parsed, **not applied** (warns at load); use `--model` |

`tools_allow` and `tools_deny` are glob patterns over tool names matched
against the whole name (`edit_file`, `kanban_*`), not the manifest's unrelated
`tool_allow` field. A preset that cannot be read is refused rather than
dropped: running the turn unfiltered would widen a read-only preset to every
tool without a word.

An unknown key is ignored, as in `config.toml`, but it is named in a startup
warning. That matters most for the deny list, whose whole job is to be
complete: a `tools_dny` typo loads a preset that denies nothing and warns
instead. A field of the wrong type fails the load (`PresetSchema`) rather than
reading as absent, and broken TOML fails as `PresetSyntax`.

```toml
description = "Research-only: file reads and web search, no writes"
system_prompt_append = "You are in research-only preset: read and search freely."
tools_allow = []
tools_deny = ["edit_file", "patch_apply", "exec", "kanban_*"]
```

## Minimal working config

The smallest useful `config.toml`: one keyless local model.

```toml
default_provider = "ollama"

[providers.ollama]
kind = "openai_compat"
base_url = "http://127.0.0.1:11434/v1"
default_model = "qwen3.5"

[models."ollama/qwen3.5"]
provider = "ollama"
context_window = 32768
```

Add a hosted provider by giving it an `api_key_env` and putting the key in
`.env`:

```toml
# config.local.toml
default_provider = "deepseek"

[providers.deepseek]
kind = "openai_compat"
base_url = "https://api.deepseek.com"
api_key_env = "DEEPSEEK_API_KEY"
default_model = "deepseek-v4-pro"

[models."deepseek/deepseek-v4-pro"]
provider = "deepseek"
context_window = 1000000
max_tokens = 16384
```

```bash
# .env
DEEPSEEK_API_KEY=sk-...
```

Then `clanker providers check` confirms it answers, and `clanker "hello"` runs
against it.

## Environment variables

Every `CLANKER_*` variable the binaries read, in one place. Precedence is
uniform: a flag beats the environment, the environment beats the file
(`config.toml`, then `config.local.toml` over it, then a `--profile`
overlay). A real variable always beats the same name in the `.env` file
`CLANKER_ENV_FILE` names. The per-tool keys (`BRAVE_SEARCH_KEY` and the
rest) are listed in the README's Environment variables section; this table
is the process's own overrides.

| Variable | Default | Meaning |
|---|---|---|
| `CLANKER_ENV_FILE` | `./.env` | File `dotenv.load` reads (gated by `modules.dotenv`). Empty is skipped. |
| `CLANKER_LOG_LEVEL` | `info` | `debug` \| `info` \| `warn` \| `error`. `--quiet`/`--verbose` still win. |
| `CLANKER_HOST` | `[serve].host`, else `127.0.0.1` | Bind interface for `clanker serve` and `clanker-proxy`. An IP literal only; a non-bind value warns and is ignored, keeping the layer below. |
| `CLANKER_WEBUI_PORT` | `[serve].webui_port`, else `17921` | Web UI port for `clanker serve`. Not a usable port number warns and is ignored. |
| `CLANKER_PROXY_PORT` | `[serve].proxy_port`, else `17922` (`clanker-proxy`) | Dedicated proxy port; setting it also enables the proxy surface. Same warn-and-ignore rule. |
| `CLANKER_PROXY_TOKEN` | unset | Token `[serve].proxy_token_env` names, when configured. Present-but-empty means no token. |
| `CLANKER_THEME` | unset | REPL/`clanker run` palette; `clanker repl --theme` overrides it. |
| `CLANKER_DEBUG_BODY` | unset | Any value logs provider name and request byte count per LLM call. Metadata only, never body content. |
| `CLANKER_BACKUP_OFFSITE_DEST` | unset | rsync destination for `backup-state.sh`, outside the store's volume. Read by the script and `clanker doctor`, not by the server. |
| `CLANKER_BACKUP_RETENTION_DAYS` | `30` | Days `backup-state.sh` keeps snapshots; `0`/unparseable keeps all and warns. |

Provider credentials are not `CLANKER_*`: each `[providers.<name>]` names
its own variable via `api_key_env` (see `.env.example` for the shipped
keys), and a name no shell can export is refused at load.
