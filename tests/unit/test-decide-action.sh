#!/usr/bin/env bash
# Unit tests for scripts/lib/decide-action.sh.

set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"

# shellcheck source=../lib/assert.sh
. "$ROOT/tests/lib/assert.sh"
# shellcheck source=../../scripts/lib/decide-action.sh
. "$ROOT/scripts/lib/decide-action.sh"

# --- Claude (% used; thresholds 85 warn / 93 pause) ---

assert_eq "claude 0%  → ok"     "ok"      "$(decide_claude 0)"
assert_eq "claude 50% → ok"     "ok"      "$(decide_claude 50)"
assert_eq "claude 84% → ok"     "ok"      "$(decide_claude 84)"
assert_eq "claude 85% → warn"   "warn"    "$(decide_claude 85)"
assert_eq "claude 92% → warn"   "warn"    "$(decide_claude 92)"
assert_eq "claude 93% → pause"  "pause"   "$(decide_claude 93)"
assert_eq "claude 100% → pause" "pause"   "$(decide_claude 100)"
assert_eq "claude empty → unknown"      "unknown" "$(decide_claude '')"
assert_eq "claude garbage → unknown"    "unknown" "$(decide_claude 'abc')"
assert_eq "claude 50% literal → ok"     "ok"      "$(decide_claude '50%')"

# --- Codex (% left; thresholds 15 warn / 7 pause) ---

assert_eq "codex 100% → ok"   "ok"      "$(decide_codex 100)"
assert_eq "codex 16% → ok"    "ok"      "$(decide_codex 16)"
assert_eq "codex 15% → warn"  "warn"    "$(decide_codex 15)"
assert_eq "codex 8% → warn"   "warn"    "$(decide_codex 8)"
assert_eq "codex 7% → pause"  "pause"   "$(decide_codex 7)"
assert_eq "codex 0% → pause"  "pause"   "$(decide_codex 0)"
assert_eq "codex empty → unknown"   "unknown" "$(decide_codex '')"

# --- Override thresholds via env ---

USAGE_MONITOR_CLAUDE_WARN_PCT=70 USAGE_MONITOR_CLAUDE_PAUSE_PCT=80 \
  assert_eq "claude 75% (warn=70 pause=80) → warn" "warn" "$(USAGE_MONITOR_CLAUDE_WARN_PCT=70 USAGE_MONITOR_CLAUDE_PAUSE_PCT=80 decide_claude 75)"

USAGE_MONITOR_CODEX_WARN_LEFT=30 USAGE_MONITOR_CODEX_PAUSE_LEFT=20 \
  assert_eq "codex 25% (warn=30 pause=20) → warn" "warn" "$(USAGE_MONITOR_CODEX_WARN_LEFT=30 USAGE_MONITOR_CODEX_PAUSE_LEFT=20 decide_codex 25)"

# --- combine_decisions: pause > warn > ok > unknown ---

assert_eq "combine ok+ok=ok"           "ok"     "$(combine_decisions ok ok)"
assert_eq "combine warn+ok=warn"       "warn"   "$(combine_decisions warn ok)"
assert_eq "combine ok+warn=warn"       "warn"   "$(combine_decisions ok warn)"
assert_eq "combine pause+ok=pause"     "pause"  "$(combine_decisions pause ok)"
assert_eq "combine ok+pause=pause"     "pause"  "$(combine_decisions ok pause)"
assert_eq "combine warn+pause=pause"   "pause"  "$(combine_decisions warn pause)"
assert_eq "combine unknown+ok=ok"      "ok"     "$(combine_decisions unknown ok)"
assert_eq "combine unknown+unknown=unknown" "unknown" "$(combine_decisions unknown unknown)"

_summary
