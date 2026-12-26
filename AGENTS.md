# AGENTS.md — LLM Proxy

Ruby (Sinatra + Puma) multi-provider LLM proxy. OpenAI-compatible API at `/v1/`.

## Start / Dev

```bash
cp config/config.yaml.example config/config.yaml   # then edit with real keys and a real auth token
bundle install
bundle exec puma -C puma.rb          # listens on :4567
docker compose up -d                 # listens on :9234 (set RACK_ENV=production for exposed deployments)
```

## Test

Minitest — no RSpec. Run a single file:

```bash
bundle exec ruby -I. test/test_provider_selector.rb
```

Or all:

```bash
export PATH=~/.local/share/mise/installs/ruby/4.0.5/bin:$PATH   # mise-managed Ruby 4.0.5
bundle exec ruby -I. test/run_all.rb
```

No typechecker (Ruby).

CI (`.github/workflows/ci.yml`) runs on PRs to `main` and pushes to `main`/`refactoring`: `bundle exec standardrb`, `bundle exec ruby -I. test/run_all.rb`, and a Docker build + smoke test that asserts unauthenticated `/v1/models` returns 401 and authenticated `/v1/models` + `/metrics` return 200. Run `bundle exec standardrb --fix` before pushing — lint failures fail CI.

**ALWAYS start the containers and perform integration tests after making changes** — unit tests alone are not sufficient. Rebuild and restart Docker, then hit the proxy endpoints to verify it works:

```bash
docker compose up -d --build
sleep 3
# Verify health endpoint
curl -sf http://localhost:9234/health | python3 -m json.tool
# Verify models endpoint (replace <auth-token> with auth.token from config/config.yaml)
curl -sf -H "Authorization: Bearer <auth-token>" http://localhost:9234/v1/models | python3 -m json.tool
```

## Key files

| File | Role |
|---|---|
| `proxy.rb` | Sinatra app: routes, config loading, before/after hooks, auth |
| `provider_selector.rb` | Per-model provider scorer with TTFT/TPS ranking, hysteresis, circuit breaker, quota pause |
| `lib/streaming.rb` | SSE chunk parser, `TimerTracker` class, token counting, TPS computation |
| `lib/http_support.rb` | HTTP connection pooling (`PoolEntry` with age/idle tracking), retry logic, quota detection, graceful shutdown |
| `lib/key_rotator.rb` | Per-provider multi-API-key rotation (`KeyRotator.for`): first-available-in-order selection, per-key rate-limit pause |
| `lib/request_handler.rb` | Sinatra helper: `with_auto_select`, `try_stream`, `try_single_request`, deadline enforcement |
| `lib/request_helpers.rb` | Sinatra helpers: `parse_request`, `json_error`, bearer-token auth, development origin guard |
| `lib/config_validator.rb` | Config validation (errors abort on boot, return errors on reload) |
| `lib/config_store.rb` | Thread-safe mutable config store — replaces frozen constants, supports hot-reload |
| `lib/config_watcher.rb` | Polls config content hash + SIGUSR1 handler, triggers `ConfigStore.reload!` |
| `lib/probe_manager.rb` | Background probe logic |
| `lib/metrics.rb` | Lightweight Prometheus-compatible counters/histograms |
| `lib/routes/*.rb` | Sinatra route modules: `completions` (chat, completions, responses, embeddings) and `admin` (health, health detail, metrics, models) |
| `lib/tps_reporter.rb` | Periodic per-model TPS reports over active providers |
| `lib/state_persistence.rb` | Atomic persistence of selector state to `data/provider_state.json` |
| `config/config.yaml.example` | Template config — reference for all valid keys |
| `config.ru` | Rack entrypoint |
| `puma.rb` | Puma config (threads 1–16, single worker, I/O-bound tuned, WRITE_TIMEOUT override) |

## Architecture notes

