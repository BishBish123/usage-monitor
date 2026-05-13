#!/usr/bin/env bash
# Adversarial tests for hook scripts: malformed input, missing dependencies,
# unusual environments. Each test asserts the hook degrades gracefully (exits
# 0 or 2; never crashes; never blocks tools accidentally).

set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"

# shellcheck source=../lib/assert.sh
. "$ROOT/tests/lib/assert.sh"

TMP_STATE="$(mktemp -d -t usage-monitor-fail-XXXX)"
export USAGE_MONITOR_STATE_DIR="$TMP_STATE"
export CLAUDE_PLUGIN_ROOT="$ROOT"
# Sandbox the codex jsonl fast-path: point at an empty dir so the fetcher
# exits 2 ("no rollouts") without reading the user's real ~/.codex/sessions.
# Without this, tests that aim to trigger "all checks fail → fail open" can
# accidentally succeed via JSONL using the user's live codex usage data.
TMP_CODEX_HOME="$(mktemp -d -t usage-monitor-fail-codex-XXXX)"
export CODEX_HOME="$TMP_CODEX_HOME"
trap 'rm -rf "$TMP_STATE" "$TMP_CODEX_HOME"' EXIT

# Helper to seed a vendor cache
_seed() {
  cat > "$TMP_STATE/$1.json" <<EOF
{"ts":9999999999,"ok":true,"raw":"sim","fields":{"session_pct":"50","fivehour_left":"50","session_reset":"Resets 7am","fivehour_reset":"06:54"},"decision":"$2","summary":"$3"}
EOF
}

############################################################################
# 1. Hook script invoked with empty stdin (no JSON event)
############################################################################

# v0.2.2: SessionStart is silent on combined=ok. Seed warn-state so the
# "still emits valid context" check actually exercises the inject path.
_seed claude warn "claude: 88% used (warn)"
_seed codex  ok   "codex: ok"

out=$(printf '' | "$ROOT/scripts/hook-pre-tool.sh" 2>&1); rc=$?
assert_exit_code "PreToolUse with empty stdin: exit 0 (allow)" 0 "$rc"

out=$(printf '' | "$ROOT/scripts/hook-user-prompt.sh" 2>&1); rc=$?
assert_exit_code "UserPromptSubmit with empty stdin: exit 0" 0 "$rc"

out=$(printf '' | "$ROOT/scripts/hook-session-start.sh" 2>&1); rc=$?
assert_exit_code "SessionStart with empty stdin: exit 0" 0 "$rc"
assert_contains "SessionStart with empty stdin: still emits valid context" \
  "additionalContext" "$out"

############################################################################
# 2. Hook script invoked with malformed JSON
############################################################################

bogus='{"this is not": valid'
out=$(printf '%s' "$bogus" | "$ROOT/scripts/hook-pre-tool.sh" 2>&1); rc=$?
assert_exit_code "PreToolUse with malformed JSON: exit 0 (allow)" 0 "$rc"

out=$(printf '%s' "$bogus" | "$ROOT/scripts/hook-user-prompt.sh" 2>&1); rc=$?
assert_exit_code "UserPromptSubmit with malformed JSON: exit 0" 0 "$rc"

############################################################################
# 3. Hook script invoked with no tool_name field at all
############################################################################

out=$(echo '{"random":"event"}' | "$ROOT/scripts/hook-pre-tool.sh" 2>&1); rc=$?
# Empty tool_name → fall through to the case "" branch → run the check
assert_exit_code "PreToolUse with no tool_name: exit 0 (treats as Agent)" 0 "$rc"

############################################################################
# 4. Hook with cache file missing entirely (first invocation)
############################################################################

rm -f "$TMP_STATE/claude.json" "$TMP_STATE/codex.json"
# This will trigger a real refresh attempt. To avoid hitting the actual TUI,
# stub the state dir AND override the check binaries. We stub by setting
# CLAUDE_USAGE_BIN / CODEX_USAGE_BIN to nonexistent commands so the check
# scripts fail fast with exit 1 (binary not in PATH).
out=$(echo '{"tool_name":"Agent","tool_input":{"prompt":"x"}}' | \
  CLAUDE_USAGE_BIN=/bin/false-this-bin-does-not-exist \
  CODEX_USAGE_BIN=/bin/false-this-bin-does-not-exist \
  USAGE_MONITOR_PRE_AGENT_TIMEOUT=5 \
  "$ROOT/scripts/hook-pre-tool.sh" 2>&1); rc=$?
# When checks fail, decision is unknown → hook allows (exit 0). The CRITICAL
# property: we should NEVER block on unknown state, only on explicit pause.
assert_exit_code "PreToolUse when checks fail: exit 0 (fail-open)" 0 "$rc"

############################################################################
# 5. Pause cache, but tool_name is not Agent or Task
############################################################################

_seed claude pause "claude: 95% used (pause)"
_seed codex  pause "codex: 5% left (pause)"

