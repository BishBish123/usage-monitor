#!/usr/bin/env bash
# Unit tests for um_tool_vendor + um_should_gate_vendor in decide-action.sh.
#
# The plugin v0.2.2 stopped using "strictest wins" combined gating for tool
# blocks. Instead each tool call resolves to a specific vendor, and only
# that vendor's state contributes to the block/allow decision.

set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"

# shellcheck source=../lib/assert.sh
. "$ROOT/tests/lib/assert.sh"
# shellcheck source=../../scripts/lib/decide-action.sh
. "$ROOT/scripts/lib/decide-action.sh"

# --- um_tool_vendor: tool_name -> vendor mapping ---
# Output: 'claude', 'codex', or '' (empty = don't gate)

# Agent / Task: always claude (host vendor)
assert_eq "Agent → claude"  "claude"  "$(um_tool_vendor Agent '')"
assert_eq "Task → claude"   "claude"  "$(um_tool_vendor Task '')"

# Bash: parse tool_input.command first word
assert_eq "Bash codex exec foo → codex" \
  "codex"  "$(um_tool_vendor Bash '{"command":"codex exec foo"}')"
assert_eq "Bash claude --print hi → claude" \
  "claude" "$(um_tool_vendor Bash '{"command":"claude --print hi"}')"
assert_eq "Bash npm test → empty (not gated)" \
  ""       "$(um_tool_vendor Bash '{"command":"npm test"}')"
assert_eq "Bash ls -la → empty" \
  ""       "$(um_tool_vendor Bash '{"command":"ls -la"}')"

# Bash with path prefix: full-path invocations should still be recognized
assert_eq "Bash /opt/homebrew/bin/codex → codex" \
  "codex"  "$(um_tool_vendor Bash '{"command":"/opt/homebrew/bin/codex exec hi"}')"
assert_eq "Bash /usr/local/bin/claude → claude" \
  "claude" "$(um_tool_vendor Bash '{"command":"/usr/local/bin/claude --version"}')"

# Bash with leading whitespace / quoting
assert_eq "Bash leading whitespace → resolved" \
  "codex"  "$(um_tool_vendor Bash '{"command":"   codex foo"}')"

# Bash with chained / cd-then-claude — first-word match only (DOES NOT catch
# `cd /foo && claude ...`). This is acceptable per the design discussion.
assert_eq "Bash cd && claude → empty (chained not matched)" \
  ""       "$(um_tool_vendor Bash '{"command":"cd /foo && claude --print hi"}')"

# Bash with substring that looks like claude but isn't
assert_eq "Bash claude-mock-tool → empty (not exact match)" \
  ""       "$(um_tool_vendor Bash '{"command":"claude-mock-tool --version"}')"
assert_eq "Bash echo claude → empty" \
  ""       "$(um_tool_vendor Bash '{"command":"echo claude is great"}')"

# Bash with no .command field
assert_eq "Bash with no command field → empty" \
  ""       "$(um_tool_vendor Bash '{}')"
assert_eq "Bash with empty tool_input arg → empty" \
  ""       "$(um_tool_vendor Bash '')"

# Bash with malformed JSON
assert_eq "Bash with bogus JSON → empty (graceful)" \
  ""       "$(um_tool_vendor Bash '{garbage')"

# Other tools: never gated
assert_eq "WebFetch → empty"     ""  "$(um_tool_vendor WebFetch  '{}')"
assert_eq "WebSearch → empty"    ""  "$(um_tool_vendor WebSearch '{}')"
assert_eq "Read → empty"         ""  "$(um_tool_vendor Read      '{}')"
assert_eq "Write → empty"        ""  "$(um_tool_vendor Write     '{}')"
assert_eq "Edit → empty"         ""  "$(um_tool_vendor Edit      '{}')"
assert_eq "Glob → empty"         ""  "$(um_tool_vendor Glob      '{}')"
assert_eq "Grep → empty"         ""  "$(um_tool_vendor Grep      '{}')"
assert_eq "TodoWrite → empty"    ""  "$(um_tool_vendor TodoWrite '{}')"
assert_eq "unknown tool → empty" ""  "$(um_tool_vendor UnknownX  '{}')"

# Empty tool name
assert_eq "empty tool_name → empty" "" "$(um_tool_vendor '' '{}')"

# --- um_should_gate_vendor: composes env-list opt-out with explicit invocation ---
#
# Unlike um_vendor_active (used for status display), um_should_gate_vendor is
# used at the moment a tool is about to invoke a vendor. It MUST gate if the
# vendor isn't explicitly opted out via USAGE_MONITOR_VENDORS, regardless of
# whether the vendor is "active" by jsonl-mtime auto-detect — because the
# user is actively invoking it RIGHT NOW.

USAGE_MONITOR_VENDORS=claude,codex um_should_gate_vendor codex
assert_exit_code "gate codex when in vendor list" 0 "$?"

USAGE_MONITOR_VENDORS=claude um_should_gate_vendor codex
assert_exit_code "DO NOT gate codex when explicitly opted out" 1 "$?"

USAGE_MONITOR_VENDORS=codex um_should_gate_vendor claude
assert_exit_code "DO NOT gate claude when explicitly opted out" 1 "$?"

USAGE_MONITOR_VENDORS=claude,codex um_should_gate_vendor claude
assert_exit_code "gate claude when in vendor list" 0 "$?"

# Empty vendors list: nothing gated
USAGE_MONITOR_VENDORS='' um_should_gate_vendor claude
assert_exit_code "empty VENDORS list → don't gate claude" 1 "$?"
USAGE_MONITOR_VENDORS='' um_should_gate_vendor codex
assert_exit_code "empty VENDORS list → don't gate codex" 1 "$?"

# Empty vendor arg
um_should_gate_vendor ''
assert_exit_code "empty vendor arg → don't gate" 1 "$?"

_summary
