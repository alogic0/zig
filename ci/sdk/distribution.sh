#!/usr/bin/env bash
# Entry point in the integration host's private fixture container.
set -euo pipefail
ulimit -c 0
temp=$(realpath --relative-to=. "$ZLLVM_TEMP_ROOT")
rows="$temp/real-rows"
mkdir -p "$rows/validation/cohort" "$rows/cache/cohort"
"$ZIG" build distribution-all -- --serial --fresh-real-rows --zig-emitter="$ZIG_EMITTER" \
    --serial-root="$temp/serial" --real-rows-validation-root="$rows/validation/cohort" \
    --real-rows-cache-root="$rows/cache/cohort" 2>&1 | tee "$ZLLVM_RUN_ROOT/distribution.log"
zigrep --no-config '^summary distribution-all-serial .*subgates=17 .*local_fail=0$' "$ZLLVM_RUN_ROOT/distribution.log"
read -r sha _ < <(sha256sum "$ZLLVM_EXE")
jqz -e --arg sha "$sha" --arg path "$ZLLVM_EXE" \
    'assert(.zllvm_resolved==$path and .zllvm_sha256==$sha,.)' "$ZLLVM_INTEGRATED_OUTPUT_ROOT/toolchain.json"
jqz -e 'assert(.status=="passed" and .completed and .returncode==0,.)' "$ZLLVM_INTEGRATED_OUTPUT_ROOT/report.json"
