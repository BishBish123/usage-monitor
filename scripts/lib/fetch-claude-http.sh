#!/usr/bin/env bash
# Fast-path claude usage fetcher: reads OAuth token from macOS keychain, calls
# https://api.anthropic.com/api/oauth/usage, emits the same key=value lines
# `parse_claude_usage` produces. Sub-second on a healthy network vs the 10-15s
# tmux+TUI scrape this replaces.
#
# Exit codes (consumed by usage-cache.sh):
#   0  parsed JSON, kv printed on stdout
#   2  preconditions absent — wrong platform, missing keychain item, missing
#      curl/jq/security/$USER, expired token. Caller should fall through to TUI.
#   3  network/HTTP/parse error other than 401/429. Caller should fall through.
#   4  HTTP 401 — token rejected. Caller should surface a re-auth hint.
#   5  HTTP 429 — rate-limited. Caller should serve cached value rather than
#      retry the TUI (the TUI hits the SAME endpoint and would also 429).
#   6  HTTP 200 with valid JSON but no usage buckets present (enterprise plans
#      legitimately return null buckets). Caller should NOT fall through to
#      TUI — the TUI hits the same endpoint and will return the same nothing,
#      stalling for 10-40s every cache refresh on enterprise. Cache should
#      record source=http and decision=unknown.
#
# Stdout: key=value lines (parse_claude_usage format) on success; JSON body on
#   nothing on non-zero. Stderr: brief error line on non-zero.
#
# Knobs:
#   USAGE_MONITOR_FAST_TIMEOUT — curl --max-time, default 4s
#   USAGE_MONITOR_DEBUG=1      — log to $state/debug.log via um_log

set -u

# Sourcing common.sh is optional: when invoked standalone we still want to
# work. um_log is no-op if USAGE_MONITOR_DEBUG isn't set, so cheap to wire up.
_FCH_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=common.sh
. "$_FCH_DIR/common.sh"

# Format an ISO-8601 UTC timestamp into "Resets H:MMam (TZ)" exactly as the
# Claude TUI renders it.
#   $1 = ISO string like "2026-05-10T06:10:00.503069+00:00"
# Prints the formatted string. Empty string on parse failure.
fch_format_reset() {
  local iso="$1"
  [ -z "$iso" ] && return 0
  [ "$iso" = "null" ] && return 0

  # Strip fractional seconds and offset/Z suffix; we already know the wire
  # format is UTC. Result e.g. "2026-05-10T06:10:00".
  local trimmed="${iso%%.*}"
  trimmed="${trimmed%%+*}"
  trimmed="${trimmed%Z}"

  # IANA tz name from /etc/localtime symlink (macOS) or $TZ; fall back to
  # whatever `date` defaults to. The bracketed tz string in the TUI only needs
  # to be informative — we don't try to round-trip it.
  local tz_name="${TZ:-}"
  if [ -z "$tz_name" ] && [ -L /etc/localtime ]; then
    local link
    link="$(readlink /etc/localtime 2>/dev/null || true)"
    # Typical link target: /var/db/timezone/zoneinfo/America/Toronto
    case "$link" in
      */zoneinfo/*) tz_name="${link##*/zoneinfo/}" ;;
      *) tz_name="" ;;
    esac
  fi
  [ -z "$tz_name" ] && tz_name="UTC"

  # BSD date: parse the trimmed UTC string (-u) into epoch seconds, then
  # re-emit each local-time component with $TZ set so the bracketed tz string
  # in the rendered output matches what the TUI shows. The TUI uses lowercase
  # am/pm and drops :MM when minutes are 00 ("9am" not "9:00am").
  local epoch
  epoch=$(date -j -u -f "%Y-%m-%dT%H:%M:%S" "$trimmed" "+%s" 2>/dev/null) || return 1
  local hour minute ampm
  hour=$(TZ="$tz_name" date -r "$epoch" "+%-I" 2>/dev/null) || return 1
  minute=$(TZ="$tz_name" date -r "$epoch" "+%M" 2>/dev/null) || return 1
  ampm=$(TZ="$tz_name" date -r "$epoch" "+%p" 2>/dev/null | tr '[:upper:]' '[:lower:]') || return 1

  if [ "$minute" = "00" ]; then
    printf 'Resets %s%s (%s)' "$hour" "$ampm" "$tz_name"
  else
    printf 'Resets %s:%s%s (%s)' "$hour" "$minute" "$ampm" "$tz_name"
  fi
}

