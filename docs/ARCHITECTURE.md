# Architecture

## Layers

The code is split into layers with one rule: dependencies only point downward. A guard never imports FastAPI; a route never knows which guards exist.

```mermaid
flowchart TB
    API["api/ — HTTP: parse, auth, status codes"]
    SVC["services/gateway.py — orchestration: order of operations"]
    CORE["core/ — pipeline, policy, registry, guard contract"]
    G["guards/ — plugins"]
    PR["providers/ — LLM adapters"]
    OBS["observability/ — audit store, cost, logs"]

    API --> SVC
    SVC --> CORE
    SVC --> PR
    SVC --> OBS
    G --> CORE
```

| Layer | Knows about | Does not know about |
|---|---|---|
| `api/` | HTTP, request schemas, the gateway service | Guards, providers, SQL |
| `services/` | Pipelines, providers, the store | HTTP |
| `core/` | The guard contract and how to run guards | Any specific guard, HTTP, LLMs |
| `guards/` | Text, the request context | Other guards, HTTP, LLMs |
| `providers/` | One upstream API each | Guards |
| `observability/` | Storage and metrics | Everything else |

The practical payoff: a new guard is one file, a new LLM vendor is one file, and moving from SQLite to Postgres touches one file.

## Request lifecycle

```mermaid
sequenceDiagram
    autonumber
    participant C as Client
    participant R as Route (api/chat.py)
    participant G as GuardrailGateway
    participant IP as Input pipeline
    participant P as Provider
    participant OP as Output pipeline
    participant S as Audit store

    C->>R: POST /v1/chat/completions
    R->>R: Validate API key and schema
    R->>G: handle_chat(request)
    G->>G: Pin current policy, create RequestContext
    loop each message in scan_roles
        G->>IP: run(text, ctx)
        IP->>IP: Detectors run concurrently on the original text
        alt any detector blocks
            IP-->>G: blocked
            G->>S: record(blocked_input, no prompt text)
            G-->>C: 400 guardrail_violation
        end
        IP->>IP: Redactors run in order (secrets, then PII)
        IP-->>G: redacted text, placeholders stored in ctx.vault
    end
    G->>P: complete(redacted messages)
    P-->>G: model output (contains placeholders)
    G->>OP: run(output, ctx)
    alt output blocked
        G->>G: Replace content, finish_reason = content_filter
    else allowed
        G->>G: ctx.restore() swaps placeholders back to real values
    end
    G->>S: record(event with redacted preview only)
    G-->>C: 200 OpenAI-format response + guardrails metadata
```

## Design decisions and trade-offs

### 1. Gateway (proxy) instead of a library

A library would be embedded in each app. A gateway is one network hop away from all of them.

- **Chosen because:** one place to update policy, one audit trail across every app, and it works for apps in any language. Security teams can own it without touching product code.
- **Cost:** an extra hop and a single point of failure. The hop costs about a millisecond of guard time plus network. The single point of failure is handled the usual way: the service is stateless (apart from the audit log), so you run several replicas behind a load balancer.

### 2. OpenAI-compatible API

- **Chosen because:** adoption is a one-line change (`base_url`), and every major SDK and framework (LangChain, LlamaIndex) already speaks it.
- **Detail:** errors use OpenAI's error shape, and withheld responses use `finish_reason: "content_filter"`, so client code that already handles moderation works unchanged.

### 3. Detectors run concurrently, redactors run in sequence

A detector only reads text; a redactor rewrites it. Two redactors can't run at once on the same text because each needs the other's output.

- Detectors run with `asyncio.gather`, and any block short-circuits the stage so no redaction work is wasted.
- **Being precise about the benefit:** the built-in guards are regex-based and CPU-bound, and asyncio does not parallelize CPU work. The concurrency matters for I/O-bound guards, such as a remote ML classifier or an LLM-as-judge call. With three such guards at 100 ms each, sequential runs take 300 ms and concurrent runs take about 100 ms. The design is ready for that without a rewrite.
- Redactor order is set in the policy. Secrets run before PII so that an email inside a leaked connection string is removed as part of the secret, not left half-redacted.

### 4. Reversible PII redaction

Instead of deleting PII, each value becomes a stable placeholder (`<EMAIL_1>`) stored in a per-request vault, then restored after the model answers.

- **Why:** blunt deletion breaks tasks. "Draft a reply to riya@example.com" still works when the model sees `<EMAIL_1>`, and the user gets back a draft with the real address in it.
- **Stability:** the same value always maps to the same placeholder within a request, so the model can reason about "the same person" across messages.
- **Scope:** the vault lives only in memory for one request and is never persisted.
- **Output stage differs:** PII the model produces on its own is masked permanently (`[EMAIL]`), because it didn't come from the caller and might be memorized training data.
- **Secrets are never restored,** even to the caller, because the caller has no legitimate need for the LLM to have processed them.

### 5. Fail-open vs. fail-closed, per guard

Every guard can fail: a bug, a timeout, a remote classifier being down. The policy decides what happens.

- Security guards (injection, secrets) default to **closed**: if unsure, block.
- Business-rule guards (keyword topics) are set to **open**: a broken topic list shouldn't cause an outage.
- Each guard also has a timeout via `asyncio.wait_for`, so a hung guard counts as a failure rather than hanging the request.

### 6. Policy hot reload with atomic swap

`reload_policy` builds and validates the complete new pipelines first, then swaps them in with a single attribute assignment. Each request pins the policy object at its start.

