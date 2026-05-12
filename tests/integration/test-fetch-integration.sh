#!/usr/bin/env bash
# End-to-end integration: drive um_refresh_{claude,codex} with stubbed
# fast-path fetchers and verify the cache file picks up the right "source"
# tag and decision.
#
# This isolates the cache-layer wiring from the network/codex binary; the
# fetchers themselves have their own unit tests.

set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"

# shellcheck source=../lib/assert.sh
. "$ROOT/tests/lib/assert.sh"

if ! command -v jq >/dev/null 2>&1; then
  _skip "jq not installed"
  _summary
  exit 0
fi
if ! command -v python3 >/dev/null 2>&1; then
  _skip "python3 not installed"
  _summary
  exit 0
fi

TMP="$(mktemp -d -t um-fi-XXXX)"
export USAGE_MONITOR_STATE_DIR="$TMP/state"
mkdir -p "$USAGE_MONITOR_STATE_DIR"

# We need a writable copy of the plugin so we can swap the fast-path scripts
# for stubs without touching the real ones. Symlink everything except the
# fast-path scripts (and the tui check.sh, which we also stub) — point those
# at controlled fakes.
PLUGIN="$TMP/plugin"
mkdir -p "$PLUGIN/scripts/lib"
mkdir -p "$PLUGIN/skills/check-claude-usage/scripts"
mkdir -p "$PLUGIN/skills/check-codex-usage/scripts"
for f in common.sh parse-usage.sh decide-action.sh usage-cache.sh; do
  ln -s "$ROOT/scripts/lib/$f" "$PLUGIN/scripts/lib/$f"
done

trap 'rm -rf "$TMP"' EXIT

############################################################################
# 1. Fast path success → cache file gets source="http" / "app-server"
############################################################################

# Stub claude fetcher: emit canned kv on stdout, exit 0
cat > "$PLUGIN/scripts/lib/fetch-claude-http.sh" <<'EOF'
#!/usr/bin/env bash
cat <<KV
session_pct=42
session_reset=Resets 7am (UTC)
week_all_pct=33
week_all_reset=Resets 9am (UTC)
KV
# Honour the raw-out side channel like the real fetcher does
if [ -n "${UM_FETCH_RAW_OUT:-}" ]; then
  echo '{"five_hour":{"utilization":42}}' > "$UM_FETCH_RAW_OUT"
fi
exit 0
EOF
chmod +x "$PLUGIN/scripts/lib/fetch-claude-http.sh"

# Stub codex fetcher
cat > "$PLUGIN/scripts/lib/fetch-codex-rpc.sh" <<'EOF'
#!/usr/bin/env bash
cat <<KV
fivehour_left=88
fivehour_reset=06:54
weekly_left=70
weekly_reset=20:29 on 5 May
KV
if [ -n "${UM_FETCH_RAW_OUT:-}" ]; then
  echo '{"rateLimits":{"primary":{"usedPercent":12}}}' > "$UM_FETCH_RAW_OUT"
fi
exit 0
EOF
chmod +x "$PLUGIN/scripts/lib/fetch-codex-rpc.sh"

# Stub TUI check.sh files so the fallback path is detectable but not actually
# usable (they exit 1 immediately). This proves we're using the fast path.
cat > "$PLUGIN/skills/check-claude-usage/scripts/check.sh" <<'EOF'
#!/usr/bin/env bash
echo "STUB-TUI-CLAUDE-OUTPUT" >&2
exit 1
EOF
chmod +x "$PLUGIN/skills/check-claude-usage/scripts/check.sh"
cat > "$PLUGIN/skills/check-codex-usage/scripts/check.sh" <<'EOF'
#!/usr/bin/env bash
echo "STUB-TUI-CODEX-OUTPUT" >&2
exit 1
EOF
chmod +x "$PLUGIN/skills/check-codex-usage/scripts/check.sh"

# Run um_refresh_claude through the doctored plugin
( CLAUDE_PLUGIN_ROOT="$PLUGIN" \
  USAGE_MONITOR_STATE_DIR="$USAGE_MONITOR_STATE_DIR" \
  bash -c ". $PLUGIN/scripts/lib/usage-cache.sh && um_refresh_claude" )
rc=$?
assert_exit_code "fast-path: refresh_claude exit 0" 0 "$rc"

claude_file="$USAGE_MONITOR_STATE_DIR/claude.json"
[ -f "$claude_file" ] && _pass "fast-path: claude.json written" \
  || _fail "fast-path: claude.json missing"