- **Non-streaming is the default** — `stream: true` must be explicit in the request body. Omitted or false `stream` values return one complete JSON response.
- **Responses API mode** — `POST /v1/responses` mirrors the OpenAI Responses API and is available for every configured model, no opt-in. Requests and SSE events are forwarded to upstream `/responses` verbatim — only `model` and `stream` are rewritten, never translated to/from chat format. `stream_options.include_usage` is never sent in Responses mode; usage arrives in the terminal `response.completed` event under its `response` field (or top-level — some providers diverge), which chunk parsing extracts for metrics. A Responses stream that ends without any `output_item.done`/`output_text.delta`/`reasoning_text.delta` events gets a synthetic `response.failed` (or `response.not_found`) event with `code: upstream_stopped` injected before `data: [DONE]`, so clients fail fast instead of hanging. Providers that do not serve `/responses` answer with their own upstream error, which the fallback loop surfaces. With `tracking.enabled`, content deltas and usage from Responses streams feed the same metrics as chat completions; reasoning deltas are only tracked with `RESPONSES_ENABLE_THINKING_TRACKING=1` (also the only condition that enables the TTFT gate in Responses mode).
- **Provider auto-selection** happens per-request via `ProviderSelector#ordered_providers`. Active provider is first; others follow config order (when `auto_switch: false`) or are sorted by score (when `auto_switch: true`). Circuit-broken and quota-paused providers are skipped.
- **Custom per-provider headers** — `headers:` under a provider (or under a model's provider entry) is merged into every upstream request to that provider; model-level entries override provider-level ones. `PROTECTED_HEADERS` (auth/host) are stripped so a misconfigured header can't override the auth strategy.
- **Multiple API keys per provider** — `api_keys:` (ordered list) is the multi-key alternative to `api_key:` for one account with several subscriptions. `KeyRotator` (`lib/key_rotator.rb`) sends the first non-rate-limited key in order and, on a quota/rate-limit error within a request, pauses that key and rotates to the next one instead of failing over to another provider. Only when every key is exhausted does the provider quota-pause (resume time = soonest key reset) and fall through to the next provider. The rotator is shared per provider account across all models; per-key pause state is in-memory only and not persisted across restarts.
- **Circuit breaker** — 3 consecutive failures opens a provider's circuit for 60s. Success resets it. Client disconnects (`client_disconnect` failure reason) do NOT count toward the circuit breaker — the provider didn't fail, the client just went away. Client-shape 4xx (`client_error`, e.g. 400/404/422) don't count either — a bad client request must not evict a healthy provider. 401/403 (`auth_error`, provider refusing our credentials) DO count.
- **Quota pause** — 429, 402, and 403 (with quota body patterns like `insufficient_quota`, `billing limit`, `credit`, etc.) responses immediately pause the provider and fall through to the next one. The pause duration is extracted from `Retry-After`, `x-ratelimit-reset-requests/tokens` headers, or the response body. If none are available, `quota_pause_default_seconds` (default 60s) is used. Paused providers are skipped by requests and probes until the pause expires. `QuotaExhaustedError` is raised in `handle_upstream_error` and caught in `try_with_retries` which returns immediately (no retry on same provider). `with_auto_select` registers the pause via `selector.quota_pause!`. `quota_pause!` takes the `max` of the current and new `paused_until` so repeated requests can't extend a pause beyond the server-stated reset time.
- **`ProviderSelector` mutates `config/config.yaml`** — during graceful shutdown `persist_active_index` writes the active provider back to the file as `primary: true`. This is by design, not a side effect to "fix".
- **Pre-warm** runs at boot: `HTTPSupport.prewarm_connections!` opens and keeps HTTP connections alive.
- **Graceful shutdown** registered via `HTTPSupport.setup_graceful_shutdown!` — cleans connection pools on SIGINT/SIGTERM.
- **No JSON parse for chunk tracking** — `Streaming.parse_chunk` uses fast string matching (`include?`) on SSE data lines to detect thinking/content/usage. Only the `usage` block gets `JSON.parse`. When `tracking.enabled: false`, all chunk parsing is skipped entirely.
- **TPS accuracy** — per-request decode rates use `(tokens - 1) / elapsed` (first-to-last spans N-1 inter-token intervals) and require a measured generation window of at least `Streaming::MIN_TPS_DURATION` (0.1s); single-token responses report no TPS. Server-reported durations (`completion_time`, `generation-duration`, and the implied `tokens_per_second` window) pass `Streaming.trusted_server_window?`, which accepts a short window once completion tokens reach `MIN_ARRIVAL_TPS_TOKENS` (50); windows derived by subtraction (Fireworks processing-time and vLLM energy decode) must still clear 0.1s. Energy duration is total request time: a server TTFT is subtracted directly, an arrival TTFT never shrinks the decode window below the observed token span, and with no server TTFT, hidden reasoning reported in usage but not streamed and replies below 50 completion tokens use `completion / duration`. Provider scoring and periodic TPS use the time-weighted aggregate `sum(tokens) / sum(tokens/tps)` so short high-TPS bursts can't skew long-run throughput.
- **EOF recovery** — two no-harm retries on `EOFError` (stale connection) that don't count against `max_attempts`.
- **Stream error classification** — `try_stream` distinguishes client-side disconnects (`ClientDisconnected`, from `EPIPE`/`IOError`/`Puma::ConnectionError` when writing to the client) from upstream-side errors (`EOFError`/`IOError`/`ECONNRESET`/`Net::ReadTimeout` when reading from the provider). Upstream errors that occur after chunks have been forwarded are wrapped in `StreamPartiallySent` (not `ClientDisconnected`) so they're classified as `upstream_disconnect` in metrics and logs — not `client_disconnect`. Both prevent retries (the client has partial data), but only `upstream_disconnect` counts toward the circuit breaker. Client disconnects also break the provider loop immediately — no point trying the next provider since the client is gone.
- **429/402/403 quota responses** — no longer retry on the same provider. `QuotaExhaustedError` is raised immediately and the request falls through to the next provider. The provider is quota-paused until its stated reset time. `RateLimitedError` and its sleep-and-retry logic have been removed.
- **Request deadline** — 600s overall limit across all fallback rounds. Backoff sleeps, including an upstream `Retry-After`, are bounded by the deadline: `maybe_retry` and the inter-round backoff skip any sleep that would start after it (an upstream asking for a 1-hour retry can't pin a Puma thread).
- **Provider-side auth failures surface as 502** — `build_failure_summary` maps a last attempt with 401/403 to 502, so the caller doesn't mistake a proxy↔provider credential problem for its own bearer token being rejected. Streaming requests have already committed HTTP 200 SSE headers, so they receive the same failure summary as an in-band SSE error event. Metrics/`failure_reason` still classify the attempt as `auth_error` internally.
- **Circular fallback rounds** (`max_rounds`, default 3) — `with_auto_select` wraps the provider walk in an outer round loop. Each round re-evaluates `ordered_providers` (so circuit-broken and quota-paused providers are excluded) and re-walks the full list, retrying each provider `max_attempts` times via `try_with_retries`. Between rounds there is an exponential backoff delay (`backoff_base * 2^(round-1)` with jitter) — the "delay between groups of retries" for transient outages. With a single provider the loop becomes repeated retry groups with inter-round delay. The circuit breaker (3 failures, 60s cooldown) naturally caps `max_rounds`: a provider that fails every round opens its circuit and is excluded from subsequent rounds. When all providers are circuit-broken or quota-paused and no alternative exists, `ordered_providers` returns all providers (active first) as a last resort so single-provider models keep retrying across rounds instead of aborting.
- **Connection lifecycle** — `PoolEntry` tracks creation time and last-used time. Connections evicted after 300s age or 60s idle. Pool keys are `scheme://host:port` (`HTTPSupport.pool_key`) so an http and https endpoint on the same host:port never share a socket; `fresh_http` sets `OpenSSL::SSL::VERIFY_PEER` explicitly for https.
- **Request parsing** — `parse_request` rejects a non-object JSON body (array/string/null) with 400, breaks the 64KB read loop on an empty chunk, and reports limits in human-readable units. `parse_request`/`json_error`/auth live in `lib/request_helpers.rb` (unit-tested with a minimal Sinatra app in `test/test_request_helpers.rb`).
- **Origin guard in unauthenticated mode** — when `auth.token` is unset, the `before` hook calls `authorize_request!` → `reject_untrusted_browser_request!` on every path including `/health` and `/metrics`: the raw `Host` header must be `localhost`/`*.localhost`, an IP literal, or listed in `server.allowed_hosts` (blocks DNS rebinding); a browser `Origin`, when present, must match that raw Host hostname (not `X-Forwarded-Host`), and `null` or cross-origin origins get 403. Non-browser clients with an allowed Host send no `Origin`; same-host browser UIs are allowed. With `auth.token` set, every path except `/health` requires the bearer token (`/metrics` uses `auth.metrics_token` when set), and `/metrics` calls `metrics_token_required!` even when the before-hook skipped the main token.
- **State restore precedence** — `StatePersistence.restore!` realigns selectors with current config first, then overlays saved state only when the config's `primary` flag still matches the saved `config_primary` and the `auto_switch` mode still matches the saved `config_auto_switch`. An unchanged config recovers the saved `active_provider` after an ungraceful shutdown; an operator edit to `primary` or `auto_switch` made while stopped wins. `to_state` records the primary written at shutdown (`@written_primary_key`) so the saved `config_primary` matches the file, and `active_key` disambiguates duplicate provider names in the same model.
- **Header changes invalidate selector state** — `ConfigStore.provider_lists_match?` compares resolved `headers` in addition to provider/base_url/model/api_keys; changing a provider's headers in a hot-reload rebuilds the selector instead of serving stale headers.
- **Config write preserves permissions** — `ProviderSelector.persist_active_provider` stats the existing `config.yaml`, creates the temp file with the same mode (falling back to 0600), narrows a pre-existing temp file with `f.chmod` before writing, and deletes the temp file if the rename fails. Out-of-range (including negative) provider indexes are ignored.
- **Selector order cache is keyed on `auto_switch`** — `ordered_providers(auto_switch:)` rebuilds when the flag changes or a circuit/quota exclusion expires.
- **Prometheus metrics** at `/metrics` — request counts/durations, per-provider success/failure counters.
- **Config hot-reload** — `ConfigWatcher` polls config content hash every 2s (configurable via `config_poll_interval`). Also supports `kill -USR1 <pid>` for manual reload. Invalid config on reload is skipped (keeps last good config, logs errors). Config path is configurable via `CONFIG_FILE` env var (default: `config/config.yaml`).
- **`ConfigStore`** replaces frozen constants — all config reads go through thread-safe accessors (`ConfigStore.providers`, `ConfigStore.model(name)`, `ConfigStore.selector(name)`, etc.). Selector state (circuit breaker, metrics) is preserved across reloads when provider lists match.
- **Per-model overrides** — each model entry can set `probing_enabled`, `auto_switch`, `probe_interval`, and `ttft_timeout` to override the global `performance.*` / `timeouts.ttft` values. When omitted, falls back to global defaults. `ttft_timeout: false` (or blank) disables the TTFT gate for that model only. The resolved value lives on the model entry (`ConfigStore.ttft_timeout_for`); `try_stream` takes `model_name:` to look it up.
- **`ConfigWatcher.expecting_write!`** — `ProviderSelector` calls this before writing `config.yaml` so the watcher ignores its own write.
- **Docker mounts `config/` directory**, not the single file — avoids inode breakage when editors do atomic writes (write-to-temp → rename) on Linux.

## Gotchas

- **`config/config.yaml` is gitignored and contains real API keys** — never read it into context or echo it.
- **`Gemfile.lock` is committed** — keep it in sync (`bundle install` after Gemfile changes); CI runs `bundle exec standardrb` and the test suite.
- **Config is parsed with `YAML.safe_load_file`** (`Symbol`, `Date`, `Time` permitted) — keep it safe; a non-mapping/empty config exits 78 at boot.
- **Auth strategy varies by provider** — most use `Authorization: Bearer`, but Anthropic uses `x-api-key`. See `HTTPSupport::AUTH_STRATEGIES`.
- **`PROTECTED_HEADERS`** (host, authorization, x-api-key, api-key) are stripped from incoming requests before forwarding upstream.
- **Docker binds port 9234**, not 4567.
- **`context_length` is optional** per model — only validated if present (must be positive integer).
- **Background probing** uses a fixed `PROBE_BODY` ("Write a brief paragraph about the weather", max_tokens: 100) and skips providers already being probed or that are quota-paused or circuit-broken.
- **Incoming auth** optional via `auth.token` in config — clients must send `Authorization: Bearer <token>`.
- **`accumulated` string** is nil'd after usage data found OR after exceeding 512KB — always nil-check before use.
- **`quota_pause_default_seconds`** (default 60s) — used when a quota error doesn't include a `Retry-After`, `x-ratelimit-reset-*`, or body reset time. Configurable via `performance.quota_pause_default_seconds`.
- **Probe quota detection** — `probe_provider` parses error strings from `Streaming.stream_response` and registers quota pauses via `HTTPSupport.quota_exhausted?` and `HTTPSupport.extract_reset_time_from_error`. These are string-based alternatives to the response-object methods used in the main request path.
- **`probing_enabled: false` disables auto_switch** — per-model `auto_switch` is forced false when `probing_enabled` is false, matching the global behaviour.
- **Probes always hit `chat/completions`** — `with_auto_select` hardcodes `"chat/completions"` as the probe path regardless of request format. A provider that serves only `/responses` cannot be probed/auto-switched by measurement; its probes fail and the circuit breaker applies. No code handles this.
- **`parse_chunk` gating strings** — the SSE gate checks the quoted substring `'"response.'` **or** the `event: response.` line prefix (event-line semantics; real providers like Zhipu send types on `event:` lines solely). Never "simplify" the event strings to `type=response.…`-style forms: Responses event detection and the synthetic-error ordering logic both depend on the exact quoted type values. Usage detection must accept both nested (`response.usage`) and top-level (`usage`) placement. `response.output_text.done` and `response.reasoning_text.done` also count as deltas (some providers emit done-without-delta for the final flush). Container events (`response.created`, `response.output_item.added`, etc.) are recognized so their embedded `content`/`text` fields don't get misread as output tokens by the flat-line heuristics.
- **`parse_chunk` requires whole JSON payload lines** — providers that split a single SSE event across network chunks evade per-chunk parsing. The accumulated-buffer fallback (`Streaming.parse_chunk(accumulated)`, only when tracking is enabled) re-parses the concatenated tail at stream end, and response-mode latch flags additionally re-parse it regardless of tracking. If terminal state (usage, `is_responses`) depends on a parse that only completed in the buffer, the flags must harvest from that fallback — see how `try_stream` recovers `is_responses` from `tail_cr`.
- **Host authorization is disabled intentionally** (`set :host_authorization, {permitted_hosts: []}`) so the proxy works behind reverse proxies, Tailscale and custom DNS; auth is enforced by `auth.token`, and the development-mode origin guard covers the unauthenticated case.
- **Puma's `WRITE_TIMEOUT` is monkey-patched to 300s** — Puma's default 10s write timeout (`Puma::Const::WRITE_TIMEOUT`) kills long-lived streaming connections with "Socket timeout writing data". `puma.rb` re-registers the constant via `remove_const`/`const_set` (so no redefinition warning) + `persistent_timeout 300`.
- **Never touch loggers or mutexes from a `Signal.trap` handler** — the shutdown trap only flips `@shutting_down` and spawns a thread; the "Shutting down gracefully..." log line and all drain/persist work happen inside that thread (Logger's mutex raises `ThreadError` in trap context).
- **Graceful shutdown stops `ConfigWatcher` and `TpsReporter`** and saves `StatePersistence`; `persist_active_index` runs for every selector re-read at exit time.
- **The SIGUSR1 handler must stay trap-safe** — the trap block only sets a plain flag (`@usr1_requested`); the watcher thread picks it up inside `sleep_interruptible`. `Mutex#synchronize` raises `ThreadError: can't be called from trap context`, so never touch `@lock` from a trap.
- **Sinatra `stream` blocks run lazily** — during response-body iteration, after the `after` filters. Streaming requests therefore defer request accounting (`finalize_request!`) to the stream block's `ensure`: that keeps `in_flight` covering the whole stream (the graceful-shutdown drain depends on it) and `request_duration_seconds` honest. Don't move that accounting back into `after`.

## Writing style for user-facing prose

Anything end users will read — GitHub release notes, CHANGELOG entries, README, error messages, the docs in `CONTRIBUTING.md` — uses a changelog voice, not a working-notes voice. Match the existing v1.2.3 release notes as the template.

- **Third person about the proxy, not first person about the work.** "The proxy now …" / "`X` is rejected at boot" — not "I added", "we changed", "you should now".
- **Lead with the user-visible behaviour change.** Short cause/effect after, only when it helps the reader act on the change. Don't open with the diagnosis.
- **Breaking changes lead with the operator action.** "Update Prometheus configs that reference the old name", "Ensure every provider has a non-empty `api_key`", "Set `user:` in compose if your host UID isn't 1000". Action first; explanation second.
- **No dev-process metadata.** Don't mention phases, commit counts, audit numbering, which tool surfaced a bug, or how work was batched. The reader doesn't care that something was "P0.4" or that "standardrb caught it".
- **No reader-direct framing.** Avoid "read these first", "for context", "as you'll see", "happy to …". These read like agent-to-maintainer chat, not a public artifact.
- **Section the notes** — `⚠️ Breaking changes`, `What's Fixed`, `What's New`, then `Code organisation` / `Tooling` / `Tests` for the contributor-facing tail. Skip empty sections. GitHub release notes never include a `Tests` section.

Internal artifacts — commit messages, plan files, conversations — are exempt and may stay in working-notes voice.
