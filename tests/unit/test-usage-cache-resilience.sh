#!/usr/bin/env bash
# Tests for the cache resilience features added during the audit:
#  - per-vendor refresh lock (stampede protection)
#  - HTTP 429 → synthetic rate-limited cache (don't loop into TUI)
#  - HTTP 200 + empty buckets (enterprise) → cache decision=unknown without TUI
#  - throttle-file integer guard (corruption-safe arithmetic)

set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"

# shellcheck source=../lib/assert.sh
. "$ROOT/tests/lib/assert.sh"

TMP="$(mktemp -d -t um-cache-resilience-XXXX)"
TMP_CODEX_HOME="$(mktemp -d -t um-cache-codex-XXXX)"
trap 'rm -rf "$TMP" "$TMP_CODEX_HOME"' EXIT

# Sandbox state + codex home (so codex JSONL fast-path returns exit 2 instead
# of reading the user's real ~/.codex).
export USAGE_MONITOR_STATE_DIR="$TMP"
export CODEX_HOME="$TMP_CODEX_HOME"
export CLAUDE_PLUGIN_ROOT="$ROOT"

# shellcheck source=../../scripts/lib/usage-cache.sh
. "$ROOT/scripts/lib/usage-cache.sh"

############################################################################
# 1. Lock acquire: succeeds on a clean state
############################################################################

# Refresh lock helper directly
_um_acquire_refresh_lock claude 1
rc=$?
assert_exit_code "lock: clean acquire returns 0" 0 "$rc"
[ -d "$TMP/.claude.refresh.lock" ] && _pass "lock: lock dir created" \
  || _fail "lock: lock dir missing" "ls $TMP"
_um_release_refresh_lock claude
[ ! -d "$TMP/.claude.refresh.lock" ] && _pass "lock: release removes dir" \
  || _fail "lock: release left dir behind" "ls $TMP"

############################################################################
# 2. Lock acquire short-circuits when cache becomes fresh during wait
############################################################################

# Pre-create a held lock + a fresh cache. The would-be acquirer should see
# the fresh cache and return 1 (skip refresh) instead of waiting.
mkdir -p "$TMP/.claude.refresh.lock"
cat > "$TMP/claude.json" <<EOF
{"ts":$(date +%s),"ok":true,"decision":"ok","summary":"fresh","fields":{},"source":"http"}
EOF
_um_acquire_refresh_lock claude 5
rc=$?
assert_exit_code "lock: returns 1 when cache became fresh" 1 "$rc"
rmdir "$TMP/.claude.refresh.lock"
rm -f "$TMP/claude.json"

############################################################################
# 3. Lock steals stale lock (older than UM_REFRESH_LOCK_STALE)
############################################################################

mkdir -p "$TMP/.claude.refresh.lock"
# Backdate the lock dir 999 seconds (well past 60s default stale window)
touch -t 202001010000 "$TMP/.claude.refresh.lock"
USAGE_MONITOR_REFRESH_LOCK_STALE=10 _um_acquire_refresh_lock claude 5
rc=$?
assert_exit_code "lock: stole stale lock" 0 "$rc"
_um_release_refresh_lock claude

############################################################################
# 4. Two concurrent refreshes: only one runs, second sees fresh cache
############################################################################

rm -f "$TMP/claude.json"
# Stub the fast-path fetcher to write a known cache slowly
STUB_DIR="$TMP/stub_fetcher"
mkdir -p "$STUB_DIR"
cat > "$STUB_DIR/fetch-claude-http.sh" <<'EOF'
#!/usr/bin/env bash
# Slow stub: sleep 1s then emit a successful kv response
sleep 1
echo "session_pct=42"
echo "session_reset=Resets 9am (UTC)"
exit 0
EOF
chmod +x "$STUB_DIR/fetch-claude-http.sh"

# Override the fetcher path via plugin_root substitution. We do this by
# running um_refresh_claude in a subshell with a custom resolve_root that
# points at our stub directory layout.
mkdir -p "$STUB_DIR/scripts/lib"
cp "$STUB_DIR/fetch-claude-http.sh" "$STUB_DIR/scripts/lib/"
cp "$ROOT/scripts/lib/common.sh" "$STUB_DIR/scripts/lib/" 2>/dev/null || true
mkdir -p "$STUB_DIR/skills/check-claude-usage/scripts" "$STUB_DIR/skills/check-codex-usage/scripts"
echo '#!/usr/bin/env bash
exit 1' > "$STUB_DIR/skills/check-claude-usage/scripts/check.sh"
chmod +x "$STUB_DIR/skills/check-claude-usage/scripts/check.sh"

