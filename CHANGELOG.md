# Changelog

All notable changes to this project are documented here. The format follows
[Keep a Changelog](https://keepachangelog.com), and versions follow
[Semantic Versioning](https://semver.org).

## [1.0.0]

### Added
- OpenAI-compatible `/v1/chat/completions` gateway with input and output guard pipelines
- Guards: prompt injection, secrets, PII with reversible redaction, keyword policy, max length
- YAML policy with per-guard actions, fail modes, and timeouts; hot reload with atomic swap
- Mock and OpenAI-compatible providers
- Privacy-safe SQLite audit log, stats endpoints, and a web dashboard
- Guardrail benchmark and end-to-end smoke test
- CI on pull requests (lint, tests on Python 3.11 to 3.13, coverage gate, benchmark, Docker smoke test)
- CD to Render with commit-pinned deploys and production verification; tagged releases to GHCR
- Pre-commit hooks and Dependabot

### Fixed
- Prompt injection detector missed "jailbroken", chat template tokens, and "no longer bound by" phrasing (benchmark recall 73% to 87%)
- PII placeholders were numbered in reverse reading order when a message contained several values
