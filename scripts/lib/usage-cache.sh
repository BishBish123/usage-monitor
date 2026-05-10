#!/usr/bin/env bash
# Cache wrapper around the per-vendor check scripts. Hooks call these — never
# the raw check scripts — so we don't spin up tmux more than once per TTL.
#
# State files live under $(um_state_dir):
#   claude.json — last successful claude check
#   codex.json  — last successful codex check
#
# Schema (both):
#   {
#     "ts": <epoch_seconds>,
#     "ok": true|false,
#     "raw": "<full pane capture>",
#     "fields": { key: value, ... },   # parsed key=value
#     "decision": "ok|warn|pause|unknown",
#     "summary": "<one-line human summary>"
#   }

# shellcheck source=common.sh
. "$(dirname "${BASH_SOURCE[0]}")/common.sh"
# shellcheck source=parse-usage.sh
. "$(dirname "${BASH_SOURCE[0]}")/parse-usage.sh"
# shellcheck source=decide-action.sh
. "$(dirname "${BASH_SOURCE[0]}")/decide-action.sh"

UM_CACHE_TTL="${USAGE_MONITOR_CACHE_TTL:-60}"

um_cache_path() {
  local vendor="$1"
  printf '%s/%s.json\n' "$(um_state_dir)" "$vendor"
}

# Returns 0 if cache exists and is fresher than TTL, 1 otherwise. Treats a
# corrupt or missing ts as stale (returns 1) — a hard fail-stale policy is
# safer than a fail-fresh: at worst we re-run the check unnecessarily.
um_cache_fresh() {
  local vendor="$1"
  local file
  file="$(um_cache_path "$vendor")"
  [ -f "$file" ] || return 1
  local ts now
  ts=$(um_json_get "$file" "ts" 0)
  # Coerce to int; any non-numeric (including negatives, decimals, "null",
  # "not-a-number", etc.) → treat as stale.
  case "$ts" in
    ''|*[!0-9]*) return 1 ;;
  esac
  now=$(um_now_epoch)
  [ "$((now - ts))" -lt "$UM_CACHE_TTL" ]
}

# Encode key=value lines as a JSON object body. Escapes basic chars.
um_kv_to_json() {
  awk -F= '
    BEGIN { first=1; printf "{" }
    /=/ {
      key=$1
      sub(/^[^=]+=/, "", $0)
      val=$0
      gsub(/\\/, "\\\\", val)
      gsub(/"/, "\\\"", val)
      gsub(/\n/, "\\n", val)
      if (!first) printf ","
      first=0
      printf "\"%s\":\"%s\"", key, val
    }
    END { printf "}" }
  '
}

