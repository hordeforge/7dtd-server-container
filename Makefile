# Recipes use `set -euo pipefail`, which dash rejects; every recipe here
# assumes bash semantics.
SHELL := /bin/bash

# Every shell script CI lints: one owner of the list so a new script is
# covered by bash -n, shellcheck, and the reference check automatically.
SCRIPTS := entrypoint.sh start.sh stop.sh $(sort $(wildcard scripts/*.sh))
# Python helpers + CI YAML get the same treatment (ruff, ty, yamllint);
# their configuration lives in pyproject.toml / .yamllint.yaml.
PY := $(sort $(wildcard scripts/*.py))
# The yamllint config itself is YAML; a broken config must fail lint, not
# silently fall back to defaults. Dependabot's file is YAML too and gets the
# same gate as the workflows. Workflows match on both .yml and .yaml so a
# differently-suffixed file cannot slip past the gate.
YAML := $(sort $(wildcard .github/workflows/*.yml) $(wildcard .github/workflows/*.yaml)) .yamllint.yaml .github/dependabot.yml
# Same single-owner rule for the suites `test` runs: a new scripts/test_*.py
# is executed by the gate as soon as it exists, not when someone remembers to
# list it here. The two bash suites run separately below: the lib-env unit
# tests and the .env parser fuzz harness.
TESTS := $(sort $(wildcard scripts/test_*.py))

# Analyzer toolchain: one uv-managed venv built from the hash-pinned closure
# in uv.lock (the dev group of pyproject.toml). uv is the only Python toolchain
# this repo uses, so dev and CI resolve identical analyzer versions from the
# same recipe; CI adds nothing but the uv binary. uv checks every artifact
# against its locked sha256. Every Python the gate runs comes from this venv,
# including the test suites, so one interpreter version covers the whole gate.
# .venv is where uv sync puts the project environment.
VENV := .venv
PYBIN := $(VENV)/bin
# The interpreter every gate command runs on, read from the one file that owns
# it (.python-version, the same file the CI cache key and setup-uv use). Passed
# to uv venv explicitly so a clean machine with a different python3 on PATH
# cannot get a gate that silently runs on another interpreter than the pin.
PYVER := $(strip $(shell cat .python-version))

.DEFAULT_GOAL := help
.PHONY: help lint format test test-one check coverage sbom venv

# The task list, so a contributor never has to read this file to find a
# command. `make` alone lands here; `make test` is the gate, not a greeting.
help:
	@echo 'make venv                  the pinned analyzer venv (.venv), nothing else'
	@echo 'make test                   every suite: the two bash ones, then scripts/test_*.py'
	@echo 'make test-one SUITE=<name>  one suite, e.g. SUITE=test_run_sh.py (test_lib_env.sh works too)'
	@echo 'make lint                   bash -n, shellcheck, script references, ruff, ty, yamllint, Containerfile'
	@echo 'make format                 rewrite the Python in place: ruff format, then ruff check --fix'
	@echo 'make check                  lint then test: everything .github/workflows/ci.yml runs'
	@echo 'make sbom                   CycloneDX inventory of the pinned analyzer closure (dist/sbom.cdx.json)'
	@echo 'make coverage               line coverage for scripts/lib-env.sh (needs kcov on PATH)'

$(PYBIN)/ruff: pyproject.toml uv.lock .python-version
	# Named failure beats "uv: command not found" from make: uv is the only
	# Python toolchain this repo resolves anything through, and a contributor
	# arriving without it has nothing else to fall back on.
	@command -v uv >/dev/null 2>&1 || { \
	  echo "FATAL: uv not found on PATH. It is the only Python toolchain here; install it from https://docs.astral.sh/uv/ (or 'curl -LsSf https://astral.sh/uv/install.sh | sh')." >&2; \
	  exit 1; \
	}
	# --locked refuses a uv.lock that no longer matches pyproject.toml instead
	# of re-resolving it, and sync is exact, so a package dropped from the lock
	# cannot linger and keep satisfying an import the gate should have failed
	# on. --python is the .python-version pin, and it is a prerequisite above,
	# so a version bump there rebuilds the venv instead of leaving a stale one
	# that make considers up to date.
	uv sync --quiet --locked --python $(PYVER)
	# uv hardlinks from its cache, so the installed files can carry an older
	# mtime than uv.lock and re-trigger this rule every run.
	touch $(PYBIN)/ruff

# The analyzer venv and nothing else. A caller that needs the pinned
# interpreter without running a whole gate depends on this, so no step ever
# downloads a second, unversioned Python to do work the venv already covers.
venv: $(PYBIN)/ruff

lint: $(PYBIN)/ruff
	# shellcheck is the one gate tool that is not a Python package, so it is
	# the one a clean machine can be missing. Name it before the loop, where
	# the raw "command not found" would otherwise be buried under the
	# bash -n output.
	set -euo pipefail; \
	command -v shellcheck >/dev/null 2>&1 || { \
	  echo "FATAL: shellcheck not found on PATH; 'make lint' needs it (Debian/Ubuntu: apt install shellcheck, Fedora: dnf install ShellCheck, macOS: brew install shellcheck)." >&2; \
	  exit 1; \
	}
	set -euo pipefail; \
	# The analyzer call stands alone in the loop body, never as the left side
	# of `&&`: `cmd && echo` is a command list, and set -e ignores a failure
	# that is not the last command in such a list, so a red file scrolled past
	# and the recipe still exited 0.
	for f in $(SCRIPTS); do bash -n "$$f"; echo "bash -n OK: $$f"; done
	set -euo pipefail; \
	for f in $(SCRIPTS); do shellcheck -x "$$f"; echo "shellcheck OK: $$f"; done
	set -euo pipefail; \
	for ref in $$(grep -hoE 'scripts/[-a-z_]+\.sh' $(SCRIPTS) | sort -u); do \
	  test -f "$$ref" || { echo "missing referenced script: $$ref" >&2; exit 1; }; \
	done; \
	echo "all internal script references exist"
	set -euo pipefail; \
	$(PYBIN)/ruff check $(PY) && echo "ruff rules OK"
	set -euo pipefail; \
	$(PYBIN)/ruff format --check $(PY) && echo "ruff format OK"
	set -euo pipefail; \
	uv check --locked --preview-features check-command --python $(PYVER) && echo "uv check OK"
	set -euo pipefail; \
	$(PYBIN)/yamllint $(YAML) && echo "yamllint OK"
	# Containerfile structure: entrypoint.sh sources lib-env.sh from the exact
	# path this file COPYs it to, so the image shape is load-bearing; pin it
	# here so dev and CI run one identical gate (single-owner rule as above).
	set -euo pipefail; \
	grep -Eq '^FROM[[:space:]]+' Containerfile; \
	grep -Eq '^COPY[[:space:]]+entrypoint\.sh' Containerfile; \
	grep -Eq '^COPY[[:space:]]+scripts/lib-env\.sh' Containerfile; \
	grep -Eq '^ENTRYPOINT[[:space:]]+\[' Containerfile; \
	test -x entrypoint.sh || { echo "entrypoint.sh is not executable" >&2; exit 1; }; \
	while read -r kw; do \
	  case "$$kw" in \
	    FROM|RUN|COPY|ENTRYPOINT|USER|LABEL|ARG) ;; \
	    *) echo "unknown Containerfile directive: $$kw" >&2; exit 1 ;; \
	  esac; \
	done < <(awk '/^[A-Z]+[[:space:]]/ {print $$1}' Containerfile | sort -u); \
	echo "Containerfile OK"

# The apply side of the two ruff gates in lint. lint runs both in check mode
# (`ruff check`, `ruff format --check`), so a red one is a report and not a fix;
# without a target that rewrites the files, a contributor's way out is to
# remember a venv-relative command nobody documented. Same venv, same file
# list, so what this writes is what lint then accepts.
format: $(PYBIN)/ruff
	$(PYBIN)/ruff format $(PY)
	$(PYBIN)/ruff check --fix $(PY)

test: $(PYBIN)/ruff
	# Each suite announces itself the way test-one does, so a red run names the
	# suite that went red instead of leaving it to be guessed from the trace.
	echo "== scripts/test_lib_env.sh"
	bash scripts/test_lib_env.sh
	bash scripts/test_fuzz_env.sh
	set -euo pipefail; \
	for t in $(TESTS); do echo "== $$t"; $(PYBIN)/python "$$t"; done

# One suite, for the edit-test loop. `make test` runs every suite in sequence,
# which is the wrong cost while iterating on a single file. The suite is named
# bare (SUITE=test_run_sh.py) or by path, several at once are fine, and each
# runs through the same interpreter and entry point `make test` uses, so a
# suite that passes here passes in the gate.
test-one: $(PYBIN)/ruff
	@test -n "$(SUITE)" || { \
	  echo "usage: make test-one SUITE=<name>   (e.g. SUITE=test_run_sh.py, SUITE=test_lib_env.sh)" >&2; \
	  exit 2; \
	}
	set -euo pipefail; \
	for s in $(SUITE); do \
	  case "$$s" in \
	    */*) suite="$$s" ;; \
	    *) suite="scripts/$$s" ;; \
	  esac; \
	  test -f "$$suite" || { echo "no such suite: $$suite (see 'make help')" >&2; exit 1; }; \
	  case "$$suite" in \
	    *.sh) echo "== $$suite"; bash "$$suite" ;; \
	    *) echo "== $$suite"; $(PYBIN)/python "$$suite" ;; \
	  esac; \
	done

