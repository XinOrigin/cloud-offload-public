#!/usr/bin/env bash
set -uo pipefail

ITEM="${OFFLOAD_ITEM:?OFFLOAD_ITEM not set}"
ROOT_DIR="$(pwd)"
META_JSON="$ROOT_DIR/patches/${ITEM}.json"
PATCH_FILE="$ROOT_DIR/patches/${ITEM}.patch"
RES_DIR="$ROOT_DIR/results"
mkdir -p "$RES_DIR"
LOG_FILE="$RES_DIR/${ITEM}.log"
SUMMARY_FILE="$RES_DIR/${ITEM}.result.json"

exec > >(tee -a "$LOG_FILE") 2>&1

echo "=========================================="
echo "[CLOUD-VERIFY] item=$ITEM host=$(hostname) cores=$(nproc) date=$(date -u +%FT%TZ)"
echo "=========================================="

KIND=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["kind"])' "$META_JSON")
BASE_SHA=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["base_sha"])' "$META_JSON")
SPARSE_PATHS=$(python3 -c 'import json,sys; print(" ".join(json.load(open(sys.argv[1]))["sparse_paths"]))' "$META_JSON")
TEST_FILES=$(python3 -c 'import json,sys; print(" ".join(json.load(open(sys.argv[1])).get("test_files", [])))' "$META_JSON")
CHANGED_PY=$(python3 -c 'import json,sys; print(" ".join(json.load(open(sys.argv[1])).get("changed_py", [])))' "$META_JSON")
PY36_FILES=$(python3 -c 'import json,sys; print(" ".join(json.load(open(sys.argv[1])).get("py36_files", [])))' "$META_JSON")
BRANCH=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["branch"])' "$META_JSON")
COMMIT_SHA=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["commit_sha"])' "$META_JSON")

STATUS="PASS"
FAILED_STEP=""
PRE_FIX_PROOF="SKIPPED"

fail_step() {
  STATUS="FAIL"
  FAILED_STEP="$1"
  echo "[CLOUD-VERIFY][FAIL] step=$1"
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
    sight_ts)
      echo "[STEP 3] Install dashboard npm deps"
      cd "$WORK/src/agentsight/dashboard"
      npm ci --no-audit --no-fund || fail_step "npm_ci"

      if [ "$STATUS" = "PASS" ] && [ -n "$TEST_FILES" ]; then
        echo "[STEP 4] Pre-fix fail proof (test hunks only on origin/main)"
        cd "$WORK"
        # Apply only test files to prove new regression tests fail before fix
        git apply --include='src/agentsight/dashboard/tests/*' "$PATCH_FILE" 2>/dev/null || true
        cd "$WORK/src/agentsight/dashboard"
        PRE_FAIL=0
        for script in test:api-client test:stale-load test:dashboard-controls test:token-savings-selection; do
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

    skill_py)
      echo "[STEP 3] Install os-skills test deps + ruff"
      python3 -m pip install -q -r "$WORK/src/os-skills/tests/requirements.txt" ruff || fail_step "pip_install"

      if [ "$STATUS" = "PASS" ] && [ -n "$TEST_FILES" ]; then
        echo "[STEP 4] Pre-fix fail proof (test hunks only on origin/main)"
        cd "$WORK"
        git apply --include='src/os-skills/tests/*' "$PATCH_FILE" 2>/dev/null || true
        if ! python3 -B -m unittest -v $TEST_FILES >/tmp/pre_skill.log 2>&1; then
          PRE_FIX_PROOF="CONFIRMED_FAIL_BEFORE_FIX"
          echo "  [PRE-FIX FAIL CONFIRMED]"
          tail -n 15 /tmp/pre_skill.log
        else
          PRE_FIX_PROOF="NO_PRE_FIX_FAIL_DETECTED"
        fi
        git checkout -- .
        git clean -fd
      fi

      if [ "$STATUS" = "PASS" ]; then
        echo "[STEP 5] Apply full patch & run upstream os-skills CI + zero-__pycache__ gate"
        cd "$WORK"
        git apply "$PATCH_FILE" || fail_step "git_apply"
        if [ -n "$PY36_FILES" ]; then
          python3 -B -c '
