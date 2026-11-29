.PHONY: install hooks run test cov lint eval smoke docker-build docker-run

install:        ## Install app and dev dependencies
	pip install -r requirements-dev.txt

hooks:          ## Install the git pre-commit hooks
	pre-commit install

run:            ## Start the dev server on :8000
	uvicorn app.main:app --reload --port 8000

test:           ## Run tests
	pytest -q

cov:            ## Run tests with a coverage report
	pytest --cov=app --cov-report=term-missing

lint:           ## Lint the code
	ruff check .

eval:           ## Run the guardrail benchmark
	python scripts/run_eval.py

smoke:          ## Smoke test a running gateway (URL=... KEY=...)
	python scripts/smoke_test.py --url $${URL:-http://localhost:8000} $${KEY:+--key $$KEY}

docker-build:   ## Build the image, stamped with the current commit
	docker build --build-arg GIT_SHA=$$(git rev-parse HEAD) -t llm-guardrail-gateway:local .

docker-run:     ## Build and run with docker compose
	docker compose up --build