# Everything .github/workflows/ci.yml runs, in the order it runs it, so the
# full local verification is one command rather than the pair a contributor has
# to know about.
check: lint test

# The dependency inventory a consumer or a vuln scanner needs to know what a
# release was resolved against. It is generated, never committed: the file is
# reproducible from uv.lock, so a checked-in copy would only be
# a second thing to forget to regenerate. Reads the lock for pins and
# hashes and the venv for licenses, so it depends on the venv like the gates do.
SBOM := dist/sbom.cdx.json
sbom: $(PYBIN)/ruff
	@mkdir -p $(dir $(SBOM))
	set -euo pipefail; \
	$(PYBIN)/python scripts/sbom.py $(SBOM); \
	echo "wrote $(SBOM)"

coverage:
	# kcov is the one optional gate tool, and `kcov: command not found` after a
	# recipe line says nothing about where to get it, so name the dependency
	# the same way lint names shellcheck.
	@command -v kcov >/dev/null 2>&1 || { \
	  echo "FATAL: kcov not found on PATH; 'make coverage' needs it (macOS: brew install kcov, Fedora: dnf install kcov, Debian/Ubuntu 24.04: no package, build v43 from source as the coverage-badge job in .github/workflows/ci.yml does)." >&2; \
	  exit 1; \
	}
	rm -rf coverage
	# Direct exec (not `bash script`): kcov traces the shebang interpreter;
	# through an extra bash layer it produces an empty report.
	# One --clean, for the first run only. A second one wipes the counts the
	# first suite just recorded, so the badge measured the fuzz harness alone
	# and the unit suite contributed nothing to the published number.
	kcov --clean --include-pattern=lib-env.sh coverage ./scripts/test_lib_env.sh
	kcov --include-pattern=lib-env.sh coverage ./scripts/test_fuzz_env.sh
	# kcov records each run in its own directory and writes the union of every
	# run in that output directory to coverage/kcov-merged/. Publish that one:
	# a per-run report measures half the suites and reads like the whole, and
	# picking it by directory order is how the badge would go backwards while
	# both suites still passed. Without the merged report the two runs were not
	# combined, so there is no number to publish.
	@merged=coverage/kcov-merged/cobertura.xml; \
	 test -f "$$merged" || { \
	   echo "FATAL: no merged kcov report at $$merged; the two suites were not measured as one run, so there is no single coverage number to publish" >&2; \
	   exit 1; \
	 }; \
	 cp "$$merged" coverage.cobertura.xml