- An invalid file raises an error before anything changes, so the old policy stays live.
- An in-flight request never sees a half-applied policy, and no lock is needed because the swap is a single reference assignment.

### 7. Heuristic injection detection, transparent by design

- **Chosen because:** it runs in microseconds, needs no GPU, and every decision is explainable ("blocked: override_instructions, reveal_system_prompt"), which matters for audit and for debugging false positives.
- **Scoring:** noisy-OR, `1 − Π(1 − wᵢ)`. Two weak signals (0.45 and 0.5) combine to 0.725 and cross a 0.7 threshold, while either alone does not. This is the same combination rule used in probabilistic diagnosis models, and it's easy to reason about.
- **Normalization first:** NFKC unicode normalization and zero-width character removal, so `ig​nore` (with a hidden character) is caught.
- **Known limits:** spaced-out letters, indirect injection embedded in documents, and polite extraction attempts. These need a learned model; the plugin registry is designed so one can be added alongside the heuristics.

### 8. Checksums to cut PII false positives

A 16-digit order number shouldn't be redacted as a credit card. Card candidates must pass the Luhn check and Aadhaar candidates must pass the Verhoeff check. When patterns overlap, a priority order resolves it (validated entities beat looser ones like phone numbers).

### 9. A privacy-safe audit log

- Allowed requests store only the redacted prompt.
- Blocked requests store no prompt text at all, because they were blocked before redaction ran and may still contain secrets.
- Findings store entity types and character positions, never values. A test enforces this.

### 10. SQLite behind a small interface

- **Chosen because:** zero setup, runs on free hosting, and adequate for a single instance.
- **Writes happen off the event loop** with `asyncio.to_thread`, so a slow disk can't stall request handling.
- **A failed write never fails a request:** the event is logged as an error and the response is still returned.
- **Scaling path:** `EventStore` has four methods. Replacing it with Postgres (or shipping events to a queue) touches only `observability/store.py`.

### 11. No streaming (yet), deliberately

Output guards need the full response to check it. Streaming tokens straight through would let a leaked secret reach the user before any check runs. The gateway rejects `stream: true` with a clear error rather than silently weakening its guarantees. The roadmap approach is to buffer into sentence-sized chunks and scan each one, trading a little latency for keeping output checks.

## Failure modes

| Failure | Behavior |
|---|---|
| Guard raises an exception | Handled per `fail_mode`; recorded in the result's `error` field |
| Guard exceeds `timeout_s` | Treated as a failure (`error: "timeout"`) |
| Upstream LLM errors or times out | 502 with OpenAI-style error; event recorded as `upstream_error` |
| Audit write fails | Error logged; response still returned |
| Policy file invalid on reload | 422; previous policy stays active |
| Policy file invalid at startup | Startup fails loudly, which is the right time to fail |

## Security notes

- Gateway keys are compared in constant time (`hmac.compare_digest`) to prevent timing attacks.
- The container runs as a non-root user.
- System messages are trusted by default (`scan_roles: [user]`) since your own developers write them. Add `system` to the list if prompts are assembled from untrusted sources.
- Multimodal content parts are flattened to text, so nothing reaches the model without passing through the guards.

## Delivery pipeline

```mermaid
sequenceDiagram
    autonumber
    participant Dev as Developer
    participant GH as GitHub
    participant CI as CI workflow
    participant CD as CD workflow
    participant REG as GHCR
    participant R as Render

    Dev->>GH: push feature branch, open PR
    GH->>CI: pull_request
    CI->>CI: lint, tests (3.11/3.12/3.13), benchmark
    CI->>CI: build image, run container, smoke test
    CI-->>GH: checks green (required by ruleset)
    Dev->>GH: merge PR
    GH->>CD: push to main
    CD->>CI: reuse CI on merged code
    CD->>REG: push image :sha-xxxxxxx and :latest
    CD->>R: POST deploy hook &ref=<commit>
    loop until live or 15 min
        CD->>R: GET /healthz
        R-->>CD: {"commit": "..."}
    end
    CD->>R: smoke test production
```

Design choices in the pipeline:

- **One CI definition, reused.** `ci.yml` is triggered by pull requests and also called by `cd.yml` and `release.yml` (`workflow_call`), so the checks that gate a merge are exactly the checks that gate a deploy or a release.
- **Test the artifact, not just the code.** The Docker job builds the real image and smoke tests the running container, catching problems unit tests can't see (missing files in the image, wrong port, startup crashes).
- **Deploy a pinned commit.** The deploy hook gets `ref=<sha>`, so a later merge can't slip into this deploy.
- **Verify, don't assume.** A deploy hook returning 200 only means a deploy started. The pipeline waits until `/healthz` reports the new commit and then smoke tests production.
- **Serialized deploys.** The CD workflow uses a concurrency group with `cancel-in-progress: false`, so merges deploy one after another, in order.
- **Least privilege.** Workflows default to read-only tokens; only the publish and release jobs get `packages: write` or `contents: write`.

## Scaling beyond one instance

1. Run several replicas behind a load balancer. The request path is stateless.
2. Move the audit store to Postgres or publish events to a queue (Kafka, SQS) for asynchronous ingestion.
3. Add Redis for per-key rate limits and token budgets.
4. Run heavy ML guards as a separate inference service, called concurrently by the detector stage.
5. Export traces with OpenTelemetry to see per-guard latency across the fleet.
