#!/usr/bin/env bash
# Decide what to do given parsed usage numbers. Pure — input via env vars,
# output a single-letter status code on stdout: "ok", "warn", "pause".
#
# Thresholds match the user's CLAUDE.md (warn 85-93% used, pause >93%).
# Override via env if needed.

# Decide for Claude (% used):
#   <warn  → ok
#   warn-pause → warn
#   ≥pause → pause
decide_claude() {
  local pct="$1"
  local warn_at="${USAGE_MONITOR_CLAUDE_WARN_PCT:-85}"
  local pause_at="${USAGE_MONITOR_CLAUDE_PAUSE_PCT:-93}"
  if [ -z "$pct" ] || [ "$pct" = "" ]; then
    printf 'unknown\n'
    return 0
  fi
  # Strip percent sign if present, ensure integer.
  pct=${pct%\%}
  if ! [[ "$pct" =~ ^[0-9]+$ ]]; then
    printf 'unknown\n'
    return 0
  fi
  if [ "$pct" -ge "$pause_at" ]; then
    printf 'pause\n'
  elif [ "$pct" -ge "$warn_at" ]; then
    printf 'warn\n'
  else
    printf 'ok\n'
  fi
}

# Decide for Codex (% left — opposite direction):
#   >warn → ok
#   pause-warn → warn
#   ≤pause → pause
decide_codex() {
  local left="$1"
  local warn_at="${USAGE_MONITOR_CODEX_WARN_LEFT:-15}"
  local pause_at="${USAGE_MONITOR_CODEX_PAUSE_LEFT:-7}"
  if [ -z "$left" ] || [ "$left" = "" ]; then
    printf 'unknown\n'
    return 0
  fi
  left=${left%\%}
  if ! [[ "$left" =~ ^[0-9]+$ ]]; then
    printf 'unknown\n'
    return 0
  fi
  if [ "$left" -le "$pause_at" ]; then
    printf 'pause\n'
  elif [ "$left" -le "$warn_at" ]; then
    printf 'warn\n'
  else
    printf 'ok\n'
  fi
}

# Combine two decisions, return the strictest. Used to summarize Claude+Codex.
combine_decisions() {
  local a="$1" b="$2"
  for level in pause warn ok unknown; do
    if [ "$a" = "$level" ] || [ "$b" = "$level" ]; then
      printf '%s\n' "$level"
      return 0
    fi
  done
  printf 'unknown\n'
}

# --- Vendor activity detection -----------------------------------------------
#
# Without this, the plugin always monitors both vendors regardless of whether
# the user actually uses them. Result: a claude-only user gets "codex: 0% left
# (pause)" injected into every message until codex's 5h window resets, plus a
# pre-agent block that has nothing to do with claude's quota.
#
# Two filters compose:
#   1. Explicit allow-list  (USAGE_MONITOR_VENDORS, default "claude,codex")
#   2. Auto-detect          (codex only, based on jsonl rollout mtime)

# Print the enabled-vendors list, one per line. Tolerates whitespace and
# csv input, dedupes nothing (typos like "claude,claude" double up — fine).
um_vendors_enabled() {
  local list="${USAGE_MONITOR_VENDORS-claude,codex}"
  printf '%s' "$list" | tr ',' '\n' | sed 's/^[[:space:]]*//;s/[[:space:]]*$//' | grep -vE '^$'
}

# Internal: is $1 in the enabled-vendors list?
_um_vendor_in_list() {
  local vendor="$1"
  um_vendors_enabled | grep -qFx "$vendor"
}

# Internal: have we seen recent codex activity? Looks at the newest
# rollout-*.jsonl mtime under $CODEX_HOME/sessions. THRESHOLD=0 means "skip
# this check" (vendor stays active per the env list); use a positive number
# of seconds (default 21600 = 6 hours) to enable auto-detection.
_um_codex_recently_active() {
  local threshold="${USAGE_MONITOR_CODEX_INACTIVE_THRESHOLD:-21600}"
  case "$threshold" in
    ''|*[!0-9]*) threshold=21600 ;;
  esac
  # 0 means "trust the env list" — don't auto-deactivate
  [ "$threshold" -eq 0 ] && return 0
  local codex_home="${CODEX_HOME:-$HOME/.codex}"
  [ -d "$codex_home/sessions" ] || return 1
  local latest_mtime
  latest_mtime=$(find "$codex_home/sessions" -name 'rollout-*.jsonl' -type f -print0 2>/dev/null \
    | xargs -0 stat -f '%m' 2>/dev/null | sort -rn | head -1)
  [ -z "$latest_mtime" ] && return 1
  case "$latest_mtime" in
    ''|*[!0-9]*) return 1 ;;
  esac
  local age=$(( $(date +%s) - latest_mtime ))
  [ "$age" -le "$threshold" ]
}

# Public: is vendor $1 active right now? Hooks call this before doing any
# vendor-specific work. Returns 0 (active) or 1 (skip this vendor).
#
# Claude is always active when in the env list — the plugin runs INSIDE claude
# code, so by definition you're using claude. Codex composes env-list +
# rollout-mtime auto-detect.
um_vendor_active() {
  local vendor="$1"
  _um_vendor_in_list "$vendor" || return 1
  case "$vendor" in
    claude) return 0 ;;
    codex)  _um_codex_recently_active ;;
    *)      return 1 ;;
  esac
}

if [ "${BASH_SOURCE[0]}" = "${0}" ]; then
  case "${1:-}" in
    claude) decide_claude "$2" ;;
    codex)  decide_codex "$2" ;;
    combine) combine_decisions "$2" "$3" ;;
    *) echo "usage: $0 {claude PCT|codex LEFT|combine A B}" >&2; exit 64 ;;
  esac
fi
