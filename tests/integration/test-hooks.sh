#!/usr/bin/env bash
# Integration tests for the three hook scripts. Uses a fake state dir so we
# can inject pause/warn/ok decisions without driving the real TUI.

set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"

# shellcheck source=../lib/assert.sh
. "$ROOT/tests/lib/assert.sh"

export USAGE_MONITOR_STATE_DIR="$(mktemp -d -t usage-monitor-hook-test-XXXX)"
export CLAUDE_PLUGIN_ROOT="$ROOT"
# Disable codex auto-inactivity detection for these tests — we want codex to
# be considered "active" purely based on USAGE_MONITOR_VENDORS, so the seeded
# cache state is what's tested. Without this, tests run on a machine where
# codex hasn't been used in 6+ hours would see codex skipped from the inject
# text, masking real bugs.
export USAGE_MONITOR_CODEX_INACTIVE_THRESHOLD=0
trap 'rm -rf "$USAGE_MONITOR_STATE_DIR"' EXIT

# Helper: write a fake cache state for a vendor
_set_state() {
  local vendor="$1" decision="$2" summary="$3"
  cat > "$USAGE_MONITOR_STATE_DIR/$vendor.json" <<EOF
{"ts":9999999999,"ok":true,"raw":"sim","fields":{"session_pct":"50","fivehour_left":"50","session_reset":"Resets 7am","fivehour_reset":"06:54"},"decision":"$decision","summary":"$summary"}
EOF
}

# --- PreToolUse hook: non-Agent tool ---

out=$(echo '{"tool_name":"Bash","tool_input":{"command":"ls"}}' | "$ROOT/scripts/hook-pre-tool.sh" 2>&1)
rc=$?
assert_exit_code "PreToolUse on non-Agent tool: exit 0" 0 "$rc"
assert_eq "PreToolUse on non-Agent tool: silent" "" "$out"

# --- PreToolUse hook: Agent tool, ok state ---

_set_state claude ok "claude: 50% used (ok); Resets 7am"
_set_state codex  ok "codex: 50% left (ok); 06:54"

out=$(echo '{"tool_name":"Agent","tool_input":{"prompt":"x"}}' | "$ROOT/scripts/hook-pre-tool.sh" 2>&1)
rc=$?
assert_exit_code "PreToolUse Agent ok: exit 0" 0 "$rc"
assert_eq "PreToolUse Agent ok: silent" "" "$out"

# Same path for the alternate tool name "Task" used by some Claude Code variants
out=$(echo '{"tool_name":"Task","tool_input":{"prompt":"x"}}' | "$ROOT/scripts/hook-pre-tool.sh" 2>&1)
rc=$?
assert_exit_code "PreToolUse Task ok: exit 0" 0 "$rc"
assert_eq "PreToolUse Task ok: silent" "" "$out"

# --- PreToolUse hook: Agent tool, warn state ---

_set_state claude warn "claude: 88% used (warn)"
_set_state codex  ok   "codex: 50% left (ok)"

out=$(echo '{"tool_name":"Agent","tool_input":{"prompt":"x"}}' | "$ROOT/scripts/hook-pre-tool.sh")
rc=$?
assert_exit_code "PreToolUse Agent warn: exit 0" 0 "$rc"
assert_contains "PreToolUse Agent warn: emits additionalContext" \
  '"additionalContext"' "$out"
assert_contains "PreToolUse Agent warn: mentions WARN" \
  "WARN" "$out"

# --- PreToolUse hook: Agent tool, pause state ---

_set_state claude pause "claude: 95% used (pause); Resets 7am"
_set_state codex  ok    "codex: 50% left (ok); 06:54"

# Capture stdout and stderr separately
stdout=$(echo '{"tool_name":"Agent","tool_input":{"prompt":"x"}}' | "$ROOT/scripts/hook-pre-tool.sh" 2>/dev/null)
stderr=$(echo '{"tool_name":"Agent","tool_input":{"prompt":"x"}}' | "$ROOT/scripts/hook-pre-tool.sh" 2>&1 >/dev/null)
rc=$?

assert_exit_code "PreToolUse Agent pause: exit 2 (blocks tool)" 2 "$rc"
assert_contains "PreToolUse Agent pause: stderr mentions pause" \
  "PAUSE" "$stderr"
assert_contains "PreToolUse Agent pause: stderr mentions ScheduleWakeup" \
  "ScheduleWakeup" "$stderr"
