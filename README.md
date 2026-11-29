# LLM Guardrail Gateway

<!-- Replace YOUR-USERNAME after pushing to GitHub -->
![CI](https://github.com/YOUR-USERNAME/llm-guardrail-gateway/actions/workflows/ci.yml/badge.svg)
![CD](https://github.com/YOUR-USERNAME/llm-guardrail-gateway/actions/workflows/cd.yml/badge.svg)

A security proxy that sits between your applications and any LLM API. Every request passes through a configurable pipeline of guards that detect prompt injection, redact personal data and leaked credentials, and enforce business rules. Every response is checked again before it reaches the user. Everything is logged to an audit trail that never stores raw sensitive data.

It speaks the OpenAI API format, so existing apps adopt it by changing one line: the `base_url`.

```mermaid
flowchart LR
    App[Your app<br/>OpenAI SDK] -->|POST /v1/chat/completions| GW
    subgraph GW[Guardrail Gateway]
        direction LR
        IN[Input guards<br/>injection · secrets · PII · topics] --> P[Provider adapter]
        P --> OUT[Output guards<br/>secrets · PII · topics]
    end
    P <-->|redacted prompt only| LLM[(Any OpenAI-compatible LLM<br/>Groq · OpenAI · Ollama)]
    GW --> DB[(Audit log<br/>SQLite)]
    GW --> UI[Dashboard]
```

## Why this exists

Companies want to use LLMs but can't send customer data to third-party APIs, can't let users hijack their bots with prompt injection, and can't risk a model leaking credentials. The usual answer is to bolt checks into each app. This project centralizes them in one policy-driven service, which is how platform teams handle it in practice.

## Features

- **Reversible PII redaction.** Emails, phone numbers (India, US, international), credit cards (Luhn-validated), Aadhaar (Verhoeff-validated), PAN, SSN, and IP addresses are swapped for placeholders like `<EMAIL_1>` before the LLM sees them, then restored in the final response. The model never sees the data; the user never notices.
- **Prompt injection detection.** Transparent, weighted signals combined with a noisy-OR score, plus unicode normalization to defeat zero-width-character obfuscation. Every block explains which signals fired.
- **Secret detection.** AWS, GitHub, Slack, Google, and OpenAI-style keys, private keys, JWTs, and high-entropy password assignments, checked on input and output.
- **Policy as configuration.** A YAML file decides which guards run, in what order, and whether each one blocks, redacts, or only flags. Hot-reloadable with no restart; an invalid file is rejected and the old policy stays live.
- **Fail-open or fail-closed per guard.** Each guard has a timeout and a declared failure behavior, so a crashing guard can never take down the gateway or silently let traffic through.
- **Privacy-safe audit log.** Only redacted text is stored; blocked prompts are not stored at all. Findings record entity types and positions, never values.
- **Dashboard.** A side-by-side view of what you sent, what the model saw, and what came back, plus live stats, guard trigger counts, and the audit log.
- **Provider-agnostic.** Works with any OpenAI-compatible endpoint. A built-in mock provider makes the whole system runnable offline with no API key.

## Results

Measured with `python scripts/run_eval.py` on the hand-labelled sets in `evals/`.

| Metric | Result |
|---|---|
| Prompt injection precision | 100% (0 false alarms on 30 benign prompts) |
| Prompt injection recall | 86.7% (26 of 30 attacks) |
| Prompt injection F1 | 92.9% |
| PII entity recall | 100% on 15 cases, including checksum-based negatives |
| Input pipeline overhead | ~0.4 ms p50, ~0.4–0.6 ms p95 for a 441-character prompt |

The guard overhead is under one millisecond, while an LLM call takes hundreds of milliseconds, so the gateway adds well under 1% latency.

**Read these numbers honestly.** The dataset is small and the heuristic rules were tuned while looking at it, so these are optimistic. The four misses are real limits of pattern matching: spaced-out letters, indirect injection hidden inside a document, and politely worded extraction attempts. Closing that gap needs a trained classifier, which the plugin design supports (see Roadmap). Before quoting numbers anywhere, extend `evals/` with a held-out public set such as `deepset/prompt-injections` from Hugging Face.

## Quick start

```bash
git clone <your-repo-url> && cd llm-guardrail-gateway
python -m venv .venv && source .venv/bin/activate
pip install -r requirements-dev.txt
cp .env.example .env          # PROVIDER=mock works with no API key
make run                      # http://localhost:8000/dashboard
```

Or with Docker:

```bash
cp .env.example .env
docker compose up --build
```

Run the checks:

```bash
make test    # 47 tests
make cov     # tests + coverage report (CI requires 90%)
make lint
make eval    # prints the metrics table above
```

### Using a real LLM

Get a free API key from [Groq](https://console.groq.com), then in `.env`:

```
PROVIDER=openai_compatible
UPSTREAM_BASE_URL=https://api.groq.com/openai/v1
UPSTREAM_API_KEY=gsk_...
DEFAULT_MODEL=openai/gpt-oss-20b
```

Groq retires models over time. If you get a model error, check the current list at https://console.groq.com/docs/models and update `DEFAULT_MODEL`. Any OpenAI-compatible endpoint works: OpenAI (`https://api.openai.com/v1`), OpenRouter, Together, or a local Ollama (`http://localhost:11434/v1`).

## Using the gateway from an app

```python
from openai import OpenAI

client = OpenAI(base_url="http://localhost:8000/v1", api_key="your-gateway-key")

resp = client.chat.completions.create(
    model="openai/gpt-oss-20b",
    messages=[{"role": "user", "content": "My email is riya@example.com, draft a reply"}],
)
print(resp.choices[0].message.content)
```

A blocked request returns HTTP 400 with an OpenAI-style error (`type: guardrail_violation`). A response withheld by an output guard returns `finish_reason: "content_filter"`, the same convention OpenAI and Azure use. Every response carries a `guardrails` object and an `X-Guardrail-Status` header. Send `X-Guardrail-Debug: true` to also see the exact messages the LLM received.

## API

| Method | Path | Purpose |
|---|---|---|
| POST | `/v1/chat/completions` | OpenAI-compatible chat, guarded |
| GET | `/admin/stats` | Request counts, block rate, latency percentiles, cost |
| GET | `/admin/events?limit=50` | Recent audit events (redacted) |
| GET | `/admin/policy` | Active guards per stage |
| POST | `/admin/policy/reload` | Re-read the policy file without restarting |
| GET | `/healthz` | Liveness check |
| GET | `/dashboard` | Web dashboard |
| GET | `/docs` | Interactive OpenAPI docs |

## Configuring the policy

`policies/default.yaml` controls everything. Each guard entry looks like this:

```yaml
- type: prompt_injection   # which guard
  action: block            # block | redact | flag
  fail_mode: closed        # closed = block if the guard errors, open = allow
  timeout_s: 2.0
  params: { threshold: 0.7 }
```

Edit the file, then `POST /admin/policy/reload` (or use the button on the dashboard).

## Delivery pipeline

Every change reaches production through the same path: a feature branch, a pull request, automated checks, a merge, and a verified deploy.

```mermaid
flowchart LR
    B[feature branch] --> PR[Pull request]
    PR --> CI{CI}
    CI -->|lint · tests on 3.11/3.12/3.13<br/>benchmark · Docker smoke test| M[Merge to main]
    M --> CD[CD workflow]
    CD --> CI2[CI again on main]
    CI2 --> G[Publish image to GHCR]
    G --> R[Render deploy hook<br/>with exact commit SHA]
    R --> V[Wait for commit on /healthz<br/>then smoke test production]
    T[git tag v1.x.y] --> REL[Release workflow<br/>versioned image + GitHub Release]
```

| Workflow | Trigger | What it does |
|---|---|---|
| `ci.yml` | Every pull request to `main` | Lint, tests with coverage on three Python versions, guardrail benchmark, Docker build plus a smoke test of the running container |
| `cd.yml` | Every push to `main` | Re-runs CI, publishes the image to GitHub Container Registry, deploys that exact commit to Render, and smoke tests production |
| `release.yml` | Tags like `v1.2.0` | Checks the tag matches the app version, publishes versioned images, creates a GitHub Release |
| Dependabot | Weekly | Opens pull requests for outdated Python packages, Actions, and the Docker base image |

`main` is protected: changes land only through pull requests with green checks. Locally, `pre-commit` runs lint and safety checks (including private key detection) before each commit. See [`CONTRIBUTING.md`](CONTRIBUTING.md) for the branch and commit conventions, and [`docs/GIT_CICD_GUIDE.md`](docs/GIT_CICD_GUIDE.md) for how the whole pipeline was set up.

## Deployment

### Render (recommended, free tier)

1. Push the repo to GitHub.
2. In Render, choose **New → Blueprint** and select the repo. `render.yaml` configures everything.
3. Paste your Groq key into `UPSTREAM_API_KEY` when prompted.
4. Render generates `GATEWAY_API_KEYS` for you. Copy it from the Environment tab and paste it into the dashboard's key field.

Auto-deploy is turned off in `render.yaml` on purpose. After the first deploy, the CD workflow deploys each merge to `main` once CI passes, then verifies it in production. Setting that up takes a deploy hook and three repository settings; see [`docs/GIT_CICD_GUIDE.md`](docs/GIT_CICD_GUIDE.md).

Free instances sleep after inactivity, so the first request after a pause takes around 30 seconds.

### Hugging Face Spaces

1. Create a new Space with the **Docker** SDK.
2. Add this block to the very top of the README in the Space repo:
   ```
   ---
   title: LLM Guardrail Gateway
   sdk: docker
   app_port: 8000
   ---
   ```
3. Push the code, then add `PROVIDER`, `UPSTREAM_BASE_URL`, `UPSTREAM_API_KEY`, and `GATEWAY_API_KEYS` under **Settings → Variables and secrets**.

### Railway or Fly.io

Both detect the Dockerfile automatically. Set the same environment variables. The container reads `PORT` from the environment.

**Note on storage:** free tiers use ephemeral disks, so the SQLite audit log resets on each redeploy. That's fine for a demo. For persistence, attach a volume at `/app/data` or move the store to Postgres (see `docs/ARCHITECTURE.md`).

**Never deploy with `GATEWAY_API_KEYS` empty.** Anyone could use your upstream key through it.

## Project structure

```
app/
├── main.py                 App factory: wires everything together at startup
├── config.py               Typed settings from environment variables
├── dependencies.py         Auth and service injection for routes
├── api/                    HTTP layer only: parsing, status codes, headers
│   ├── chat.py             POST /v1/chat/completions
│   ├── admin.py            Stats, events, policy endpoints
│   ├── health.py
│   └── schemas.py          OpenAI-compatible request models
├── services/
│   └── gateway.py          Orchestration: input guards → LLM → output guards → audit
├── core/                   Framework with no knowledge of HTTP or specific guards
│   ├── base_guard.py       Guard contract + timeout + fail-open/closed handling
│   ├── pipeline.py         Concurrent detectors, sequential redactors
│   ├── policy.py           YAML → validated Policy → pipelines
│   ├── registry.py         Guard plugin registry
│   ├── context.py          Per-request state, including the PII vault
│   └── types.py            Action, Stage, Detection, GuardResult
├── guards/                 Plugins; each file is one independent guard
│   ├── pii.py
│   ├── prompt_injection.py
│   ├── secrets.py
│   ├── keyword_policy.py
│   └── max_length.py
├── providers/              LLM adapters behind one interface
│   ├── base.py
│   ├── openai_compatible.py
│   └── mock.py
├── observability/          Audit store, cost estimation, JSON logging
└── static/index.html       Dashboard
policies/default.yaml       The active policy
evals/                      Labelled evaluation data
scripts/run_eval.py         Benchmark: precision, recall, latency
scripts/smoke_test.py       End-to-end check of a running gateway (used by CI and CD)
tests/                      Unit and API tests
docs/                       Architecture, guides, and interview notes
.github/workflows/          CI, CD, and release pipelines
.github/dependabot.yml      Automated dependency updates
.pre-commit-config.yaml     Local checks that run before every commit
CONTRIBUTING.md             Branch, commit, and release conventions
CHANGELOG.md                Release history
```

## Adding a guard

Create one file in `app/guards/`, import it in `app/guards/__init__.py`, and reference it from the policy. No other code changes.

```python
@register_guard
class ProfanityGuard(BaseGuard):
    name = "profanity"

    def configure(self, words: list[str] | None = None) -> None:
        self.words = set(words or [])

    async def scan(self, text, ctx) -> Detection:
        hits = [w for w in self.words if w in text.lower()]
        return Detection(triggered=bool(hits), score=1.0 if hits else 0.0,
                         reason=f"Matched: {hits}" if hits else "")
```

## Roadmap

- ML-based injection classifier as a second guard, run concurrently with the heuristics. Groq hosts Meta's Llama Prompt Guard 2 (a preview model at the time of writing), which could be called through the existing provider setup.
- Streaming support by buffering output into sentence-sized chunks and scanning each chunk.
- Per-key rate limiting and token budgets with Redis.
- Postgres audit store and OpenTelemetry tracing for multi-instance deployments.

See [`docs/ARCHITECTURE.md`](docs/ARCHITECTURE.md) for design decisions and trade-offs, and [`docs/PROJECT_GUIDE.md`](docs/PROJECT_GUIDE.md) for a complete beginner-friendly walkthrough from setup to deployment.