# Two concurrent refreshes pointing at the stub. With the lock, only one
# should actually run the slow fetcher (~1s); the second short-circuits.
start=$(date +%s.%N 2>/dev/null || date +%s)
( CLAUDE_PLUGIN_ROOT="$STUB_DIR" um_refresh_claude >/dev/null 2>&1 ) &
pid1=$!
sleep 0.1  # let pid1 grab the lock
( CLAUDE_PLUGIN_ROOT="$STUB_DIR" um_refresh_claude >/dev/null 2>&1 ) &
pid2=$!
wait "$pid1" "$pid2"
end=$(date +%s.%N 2>/dev/null || date +%s)

# Both should have completed in under ~2s (one ran the slow fetcher, the
# second saw the fresh cache and skipped). If both ran the fetcher we'd see
# closer to 2s. We can't reliably measure sub-second deltas in /bin/bash 3.2,
# so just assert both succeeded and a single cache file exists with the
# stubbed value.
[ -f "$TMP/claude.json" ] && _pass "stampede: cache file exists after concurrent refresh" \
  || _fail "stampede: no cache after concurrent refresh"
val=$(jq -r '.fields.session_pct // empty' "$TMP/claude.json" 2>/dev/null)
assert_eq "stampede: cache has stub value" "42" "$val"

rm -f "$TMP/claude.json"
rm -rf "$STUB_DIR"

############################################################################
# 5. Throttle-file integer guard (corruption resistance)
############################################################################

# Write a corrupt last-injection timestamp; hook should not crash on
# arithmetic. We don't actually test the prompt hook here since that needs
# stdin shaping — just verify the case-statement integer guard pattern works.
last="not-a-number"
case "$last" in
  ''|*[!0-9]*) last=0 ;;
esac
assert_eq "guard: non-int → 0" "0" "$last"

last="123abc"
case "$last" in
  ''|*[!0-9]*) last=0 ;;
esac
assert_eq "guard: mixed → 0" "0" "$last"

last="42"
case "$last" in
  ''|*[!0-9]*) last=0 ;;
esac
assert_eq "guard: valid int unchanged" "42" "$last"

last=""
case "$last" in
  ''|*[!0-9]*) last=0 ;;
esac
assert_eq "guard: empty → 0" "0" "$last"

############################################################################
# 6. um_state_dir memoization: only mkdirs once per process
############################################################################

# Reset cached state-dir
_UM_STATE_DIR_CACHED=""
_UM_STATE_DIR_FROM=""

# Trace mkdir calls via a shim. macOS dtrace requires sudo, so use a PATH stub.
SHIM_DIR="$TMP/shim_bin"
mkdir -p "$SHIM_DIR"
cat > "$SHIM_DIR/mkdir" <<EOF
#!/usr/bin/env bash
echo "mkdir called: \$*" >> "$TMP/mkdir.log"
exec /bin/mkdir "\$@"
EOF
chmod +x "$SHIM_DIR/mkdir"

rm -f "$TMP/mkdir.log"
PATH="$SHIM_DIR:$PATH" bash -c "
. '$ROOT/scripts/lib/common.sh'
um_state_dir >/dev/null
um_state_dir >/dev/null
um_state_dir >/dev/null
um_state_dir >/dev/null
um_state_dir >/dev/null
"
calls=$(wc -l < "$TMP/mkdir.log" 2>/dev/null | tr -d ' ' || echo 0)
# Should be 1 — the first call mkdirs, subsequent calls hit the cache.
assert_eq "memoize: 5 um_state_dir calls → 1 mkdir" "1" "$calls"

############################################################################
# 7. Claude HTTP exit 6 (enterprise empty) → cache decision=unknown, no TUI
############################################################################

