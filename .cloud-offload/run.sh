#!/usr/bin/env bash
set -eo pipefail
set -euo pipefail
export UV_DEFAULT_INDEX=https://pypi.org/simple
command -v uv >/dev/null || python3 -m pip install -q uv
uname -sm
cd swe-runner
uv sync --extra dev
uv run python --version

echo "=== POST-FIX TARGETED ==="
env -u GITHUB_ACTIONS -u FORCE_COLOR NO_COLOR=1 TERM=dumb COLUMNS=120 PYTHONDONTWRITEBYTECODE=1 \
  uv run pytest -v tests/unit/run/test_instance_lifecycle_cleanup_and_store.py

echo "=== POST-FIX FULL PYTEST ==="
env -u GITHUB_ACTIONS -u FORCE_COLOR NO_COLOR=1 TERM=dumb COLUMNS=120 PYTHONDONTWRITEBYTECODE=1 \
  uv run pytest -q tests/

echo "=== POST-FIX MYPY STRICT ==="
set +e
uv run mypy --strict src/swe_runner
MYPY_RC=$?
echo "MYPY_FULL_RC=$MYPY_RC"
uv run mypy --strict src/swe_runner/agents/lifecycle.py src/swe_runner/run/execution/finalization.py src/swe_runner/run/execution/instance_lifecycle.py src/swe_runner/run/execution/complete.py
MYPY_CHANGED_RC=$?
echo "MYPY_CHANGED_RC=$MYPY_CHANGED_RC"

echo "=== POST-FIX RUFF CHECK ==="
uv run ruff check src/ tests/
RUFF_FULL_RC=$?
echo "RUFF_FULL_RC=$RUFF_FULL_RC"
uv run ruff check src/swe_runner/agents/lifecycle.py src/swe_runner/run/execution/finalization.py src/swe_runner/run/execution/instance_lifecycle.py src/swe_runner/run/execution/complete.py tests/unit/run/test_instance_lifecycle_cleanup_and_store.py
RUFF_CHANGED_RC=$?
echo "RUFF_CHANGED_RC=$RUFF_CHANGED_RC"
set -e

if [ "$MYPY_FULL_RC" -ne 0 ] || [ "$RUFF_FULL_RC" -ne 0 ]; then
  exit 1
fi
echo "ALL_GATES_GREEN"
