# Contributing to LLM Proxy

Developer reference for understanding, modifying, and testing the proxy internals.

## Development Setup

### Local

```bash
cp config/config.yaml.example config/config.yaml   # then edit with real keys and a real auth token
bundle install
bundle exec puma -C puma.rb          # listens on :4567
```

### Docker

```bash
cp config/config.yaml.example config/config.yaml   # then edit with real keys and a real auth token
docker compose up -d                 # listens on :9234
```

Under `RACK_ENV=production` (the Puma default) the proxy refuses to boot with a missing, placeholder, or shorter than 16-character `auth.token`. The compose file defaults to `RACK_ENV=development` so local runs work with the example placeholder; set `RACK_ENV=production` for exposed deployments.

Config is mounted from host (`./config:/app/config` — mounted as a directory, not a single file, to avoid inode breakage when editors do atomic writes on Linux) so edits apply without rebuild. To rebuild after code changes:

```bash
docker compose up -d --build
```

## Key Files

| File | Role |
|---|---|
| `proxy.rb` | Sinatra app: routes, config loading, before/after hooks, auth |
| `provider_selector.rb` | Per-model provider scorer with TTFT/TPS ranking, hysteresis, circuit breaker |
| `lib/streaming.rb` | SSE chunk parser, `TimerTracker` class, token counting, TPS computation |
| `lib/http_support.rb` | HTTP connection pooling, request building, retry logic, quota detection, graceful shutdown |
| `lib/request_handler.rb` | Sinatra helper: `with_auto_select`, `try_stream`, `try_single_request`, deadline enforcement |
| `lib/request_helpers.rb` | Sinatra helpers: `parse_request`, `json_error`, bearer-token auth, development origin guard |
| `lib/key_rotator.rb` | Per-provider multi-API-key rotation and per-key rate-limit pause |
| `lib/routes/*.rb` | Sinatra route modules: `completions` (chat, completions, responses, embeddings) and `admin` (health, health detail, metrics, models) |
| `lib/config_validator.rb` | Config validation (errors abort on boot, return errors on reload) |
| `lib/config_store.rb` | Thread-safe mutable config store — replaces frozen constants, supports hot-reload |
| `lib/config_watcher.rb` | Polls config content hash + SIGUSR1 handler, triggers `ConfigStore.reload!` |
| `lib/probe_manager.rb` | Background probe logic |
| `lib/metrics.rb` | Lightweight Prometheus-compatible counters/histograms |
| `lib/state_persistence.rb` | Atomic persistence of selector state to `data/provider_state.json` |
| `lib/tps_reporter.rb` | Periodic per-model TPS reports over active providers |
| `config/config.yaml.example` | Template config — reference for all valid keys |
| `config.ru` | Rack entrypoint |
| `puma.rb` | Puma config (threads 1–16, single worker, I/O-bound tuned) |

## Architecture Internals

### Core components

