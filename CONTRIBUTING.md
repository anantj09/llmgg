# Contributing

## Workflow

`main` is always deployable and is protected: every change goes through a pull request, and the CI checks must pass before it can merge.

1. Update your local `main`: `git switch main && git pull`
2. Create a branch: `git switch -c feat/short-description`
3. Make small, focused commits (see below)
4. Push: `git push -u origin feat/short-description`
5. Open a pull request, fill in the template, and wait for green checks
6. Merge with **Create a merge commit**, then delete the branch

## Branch names

| Prefix | Use for |
|---|---|
| `feat/` | New functionality |
| `fix/` | Bug fixes |
| `test/` | Tests only |
| `refactor/` | Code changes that don't change behavior |
| `docs/` | Documentation only |
| `ci/` | GitHub Actions and automation |
| `build/` | Docker, dependencies, packaging |
| `chore/` | Repository housekeeping |

## Commit messages

This project uses [Conventional Commits](https://www.conventionalcommits.org):

```
<type>(<optional scope>): <what changed, in the imperative mood>
```

Examples:

```
feat(guards): add PII guard with reversible redaction
fix(guards): number placeholders in reading order
test(api): cover upstream provider failures
ci: add Docker build and smoke test job
docs: explain the delivery pipeline
```

Keep each commit to one logical change, and make sure the tests still pass after it when you can.

## Local checks

```bash
pip install -r requirements-dev.txt
pre-commit install        # once per clone: runs checks on every commit
ruff check .
pytest --cov=app          # CI requires 90% coverage
python scripts/run_eval.py
```

## Releasing

1. On a branch, bump `__version__` in `app/__init__.py` and add a section to `CHANGELOG.md`
2. Merge it through a pull request
3. Tag the merge commit on `main` and push the tag:
   ```bash
   git switch main && git pull
   git tag -a v1.1.0 -m "v1.1.0"
   git push origin v1.1.0
   ```
4. The Release workflow checks the tag matches the app version, publishes the images, and creates the GitHub Release