assert_contains "PreToolUse Agent pause: stderr mentions reset time" \
  "Resets 7am" "$stderr"

# Same blocking behavior for the Task tool name
stderr_task=$(echo '{"tool_name":"Task","tool_input":{"prompt":"x"}}' | "$ROOT/scripts/hook-pre-tool.sh" 2>&1 >/dev/null)
rc_task=$?
assert_exit_code "PreToolUse Task pause: exit 2 (blocks tool)" 2 "$rc_task"
assert_contains "PreToolUse Task pause: stderr mentions PAUSE" "PAUSE" "$stderr_task"

# Verify an unrelated tool name still passes through silently even with pause cache
out_other=$(echo '{"tool_name":"Bash","tool_input":{"command":"x"}}' | "$ROOT/scripts/hook-pre-tool.sh" 2>&1)
rc_other=$?
assert_exit_code "PreToolUse Bash even in pause: exit 0 (only Agent/Task gated)" 0 "$rc_other"
assert_eq "PreToolUse Bash even in pause: silent" "" "$out_other"

# --- UserPromptSubmit hook: ok state, silent ---

_set_state claude ok "claude: ok"
_set_state codex  ok "codex: ok"

out=$(echo '{"prompt":"hi"}' | "$ROOT/scripts/hook-user-prompt.sh")
rc=$?
assert_exit_code "UserPromptSubmit ok: exit 0" 0 "$rc"
assert_eq "UserPromptSubmit ok: silent" "" "$out"

# --- UserPromptSubmit hook: warn state, throttling ---

_set_state claude warn "claude: warn"
_set_state codex  ok   "codex: ok"
rm -f "$USAGE_MONITOR_STATE_DIR/last-prompt-injection.ts"

out1=$(echo '{"prompt":"hi"}' | "$ROOT/scripts/hook-user-prompt.sh")
assert_contains "UserPromptSubmit warn (1st run): injects" "additionalContext" "$out1"

out2=$(echo '{"prompt":"hi"}' | "$ROOT/scripts/hook-user-prompt.sh")
assert_eq "UserPromptSubmit warn (2nd run): silent due to throttle" "" "$out2"

# Override throttle to 0 and try again — should re-inject. The env var must
# go on the line that runs the hook, not on the echo subshell.
out3=$(echo '{"prompt":"hi"}' | USAGE_MONITOR_PROMPT_THROTTLE=0 "$ROOT/scripts/hook-user-prompt.sh")
assert_contains "UserPromptSubmit warn (throttle=0): re-injects" "additionalContext" "$out3"

# --- UserPromptSubmit hook: pause state respects its own throttle (v0.2.2) ---

_set_state claude pause "claude: pause"
_set_state codex  ok    "codex: ok"
# Reset the throttle file so first fire injects
rm -f "$USAGE_MONITOR_STATE_DIR/last-prompt-injection.ts"

# 1st fire after reset → injects (throttle clock starts here)
out=$(echo '{"prompt":"hi"}' | "$ROOT/scripts/hook-user-prompt.sh")
assert_contains "UserPromptSubmit pause: 1st fire injects" "additionalContext" "$out"
assert_contains "UserPromptSubmit pause: mentions pause" "pause" "$out"

# 2nd fire immediately → silent due to pause throttle (v0.2.2: default 300s)
out=$(echo '{"prompt":"hi"}' | "$ROOT/scripts/hook-user-prompt.sh")
assert_eq "UserPromptSubmit pause (2nd run): silent due to throttle" "" "$out"

# 3rd fire with PAUSE_THROTTLE=0 → re-injects
out=$(echo '{"prompt":"hi"}' | USAGE_MONITOR_PAUSE_THROTTLE=0 \
      "$ROOT/scripts/hook-user-prompt.sh")
assert_contains "UserPromptSubmit pause (PAUSE_THROTTLE=0): re-injects" \
  "additionalContext" "$out"

# --- SessionStart hook: emits valid JSON (v0.2.2 only injects on warn/pause) ---

# v0.2.2: SessionStart is silent on combined=ok. Seed warn-state so it emits.
cache_dir="$USAGE_MONITOR_STATE_DIR"
_set_state claude warn "claude: 88% used (warn); Resets 7am"
_set_state codex  ok   "codex: 60% left (ok); 06:54"