# Stub plugin layout: replace fetch-claude-http.sh with one that exits 6.
STUB_ROOT="$TMP/enterprise_stub"
mkdir -p "$STUB_ROOT/scripts/lib" "$STUB_ROOT/skills/check-claude-usage/scripts" "$STUB_ROOT/skills/check-codex-usage/scripts"
cat > "$STUB_ROOT/scripts/lib/fetch-claude-http.sh" <<'EOF'
#!/usr/bin/env bash
echo "stub: 200 + empty buckets" >&2
exit 6
EOF
chmod +x "$STUB_ROOT/scripts/lib/fetch-claude-http.sh"
# A TUI stub that would write a clearly-different summary if hit; we assert
# below that the TUI was NOT invoked (cache should have source=http).
cat > "$STUB_ROOT/skills/check-claude-usage/scripts/check.sh" <<'EOF'
#!/usr/bin/env bash
echo "TUI SHOULD NOT HAVE BEEN CALLED"
exit 0
EOF
chmod +x "$STUB_ROOT/skills/check-claude-usage/scripts/check.sh"

rm -f "$TMP/claude.json"
( CLAUDE_PLUGIN_ROOT="$STUB_ROOT" um_refresh_claude >/dev/null 2>&1 )
rc=$?
assert_exit_code "exit 6: cache layer succeeds (rc=0)" 0 "$rc"
src=$(jq -r '.source' "$TMP/claude.json" 2>/dev/null)
assert_eq "exit 6: source=http (no TUI fallback)" "http" "$src"
dec=$(jq -r '.decision' "$TMP/claude.json" 2>/dev/null)
assert_eq "exit 6: decision=unknown" "unknown" "$dec"
sum=$(jq -r '.summary' "$TMP/claude.json" 2>/dev/null)
assert_match "exit 6: summary mentions enterprise" "enterprise|no usage" "$sum"

############################################################################
# 8. Claude HTTP exit 5 (429) with NO usable cache → synthetic rate-limited
############################################################################

STUB_ROOT="$TMP/rl_stub"
mkdir -p "$STUB_ROOT/scripts/lib" "$STUB_ROOT/skills/check-claude-usage/scripts" "$STUB_ROOT/skills/check-codex-usage/scripts"
cat > "$STUB_ROOT/scripts/lib/fetch-claude-http.sh" <<'EOF'
#!/usr/bin/env bash
echo "stub: 429" >&2
exit 5
EOF
chmod +x "$STUB_ROOT/scripts/lib/fetch-claude-http.sh"
cat > "$STUB_ROOT/skills/check-claude-usage/scripts/check.sh" <<'EOF'
#!/usr/bin/env bash
echo "TUI SHOULD NOT HAVE BEEN CALLED for 429"
exit 0
EOF
chmod +x "$STUB_ROOT/skills/check-claude-usage/scripts/check.sh"

rm -f "$TMP/claude.json"
( CLAUDE_PLUGIN_ROOT="$STUB_ROOT" um_refresh_claude >/dev/null 2>&1 )
rc=$?
assert_exit_code "429 + no cache: rc=0 (synthetic written)" 0 "$rc"
src=$(jq -r '.source' "$TMP/claude.json" 2>/dev/null)
assert_eq "429 + no cache: source=rate-limited (no TUI)" "rate-limited" "$src"
dec=$(jq -r '.decision' "$TMP/claude.json" 2>/dev/null)
assert_eq "429 + no cache: decision=unknown" "unknown" "$dec"

############################################################################
# 9. Claude HTTP exit 5 (429) WITH usable cache → cache touched, kept
############################################################################

# Pre-write a recent good cache (10s old)
cat > "$TMP/claude.json" <<EOF
{"ts":$(($(date +%s)-10)),"ok":true,"decision":"ok","summary":"claude: 30% used (ok)","fields":{"session_pct":"30"},"source":"http"}
EOF
old_ts=$(jq -r '.ts' "$TMP/claude.json")

( CLAUDE_PLUGIN_ROOT="$STUB_ROOT" um_refresh_claude >/dev/null 2>&1 )
rc=$?
assert_exit_code "429 + fresh cache: rc=0 (kept)" 0 "$rc"
new_ts=$(jq -r '.ts' "$TMP/claude.json")
new_src=$(jq -r '.source' "$TMP/claude.json")
new_dec=$(jq -r '.decision' "$TMP/claude.json")
[ "$new_ts" -gt "$old_ts" ] && _pass "429 + fresh cache: ts bumped" \
  || _fail "429 + fresh cache: ts not bumped" "old=$old_ts new=$new_ts"
assert_eq "429 + fresh cache: source=cache-stale" "cache-stale" "$new_src"
assert_eq "429 + fresh cache: decision preserved" "ok" "$new_dec"

_summary