source_field=$(jq -r '.source' "$claude_file" 2>/dev/null)
assert_eq "fast-path: claude source=http" "http" "$source_field"
decision=$(jq -r '.decision' "$claude_file" 2>/dev/null)
assert_eq "fast-path: claude decision=ok (42% < warn 85%)" "ok" "$decision"
session_pct=$(jq -r '.fields.session_pct' "$claude_file" 2>/dev/null)
assert_eq "fast-path: claude session_pct=42" "42" "$session_pct"
raw=$(jq -r '.raw' "$claude_file" 2>/dev/null)
assert_match "fast-path: claude raw contains JSON body" "five_hour" "$raw"

# Codex
( CLAUDE_PLUGIN_ROOT="$PLUGIN" \
  USAGE_MONITOR_STATE_DIR="$USAGE_MONITOR_STATE_DIR" \
  bash -c ". $PLUGIN/scripts/lib/usage-cache.sh && um_refresh_codex" )
rc=$?
assert_exit_code "fast-path: refresh_codex exit 0" 0 "$rc"

codex_file="$USAGE_MONITOR_STATE_DIR/codex.json"
source_field=$(jq -r '.source' "$codex_file" 2>/dev/null)
assert_eq "fast-path: codex source=app-server" "app-server" "$source_field"
decision=$(jq -r '.decision' "$codex_file" 2>/dev/null)
assert_eq "fast-path: codex decision=ok (88% left > warn 15%)" "ok" "$decision"
fivehour_left=$(jq -r '.fields.fivehour_left' "$codex_file" 2>/dev/null)
assert_eq "fast-path: codex fivehour_left=88" "88" "$fivehour_left"

############################################################################
# 2. Fast path returns exit 4 (token rejected) → fall back to TUI
############################################################################

cat > "$PLUGIN/scripts/lib/fetch-claude-http.sh" <<'EOF'
#!/usr/bin/env bash
echo "fake: 401" >&2
exit 4
EOF
chmod +x "$PLUGIN/scripts/lib/fetch-claude-http.sh"

# Replace TUI stub with a successful one this time
cat > "$PLUGIN/skills/check-claude-usage/scripts/check.sh" <<'EOF'
#!/usr/bin/env bash
cat <<TUI
  Current session
  ████████ 50% used
  Resets 9am (America/Toronto)
  Current week (all models)
  ████ 22% used
  Resets May 10 at 9am (America/Toronto)
TUI
exit 0
EOF
chmod +x "$PLUGIN/skills/check-claude-usage/scripts/check.sh"

rm -f "$claude_file"
( CLAUDE_PLUGIN_ROOT="$PLUGIN" \
  USAGE_MONITOR_STATE_DIR="$USAGE_MONITOR_STATE_DIR" \
  bash -c ". $PLUGIN/scripts/lib/usage-cache.sh && um_refresh_claude" )
rc=$?
assert_exit_code "401-fallback: refresh_claude exit 0 (TUI succeeded)" 0 "$rc"

source_field=$(jq -r '.source' "$claude_file" 2>/dev/null)
assert_eq "401-fallback: source=tui" "tui" "$source_field"
session_pct=$(jq -r '.fields.session_pct' "$claude_file" 2>/dev/null)
assert_eq "401-fallback: parser extracted session_pct from TUI" "50" "$session_pct"

############################################################################
# 3. Fast path returns exit 5 (rate-limited) + cache exists → keep stale cache
############################################################################

# Seed a fresh-looking cache (ts = now-30s) so the rate-limit branch decides
# to keep it instead of falling back.
now=$(date +%s)
cat > "$claude_file" <<EOF
{"ts":$((now-30)),"ok":true,"source":"http","raw":"old","fields":{"session_pct":"55"},"decision":"ok","summary":"stale-but-valid"}
EOF

cat > "$PLUGIN/scripts/lib/fetch-claude-http.sh" <<'EOF'
#!/usr/bin/env bash
echo "fake: 429" >&2
exit 5
EOF
chmod +x "$PLUGIN/scripts/lib/fetch-claude-http.sh"

# This TUI stub MUST NOT be called — if it is, we'll see source=tui below
cat > "$PLUGIN/skills/check-claude-usage/scripts/check.sh" <<'EOF'
#!/usr/bin/env bash
echo "TUI-CALLED-WHEN-IT-SHOULDNT-BE" >&2
exit 1
EOF
chmod +x "$PLUGIN/skills/check-claude-usage/scripts/check.sh"

( CLAUDE_PLUGIN_ROOT="$PLUGIN" \
  USAGE_MONITOR_STATE_DIR="$USAGE_MONITOR_STATE_DIR" \
  bash -c ". $PLUGIN/scripts/lib/usage-cache.sh && um_refresh_claude" )
rc=$?
assert_exit_code "429-stale: refresh_claude exit 0 (kept cache)" 0 "$rc"

