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

if [ "${BASH_SOURCE[0]}" = "${0}" ]; then
  case "${1:-}" in
    claude) decide_claude "$2" ;;
    codex)  decide_codex "$2" ;;
    combine) combine_decisions "$2" "$3" ;;
    *) echo "usage: $0 {claude PCT|codex LEFT|combine A B}" >&2; exit 64 ;;
  esac
fi
