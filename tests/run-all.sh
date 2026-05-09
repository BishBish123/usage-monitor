#!/usr/bin/env bash
# Run all unit + integration tests, aggregate results, exit non-zero on any
# failure. Designed to be run by CI or by users via `bash tests/run-all.sh`.
#
# Usage:
#   tests/run-all.sh              — run all
#   tests/run-all.sh unit         — only unit tests (no TUI; <5s)
#   tests/run-all.sh integration  — only integration tests
#
# Env:
#   USAGE_MONITOR_SKIP_TUI=1      — skip the TUI integration test even when
#                                   binaries are present (CI / fast mode)

set -u
HERE="$(cd "$(dirname "$0")" && pwd)"

mode="${1:-all}"

run_test() {
  local file="$1"
  printf '\n## %s\n' "$file"
  if bash "$file"; then
    return 0
  else
    return 1
  fi
}

failed=0
ran=0

if [ "$mode" = "all" ] || [ "$mode" = "unit" ]; then
  for t in "$HERE/unit/"*.sh; do
    [ -f "$t" ] || continue
    ran=$((ran+1))
    run_test "$t" || failed=$((failed+1))
  done
fi

if [ "$mode" = "all" ] || [ "$mode" = "integration" ]; then
  for t in "$HERE/integration/"*.sh; do
    [ -f "$t" ] || continue
    # The TUI test is the slow one — let users opt out
    if [ "${USAGE_MONITOR_SKIP_TUI:-0}" = "1" ] && [[ "$t" == *test-tui-checks* ]]; then
      printf '\n## %s — SKIPPED (USAGE_MONITOR_SKIP_TUI=1)\n' "$t"
      continue
    fi
    ran=$((ran+1))
    run_test "$t" || failed=$((failed+1))
  done
fi

printf '\n========================================\n'
printf 'Test files run:    %d\n' "$ran"
printf 'Test files failed: %d\n' "$failed"

if [ "$failed" -gt 0 ]; then
  exit 1
fi
exit 0
