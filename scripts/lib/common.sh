#!/usr/bin/env bash
# Shared helpers for the usage-monitor plugin. Sourced by other scripts.
# Pure functions only — no side effects on source.

# Resolve plugin root. ${CLAUDE_PLUGIN_ROOT} is set by Claude Code when running
# hooks from this plugin. When sourced from a script under scripts/ we fall
# back to walking up from BASH_SOURCE.
um_resolve_root() {
  if [ -n "${CLAUDE_PLUGIN_ROOT:-}" ] && [ -d "$CLAUDE_PLUGIN_ROOT" ]; then
    printf '%s\n' "$CLAUDE_PLUGIN_ROOT"
    return 0
  fi
  local src="${BASH_SOURCE[0]}"
  local dir
  dir="$(cd "$(dirname "$src")/../.." && pwd)"
  printf '%s\n' "$dir"
}

# State dir: where we cache checks and throttle timestamps. Per-user, not
# per-project — usage limits are account-wide.
#
# Memoized per-process: hooks call this 5-8 times via um_cache_path/um_get_*,
# and each call previously did a fresh mkdir -p (and stat the dir). Cache the
# computed path AND the env var that produced it; if USAGE_MONITOR_STATE_DIR
# changes between calls (e.g. tests), recompute.
_UM_STATE_DIR_CACHED=""
_UM_STATE_DIR_FROM=""
um_state_dir() {
  local base="${USAGE_MONITOR_STATE_DIR:-$HOME/.claude/usage-monitor-state}"
  if [ "$base" != "$_UM_STATE_DIR_FROM" ] || [ -z "$_UM_STATE_DIR_CACHED" ]; then
    mkdir -p "$base" 2>/dev/null || true
    _UM_STATE_DIR_CACHED="$base"
    _UM_STATE_DIR_FROM="$base"
  fi
  printf '%s\n' "$_UM_STATE_DIR_CACHED"
}

um_log() {
  # Log to a rotating file under state dir; tiny, only for debugging.
  # Disabled by default; enable with USAGE_MONITOR_DEBUG=1.
  [ "${USAGE_MONITOR_DEBUG:-0}" = "1" ] || return 0
  local log_file max_size cur_size
  log_file="$(um_state_dir)/debug.log"
  max_size="${USAGE_MONITOR_DEBUG_LOG_MAX_BYTES:-1048576}"  # 1 MiB
  # Rotate if oversized: keep one previous file (debug.log.1). The check uses
  # a quick stat — cheap, and only when DEBUG=1 is on.
  if [ -f "$log_file" ]; then
    cur_size=$(stat -f '%z' "$log_file" 2>/dev/null || stat -c '%s' "$log_file" 2>/dev/null || echo 0)
    case "$cur_size" in
      ''|*[!0-9]*) cur_size=0 ;;
    esac
    if [ "$cur_size" -gt "$max_size" ]; then
      mv -f "$log_file" "${log_file}.1" 2>/dev/null || true
    fi
  fi
  printf '[%s] %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*" >> "$log_file"
}

# now_epoch — uses gnu date if available, falls back to BSD date (mac default).
um_now_epoch() {
  date +%s
}

# Read a JSON value from a file with a default. Uses jq if present, otherwise
# a tiny grep/sed fallback that works for our flat state files.
um_json_get() {
  local file="$1" key="$2" default="${3:-}"
  if [ ! -f "$file" ]; then
    printf '%s\n' "$default"
    return 0
  fi
  if command -v jq >/dev/null 2>&1; then
    local val
    val=$(jq -r --arg k "$key" '.[$k] // empty' "$file" 2>/dev/null)
    if [ -z "$val" ] || [ "$val" = "null" ]; then
      printf '%s\n' "$default"
    else
      printf '%s\n' "$val"
    fi
    return 0
  fi
  # Fallback: handle "key": "value" or "key": number
  local val
  val=$(grep -oE "\"${key}\"[[:space:]]*:[[:space:]]*\"[^\"]*\"|\"${key}\"[[:space:]]*:[[:space:]]*[0-9.-]+" "$file" 2>/dev/null \
    | head -1 \
    | sed -E "s/\"${key}\"[[:space:]]*:[[:space:]]*//" \
    | sed -E 's/^"//; s/"$//')
  if [ -z "$val" ]; then
    printf '%s\n' "$default"
  else
    printf '%s\n' "$val"
  fi
}

# Atomic JSON write — write tmp then mv. Tmp filename includes both $$ and
# a random suffix so concurrent subshells (which share $$) don't race on the
# same tmp path. Cleans up the tmp file on either write OR mv failure so we
# don't leak `.tmp.*` litter under the state dir.
um_json_write() {
  local file="$1" content="$2"
  local tmp="${file}.tmp.$$.${RANDOM}"
  if printf '%s\n' "$content" > "$tmp" && mv "$tmp" "$file"; then
    return 0
  fi
  rm -f "$tmp" 2>/dev/null || true
  return 1
}
