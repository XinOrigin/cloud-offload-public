#!/usr/bin/env bash
set -euo pipefail

BASE=d6805c4942aec3e8a06f5af4fcf7e82560319983
PATCH_DIR="$PWD/patches"

git init -q /tmp/anolisa
git -C /tmp/anolisa remote add origin https://github.com/agentic-os-org/ANOLISA.git
git -C /tmp/anolisa fetch -q --depth 1 origin "$BASE"
git -C /tmp/anolisa checkout -q -B base FETCH_HEAD
cd /tmp/anolisa

curl -LsSf https://astral.sh/uv/install.sh | sh >/dev/null 2>&1
export PATH="$HOME/.local/bin:$PATH"
uv python install 3.11.6 >/dev/null 2>&1
uv venv -q /tmp/py311 --python 3.11.6
uv pip install --python /tmp/py311/bin/python -q \
  pytest pytest-mock pyyaml 'mcp>=1.0,<2' httpx fastapi uvicorn pypdf trafilatura requests docker openai

PYTEST=/tmp/py311/bin/pytest
FAILS=0
reset_repo() { git reset --hard -q base; git clean -fdx -q; }

echo "=== [1] w18-sight-resource-gate ==="
reset_repo
git apply "$PATCH_DIR/w18-sight-resource-gate.patch"
t_out=$($PYTEST -q src/agentsight/scripts/benchmark/tests/test_resource_gate_validation.py)
all_out=$($PYTEST -q \
  src/agentsight/scripts/benchmark/tests/test_resource_*.py \
  src/agentsight/scripts/benchmark/tests/test_campaign_*.py \
  src/agentsight/scripts/benchmark/tests/test_benchmark*.py)
git checkout -q base -- src/agentsight/scripts/benchmark/single_run/
if $PYTEST -q src/agentsight/scripts/benchmark/tests/test_resource_gate_validation.py >/tmp/pre1.log 2>&1; then
  echo ">>> [w18-sight-resource-gate] FAIL :: pre-fix unexpectedly passed"
  FAILS=$((FAILS+1))
else
  echo ">>> [w18-sight-resource-gate] PASS :: gate=$(echo "$t_out" | tail -1) | suites=$(echo "$all_out" | tail -1) | pre-fix=$(tail -1 /tmp/pre1.log)"
fi

CE_IGNORES="--ignore=benchmark/claweval-runner/tests/test_environment.py --ignore=benchmark/claweval-runner/tests/test_cleanup_config.py --ignore=benchmark/claweval-runner/tests/test_tool_isolation.py --ignore=benchmark/claweval-runner/tests/test_trace_timestamps.py"

echo "=== [2] w18-bench-report-nulls ==="
reset_repo
git apply "$PATCH_DIR/w18-bench-report-nulls.patch"
t_out=$(PYTHONPATH=benchmark/claweval-runner/src $PYTEST -q benchmark/claweval-runner/tests/test_report_evidence_validation.py)
all_out=$(PYTHONPATH=benchmark/claweval-runner/src $PYTEST -q benchmark/claweval-runner/tests $CE_IGNORES -k "not live and not TestRealTaskDiscovery")
git checkout -q base -- benchmark/claweval-runner/scripts/
if PYTHONPATH=benchmark/claweval-runner/src $PYTEST -q benchmark/claweval-runner/tests/test_report_evidence_validation.py >/tmp/pre2.log 2>&1; then
  echo ">>> [w18-bench-report-nulls] FAIL :: pre-fix unexpectedly passed"
  FAILS=$((FAILS+1))
else
  echo ">>> [w18-bench-report-nulls] PASS :: target=$(echo "$t_out" | tail -1) | full=$(echo "$all_out" | tail -1) | pre-fix=$(tail -1 /tmp/pre2.log)"
fi

echo "=== [3] w19-bench-ce-scripts ==="
reset_repo
git apply "$PATCH_DIR/w19-bench-ce-scripts.patch"
t_out=$(PYTHONPATH=benchmark/claweval-runner/src $PYTEST -q benchmark/claweval-runner/tests/test_script_config_isolation_and_utf8.py)
all_out=$(PYTHONPATH=benchmark/claweval-runner/src $PYTEST -q benchmark/claweval-runner/tests $CE_IGNORES -k "not live and not TestRealTaskDiscovery")
git checkout -q base -- benchmark/claweval-runner/scripts/
if PYTHONPATH=benchmark/claweval-runner/src $PYTEST -q benchmark/claweval-runner/tests/test_script_config_isolation_and_utf8.py >/tmp/pre3.log 2>&1; then
  echo ">>> [w19-bench-ce-scripts] FAIL :: pre-fix unexpectedly passed"
  FAILS=$((FAILS+1))
else
  echo ">>> [w19-bench-ce-scripts] PASS :: target=$(echo "$t_out" | tail -1) | full=$(echo "$all_out" | tail -1) | pre-fix=$(tail -1 /tmp/pre3.log)"
fi

echo "TOTAL_FAILS=$FAILS"
[ "$FAILS" -eq 0 ]
