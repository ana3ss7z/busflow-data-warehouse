-include .env
export

PY ?= ../.venv/bin/python

.PHONY: up down seed simulate static load dq test rebuild perf

up:
	docker compose up -d
	./scripts/wait-for-db.sh

down:
	docker compose down

seed:
	$(PY) src/generate_reference.py

test:
	$(PY) -m pytest -q

simulate:
	$(PY) src/simulate.py $(if $(START),--start $(START)) $(if $(END),--end $(END))

static:
	$(PY) src/static_dims.py

load:
	$(PY) src/etl.py $(if $(AS_OF),--as-of $(AS_OF))

dq:
	$(PY) src/dq.py

rebuild perf:
	@echo "$@: not implemented yet"