- `proxy.rb` — Sinatra app handling routing, retry logic, streaming, chunk parsing, metrics tracking.
- `provider_selector.rb` — per-model scorer. Maintains rolling samples (TTFT + TPS), prunes older than `sample_window` (default 180s). When `probing_enabled` is true: after every `probe_interval` requests, sends a test prompt to non-active providers, scores all, switches if a better provider exceeds current by hysteresis (`10%`). At graceful shutdown the active provider is written back to `config.yaml` as `primary: true` (preserving the file's permissions); nothing is written at switch time.
- `ChunkResult` struct — fast string-match parsing of SSE chunks. No `JSON.parse` except for `usage` blocks. When tracking is off, parsing is skipped entirely.

### Request lifecycle

- **Non-streaming is the default** — `stream: true` must be explicit in the request body. Omitted or false `stream` values return one complete JSON response.
- **Provider auto-selection** happens per-request via `ProviderSelector#ordered_providers`. Active provider is first; others follow config order when `auto_switch` is false (the default) or are sorted by score when `auto_switch` is true. Circuit-broken and quota-paused providers are skipped.
- **Circuit breaker** — 3 consecutive failures opens a provider's circuit for 60s. Success resets it. Client disconnects and client-shape 4xx do not count.
- **Quota pause** — 429, 402, and quota-pattern 403 pause the provider until its stated reset time (or `quota_pause_default_seconds`) and fall through to the next provider.
- **`ProviderSelector` mutates `config.yaml`** — at graceful shutdown the active provider is persisted as `primary: true`; nothing is written at switch time. This is by design, not a side effect to "fix".
- **Pre-warm** runs at boot: `HTTPSupport.prewarm_connections!` opens and keeps HTTP connections alive.
- **Graceful shutdown** registered via `HTTPSupport.setup_graceful_shutdown!` — cleans connection pools on SIGINT/SIGTERM, stops background threads and saves selector state.
- **Origin guard** — in unauthenticated development mode, requests whose raw `Host` is not `localhost`, `*.localhost`, an IP literal, or in `server.allowed_hosts` are rejected (403) on every path including `/health`, and browser `Origin` headers must match that host; cross-origin browser requests are rejected (403) so a local proxy can't be driven by arbitrary web pages or DNS rebinding.
- **State restore precedence** — saved selector state is overlaid after realigning with config only when the config's `primary` flag still matches the saved `config_primary` and the `auto_switch` mode still matches the saved `config_auto_switch`; an operator edit made while stopped wins, while an unchanged config recovers the saved `active_provider` after a crash.

### Chunk parsing

- **No JSON parse for chunk tracking** — `Streaming.parse_chunk` uses fast string matching (`include?`) on SSE data lines to detect thinking/content/usage. Only the `usage` block gets `JSON.parse`. When `tracking.enabled: false`, all chunk parsing is skipped entirely.

### Retry and fallback

- **EOF recovery** — two no-harm retries on `EOFError` (stale connection) that don't count against `max_attempts`.
- **Quota responses** — 429/402/quota-403 raise `QuotaExhaustedError` immediately; no retry on the same provider, it falls through to the next one and the provider is quota-paused.
- **Request deadline** — 600s overall limit across all fallback rounds. Backoff sleeps, including an upstream `Retry-After`, are bounded by the deadline.
- **Circular fallback rounds** (`max_rounds`, default 3) — each round re-evaluates the provider order and retries each provider `max_attempts` times with exponential backoff between rounds.
- **Provider-side auth failures surface as 502** — a last attempt that got 401/403 from a provider maps to 502 so the caller doesn't confuse it with its own bearer token being rejected. Streaming requests have already committed HTTP 200 SSE headers, so they receive the same failure summary as an in-band error event.

### Connection lifecycle

- `PoolEntry` tracks creation time and last-used time. Connections evicted after 300s age or 60s idle. Pool keys include the scheme so http and https endpoints on the same host:port never share a socket; https connections verify peer certificates explicitly.

### Observability

- **Prometheus metrics** at `/metrics` — request counts/durations, per-provider success/failure counters. Gated by `auth.metrics_token` when set, otherwise `auth.token`; public only when neither is configured.
- **Request IDs** — responses carry `X-Request-Id`, threaded through structured JSON logs.
- **Health** — `/health` is public; `/v1/health/detail` requires authentication and returns per-provider stats.


### Config hot-reload

- `ConfigWatcher` polls `config/config.yaml` content hash (and mtime) every 2s (configurable via `config_poll_interval`). Also supports `kill -USR1 <pid>` for manual reload. Invalid config on reload is skipped (keeps last good config, logs errors).
- `ConfigStore` replaces frozen constants — all config reads go through thread-safe accessors (`ConfigStore.providers`, `ConfigStore.model(name)`, `ConfigStore.selector(name)`, etc.). Selector state (circuit breaker, metrics) is preserved across reloads when provider lists (including resolved headers) match.
- `ConfigWatcher.expecting_write!` — `ProviderSelector` calls this before writing `config.yaml` so the watcher ignores its own write.

## Gotchas

- **`config/config.yaml` is gitignored and contains real API keys** — never read it into context or echo it.
- **`Gemfile.lock` is committed** — keep it in sync after Gemfile changes.
- **Config is parsed with `YAML.safe_load_file`** (`Symbol`, `Date`, `Time` permitted) — keep it safe; a non-mapping/empty config exits 78 at boot.
- **Auth strategy varies by provider** — most use `Authorization: Bearer`, but Anthropic uses `x-api-key`. See `HTTPSupport::AUTH_STRATEGIES`.
- **`PROTECTED_HEADERS`** (host, authorization, x-api-key, api-key) are stripped from incoming requests before forwarding upstream.
- **Docker binds port 9234**, not 4567.
- **`context_length` is optional** per model — only validated if present (must be positive integer).
- **Background probing** uses a fixed `PROBE_BODY` ("Write a brief paragraph about the weather", max_tokens: 100) and skips providers already being probed or that are quota-paused or circuit-broken.
- **Incoming auth** is required in production via `auth.token` (optional in development); clients send `Authorization: Bearer <token>`. `/health` stays public.
- **`accumulated` string** is nil'd after usage data found OR after exceeding 512KB — always nil-check before use.
- **Rewriting config preserves permissions** — `persist_active_provider` copies the existing file mode to the temp file (falling back to 0600).
- **Never log or touch a mutex inside `Signal.trap`** — traps only flip flags; threads do the work.

## Testing

Minitest — no RSpec. Run a single file:

```bash
bundle exec ruby -I. test/test_provider_selector.rb
```

Or all:

```bash
bundle exec ruby -I. test/run_all.rb
```

Lint with standardrb:

```bash
bundle exec standardrb
```

CI (`.github/workflows/ci.yml`) runs standardrb, the full test suite, and a Docker build + smoke test (asserts unauthenticated `/v1/models` returns 401 and authenticated `/v1/models` + `/metrics` return 200). Run `bundle exec standardrb --fix` before pushing.

**Always start the containers and perform integration tests after making changes** — unit tests alone are not sufficient. Rebuild and restart Docker, then hit the proxy endpoints to verify it works:

```bash
docker compose up -d --build
sleep 3
# Verify health endpoint
curl -sf http://localhost:9234/health | python3 -m json.tool
# Verify models endpoint (replace <auth-token> with auth.token from config/config.yaml)
curl -sf -H "Authorization: Bearer <auth-token>" http://localhost:9234/v1/models | python3 -m json.tool
```