source_field=$(jq -r '.source' "$claude_file" 2>/dev/null)
assert_eq "429-stale: source bumped to cache-stale" "cache-stale" "$source_field"
session_pct=$(jq -r '.fields.session_pct' "$claude_file" 2>/dev/null)
assert_eq "429-stale: kept original fields" "55" "$session_pct"
new_ts=$(jq -r '.ts' "$claude_file" 2>/dev/null)
[ "$new_ts" -ge "$now" ] && _pass "429-stale: ts re-stamped to now" \
  || _fail "429-stale: ts not re-stamped" "got=$new_ts now=$now"

############################################################################
# 4. USAGE_MONITOR_DISABLE_FAST=1 → skip fast path entirely, use TUI
############################################################################

# Restore working TUI stubs
cat > "$PLUGIN/skills/check-claude-usage/scripts/check.sh" <<'EOF'
#!/usr/bin/env bash
cat <<TUI
  Current session
  ████ 25% used
  Resets 11am (America/Toronto)
TUI
exit 0
EOF
chmod +x "$PLUGIN/skills/check-claude-usage/scripts/check.sh"

# Make the fast-path stub blow up if called, to prove we never call it
cat > "$PLUGIN/scripts/lib/fetch-claude-http.sh" <<'EOF'
#!/usr/bin/env bash
echo "FAST-PATH-CALLED-DESPITE-DISABLE-FAST" >&2
exit 99
EOF
chmod +x "$PLUGIN/scripts/lib/fetch-claude-http.sh"

rm -f "$claude_file"
( CLAUDE_PLUGIN_ROOT="$PLUGIN" \
  USAGE_MONITOR_STATE_DIR="$USAGE_MONITOR_STATE_DIR" \
  USAGE_MONITOR_DISABLE_FAST=1 \
  bash -c ". $PLUGIN/scripts/lib/usage-cache.sh && um_refresh_claude" )
rc=$?
assert_exit_code "disable-fast: refresh_claude exit 0" 0 "$rc"

source_field=$(jq -r '.source' "$claude_file" 2>/dev/null)
assert_eq "disable-fast: source=tui" "tui" "$source_field"
session_pct=$(jq -r '.fields.session_pct' "$claude_file" 2>/dev/null)
assert_eq "disable-fast: TUI parser ran" "25" "$session_pct"

############################################################################
# 5. End-to-end against the REAL fetchers (skip if can't talk to backends)
############################################################################

# Only run if claude keychain item exists AND codex CLI present. Mirrors the
# tui-check skip pattern.
have_claude_token=false
if command -v security >/dev/null 2>&1 && command -v jq >/dev/null 2>&1; then
  if [ "$(uname -s)" = "Darwin" ]; then
    if security find-generic-password -s "Claude Code-credentials" -a "$USER" -w >/dev/null 2>&1; then
      have_claude_token=true
    fi
  fi
fi

if [ "$have_claude_token" = true ]; then
  rm -f "$USAGE_MONITOR_STATE_DIR/claude.json"
  ( CLAUDE_PLUGIN_ROOT="$ROOT" \
    USAGE_MONITOR_STATE_DIR="$USAGE_MONITOR_STATE_DIR" \
    bash -c ". $ROOT/scripts/lib/usage-cache.sh && um_refresh_claude" ) 2>/dev/null
  rc=$?
  if [ "$rc" -eq 0 ] && [ -f "$USAGE_MONITOR_STATE_DIR/claude.json" ]; then
    src=$(jq -r '.source' "$USAGE_MONITOR_STATE_DIR/claude.json" 2>/dev/null)
    assert_match "real-claude: source is http|tui|rate-limited" "^(http|tui|rate-limited)$" "$src"
    decision=$(jq -r '.decision' "$USAGE_MONITOR_STATE_DIR/claude.json" 2>/dev/null)
    assert_match "real-claude: decision is ok|warn|pause|unknown" "^(ok|warn|pause|unknown)$" "$decision"
  else
    _skip "real-claude: refresh failed (rc=$rc), maybe network"
  fi
else
  _skip "real-claude: no keychain token / not on macOS"
fi

if command -v codex >/dev/null 2>&1; then
  rm -f "$USAGE_MONITOR_STATE_DIR/codex.json"
  ( CLAUDE_PLUGIN_ROOT="$ROOT" \
    USAGE_MONITOR_STATE_DIR="$USAGE_MONITOR_STATE_DIR" \
    bash -c ". $ROOT/scripts/lib/usage-cache.sh && um_refresh_codex" ) 2>/dev/null
  rc=$?
  if [ "$rc" -eq 0 ] && [ -f "$USAGE_MONITOR_STATE_DIR/codex.json" ]; then
    src=$(jq -r '.source' "$USAGE_MONITOR_STATE_DIR/codex.json" 2>/dev/null)
    assert_match "real-codex: source is jsonl|app-server|tui" "^(jsonl|app-server|tui)$" "$src"
  else
    _skip "real-codex: refresh failed (rc=$rc)"
  fi
else
  _skip "real-codex: codex binary not installed"
fi

_summary
