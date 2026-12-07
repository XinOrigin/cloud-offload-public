#!/usr/bin/env bash
set -uo pipefail

ITEM="${OFFLOAD_ITEM:-${MATRIX_ITEM:-}}"
if [ -z "$ITEM" ]; then
  echo "ERROR: OFFLOAD_ITEM is empty" >&2
  exit 2
fi

ROOT_DIR="$(pwd)"
META_JSON="$ROOT_DIR/patches/${ITEM}.json"
PATCH_FILE="$ROOT_DIR/patches/${ITEM}.patch"
RES_DIR="$ROOT_DIR/results"
mkdir -p "$RES_DIR"
LOG_FILE="$RES_DIR/${ITEM}.log"
SUMMARY_FILE="$RES_DIR/${ITEM}.result.json"

exec > >(tee -a "$LOG_FILE") 2>&1

echo "=========================================="
echo "[W18-CLOUD] item=$ITEM host=$(hostname) cores=$(nproc) date=$(date -u +%FT%TZ)"
echo "=========================================="

KIND=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["kind"])' "$META_JSON")
BASE_SHA=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["base_sha"])' "$META_JSON")
SPARSE_PATHS=$(python3 -c 'import json,sys; print(" ".join(json.load(open(sys.argv[1]))["sparse_paths"]))' "$META_JSON")
TEST_FILES=$(python3 -c 'import json,sys; print(" ".join(json.load(open(sys.argv[1])).get("test_files", [])))' "$META_JSON")
CHANGED_PY=$(python3 -c 'import json,sys; print(" ".join(json.load(open(sys.argv[1])).get("changed_py", [])))' "$META_JSON")
BRANCH=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["branch"])' "$META_JSON")
COMMIT_SHA=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["commit_sha"])' "$META_JSON")

STATUS="PASS"
FAILED_STEP=""
PRE_FIX_PROOF="SKIPPED"

fail_step() {
  STATUS="FAIL"
  FAILED_STEP="${FAILED_STEP:+$FAILED_STEP,}$1"
  echo "[W18-CLOUD][FAIL] step=$1"
}

run_ruff_diff() {
  local runner="$1"
  shift
  $runner python3 -B - "$@" <<'PY'
import json, re, subprocess, sys
files = sys.argv[1:]
diff_out = subprocess.check_output(["git", "diff", "-U0", "--", *files], text=True)
changed_lines = {}
cur = None
for ln in diff_out.splitlines():
    if ln.startswith("+++ b/"):
        cur = ln[6:]
        changed_lines.setdefault(cur, set())
    elif ln.startswith("@@ ") and cur:
        m = re.search(r"\+(\d+)(?:,(\d+))?", ln)
        if m:
            start = int(m.group(1))
            cnt = int(m.group(2)) if m.group(2) is not None else 1
            for n in range(start, start + max(cnt, 1)):
                changed_lines[cur].add(n)
r = subprocess.run(["ruff", "check", "--output-format=json", *files], capture_output=True, text=True)
try:
    issues = json.loads(r.stdout or "[]")
except Exception:
    print(r.stdout, r.stderr)
    sys.exit(r.returncode)
bad = []
for it in issues:
    fn = it.get("filename", "")
    for k, lines in changed_lines.items():
        if fn.endswith(k):
            row = it.get("location", {}).get("row", -1)
            if row in lines:
                bad.append((k, row, it.get("code"), it.get("message")))
            break
if bad:
    for k, row, code, msg in bad:
        print(f"RUFF_DIFF_FAIL {k}:{row} {code} {msg}")
    sys.exit(1)
print(f"RUFF_DIFF_OK (0 new issues across {len(files)} files; total pre-existing={len(issues)})")
PY
}

WORK="/tmp/repo-${ITEM}"
rm -rf "$WORK"
mkdir -p "$WORK"
cd "$WORK"

