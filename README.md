<div align="center">

<img src="assets/banner.svg" alt="LLM Proxy — route every LLM request to the fastest provider, fall back automatically" width="100%">

**One OpenAI-compatible endpoint for every LLM provider you use.**
The proxy measures who is fastest *right now*, routes there, and falls back automatically when a provider breaks.

[![Release](https://img.shields.io/github/v/release/vitobotta/llm-proxy?label=release)](https://github.com/vitobotta/llm-proxy/releases)
[![Ruby](https://img.shields.io/badge/Ruby-4.0-e95420?logo=ruby&logoColor=white)](https://www.ruby-lang.org/)
[![Docker ready](https://img.shields.io/badge/docker-ready-2496ed?logo=docker&logoColor=white)](#-quick-start)
[![OpenAI-compatible](https://img.shields.io/badge/OpenAI-compatible-74aa9c?logo=openai&logoColor=white)](#-endpoints)

</div>

---

## 🤔 Why LLM Proxy?

Open-source models have changed the game — powerful LLMs are now available from dozens of providers at a fraction of the cost of closed-model APIs. But there's a catch: most of these providers are smaller companies. None of them offer the uptime or consistent inference speeds of the big incumbents. One goes down for maintenance, another starts rate-limiting at peak hours, a third is fast today but crawling tomorrow.

The cost isn't the problem — these providers are cheap. The problem is **orchestration**: how do you use several of them together so that downtime on one doesn't take down your app? How do you know which one is fastest *right now*?

LLM Proxy automates this. You list multiple providers for each model, and the proxy routes your requests to whichever one is performing best at that moment. If a provider goes down, it falls back to the next one — transparently, so your app keeps working. In most cases you won't notice individual provider outages unless *all* your configured providers for a model happen to be down at the same time.

## ⚙️ How It Works

```mermaid
flowchart LR
    C([Client]) -->|"OpenAI-compatible request"| P["LLM Proxy<br/>(Sinatra)"]
    P --> S{"ProviderSelector<br/>scores · probes ·<br/>circuit breakers"}
    S -->|"best TTFT / TPS"| A[Provider A]
    S --> B[Provider B]
    S --> D[Provider C]
    A -.->|"fail · quota"| B
    B -.->|"fail · quota"| D
```

Every incoming request follows this path:

1. **Route** — the proxy matches the requested model name to your config
2. **Select** — `ProviderSelector` picks the best provider: the active primary, or the highest-scoring alternative if the primary's circuit breaker is open or quota-paused
3. **Forward** — the request is sent to the chosen provider; the response returns either as one complete JSON document or as a real-time server-sent event (SSE) stream when `stream: true` is set
4. **Measure** — TTFT, token counts, and tokens-per-second are recorded per-request
5. **Auto-switch** — a background probe periodically compares providers on real TTFT/TPS data; if a non-primary provider consistently outperforms the active one, the proxy switches and persists the change to your config
6. **Fallback** — if the chosen provider fails, the proxy retries it up to `max_attempts` times, then falls through to the next provider. After all providers in a round fail, the proxy starts a new round (up to `max_rounds`) with a backoff delay between rounds, re-walking the provider list. Circuit-broken and quota-paused providers are excluded from subsequent rounds.

## ✨ Key Capabilities

### 🧭 Smart Routing

- Scores providers by real **TTFT** (time to first token) and **TPS** (tokens per second) — not guesswork
- **Auto-switches** to the fastest provider after background probes compare performance
- **Circuit breaker** opens after 3 consecutive failures on a provider (60s cooldown), so bad providers are skipped until they recover
- **Quota pause** — 429, 402, and quota-flavoured 403 responses pause the provider until its stated reset time (`Retry-After`, `x-ratelimit-reset-*`, JSON reset fields, or durations parsed from the message). While paused, requests fall through to the next provider

### 🛡️ Resilience

- **Exponential backoff** retry — configurable max attempts with `2^n` second delays, plus circular fallback rounds (`max_rounds`) that re-walk the provider list with inter-round backoff until success or circuits open
- **Stale-connection recovery** — `EOFError` from idle connections gets 2 free retries that don't count against your attempt limit
- **Quota-aware fallback** — quota responses immediately fall through to the next provider instead of retrying the same one
- **Request deadline** — 600s overall limit across all fallback rounds, so a cascade of slow providers can't hang your request forever

### ⚡ Performance

- **HTTP connection pool** — connections are pooled per `scheme://host:port` with 300s max-age and 60s max-idle eviction, eliminating TLS handshake overhead on subsequent requests
- **Boot-time pre-warm** — background connections opened to all providers at startup, so the first real request skips the TCP/TLS handshake
- **Lock-free config reads** — config snapshot is swapped atomically; request-path accessors take no mutex
- **Zero-overhead passthrough** — set `tracking.enabled: false` to skip all chunk parsing; raw bytes pass straight through with negligible CPU cost
- **Bounded probe cost** — `performance.probe_max_per_minute` caps probe launches across all models with a sliding 60-second window

### 📊 Observability

- **Per-request streaming stats** — TTFT, content/thinking token counts, and tokens-per-second logged for every streaming response
- **Periodic TPS logging** — rolling per-provider TPS summary every 5s (time-weighted aggregate, p50/p90)
- **Prometheus `/metrics`** — request counts/durations, per-provider success/failure counters with a `reason` label, and a per-provider `upstream_ttft_seconds` histogram
- **Structured JSON logs** — set `logging.format: json` to emit one JSON record per log line with `request_id` threaded through helper calls
- **Request IDs** — responses produced by the request pipeline carry an `X-Request-Id` header; include it when reporting an issue
- **Per-provider detail endpoint** — `GET /v1/health/detail` returns per-model provider stats including active provider, TTFT/TPS metrics, quota pause state, and circuit breaker status

### 🔧 Operations

- **Config hot-reload** — edit `config.yaml` and the proxy picks up changes within seconds (polls every 2s); or send `kill -USR1 <pid>` for an instant reload
- **Docker with live config** — mount `config/` from the host; edits apply without rebuild or restart
- **Health check** — `GET /health` returns `{"status":"ok"}` for load balancers and monitors
- **Incoming auth** — `auth.token` is required in production (the proxy refuses to boot without it, or with a placeholder or shorter than 16-character token) and optional in development

## 🎯 Use Cases

**Multi-provider redundancy** — The same open-source model is available via 3 providers. One goes down for maintenance? The proxy falls back to the next. Your app never notices.

**Speed optimisation** — Provider A is fast right now but slows at peak hours. The proxy measures real performance and auto-switches to Provider B when it's faster.

**Zero-downtime migration** — Adding a new provider? Add it to config — the proxy hot-reloads. Removing one? Delete it. No restart needed.

**Single endpoint for all models** — Front all your LLM calls through one URL. Swap providers, add models, change routing — all without touching client code.

## 🚀 Quick Start

### Local

```bash
bundle install
cp config/config.yaml.example config/config.yaml    # then edit with real keys and a real auth token
bundle exec puma -C puma.rb
```

Exposes `http://localhost:4567`.

The example config ships with a placeholder `auth.token` for local development; replace it with a real secret (`openssl rand -hex 32`). `puma.rb` defaults `RACK_ENV` to production, which refuses to start with a missing, placeholder, or shorter than 16-character `auth.token`; run `RACK_ENV=development bundle exec puma -C puma.rb` to boot with the placeholder (the compose default is development).

### Docker Compose

```bash
cp config/config.yaml.example config/config.yaml     # then edit with real keys and a real auth token
docker compose up -d
```

Exposes `http://localhost:9234` (shows `(healthy)` in `docker compose ps` once ready).

Config is mounted from host (`./config/:/app/config/`) so edits apply without rebuild. To rebuild after code changes:

```bash
docker compose up -d --build
```

## 📮 Usage

```bash
# Replace <auth-token> with the auth.token value from config.yaml
curl http://localhost:9234/v1/chat/completions \
  -H "Content-Type: application/json" \
  -H "Authorization: Bearer <auth-token>" \
  -d '{
    "model": "glm-5",
    "messages": [{"role": "user", "content": "Hello!"}]
  }'
```

Set `"stream": true` in the body to receive server-sent events instead of one JSON document. `POST /v1/responses` serves the OpenAI Responses API with the same routing and fallback.

Upstream authentication uses each provider's configured `api_key`: a bearer credential via the `Authorization` header by default, or the `x-api-key` header for `anthropic`. Incoming `Authorization` is never forwarded upstream; `OpenAI-Organization` and `OpenAI-Beta` are.

## 📚 Configuration

### Providers

Define once, reference by name in models.

```yaml
providers:
  fireworks:
    base_url: "https://api.fireworks.ai/inference/v1"
    api_key: "YOUR_FIREWORKS_API_KEY"

  anthropic:
    base_url: "https://api.anthropic.com/v1"
    api_key: "YOUR_ANTHROPIC_API_KEY"
    headers:
      anthropic-version: "2023-06-01"
```

Provider auth strategies:
- Default: a bearer credential via the `Authorization` header
- `anthropic`: `x-api-key` header

### Models

Each model lists one or more providers. Optional `primary: true` sets the initial active choice; the proxy persists its selection to `data/` and writes `primary` back to the config on shutdown.

```yaml
models:
  - name: "glm-5"
    providers:
      - provider: "fireworks"
        model: "accounts/fireworks/routers/glm-5-fast"
      - provider: "alibaba"
        model: "glm-5"
        primary: true
```

Provider entries can also override or extend headers:

```yaml
      - provider: "openrouter"
        model: "qwen/qwq-32b"
        headers:
          HTTP-Referer: "https://example.com"
```

Per-model overrides — each model entry can set `probing_enabled`, `auto_switch`, `probe_interval`, and `ttft_timeout` to override the global `performance.*` / `timeouts.ttft` values. When omitted, falls back to global defaults. Set `ttft_timeout: false` to disable the TTFT gate for one model.

<details>
<summary><b>Timeouts</b></summary>

```yaml
timeouts:
  open: 30    # connection open (seconds)
  read: 300   # per-chunk read timeout for streaming
  write: 60   # request body send timeout
  ttft: 15    # max seconds to wait for the first token before falling back (streaming only; omit to disable)
```

Models can override `ttft` with their own `ttft_timeout` — useful when one model's reasoning phase legitimately delays the first content token while others must fail fast.

</details>

<details>
<summary><b>Retries</b></summary>

```yaml
retries:
  max_attempts: 3        # retries on the same provider before falling through (per round)
  max_rounds: 3         # circular fallback rounds: A→B→A→B until success or circuits open
  backoff_base: 2       # seconds (2, 4, 8, ... — used for both per-attempt and inter-round backoff)
```

Retry behaviour:

1. Within each round, attempt each provider up to `max_attempts` with exponential backoff.
2. Fall through to the next provider (config order when auto_switch is off, by score when on) and retry there.
3. After every provider in a round fails, start the next round — re-walking the provider list — with an inter-round backoff delay. This gives transient outages time to recover: `A×3 → B×3` ⟶ delay ⟶ `A×3 → B×3` ⟶ delay ⟶ `A×3 → B×3`.
4. Repeat up to `max_rounds` times. With a single provider, this becomes repeated retry groups with a delay between them.
5. The circuit breaker (3 consecutive failures, 60s cooldown) and quota pauses are re-evaluated each round. A provider that opens its circuit or hits quota is excluded from subsequent rounds, so the loop naturally narrows to providers that are still healthy. When every provider for a model is circuit-broken or quota-paused and no alternative exists, the proxy falls back to retrying the configured providers (active first) rather than aborting — so single-provider models keep retrying across `max_rounds` instead of stopping early.
6. EOF on stale connection gets 2 fast retries that do **not** count against attempts; then counts as a normal failure.
7. Timeouts count as failures and trigger retry/backoff.
8. Quota responses (429, 402, and 403 with quota body patterns) immediately pause the provider and fall through to the next one — no retry on the same provider. The provider is skipped until its stated reset time expires.
9. 600s overall request deadline across all rounds. Backoff sleeps — including an upstream `Retry-After` — are bounded by the deadline: a retry that would start after the deadline is skipped instead of holding the request open.
10. Provider-side credential failures (401/403) are reported to the client as `502` with the failure summary, never as `401`/`403` — those would make the caller think its own proxy token was rejected. Streaming requests have already committed HTTP 200 SSE headers, so they receive the same failure summary as an in-band error event.

</details>

<details>
<summary><b>Logging</b></summary>

```yaml
logging:
  level: "info"        # debug, info, warn, error
  format: "json"       # json or text (default: text)
```

</details>

<details>
<summary><b>Tracking (TPS stats)</b></summary>

```yaml
tracking:
  enabled: true        # false = zero-overhead passthrough
```

When `enabled: false` the proxy skips all chunk parsing — no string matching, no JSON inspection. Raw bytes pass straight through and TPS logging is suppressed. Use this for pure transparent proxying with negligible CPU overhead.

</details>

<details>
<summary><b>Periodic TPS logging</b></summary>

```yaml
metrics:
  tps_log:
    interval: 5          # How often to log (seconds, set 0 to disable)
    activity_window: 10  # Only log providers with activity in this window
    eval_window: 60      # Compute the metric over this window
    min_tokens: 500      # Suppress log lines until this many tokens have
                         # accumulated in the eval window. Set 0 to disable.
```

A background thread prints a rolling TPS summary for each provider with recent activity. The headline is a time-weighted aggregate: total tokens divided by total generation time (`sum(tokens) / sum(tokens/tps)`), so a short high-TPS burst contributes only its brief generation time instead of skewing the result. Per-request TPS estimates need a 0.1s measurement window unless the provider reported a duration with at least 50 completion tokens; single-token responses report no TPS. Short requests (< 50 tokens) are excluded from percentile computation to avoid TTFT-dominated noise inflating the distribution. The `min_tokens` gate suppresses log lines entirely until enough real generation has accumulated for the statistics to be meaningful.

</details>

<details>
<summary><b>Performance</b></summary>

```yaml
performance:
  prewarm_connections: true   # background connection warming at boot
  probing_enabled: true       # enable/disable background probing and auto-selection (default: true)
  auto_switch: false          # auto-switch active provider when better one found (requires probing_enabled)
  probe_interval: 3           # run background probe every N requests
  probe_max_per_minute: 60    # cap probe launches across all models (sliding 60s window; omit/0 = unlimited)
  sample_window: 180          # seconds to keep probe/metrics samples for scoring (default: 180 = 3 min)
  config_poll_interval: 2     # seconds between config.yaml change checks (set 0 to disable hot-reload)
```

`ConfigValidator` rejects out-of-range values for `retries.max_attempts`, `retries.backoff_base`, `retries.max_rounds`, `performance.probe_interval`, `performance.probe_max_per_minute`, `performance.quota_pause_default_seconds`, `performance.sample_window`, `metrics.tps_log.{interval,activity_window,eval_window,min_tokens}`, `limits.max_request_body`, `timeouts.{open,read,write,ttft}`, `server.allowed_hosts`, and per-model `ttft_timeout` at boot/reload, so a fat-fingered config can't silently DoS the proxy.

</details>

<details>
<summary><b>Authentication</b></summary>

```yaml
auth:
  token: "your-secret-token"           # Clients must send this token in the Authorization header
  metrics_token: "scrape-only-token"   # Optional separate token gating only /metrics
```

`auth.token` is required in production — the proxy refuses to start without it, or with a placeholder or shorter than 16-character token — and optional in development. With `auth.token` set, `/health` is public so load balancers can probe it; every other path requires a token (`/metrics` takes `auth.metrics_token` when one is set, otherwise `auth.token`). `/v1/health/detail` requires authentication and returns detailed per-provider stats. Token comparison is constant-time.

In unauthenticated mode (`auth.token` unset), the host/origin guard applies to every path including `/health`: the proxy only accepts requests whose raw `Host` header is `localhost`, `*.localhost`, an IP literal, or listed under `server.allowed_hosts` (for Tailscale or custom DNS hostnames). A browser `Origin` hostname must match the raw `Host` hostname (or the request is rejected with 403; `null` origins are rejected). Non-browser clients with an allowed `Host` and no `Origin` are accepted. Under `RACK_ENV=production` with `auth.token` set, every path except `/health` requires a token, so this guard does not apply.

</details>

## 🌍 Environment Variables

| Variable | Default | Description |
|---|---|---|
| `PORT` | `4567` | Sinatra listen port |
| `PUMA_BIND` | `tcp://0.0.0.0` | Puma bind address |
| `PUMA_MIN_THREADS` | `1` | Puma thread pool minimum |
| `PUMA_MAX_THREADS` | `16` | Puma thread pool maximum |
| `RACK_ENV` | `production` | Rack environment |
| `CONFIG_FILE` | `config/config.yaml` | Absolute path to the config file |
| `STATE_DIR` | `data/` | Directory for persisted provider state |
| `RESPONSES_ENABLE_THINKING_TRACKING` | unset | Track Responses API reasoning deltas for metrics and enable the TTFT timeout gate (`1` to enable) |

Each in-flight request holds one Puma thread for the duration of the upstream call, so size `PUMA_MAX_THREADS` above the expected concurrent request count: `64` comfortably covers 30-40 concurrent streaming requests with burst headroom. Keep a single worker (`workers 0`); provider state, circuit breakers, quota pauses and metrics are per-process.

## 🔌 Endpoints

| Endpoint | Method | Description |
|---|---|---|
| `/v1/chat/completions` | POST | Chat completions (streaming or single) |
| `/v1/completions` | POST | Legacy completions (streaming or single) |
| `/v1/responses` | POST | OpenAI Responses API (streaming or single) |
| `/v1/embeddings` | POST | Embeddings (non-streaming) |
| `/v1/models` | GET | List configured models |
| `/v1/models/:name` | GET | Model details with provider routing |
| `/health` | GET | Health check — returns `{"status":"ok"}` |
| `/v1/health/detail` | GET | Detailed provider stats (requires auth) |
| `/metrics` | GET | Prometheus-compatible metrics |

Completion requests return one complete JSON response by default. Set `"stream": true` to receive a server-sent event stream instead.

Requests to `/v1/responses` mirror the OpenAI Responses API: they are forwarded to the upstream `/responses` endpoint verbatim — only `model` and `stream` are rewritten — and are never translated to or from chat format. Chat-only injections like `stream_options.include_usage` are not sent. If a Responses stream ends without any output events, the proxy injects a `response.failed` (or `response.not_found`) event with `code: upstream_stopped` before `data: [DONE]`, so clients fail fast instead of hanging. Providers that do not serve `/responses` answer with their own upstream error, which the fallback loop surfaces.

## 📈 Streaming Stats

Every streaming chat completion request logs token statistics:

```
[glm-5/wafer] Success | content=187 thinking=42 ttft=0.342s content_tps=54.3 thinking_tps=18.7 total_tps=48.9
```

- **content** — output tokens (`delta.content` / `delta.text`)
- **thinking** — reasoning tokens (`delta.reasoning_content` / `delta.thinking` / `delta.reasoning`)
- **ttft** — time to first token. Uses the provider's server-side value when reported (Groq's `queue_time + prompt_time`, Fireworks' `perf_metrics.server-time-to-first-token`); otherwise the measured time from request start to the first thinking or content token
- **content_tps** — content tokens per second, computed as `(content_tokens - 1) / elapsed` from the first content token to the last; omitted when fewer than 2 content tokens or the span is under 0.1s
- **thinking_tps** — thinking tokens per second, computed as `(thinking_tokens - 1) / elapsed` from the first thinking token to the last; omitted when fewer than 2 thinking tokens or the span is under 0.1s
- **total_tps** — completion tokens per second. Uses server-side timing when reported by the provider (in priority order: Groq's `usage.completion_time`, `usage.tokens_per_second`, Fireworks' `perf_metrics.generation-duration` (or `server-processing-time` minus `server-time-to-first-token`), or the vLLM `: energy` comment's `duration_seconds`); falls back to the arrival-window estimate `(completion_tokens - 1) / elapsed` (first token to last of any kind) when no server timing is available. The arrival estimate is omitted below 50 completion tokens, and for providers that count reasoning tokens without streaming them; provider scoring then uses `content_tps`, weighted by content tokens and applied only when at least 50 content tokens were observed. Server-reported durations (`completion_time`, `generation-duration`, and the implied `completion_tokens / tokens_per_second` window) are trusted when the window is at least 0.1s or completion tokens reach 50; single-token responses report no server TPS. Derived windows (Fireworks `server-processing-time` minus `server-time-to-first-token`, and vLLM energy after subtracting TTFT) must be at least 0.1s. The vLLM energy duration is total request time: a server TTFT is subtracted directly, and an arrival TTFT uses the larger of `duration - arrival_ttft` and the observed token span. With no server TTFT, short replies below 50 completion tokens and hidden reasoning reported in `usage` but not streamed use `completion_tokens / duration_seconds`

Responses API content deltas feed these stats, but reasoning deltas are not tracked by default. Set `RESPONSES_ENABLE_THINKING_TRACKING=1` to also track reasoning deltas and enable the TTFT timeout gate; without it, long reasoning-only Responses streams are not cut off by the first-token timeout.

In addition to per-request stats, a periodic TPS summary is logged every 5 seconds for each provider with recent activity:

```
[tps] glm-5/wafer tps=48.9 p50=47.2 p90=52.1 n=5 tokens=1240
```

- **tps** — time-weighted aggregate TPS (`sum(tokens) / sum(tokens/tps)`), i.e. total tokens over total generation time; marked with `*` when only the median is available (no token counts)
- **p50** / **p90** — median and 90th percentile of per-sample TPS, computed only from samples with ≥ 50 tokens
- **n** — number of samples in the eval window
- **tokens** — total tokens generated across all samples in the window

<details>
<summary><b>Docker Compose reference</b></summary>

```yaml
services:
  llm-proxy:
    build: .
    ports:
      - "9234:4567"
    volumes:
      # Mount as directory, not single file — avoids inode breakage on atomic writes
      - ./config:/app/config
      # Persist provider state across container restarts
      - ./data:/app/data
    restart: unless-stopped
    environment:
      - RACK_ENV=${RACK_ENV:-development}
      - CONFIG_FILE=/app/config/config.yaml
      - PUMA_MIN_THREADS=${PUMA_MIN_THREADS:-8}
      - PUMA_MAX_THREADS=${PUMA_MAX_THREADS:-64}
```

Editable fields:
- `ports` — change left side to remap host port.
- `volumes` — mount your `config/` and `data/` directories from host. The `data/` mount preserves provider scoring state (TTFT/TPS samples, active-provider selection) across container restarts.
- `environment` — add any env vars from the table above (the compose file already sets `PUMA_MAX_THREADS=64`). Set `RACK_ENV=production` for exposed deployments: the proxy then refuses to boot without an `auth.token`, or with a placeholder or shorter than 16-character token.

The image runs as a non-root user (UID 1000). Bind-mounted host directories must be writable by UID 1000, or set `user: "${UID}:${GID}"` in a `docker-compose.override.yml` to match the host UID.

A `HEALTHCHECK` is built into the image that polls `/health` every 30 seconds (`docker compose ps` will show `(healthy)` when ready).

</details>

---

For developer internals, key files, architecture notes, and testing — see [CONTRIBUTING.md](CONTRIBUTING.md).
