#!/usr/bin/env bash
set -eo pipefail
bash -c 'cd src/ws-ckpt/src/plugins/hermes && python3 -m pip install -q pytest >/dev/null 2>&1; echo "HERMES: $(python3 -m pytest -q 2>&1 | tail -1)"; cd ../openclaw && npm ci --silent >/dev/null 2>&1 && npx tsc --noEmit && echo TSC_OK && npx vitest run 2>&1 | grep -E "Test Files|Tests |FAIL"'