echo "[STEP 1] Sparse clone upstream ANOLISA @ $BASE_SHA"
git init -q
git remote add origin https://github.com/agentic-os-org/ANOLISA.git
git config core.sparseCheckout true
git sparse-checkout set --no-cone $SPARSE_PATHS
git fetch --depth 1 --filter=blob:none origin "$BASE_SHA"
git checkout -q "$BASE_SHA"

echo "[STEP 2] Verify patch applies cleanly"
if ! git apply --check "$PATCH_FILE"; then
  fail_step "git_apply_check"
fi

if [ "$STATUS" = "PASS" ]; then
  case "$KIND" in
    benchmark_py)
      echo "[STEP 3] Install uv + benchmark/claweval-runner deps"
      command -v uv >/dev/null 2>&1 || curl -LsSf https://astral.sh/uv/install.sh | sh
      export PATH="$HOME/.local/bin:$PATH"
      REL_TESTS=$(echo "$TEST_FILES" | tr ' ' '\n' | sed 's#^benchmark/claweval-runner/##' | tr '\n' ' ')

      if [ "$STATUS" = "PASS" ] && [ -n "$REL_TESTS" ]; then
        echo "[STEP 4] Pre-fix fail proof"
        cd "$WORK"
        git apply --include='benchmark/claweval-runner/tests/*' "$PATCH_FILE" 2>/dev/null || true
        if ! (cd "$WORK/benchmark/claweval-runner" && PYTHONDONTWRITEBYTECODE=1 uv run --extra dev --with pytest pytest -o cache_dir=/tmp/pytest_pre -q $REL_TESTS >/tmp/pre_bench.log 2>&1); then
          PRE_FIX_PROOF="CONFIRMED_FAIL_BEFORE_FIX"
          echo "  [PRE-FIX FAIL CONFIRMED]"
          tail -n 20 /tmp/pre_bench.log
        else
          PRE_FIX_PROOF="NO_PRE_FIX_FAIL_DETECTED"
        fi
        git checkout -- .
        git clean -fd
      fi

      if [ "$STATUS" = "PASS" ]; then
        echo "[STEP 5] Apply full patch & run diff-ruff + pytest + full claweval-runner suite"
        cd "$WORK"
        git apply "$PATCH_FILE" || fail_step "git_apply"
        if [ -n "$CHANGED_PY" ]; then
          run_ruff_diff "uv run --with ruff" $CHANGED_PY || fail_step "ruff_diff_check"
        fi
        (cd "$WORK/benchmark/claweval-runner" && PYTHONDONTWRITEBYTECODE=1 uv run --extra dev --with pytest pytest -o cache_dir=/tmp/pytest_post -v $REL_TESTS) || fail_step "pytest_targeted"
        (cd "$WORK/benchmark/claweval-runner" && PYTHONDONTWRITEBYTECODE=1 uv run --extra dev --with pytest pytest -o cache_dir=/tmp/pytest_all -q tests) || fail_step "pytest_full"
        UNTRACKED=$(git status --short --untracked-files=all | grep -E '__pycache__|\.pyc' || true)
        if [ -n "$UNTRACKED" ]; then
          echo "ERROR: __pycache__ / .pyc pollution detected:"
          echo "$UNTRACKED"
          fail_step "pycache_pollution"
        else
          echo "ZERO_PYCACHE_POLLUTION_OK"
        fi
      fi
      ;;

    tokenless_py)
      echo "[STEP 3] Install uv + pytest + ruff for tokenless Python"
      command -v uv >/dev/null 2>&1 || curl -LsSf https://astral.sh/uv/install.sh | sh
      export PATH="$HOME/.local/bin:$PATH"

      if [ "$STATUS" = "PASS" ] && [ -n "$TEST_FILES" ]; then
        echo "[STEP 4] Pre-fix fail proof"
        cd "$WORK"
        git apply --include='src/tokenless/*test*' "$PATCH_FILE" 2>/dev/null || true
        if ! (cd "$WORK" && PYTHONDONTWRITEBYTECODE=1 uv run --python 3.11 --with pytest pytest -o cache_dir=/tmp/pytest_pre -q $TEST_FILES >/tmp/pre_tl.log 2>&1); then
          PRE_FIX_PROOF="CONFIRMED_FAIL_BEFORE_FIX"
          echo "  [PRE-FIX FAIL CONFIRMED]"
          tail -n 20 /tmp/pre_tl.log
        else
          PRE_FIX_PROOF="NO_PRE_FIX_FAIL_DETECTED"
        fi
        git checkout -- .
        git clean -fd
      fi

      if [ "$STATUS" = "PASS" ]; then
        echo "[STEP 5] Apply full patch & run diff-ruff + targeted + regression suites"
        cd "$WORK"
        git apply "$PATCH_FILE" || fail_step "git_apply"
        if [ -n "$CHANGED_PY" ]; then
          run_ruff_diff "uv run --with ruff" $CHANGED_PY || fail_step "ruff_diff_check"
        fi
        PYTHONDONTWRITEBYTECODE=1 uv run --python 3.11 --with pytest pytest -o cache_dir=/tmp/pytest_post -v $TEST_FILES || fail_step "pytest_targeted"
        if echo "$CHANGED_PY" | grep -q "hooks/\|hook_adapter"; then
          PYTHONDONTWRITEBYTECODE=1 uv run --python 3.11 --with pytest pytest -o cache_dir=/tmp/pytest_hc -q src/tokenless/tests/test_hook_contract.py || fail_step "pytest_hook_contract"
        fi
        if echo "$CHANGED_PY" | grep -q "qwenpaw\|agentscope"; then
          PYTHONDONTWRITEBYTECODE=1 uv run --python 3.11 --with pytest pytest -o cache_dir=/tmp/pytest_as -q src/tokenless/tests/test_qwenpaw_plugin.py src/tokenless/tests/test_agentscope_middleware.py || fail_step "pytest_agentscope_qwenpaw"
        fi
        UNTRACKED=$(git status --short --untracked-files=all | grep -E '__pycache__|\.pyc' || true)
        if [ -n "$UNTRACKED" ]; then
          echo "ERROR: __pycache__ / .pyc pollution detected:"
          echo "$UNTRACKED"
          fail_step "pycache_pollution"
        else
          echo "ZERO_PYCACHE_POLLUTION_OK"
        fi
      fi
      ;;

    sec_core_py)
      echo "[STEP 3] Install uv + sec-core Python deps"
      command -v uv >/dev/null 2>&1 || curl -LsSf https://astral.sh/uv/install.sh | sh
      export PATH="$HOME/.local/bin:$PATH"
      REL_TESTS=$(echo "$TEST_FILES" | tr ' ' '\n' | sed 's#^src/agent-sec-core/##' | tr '\n' ' ')
      REL_PY=$(echo "$CHANGED_PY" | tr ' ' '\n' | sed 's#^src/agent-sec-core/##' | tr '\n' ' ')

      if [ "$STATUS" = "PASS" ] && [ -n "$REL_TESTS" ]; then
        echo "[STEP 4] Pre-fix fail proof on sec-core Python tests"
        cd "$WORK"
        git apply --include='src/agent-sec-core/tests/*' "$PATCH_FILE" 2>/dev/null || true
        if ! (cd "$WORK/src/agent-sec-core" && PYTHONDONTWRITEBYTECODE=1 uv run --project agent-sec-cli --with pytest pytest -o cache_dir=/tmp/pytest_pre -q $REL_TESTS >/tmp/pre_sec.log 2>&1); then
          PRE_FIX_PROOF="CONFIRMED_FAIL_BEFORE_FIX"
          echo "  [PRE-FIX FAIL CONFIRMED]"
          tail -n 20 /tmp/pre_sec.log
        else
          PRE_FIX_PROOF="NO_PRE_FIX_FAIL_DETECTED"
        fi
        git checkout -- .
        git clean -fd
      fi

      if [ "$STATUS" = "PASS" ]; then
        echo "[STEP 5] Apply full patch & run upstream sec-core ruff/black/isort/pytest"
        cd "$WORK"
        git apply "$PATCH_FILE" || fail_step "git_apply"
        cd "$WORK/src/agent-sec-core"
        uv run --project agent-sec-cli --with ruff ruff check --config agent-sec-cli/pyproject.toml --ignore I001 $REL_PY || fail_step "py_ruff"
        uv run --project agent-sec-cli --with black black --check --diff --config agent-sec-cli/pyproject.toml $REL_PY || fail_step "py_black"
        uv run --project agent-sec-cli --with isort isort --check-only --diff --settings-path ../.. --profile black --line-length 80 $REL_PY || fail_step "py_isort"
        PYTHONDONTWRITEBYTECODE=1 uv run --project agent-sec-cli --with pytest pytest -o cache_dir=/tmp/pytest_post -v $REL_TESTS || fail_step "py_pytest"
        if echo "$REL_PY" | grep -q "daemon/"; then
          PYTHONDONTWRITEBYTECODE=1 uv run --project agent-sec-cli --with pytest pytest -o cache_dir=/tmp/pytest_daemon -q tests/unit-test/daemon || fail_step "py_pytest_daemon_all"
        fi
      fi
      ;;

    sight_bench_py)
      echo "[STEP 3] Install uv + ruff + pytest for agentsight benchmark Python"
      command -v uv >/dev/null 2>&1 || curl -LsSf https://astral.sh/uv/install.sh | sh
      export PATH="$HOME/.local/bin:$PATH"

      if [ "$STATUS" = "PASS" ] && [ -n "$TEST_FILES" ]; then
        echo "[STEP 4] Pre-fix fail proof"
        cd "$WORK"
        git apply --include='src/agentsight/scripts/benchmark/tests/*' "$PATCH_FILE" 2>/dev/null || true
        if ! (cd "$WORK" && PYTHONDONTWRITEBYTECODE=1 uv run --python 3.11 --with pytest pytest -o cache_dir=/tmp/pytest_pre -q $TEST_FILES >/tmp/pre_sight_py.log 2>&1); then
          PRE_FIX_PROOF="CONFIRMED_FAIL_BEFORE_FIX"
          echo "  [PRE-FIX FAIL CONFIRMED]"
          tail -n 20 /tmp/pre_sight_py.log
        else
          PRE_FIX_PROOF="NO_PRE_FIX_FAIL_DETECTED"
        fi
        git checkout -- .
        git clean -fd
      fi

      if [ "$STATUS" = "PASS" ]; then
        echo "[STEP 5] Apply full patch & run diff-ruff + pytest + upstream benchmark suites"
        cd "$WORK"
        git apply "$PATCH_FILE" || fail_step "git_apply"
        if [ -n "$CHANGED_PY" ]; then
          run_ruff_diff "uv run --with ruff" $CHANGED_PY || fail_step "ruff_diff_check"
        fi
        PYTHONDONTWRITEBYTECODE=1 uv run --python 3.11 --with pytest pytest -o cache_dir=/tmp/pytest_post -v $TEST_FILES || fail_step "pytest_targeted"
        # Run all related non-procfs campaign/resource/upstream benchmark suites
        EXTRA_SUITES=""
        for f in \
          src/agentsight/scripts/benchmark/tests/test_campaign_evidence.py \
          src/agentsight/scripts/benchmark/tests/test_campaign_evaluation.py \
          src/agentsight/scripts/benchmark/tests/test_campaign_claim_gate.py \
          src/agentsight/scripts/benchmark/tests/test_campaign_partial_json.py \
          src/agentsight/scripts/benchmark/tests/test_campaign_overflow.py \
          src/agentsight/scripts/benchmark/tests/test_resource_report.py \
          src/agentsight/scripts/benchmark/tests/test_resource_cpu_intervals.py \
          src/agentsight/scripts/benchmark/tests/test_resource_limits.py \
          src/agentsight/scripts/benchmark/tests/test_benchmark_stats.py \
          src/agentsight/scripts/benchmark/tests/test_benchmark.py; do
          [ -f "$f" ] && EXTRA_SUITES="$EXTRA_SUITES $f"
        done
        PYTHONDONTWRITEBYTECODE=1 uv run --python 3.11 --with pytest --with h2 pytest -o cache_dir=/tmp/pytest_all -q $EXTRA_SUITES || fail_step "pytest_upstream_bench"
        UNTRACKED=$(git status --short --untracked-files=all | grep -E '__pycache__|\.pyc' || true)
        if [ -n "$UNTRACKED" ]; then
          echo "ERROR: __pycache__ / .pyc pollution detected:"
          echo "$UNTRACKED"
          fail_step "pycache_pollution"
        else
          echo "ZERO_PYCACHE_POLLUTION_OK"
        fi
      fi
      ;;

    sight_ts)
      echo "[STEP 3] Install dashboard npm deps"
      cd "$WORK/src/agentsight/dashboard"
      npm ci --no-audit --no-fund || fail_step "npm_ci"

      if [ "$STATUS" = "PASS" ] && [ -n "$TEST_FILES" ]; then
        echo "[STEP 4] Pre-fix fail proof (test hunks only on origin/main)"
        cd "$WORK"
        git apply --include='src/agentsight/dashboard/tests/*' "$PATCH_FILE" 2>/dev/null || true
        cd "$WORK/src/agentsight/dashboard"
        PRE_FAIL=0
        for script in test:token-savings-rate test:token-savings-selection test:api-client test:stale-load test:dashboard-controls; do
          if ! npm run "$script" >/tmp/pre_${script}.log 2>&1; then
            PRE_FAIL=1
            echo "  [PRE-FIX FAIL CONFIRMED] npm run $script failed as expected"
          fi
        done
        if [ "$PRE_FAIL" = "1" ]; then
          PRE_FIX_PROOF="CONFIRMED_FAIL_BEFORE_FIX"
        else
          PRE_FIX_PROOF="NO_PRE_FIX_FAIL_DETECTED"
        fi
        cd "$WORK"
        git checkout -- .
        git clean -fd
      fi

      if [ "$STATUS" = "PASS" ]; then
        echo "[STEP 5] Apply full patch & run tsc + ALL dashboard tests"
        cd "$WORK"
        git apply "$PATCH_FILE" || fail_step "git_apply"
        cd "$WORK/src/agentsight/dashboard"
        npm run typecheck || fail_step "tsc_typecheck"
        if [ "$STATUS" = "PASS" ]; then
          SCRIPTS=$(node -e 'const p=require("./package.json"); console.log(Object.keys(p.scripts).filter(k=>k.startsWith("test:")).join(" "))')
          for s in $SCRIPTS; do
            echo "--- Running npm run $s ---"
            if ! npm run "$s"; then
              fail_step "npm_${s}"
            fi
          done
        fi
      fi
      ;;

    *)
      fail_step "unknown_kind_${KIND}"
      ;;
  esac
fi

python3 - "$SUMMARY_FILE" "$ITEM" "$BRANCH" "$COMMIT_SHA" "$STATUS" "$FAILED_STEP" "$PRE_FIX_PROOF" <<'PY'
import json, sys
out, item, branch, sha, status, failed, prefix = sys.argv[1:]
with open(out, "w", encoding="utf-8") as fp:
    json.dump({
        "item": item,
        "branch": branch,
        "commit_sha": sha,
        "status": status,
        "failed_step": failed,
        "pre_fix_proof": prefix,
    }, fp, indent=2)
PY

echo "=========================================="
echo "[W18-CLOUD] DONE item=$ITEM status=$STATUS failed_step=$FAILED_STEP pre_fix=$PRE_FIX_PROOF"
echo "=========================================="
[ "$STATUS" = "PASS" ]