# Cache is fresh (ts=9999999999) so refresh is skipped; the warn state surfaces.
out=$(echo '{"session_id":"x"}' | "$ROOT/scripts/hook-session-start.sh")
rc=$?
assert_exit_code "SessionStart warn: exit 0" 0 "$rc"
assert_contains "SessionStart warn: emits SessionStart event name" "SessionStart" "$out"
assert_contains "SessionStart warn: includes claude summary" "claude" "$out"
assert_contains "SessionStart warn: includes codex summary" "codex" "$out"

# v0.2.2 silence-on-ok: both ok → empty stdout (no JSON inject at all)
_set_state claude ok "claude: 30% used (ok); Resets 7am"
_set_state codex  ok "codex: 60% left (ok); 06:54"
out=$(echo '{"session_id":"x"}' | "$ROOT/scripts/hook-session-start.sh")
rc=$?
assert_exit_code "SessionStart ok: exit 0" 0 "$rc"
assert_eq "SessionStart ok: silent (no inject)" "" "$out"

# Restore warn state for the JSON validity check below
_set_state claude warn "claude: 88% used (warn); Resets 7am"
out=$(echo '{"session_id":"x"}' | "$ROOT/scripts/hook-session-start.sh")

# Validate JSON output parses
if command -v python3 >/dev/null 2>&1; then
  parse_ok=$(printf '%s' "$out" | python3 -c 'import sys,json; json.loads(sys.stdin.read()); print("ok")' 2>/dev/null || echo "fail")
  assert_eq "SessionStart: stdout is valid JSON" "ok" "$parse_ok"
else
  _skip "SessionStart JSON validity (python3 not available)"
fi

# --- Vendor-inactivity: codex disabled via USAGE_MONITOR_VENDORS ---
#
# The bug this guards against: a claude-only user gets codex pause-band
# injections every message. Fix: USAGE_MONITOR_VENDORS=claude (or codex
# auto-detected as inactive) makes the hook ignore that vendor entirely.

# Pause-band codex but claude is ok. Without vendor filter the combined
# decision would be pause and the inject text would mention codex.
_set_state claude ok    "claude: 30% used (ok); Resets 7am"
_set_state codex  pause "codex: 0% left (pause); 06:54"

# 1. UserPromptSubmit with codex disabled → no inject (claude alone is ok).
out=$(USAGE_MONITOR_VENDORS=claude echo '{"prompt":"hi"}' | \
      USAGE_MONITOR_VENDORS=claude USAGE_MONITOR_PROMPT_THROTTLE=0 \
      "$ROOT/scripts/hook-user-prompt.sh" 2>&1)
rc=$?
assert_exit_code "UserPromptSubmit codex-disabled: exit 0" 0 "$rc"
assert_eq "UserPromptSubmit codex-disabled: silent (claude alone is ok)" "" "$out"

# 2. UserPromptSubmit with BOTH enabled + PAUSE_THROTTLE=0 → injects (codex
#    pause leaks through). Need to override both throttles since v0.2.2
#    introduced separate pause throttling.
rm -f "$USAGE_MONITOR_STATE_DIR/last-prompt-injection.ts"
out=$(echo '{"prompt":"hi"}' | USAGE_MONITOR_PROMPT_THROTTLE=0 \
      USAGE_MONITOR_PAUSE_THROTTLE=0 \
      USAGE_MONITOR_VENDORS=claude,codex \
      "$ROOT/scripts/hook-user-prompt.sh" 2>&1)
assert_contains "UserPromptSubmit both-enabled: still injects codex pause noise" "pause" "$out"
assert_contains "UserPromptSubmit both-enabled: text mentions codex" "codex" "$out"

# 3. PreToolUse Agent with codex disabled → exit 0 (NOT blocked) even though
# codex is in pause band. THE KEY ASSERTION: codex's quota cannot block a
# claude-only workflow's Agent dispatches.
out=$(echo '{"tool_name":"Agent","tool_input":{}}' | \
      USAGE_MONITOR_VENDORS=claude "$ROOT/scripts/hook-pre-tool.sh" 2>&1)
rc=$?
assert_exit_code "PreToolUse Agent codex-disabled: exit 0 (not blocked by codex pause)" 0 "$rc"

# 4. PreToolUse Agent with BOTH enabled, claude=ok, codex=pause → STILL exit 0.
# v0.2.2 per-tool gating: Agent is a claude tool, so only claude's state
# matters for the block decision. codex pause is irrelevant for Agent
# dispatches. (Previous v0.2.0 behavior was exit 2 via "strictest wins";
# v0.2.2 explicitly removes that for the same UX-bug reason as the
# vendor-inactivity fix.)
out=$(echo '{"tool_name":"Agent","tool_input":{}}' | \
      USAGE_MONITOR_VENDORS=claude,codex "$ROOT/scripts/hook-pre-tool.sh" 2>&1)