import ast, sys
for f in sys.argv[1:]:
    ast.parse(open(f, encoding="utf-8").read(), filename=f, feature_version=(3, 6))
    print("PY36_AST_OK:", f)
' $PY36_FILES || fail_step "py36_ast"
        fi
        if [ -n "$CHANGED_PY" ]; then
          python3 -B - $CHANGED_PY <<'PY' || fail_step "ruff_diff_check"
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
r = subprocess.run(["ruff", "check", "--ignore", "TRY004,FURB188", "--output-format=json", *files], capture_output=True, text=True)
try:
    issues = json.loads(r.stdout or "[]")
except Exception:
    print(r.stdout, r.stderr)
    sys.exit(r.returncode)
bad = []
for it in issues:
    fn = it.get("filename", "")
    # normalize to repo-relative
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
        fi
        # Run WITHOUT -B exactly like upstream CI (never skip on ruff)!
        python3 -m unittest discover -s src/os-skills/tests -v || fail_step "unittest_discover"
        UNTRACKED=$(git status --short --untracked-files=all | grep -E '__pycache__|\.pyc' || true)
        if [ -n "$UNTRACKED" ]; then
          echo "ERROR: __pycache__ / .pyc pollution detected without -B:"
          echo "$UNTRACKED"
          fail_step "pycache_pollution"
        else
          echo "ZERO_PYCACHE_POLLUTION_OK"
        fi
        python3 src/os-skills/packaging/cosh_manifests.py || fail_step "cosh_manifests_run"
        if [ -f .github/actions/prebuilt-rust-common/test_plan_matrix.py ]; then
          python3 .github/actions/prebuilt-rust-common/test_plan_matrix.py || fail_step "test_plan_matrix"
        fi
        if [ -f .github/actions/build-os-skills-prebuilt/test.sh ]; then
          bash .github/actions/build-os-skills-prebuilt/test.sh || fail_step "build_os_skills_test_sh"
        fi
      fi
      ;;

    sec_core_v2_py)
      echo "[STEP 3] Setup Python lint/test tools & pin upstream Rust 1.93.0 toolchain"
      command -v uv >/dev/null 2>&1 || curl -LsSf https://astral.sh/uv/install.sh | sh
      export PATH="$HOME/.local/bin:$HOME/.cargo/bin:$PATH"
      rustup toolchain install 1.93.0 --profile minimal --component rustfmt,clippy --no-self-update
      rustc +1.93.0 --version
      cargo +1.93.0 --version

      if [ "$STATUS" = "PASS" ]; then
        echo "[STEP 4] Pre-fix fail proof on Python test_llm_engine.py"
        cd "$WORK"
        git apply --include='src/agent-sec-core/tests/*' "$PATCH_FILE" 2>/dev/null || true
        if ! (cd "$WORK/src/agent-sec-core" && uv run --project agent-sec-cli --with pytest pytest -q tests/unit-test/code_scanner/test_llm_engine.py >/tmp/pre_sec_py.log 2>&1); then
          PRE_FIX_PROOF="CONFIRMED_FAIL_BEFORE_FIX_PY"
          echo "  [PRE-FIX PY FAIL CONFIRMED]"
          tail -n 15 /tmp/pre_sec_py.log
        else
          PRE_FIX_PROOF="NO_PY_PRE_FAIL"
        fi
        git checkout -- .
        git clean -fd
      fi

      if [ "$STATUS" = "PASS" ]; then
        echo "[STEP 5] Apply full patch & verify Rust V2 (1.93.0) + Python V1 gates (no short-circuit)"
        cd "$WORK"
        git apply "$PATCH_FILE" || fail_step "git_apply"

        echo "--- Rust V2 fmt (+1.93.0) ---"
        cargo +1.93.0 fmt --manifest-path src/agent-sec-core/v2/Cargo.toml --all -- --check || fail_step "cargo_fmt"

        echo "--- Rust V2 clippy (+1.93.0 pedantic + deny warnings) ---"
        cargo +1.93.0 clippy --manifest-path src/agent-sec-core/v2/Cargo.toml -p asc-capability-code-scan --all-targets --locked -- -D warnings || fail_step "cargo_clippy"

        echo "--- Rust V2 unit tests (+1.93.0) ---"
        cargo +1.93.0 test --manifest-path src/agent-sec-core/v2/Cargo.toml -p asc-capability-code-scan --locked -- --nocapture || fail_step "cargo_test"

        echo "--- Rust V2 docs (+1.93.0) ---"
        cargo +1.93.0 doc --manifest-path src/agent-sec-core/v2/Cargo.toml -p asc-capability-code-scan --no-deps --locked || fail_step "cargo_doc"

        echo "--- Python V1 black/isort/ruff/pytest ---"
        cd "$WORK/src/agent-sec-core"
        uv run --project agent-sec-cli --with ruff --with black --with isort --with pytest ruff check --config agent-sec-cli/pyproject.toml \
          agent-sec-cli/src/agent_sec_cli/code_scanner/engine/llm_engine.py \
          tests/unit-test/code_scanner/test_llm_engine.py || fail_step "py_ruff"
        uv run --project agent-sec-cli --with black black --check --diff --config agent-sec-cli/pyproject.toml \
          agent-sec-cli/src/agent_sec_cli/code_scanner/engine/llm_engine.py \
          tests/unit-test/code_scanner/test_llm_engine.py || fail_step "py_black"
        uv run --project agent-sec-cli --with isort isort --check --diff --profile black --line-length 80 \
          agent-sec-cli/src/agent_sec_cli/code_scanner/engine/llm_engine.py \
          tests/unit-test/code_scanner/test_llm_engine.py || fail_step "py_isort"
        uv run --project agent-sec-cli --with pytest pytest -v tests/unit-test/code_scanner/test_llm_engine.py || fail_step "py_pytest"
      fi
      ;;

    tokenless_py)
      echo "[STEP 3] Install tokenless deps + ruff + pytest"
      command -v uv >/dev/null 2>&1 || curl -LsSf https://astral.sh/uv/install.sh | sh
      export PATH="$HOME/.local/bin:$PATH"

      if [ "$STATUS" = "PASS" ] && [ -n "$TEST_FILES" ]; then
        echo "[STEP 4] Pre-fix fail proof"
        cd "$WORK"
        git apply --include='src/tokenless/*test*' "$PATCH_FILE" 2>/dev/null || true
        if ! (cd "$WORK" && uv run --with pytest pytest -o cache_dir=/tmp/pytest_pre -q $TEST_FILES >/tmp/pre_tl.log 2>&1); then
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
        echo "[STEP 5] Apply full patch & run diff-ruff + pytest + zero-__pycache__ (no short-circuit)"
        cd "$WORK"
        git apply "$PATCH_FILE" || fail_step "git_apply"
        if [ -n "$CHANGED_PY" ]; then
          uv run --with ruff python3 -B - $CHANGED_PY <<'PY' || fail_step "ruff_diff_check"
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
        fi
        uv run --with pytest pytest -o cache_dir=/tmp/pytest_post -v $TEST_FILES || fail_step "pytest"
        UNTRACKED=$(git status --short --untracked-files=all | grep -E '__pycache__|\.pyc' || true)
        if [ -n "$UNTRACKED" ]; then
          echo "ERROR: __pycache__ / .pyc pollution detected:"
          echo "$UNTRACKED"
          fail_step "pycache_pollution"
        else
          echo "ZERO_PYCACHE_POLLUTION_OK"
        fi
        if echo "$TEST_FILES" | grep -q "benchmark/reporting/tests"; then
          PYTHONDONTWRITEBYTECODE=1 uv run --with pytest pytest -o cache_dir=/tmp/pytest_all -q src/tokenless/benchmark/reporting/tests || fail_step "pytest_reporting_all"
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
        if ! (cd "$WORK" && uv run --with pytest pytest -o cache_dir=/tmp/pytest_pre -q $TEST_FILES >/tmp/pre_bench.log 2>&1); then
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
        echo "[STEP 5] Apply full patch & run diff-ruff + pytest + upstream benchmark suites"
        cd "$WORK"
        git apply "$PATCH_FILE" || fail_step "git_apply"
        if [ -n "$CHANGED_PY" ]; then
          uv run --with ruff python3 -B - $CHANGED_PY <<'PY' || fail_step "ruff_diff_check"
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
        fi
        uv run --with pytest pytest -o cache_dir=/tmp/pytest_post -v $TEST_FILES || fail_step "pytest"
        UNTRACKED=$(git status --short --untracked-files=all | grep -E '__pycache__|\.pyc' || true)
        if [ -n "$UNTRACKED" ]; then
          echo "ERROR: __pycache__ / .pyc pollution detected:"
          echo "$UNTRACKED"
          fail_step "pycache_pollution"
        else
          echo "ZERO_PYCACHE_POLLUTION_OK"
        fi
        PYTHONDONTWRITEBYTECODE=1 uv run --with pytest pytest -o cache_dir=/tmp/pytest_all -q \
          src/agentsight/scripts/benchmark/tests/test_benchmark_stats.py \
          src/agentsight/scripts/benchmark/tests/test_latency_statistics.py \
          src/agentsight/scripts/benchmark/tests/test_collector_cpu_gaps.py \
          src/agentsight/scripts/benchmark/tests/test_benchmark_process_identity.py \
          src/agentsight/scripts/benchmark/tests/test_resource_cpu_intervals.py \
          src/agentsight/scripts/benchmark/tests/test_benchmark.py || fail_step "pytest_upstream_bench"
      fi
      ;;

    sec_core_py)
      echo "[STEP 3] Install uv + sec-core Python deps (no Rust needed)"
      command -v uv >/dev/null 2>&1 || curl -LsSf https://astral.sh/uv/install.sh | sh
      export PATH="$HOME/.local/bin:$PATH"

      REL_TESTS=$(echo "$TEST_FILES" | tr ' ' '\n' | sed 's#^src/agent-sec-core/##' | tr '\n' ' ')
      REL_PY=$(echo "$CHANGED_PY" | tr ' ' '\n' | sed 's#^src/agent-sec-core/##' | tr '\n' ' ')

      if [ "$STATUS" = "PASS" ] && [ -n "$REL_TESTS" ]; then
        echo "[STEP 4] Pre-fix fail proof on sec-core Python tests"
        cd "$WORK"
        git apply --include='src/agent-sec-core/tests/*' "$PATCH_FILE" 2>/dev/null || true
        if ! (cd "$WORK/src/agent-sec-core" && PYTHONDONTWRITEBYTECODE=1 uv run --project agent-sec-cli --with pytest pytest -o cache_dir=/tmp/pytest_pre -q $REL_TESTS >/tmp/pre_sec_py.log 2>&1); then
          PRE_FIX_PROOF="CONFIRMED_FAIL_BEFORE_FIX"
          echo "  [PRE-FIX FAIL CONFIRMED]"
          tail -n 20 /tmp/pre_sec_py.log
        else
          PRE_FIX_PROOF="NO_PRE_FIX_FAIL_DETECTED"
        fi
        git checkout -- .
        git clean -fd
      fi

      if [ "$STATUS" = "PASS" ]; then
        echo "[STEP 5] Apply full patch & run upstream sec-core ruff/black/isort/pytest (no short-circuit)"
        cd "$WORK"
        git apply "$PATCH_FILE" || fail_step "git_apply"
        cd "$WORK/src/agent-sec-core"
        uv run --project agent-sec-cli --with ruff ruff check --config agent-sec-cli/pyproject.toml $REL_PY || fail_step "py_ruff"
        uv run --project agent-sec-cli --with black black --check --diff --config agent-sec-cli/pyproject.toml $REL_PY || fail_step "py_black"
        uv run --project agent-sec-cli --with isort isort --check --diff --profile black --line-length 80 $REL_PY || fail_step "py_isort"
        PYTHONDONTWRITEBYTECODE=1 uv run --project agent-sec-cli --with pytest pytest -o cache_dir=/tmp/pytest_post -v $REL_TESTS || fail_step "py_pytest"
        if echo "$REL_PY" | grep -q "skill_ledger/"; then
          PYTHONDONTWRITEBYTECODE=1 uv run --project agent-sec-cli --with pytest pytest -o cache_dir=/tmp/pytest_sl -q tests/unit-test/skill_ledger || fail_step "py_pytest_skill_ledger_all"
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
echo "[CLOUD-VERIFY] DONE item=$ITEM status=$STATUS failed_step=$FAILED_STEP pre_fix=$PRE_FIX_PROOF"
echo "=========================================="
[ "$STATUS" = "PASS" ]