# A Bash tool call should pass through cleanly even when in pause state
for tool in Bash Read Write Edit Glob Grep TodoWrite WebFetch; do
  out=$(echo "{\"tool_name\":\"$tool\",\"tool_input\":{}}" | \
    "$ROOT/scripts/hook-pre-tool.sh" 2>&1); rc=$?
  assert_exit_code "PreToolUse $tool in pause state: exit 0 (only Agent/Task gated)" 0 "$rc"
done

############################################################################
# 6. Concurrent hook invocations (no race / corruption)
############################################################################

_seed claude warn "claude: 90% (warn)"
_seed codex  ok   "codex: ok"
rm -f "$TMP_STATE/last-prompt-injection.ts"

# Fire 5 user-prompt hooks in parallel, each with throttle=0
pids=()
for i in 1 2 3 4 5; do
  (echo '{"prompt":"hi"}' | USAGE_MONITOR_PROMPT_THROTTLE=0 \
    "$ROOT/scripts/hook-user-prompt.sh" >"$TMP_STATE/concurrent.$i.out" 2>&1) &
  pids+=($!)
done
for p in "${pids[@]}"; do wait "$p"; done

# All five should have run cleanly (no shell error in output)
all_clean=true
for i in 1 2 3 4 5; do
  if grep -qiE "error|fatal|line [0-9]+:" "$TMP_STATE/concurrent.$i.out" 2>/dev/null; then
    all_clean=false
    break
  fi
done
assert_eq "5x parallel UserPromptSubmit: no crashes" "true" "$all_clean"

############################################################################
# 7. Hook scripts run from a directory other than CLAUDE_PLUGIN_ROOT
############################################################################

# Hooks should work whether invoked with CWD set anywhere.
old_pwd="$PWD"
cd /tmp
out=$(echo '{"prompt":"hi"}' | "$ROOT/scripts/hook-user-prompt.sh" 2>&1); rc=$?
cd "$old_pwd"
assert_exit_code "UserPromptSubmit from /tmp: exit 0" 0 "$rc"

############################################################################
# 8. STATE_DIR override survives when set via env per call
############################################################################

other_state="$(mktemp -d -t usage-monitor-other-XXXX)"
USAGE_MONITOR_STATE_DIR="$other_state" out=$(USAGE_MONITOR_STATE_DIR="$other_state" \
  echo '{"prompt":"hi"}' | USAGE_MONITOR_STATE_DIR="$other_state" \
  "$ROOT/scripts/hook-user-prompt.sh" 2>&1); rc=$?
# Should silently succeed because $other_state has no cache files
assert_exit_code "UserPromptSubmit with empty alt state dir: exit 0" 0 "$rc"
rm -rf "$other_state"

############################################################################
# 9. SessionStart timeout cap (no real TUI: stub the binaries)
############################################################################

# With binaries stubbed and a tight 3s timeout, SessionStart should not
# stall longer than ~5s and should still emit something for Claude to see.
start_ts=$(date +%s)
out=$(echo '{}' | \
  CLAUDE_USAGE_BIN=/bin/false-this-bin-does-not-exist \
  CODEX_USAGE_BIN=/bin/false-this-bin-does-not-exist \
  USAGE_MONITOR_SESSION_START_TIMEOUT=3 \
  "$ROOT/scripts/hook-session-start.sh" 2>&1); rc=$?
end_ts=$(date +%s)
elapsed=$((end_ts - start_ts))

assert_exit_code "SessionStart with stubbed binaries: exit 0" 0 "$rc"
[ "$elapsed" -le 6 ] && _pass "SessionStart respects timeout (${elapsed}s ≤ 6s)" \
  || _fail "SessionStart respects timeout" "took ${elapsed}s, expected ≤ 6s"

############################################################################
# 10. Cache TTL boundary
############################################################################

now=$(date +%s)
# Write a cache file with ts = now-59 (still fresh under default 60s TTL)
cat > "$TMP_STATE/claude.json" <<EOF
{"ts":$((now-59)),"ok":true,"decision":"ok","summary":"under TTL"}
EOF
out=$(echo '{"tool_name":"Agent","tool_input":{}}' | \
  USAGE_MONITOR_CACHE_TTL=60 "$ROOT/scripts/hook-pre-tool.sh" 2>&1); rc=$?
assert_exit_code "Cache 59s old, TTL=60: hook uses cache, exit 0" 0 "$rc"

# Now write a cache file with ts = now-61 (stale, would refresh)
cat > "$TMP_STATE/claude.json" <<EOF
{"ts":$((now-61)),"ok":true,"decision":"ok","summary":"over TTL"}
EOF
# Stub binaries so refresh fails fast — but the OLD cache decision should
# NOT be lost; hook should still allow.
out=$(echo '{"tool_name":"Agent","tool_input":{}}' | \
  CLAUDE_USAGE_BIN=/bin/false-this-bin-does-not-exist \
  CODEX_USAGE_BIN=/bin/false-this-bin-does-not-exist \
  USAGE_MONITOR_CACHE_TTL=60 \
  USAGE_MONITOR_PRE_AGENT_TIMEOUT=5 \
  "$ROOT/scripts/hook-pre-tool.sh" 2>&1); rc=$?
assert_exit_code "Cache 61s old + failed refresh: hook still exits 0 (no false-pause)" 0 "$rc"

_summary