rc=$?
assert_exit_code "PreToolUse Agent both-enabled (claude ok, codex pause): exit 0 (per-tool gating)" 0 "$rc"

# 4b. Per-tool gating still blocks when the TOOL's vendor is the paused one:
# Bash `codex exec ...` with codex pause → block, regardless of claude.
out=$(echo '{"tool_name":"Bash","tool_input":{"command":"codex exec foo"}}' | \
      USAGE_MONITOR_VENDORS=claude,codex "$ROOT/scripts/hook-pre-tool.sh" 2>&1)
rc=$?
assert_exit_code "PreToolUse Bash codex in codex-pause: exit 2 (per-tool gating fires)" 2 "$rc"

# 4c. Bash with non-vendor command in codex pause → exit 0 (not gated).
out=$(echo '{"tool_name":"Bash","tool_input":{"command":"ls -la"}}' | \
      USAGE_MONITOR_VENDORS=claude,codex "$ROOT/scripts/hook-pre-tool.sh" 2>&1)
rc=$?
assert_exit_code "PreToolUse Bash unrelated in codex-pause: exit 0 (not gated)" 0 "$rc"

# 4d. Bash `claude` with claude-pause (swap states): block.
_set_state claude pause "claude: 95% used (pause); Resets 7am"
_set_state codex  ok    "codex: 60% left (ok); 06:54"
out=$(echo '{"tool_name":"Bash","tool_input":{"command":"claude --print hi"}}' | \
      USAGE_MONITOR_VENDORS=claude,codex "$ROOT/scripts/hook-pre-tool.sh" 2>&1)
rc=$?
assert_exit_code "PreToolUse Bash claude in claude-pause: exit 2 (per-tool gating fires)" 2 "$rc"

# 4e. Bash `claude` with claude-ok: pass.
_set_state claude ok    "claude: 30% used (ok); Resets 7am"
out=$(echo '{"tool_name":"Bash","tool_input":{"command":"claude --print hi"}}' | \
      USAGE_MONITOR_VENDORS=claude,codex "$ROOT/scripts/hook-pre-tool.sh" 2>&1)
rc=$?
assert_exit_code "PreToolUse Bash claude in claude-ok: exit 0" 0 "$rc"

# Restore the pause/ok state for the rest of the file
_set_state claude ok    "claude: 30% used (ok); Resets 7am"
_set_state codex  pause "codex: 0% left (pause); 06:54"

# 5. SessionStart with codex disabled → context contains claude only.
# v0.2.2: ok-state is silent, so seed claude=warn to force a non-empty inject.
_set_state claude warn "claude: 88% used (warn); Resets 7am"
out=$(echo '{"session_id":"x"}' | USAGE_MONITOR_VENDORS=claude \
      "$ROOT/scripts/hook-session-start.sh" 2>&1)
rc=$?
assert_exit_code "SessionStart codex-disabled: exit 0" 0 "$rc"
assert_contains "SessionStart codex-disabled: includes claude" "claude" "$out"
if echo "$out" | grep -q "codex"; then
  _fail "SessionStart codex-disabled: should NOT mention codex" \
        "got: $(echo "$out" | head -3)"
else
  _pass "SessionStart codex-disabled: does NOT mention codex"
fi
# Restore claude to ok for any subsequent tests
_set_state claude ok "claude: 30% used (ok); Resets 7am"

# 6. Codex auto-detected inactive via empty CODEX_HOME → same as disabled.
# Override the file-global THRESHOLD=0 so auto-detect is actually enabled
# for this single test case.
TMP_EMPTY_CODEX=$(mktemp -d -t um-empty-codex-XXXX)
out=$(echo '{"prompt":"hi"}' | USAGE_MONITOR_PROMPT_THROTTLE=0 \
      USAGE_MONITOR_CODEX_INACTIVE_THRESHOLD=21600 \
      CODEX_HOME="$TMP_EMPTY_CODEX" \
      "$ROOT/scripts/hook-user-prompt.sh" 2>&1)
rc=$?
assert_exit_code "UserPromptSubmit codex auto-inactive: exit 0" 0 "$rc"
assert_eq "UserPromptSubmit codex auto-inactive: silent (no rollout files)" "" "$out"
rm -rf "$TMP_EMPTY_CODEX"

_summary