# JSON-escape a single string for embedding in a JSON value.
um_json_escape() {
  local s="$1"
  s=${s//\\/\\\\}
  s=${s//\"/\\\"}
  s=${s//$'\n'/\\n}
  s=${s//$'\r'/\\r}
  s=${s//$'\t'/\\t}
  printf '%s' "$s"
}

# Run the claude check, parse, decide, and write cache.
# Stdout: nothing. Stderr: errors. Returns the exit code of the check script.
um_refresh_claude() {
  local plugin_root
  plugin_root="$(um_resolve_root)"
  local check="$plugin_root/skills/check-claude-usage/scripts/check.sh"
  if [ ! -x "$check" ]; then
    um_log "claude check script missing: $check"
    return 127
  fi
  local raw rc
  raw="$("$check" 2>/dev/null)" || rc=$?
  rc=${rc:-0}
  local kv decision summary fields_json session_pct session_reset
  if [ "$rc" -eq 0 ]; then
    kv="$(printf '%s\n' "$raw" | parse_claude_usage)"
    fields_json="$(printf '%s\n' "$kv" | um_kv_to_json)"
    session_pct="$(printf '%s\n' "$kv" | awk -F= '/^session_pct=/{print $2}')"
    session_reset="$(printf '%s\n' "$kv" | awk -F= '/^session_reset=/{print $2}')"
    decision="$(decide_claude "$session_pct")"
    if [ -n "$session_pct" ]; then
      summary="claude: ${session_pct}% used (${decision}); ${session_reset:-reset unknown}"
    else
      summary="claude: panel rendered but pct not parseable"
      decision="unknown"
    fi
  else
    fields_json="{}"
    decision="unknown"
    summary="claude: check failed (exit $rc)"
  fi
  local now esc_raw esc_summary
  now=$(um_now_epoch)
  esc_raw="$(um_json_escape "$raw")"
  esc_summary="$(um_json_escape "$summary")"
  um_json_write "$(um_cache_path claude)" "$(printf '{"ts":%d,"ok":%s,"raw":"%s","fields":%s,"decision":"%s","summary":"%s"}' \
    "$now" \
    "$([ "$rc" -eq 0 ] && echo true || echo false)" \
    "$esc_raw" \
    "$fields_json" \
    "$decision" \
    "$esc_summary")"
  return "$rc"
}

um_refresh_codex() {
  local plugin_root
  plugin_root="$(um_resolve_root)"
  local check="$plugin_root/skills/check-codex-usage/scripts/check.sh"
  if [ ! -x "$check" ]; then
    um_log "codex check script missing: $check"
    return 127
  fi
  local raw rc
  raw="$("$check" 2>/dev/null)" || rc=$?
  rc=${rc:-0}
  local kv decision summary fields_json fivehour_left fivehour_reset
  if [ "$rc" -eq 0 ]; then
    kv="$(printf '%s\n' "$raw" | parse_codex_status)"
    fields_json="$(printf '%s\n' "$kv" | um_kv_to_json)"
    fivehour_left="$(printf '%s\n' "$kv" | awk -F= '/^fivehour_left=/{print $2}')"
    fivehour_reset="$(printf '%s\n' "$kv" | awk -F= '/^fivehour_reset=/{print $2}')"
    decision="$(decide_codex "$fivehour_left")"
    if [ -n "$fivehour_left" ]; then
      summary="codex: ${fivehour_left}% left (${decision}); ${fivehour_reset:-reset unknown}"
    else
      summary="codex: panel rendered but pct not parseable"
      decision="unknown"
    fi
  else
    fields_json="{}"
    decision="unknown"
    summary="codex: check failed (exit $rc)"
  fi
  local now esc_raw esc_summary
  now=$(um_now_epoch)
  esc_raw="$(um_json_escape "$raw")"
  esc_summary="$(um_json_escape "$summary")"
  um_json_write "$(um_cache_path codex)" "$(printf '{"ts":%d,"ok":%s,"raw":"%s","fields":%s,"decision":"%s","summary":"%s"}' \
    "$now" \
    "$([ "$rc" -eq 0 ] && echo true || echo false)" \
    "$esc_raw" \
    "$fields_json" \
    "$decision" \
    "$esc_summary")"
  return "$rc"
}

# Get cached state, refreshing if stale. Vendors: claude, codex.
um_get_state() {
  local vendor="$1"
  if ! um_cache_fresh "$vendor"; then
    case "$vendor" in
      claude) um_refresh_claude || true ;;
      codex)  um_refresh_codex  || true ;;
      *) return 64 ;;
    esac
  fi
  cat "$(um_cache_path "$vendor")" 2>/dev/null
}

# Get just the decision string (ok|warn|pause|unknown) for a vendor.
um_get_decision() {
  local vendor="$1" file
  file="$(um_cache_path "$vendor")"
  if [ ! -f "$file" ]; then printf 'unknown\n'; return 0; fi
  um_json_get "$file" "decision" "unknown"
}

# Get just the human summary for a vendor.
um_get_summary() {
  local vendor="$1" file
  file="$(um_cache_path "$vendor")"
  if [ ! -f "$file" ]; then printf '%s: never checked\n' "$vendor"; return 0; fi
  um_json_get "$file" "summary" "$vendor: no summary"
}

if [ "${BASH_SOURCE[0]}" = "${0}" ]; then
  case "${1:-}" in
    refresh-claude) um_refresh_claude ;;
    refresh-codex)  um_refresh_codex ;;
    get-state)      um_get_state "$2" ;;
    get-decision)   um_get_decision "$2" ;;
    get-summary)    um_get_summary "$2" ;;
    *) echo "usage: $0 {refresh-claude|refresh-codex|get-state V|get-decision V|get-summary V}" >&2; exit 64 ;;
  esac
fi