# Round a JSON number string ("43" or "43.7") to nearest int. Empty → empty.
fch_round_pct() {
  local v="$1"
  [ -z "$v" ] && return 0
  [ "$v" = "null" ] && return 0
  # awk handles both ints and floats portably. printf "%.0f" rounds half away.
  awk -v n="$v" 'BEGIN { printf "%.0f", n }'
}

# Main fetch+parse. Stdout = kv on success, nothing otherwise.
um_fetch_claude_fast() {
  # Platform gate — keychain extraction is mac-only.
  case "$(uname -s 2>/dev/null)" in
    Darwin) ;;
    *) echo "fetch-claude-http: non-Darwin platform, skipping" >&2; return 2 ;;
  esac

  # Required tools. `security` is preinstalled on macOS, but check anyway in
  # case we ever run inside a stripped container.
  for cmd in security curl jq; do
    if ! command -v "$cmd" >/dev/null 2>&1; then
      echo "fetch-claude-http: missing dependency: $cmd" >&2
      return 2
    fi
  done

  if [ -z "${USER:-}" ]; then
    echo "fetch-claude-http: \$USER not set" >&2
    return 2
  fi

  local cred
  cred=$(security find-generic-password -s "Claude Code-credentials" -a "$USER" -w 2>/dev/null) || {
    echo "fetch-claude-http: keychain item missing" >&2
    return 2
  }
  [ -n "$cred" ] || { echo "fetch-claude-http: empty keychain item" >&2; return 2; }

  local token expires_at now_ms
  token=$(printf '%s' "$cred" | jq -r '.claudeAiOauth.accessToken' 2>/dev/null)
  if [ -z "$token" ] || [ "$token" = "null" ]; then
    echo "fetch-claude-http: no accessToken in keychain payload" >&2
    return 2
  fi

  expires_at=$(printf '%s' "$cred" | jq -r '.claudeAiOauth.expiresAt // empty' 2>/dev/null)
  if [ -n "$expires_at" ]; then
    now_ms=$(( $(date +%s) * 1000 ))
    # If expiresAt looks like a unix-ms (>= 13 digits), check it.
    case "$expires_at" in
      ''|*[!0-9]*) ;;  # non-numeric, skip check
      *)
        if [ "$expires_at" -lt "$now_ms" ]; then
          echo "fetch-claude-http: token expired (expiresAt=$expires_at < now=$now_ms)" >&2
          return 2
        fi
        ;;
    esac
  fi

  local timeout
  timeout="${USAGE_MONITOR_FAST_TIMEOUT:-4}"

  # -w prepends a newline + http_code so we can tear off the status without
  # parsing headers. -sS suppresses progress meter but keeps errors on stderr.
  local body http_code curl_rc
  body=$(curl -sS --max-time "$timeout" \
    -w '\n%{http_code}' \
    -H "Authorization: Bearer $token" \
    -H "anthropic-beta: oauth-2025-04-20" \
    "https://api.anthropic.com/api/oauth/usage" 2>/dev/null)
  curl_rc=$?

  if [ "$curl_rc" -ne 0 ]; then
    echo "fetch-claude-http: curl failed (rc=$curl_rc)" >&2
    return 3
  fi

  http_code="${body##*$'\n'}"
  body="${body%$'\n'*}"

  case "$http_code" in
    200) ;;  # fall through to parse
    401)
      echo "fetch-claude-http: HTTP 401 (token rejected)" >&2
      return 4
      ;;
    429)
      echo "fetch-claude-http: HTTP 429 (rate-limited)" >&2
      return 5
      ;;
    *)
      echo "fetch-claude-http: HTTP $http_code" >&2
      return 3
      ;;
  esac

  # Validate JSON before extracting fields. jq exits non-zero on parse error.
  if ! printf '%s' "$body" | jq -e . >/dev/null 2>&1; then
    echo "fetch-claude-http: response is not valid JSON" >&2
    return 3
  fi

  # Extract the four primary fields. Each may be null per discovery report.
  local s_pct s_iso w_pct w_iso ws_pct ws_iso
  s_pct=$(printf '%s' "$body"  | jq -r '.five_hour.utilization // empty')
  s_iso=$(printf '%s' "$body"  | jq -r '.five_hour.resets_at // empty')
  w_pct=$(printf '%s' "$body"  | jq -r '.seven_day.utilization // empty')
  w_iso=$(printf '%s' "$body"  | jq -r '.seven_day.resets_at // empty')
  ws_pct=$(printf '%s' "$body" | jq -r '.seven_day_sonnet.utilization // empty')
  ws_iso=$(printf '%s' "$body" | jq -r '.seven_day_sonnet.resets_at // empty')

  # Emit ONLY lines whose source value is present. Order matches what
  # parse_claude_usage emits (session, week_all, week_sonnet) for greppability.
  local s_pct_int s_reset w_pct_int w_reset ws_pct_int ws_reset
  local emitted_any=0
  s_pct_int=$(fch_round_pct "$s_pct")
  if [ -n "$s_pct_int" ]; then
    printf 'session_pct=%s\n' "$s_pct_int"
    emitted_any=1
  fi
  if [ -n "$s_iso" ]; then
    s_reset=$(fch_format_reset "$s_iso") || s_reset=""
    [ -n "$s_reset" ] && { printf 'session_reset=%s\n' "$s_reset"; emitted_any=1; }
  fi
  w_pct_int=$(fch_round_pct "$w_pct")
  if [ -n "$w_pct_int" ]; then
    printf 'week_all_pct=%s\n' "$w_pct_int"
    emitted_any=1
  fi
  if [ -n "$w_iso" ]; then
    w_reset=$(fch_format_reset "$w_iso") || w_reset=""
    [ -n "$w_reset" ] && { printf 'week_all_reset=%s\n' "$w_reset"; emitted_any=1; }
  fi
  ws_pct_int=$(fch_round_pct "$ws_pct")
  if [ -n "$ws_pct_int" ]; then
    printf 'week_sonnet_pct=%s\n' "$ws_pct_int"
    emitted_any=1
  fi
  if [ -n "$ws_iso" ]; then
    ws_reset=$(fch_format_reset "$ws_iso") || ws_reset=""
    [ -n "$ws_reset" ] && { printf 'week_sonnet_reset=%s\n' "$ws_reset"; emitted_any=1; }
  fi

  # Stash raw body where the caller can find it; the cache layer reads this.
  if [ -n "${UM_FETCH_RAW_OUT:-}" ]; then
    printf '%s' "$body" > "$UM_FETCH_RAW_OUT" 2>/dev/null || true
  fi

  # Enterprise plans: 200 OK + valid JSON but every bucket is null. Return 6
  # so the cache layer can record this distinctly without falling through to
  # the TUI (which hits the same endpoint and is also useless).
  if [ "$emitted_any" -eq 0 ]; then
    echo "fetch-claude-http: HTTP 200 but no usage buckets in response" >&2
    return 6
  fi

  return 0
}

# CLI entry: `bash fetch-claude-http.sh` runs the fetcher.
if [ "${BASH_SOURCE[0]}" = "${0}" ]; then
  um_fetch_claude_fast
  exit $?
fi
