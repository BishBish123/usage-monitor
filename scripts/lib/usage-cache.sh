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
# Wall-time budget for the fast-path probe (curl --max-time / app-server RPC).
# Exposed mostly for tests and constrained networks.
UM_FAST_TIMEOUT="${USAGE_MONITOR_FAST_TIMEOUT:-5}"
# How long after a 429 we trust a stale cache to ride out the rate-limit
# window without falling back to the (same-endpoint) TUI.
UM_RATELIMIT_STALE_SECONDS="${USAGE_MONITOR_RATELIMIT_STALE_SECONDS:-600}"
# Per-vendor refresh lock TTL — how long we wait for a sibling process to
# finish before stealing the lock and proceeding without it.
UM_REFRESH_LOCK_WAIT="${USAGE_MONITOR_REFRESH_LOCK_WAIT:-30}"
# Above this lock-dir age we declare the lock stale (holder probably died).
UM_REFRESH_LOCK_STALE="${USAGE_MONITOR_REFRESH_LOCK_STALE:-60}"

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

# Build cache JSON for a single vendor and atomic-write it. Centralized so
# the fast-path and TUI-path branches in the refresh functions stay narrow.
#   $1 vendor      claude|codex
#   $2 ok          true|false
#   $3 raw         the raw response (TUI pane text, or JSON body)
#   $4 fields_json compact JSON object with parsed kv fields ({} if none)
#   $5 decision    ok|warn|pause|unknown
#   $6 summary     human one-liner
#   $7 source      http|app-server|tui|cache-stale
um_write_cache() {
  local vendor="$1" ok="$2" raw="$3" fields_json="$4" decision="$5" summary="$6" source="$7"
  local now esc_raw esc_summary esc_source
  now=$(um_now_epoch)
  esc_raw="$(um_json_escape "$raw")"
  esc_summary="$(um_json_escape "$summary")"
  esc_source="$(um_json_escape "$source")"
  um_json_write "$(um_cache_path "$vendor")" "$(printf '{"ts":%d,"ok":%s,"source":"%s","raw":"%s","fields":%s,"decision":"%s","summary":"%s"}' \
    "$now" \
    "$ok" \
    "$esc_source" \
    "$esc_raw" \
    "$fields_json" \
    "$decision" \
    "$esc_summary")"
}

# Re-stamp the existing cache file's ts to "now" so the next read sees it as
# fresh. Used on 429 to avoid hammering an upstream that just throttled us.
# Source field is bumped to "cache-stale" to make the path visible.
# Returns 0 if a usable cache existed; 1 if not.
um_cache_touch_stale() {
  local vendor="$1" file
  file="$(um_cache_path "$vendor")"
  [ -f "$file" ] || return 1
  if ! command -v python3 >/dev/null 2>&1; then
    # Fallback: just touch the file on disk. Without rewriting ts, downstream
    # may still consider it stale — but at least we don't crash.
    return 1
  fi
  local now updated tmp
  now=$(um_now_epoch)
  if ! updated=$(USAGE_MONITOR_NOW="$now" python3 -c '
import json, os, sys
path = sys.argv[1]
now = int(os.environ["USAGE_MONITOR_NOW"])
try:
    with open(path) as fh:
        d = json.load(fh)
except Exception:
    sys.exit(1)
if not isinstance(d, dict):
    sys.exit(1)
d["ts"] = now
d["source"] = "cache-stale"
sys.stdout.write(json.dumps(d))
' "$file" 2>/dev/null); then
    return 1
  fi
  tmp="${file}.tmp.$$.${RANDOM}"
  if printf '%s\n' "$updated" > "$tmp" && mv "$tmp" "$file"; then
    return 0
  fi
  rm -f "$tmp" 2>/dev/null || true
  return 1
}

# Run the slow TUI scrape + parser path. Writes cache, returns the check's
# exit code. Source is tagged "tui".
_um_refresh_claude_tui() {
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
  um_write_cache claude "$([ "$rc" -eq 0 ] && echo true || echo false)" \
    "$raw" "$fields_json" "$decision" "$summary" "tui"
  return "$rc"
}

_um_refresh_codex_tui() {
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
  um_write_cache codex "$([ "$rc" -eq 0 ] && echo true || echo false)" \
    "$raw" "$fields_json" "$decision" "$summary" "tui"
  return "$rc"
}

# Per-vendor refresh stampede protection.
#
# Without this, N concurrent SessionStart hooks (multi-terminal resume) or N
# concurrent PreToolUse(Agent) hooks each independently call um_refresh_*.
# That's N curl/RPC requests to the same upstream — Anthropic's
# /api/oauth/usage 429s above ~20 req/s, so a 5-terminal resume can put the
# plugin in a 60s window where every hook pays a slow TUI fallback.
#
# Atomic mkdir is the portable lock primitive (POSIX guarantees it). flock(1)
# isn't on stock macOS without homebrew.
#
# Returns: 0=acquired, 1=cache became fresh during wait (skip refresh),
#          2=timed out (proceed without lock; better stale than stuck)
_um_acquire_refresh_lock() {
  local vendor="$1" timeout="${2:-$UM_REFRESH_LOCK_WAIT}"
  local lock_dir
  lock_dir="$(um_state_dir)/.${vendor}.refresh.lock"
  local deadline=$(( $(date +%s) + timeout ))
  while ! mkdir "$lock_dir" 2>/dev/null; do
    # Lock contended. While we wait, did somebody else just refresh?
    if um_cache_fresh "$vendor"; then
      return 1
    fi
    # Stale-lock detection: holder probably died mid-refresh. Steal it.
    local lock_age now lock_mtime
    now=$(date +%s)
    lock_mtime=$(stat -f '%m' "$lock_dir" 2>/dev/null || echo 0)
    lock_age=$(( now - lock_mtime ))
    if [ "$lock_age" -gt "$UM_REFRESH_LOCK_STALE" ]; then
      um_log "$vendor: stealing stale refresh lock (age ${lock_age}s)"
      rmdir "$lock_dir" 2>/dev/null || true
      continue
    fi
    [ "$now" -lt "$deadline" ] || return 2
    sleep 0.2
  done
  return 0
}

_um_release_refresh_lock() {
  local vendor="$1"
  rmdir "$(um_state_dir)/.${vendor}.refresh.lock" 2>/dev/null || true
}

# Mirror of _um_codex_emit_kv_to_cache for claude — extracts session_pct and
# session_reset from a kv block and writes the cache entry.
_um_claude_emit_kv_to_cache() {
  local kv="$1" raw_file="$2" source="$3"
  local fields_json session_pct session_reset decision summary raw
  fields_json="$(printf '%s\n' "$kv" | um_kv_to_json)"
  session_pct="$(printf '%s\n' "$kv" | awk -F= '/^session_pct=/{print $2}')"
  session_reset="$(printf '%s\n' "$kv" | awk -F= '/^session_reset=/{print $2}')"
  decision="$(decide_claude "$session_pct")"
  if [ -n "$session_pct" ]; then
    summary="claude: ${session_pct}% used (${decision}); ${session_reset:-reset unknown}"
  else
    summary="claude: fast-path returned no pct"
    decision="unknown"
  fi
  raw=""
  [ -f "$raw_file" ] && raw="$(cat "$raw_file" 2>/dev/null || true)"
  um_write_cache claude true "$raw" "$fields_json" "$decision" "$summary" "$source"
}

# Fast-path → fallback wrappers. Public names match what hooks already call.
# These wrap _um_do_refresh_* with stampede locking so concurrent siblings
# don't all hit the upstream simultaneously.

um_refresh_claude() {
  _um_acquire_refresh_lock claude
  case "$?" in
    1) um_log "claude: cache became fresh during lock wait — skipping refresh"; return 0 ;;
    2) um_log "claude: lock wait timed out — proceeding without lock" ;;
  esac
  _um_do_refresh_claude
  local rc=$?
  _um_release_refresh_lock claude
  return $rc
}

um_refresh_codex() {
  _um_acquire_refresh_lock codex
  case "$?" in
    1) um_log "codex: cache became fresh during lock wait — skipping refresh"; return 0 ;;
    2) um_log "codex: lock wait timed out — proceeding without lock" ;;
  esac
  _um_do_refresh_codex
  local rc=$?
  _um_release_refresh_lock codex
  return $rc
}

_um_do_refresh_claude() {
  if [ "${USAGE_MONITOR_DISABLE_FAST:-0}" = "1" ]; then
    um_log "claude: fast path disabled by env, using TUI"
    _um_refresh_claude_tui
    return $?
  fi

  local plugin_root fetcher
  plugin_root="$(um_resolve_root)"
  fetcher="$plugin_root/scripts/lib/fetch-claude-http.sh"
  if [ ! -f "$fetcher" ]; then
    um_log "claude: fast-path fetcher missing, using TUI"
    _um_refresh_claude_tui
    return $?
  fi

  # Capture stdout (kv) and exit code separately. We don't pipe to parse —
  # the fetcher already produces the same kv format parse_claude_usage emits.
  # Use a tmp file for the raw JSON body so we don't need shell-level base64.
  # Each `case` arm does its own `rm -f "$raw_file"` — we don't use a RETURN
  # trap because in bash 3.2 it persists past function return into our caller
  # (the um_refresh_claude wrapper) and fires there with raw_file unbound.
  local raw_file kv rc
  raw_file="$(um_state_dir)/.claude-fast-raw.$$.${RANDOM}"
  kv="$(UM_FETCH_RAW_OUT="$raw_file" \
    USAGE_MONITOR_FAST_TIMEOUT="$UM_FAST_TIMEOUT" \
    bash "$fetcher" 2>/dev/null)" || rc=$?
  rc=${rc:-0}

  case "$rc" in
    0)
      if [ -z "$kv" ]; then
        # Successful exit but no fields — treat as fallback signal.
        um_log "claude: fast path exit 0 but empty kv, falling back to TUI"
        rm -f "$raw_file" 2>/dev/null || true
        _um_refresh_claude_tui
        return $?
      fi
      _um_claude_emit_kv_to_cache "$kv" "$raw_file" "http"
      um_log "claude: fast path ok"
      rm -f "$raw_file" 2>/dev/null || true
      return 0
      ;;
    4)
      # Token rejected. Fall back to the TUI (which uses a different code
      # path internally) but flag the underlying reason so the user sees a
      # useful summary either way.
      um_log "claude: HTTP 401, falling back to TUI + surfacing re-auth hint"
      rm -f "$raw_file" 2>/dev/null || true
      _um_refresh_claude_tui
      local tui_rc=$?
      # Patch the summary if the TUI fell over too — surface re-auth hint.
      if [ "$tui_rc" -ne 0 ]; then
        um_write_cache claude false "" "{}" "unknown" \
          "claude: HTTP 401 from /api/oauth/usage; TUI also failed (exit $tui_rc) — try re-auth via 'claude login'" \
          "http"
      fi
      return $tui_rc
      ;;
    5)
      # Rate-limited. Don't call the TUI (it hits the same endpoint and would
      # also 429). If we have a cache file < UM_RATELIMIT_STALE_SECONDS old
      # by content age, bump its ts and keep using it. Otherwise write a
      # synthetic "rate-limited" entry so subsequent hooks for the next TTL
      # window short-circuit to "unknown" instead of paying the slow TUI cost
      # 60+ times waiting for the 429 window to subside.
      um_log "claude: HTTP 429, attempting to keep stale cache"
      rm -f "$raw_file" 2>/dev/null || true
      local file orig_ts age
      file="$(um_cache_path claude)"
      if [ -f "$file" ]; then
        orig_ts=$(um_json_get "$file" "ts" 0)
        case "$orig_ts" in
          ''|*[!0-9]*) orig_ts=0 ;;
        esac
        age=$(( $(um_now_epoch) - orig_ts ))
        if [ "$orig_ts" -gt 0 ] && [ "$age" -lt "$UM_RATELIMIT_STALE_SECONDS" ]; then
          um_cache_touch_stale claude || true
          um_log "claude: 429 — keeping cache (age ${age}s)"
          return 0
        fi
      fi
      um_log "claude: 429 with no usable cache, writing synthetic rate-limited entry"
      um_write_cache claude false "" "{}" "unknown" \
        "claude: rate-limited by /api/oauth/usage; will retry after ${UM_RATELIMIT_STALE_SECONDS}s" \
        "rate-limited"
      return 0
      ;;
    6)
      # Enterprise plan: 200 OK with valid JSON but every bucket is null. The
      # TUI hits the same endpoint and returns the same nothing — falling
      # back would stall every refresh by 10-40s for no information gain.
      # Cache the "no buckets" state with decision=unknown so hooks treat
      # this as benign and the TTL controls retry cadence.
      um_log "claude: HTTP 200 with no buckets (enterprise plan?), caching unknown"
      rm -f "$raw_file" 2>/dev/null || true
      local raw=""
      [ -n "${UM_FETCH_RAW_OUT:-}" ] && [ -f "$UM_FETCH_RAW_OUT" ] && \
        raw="$(cat "$UM_FETCH_RAW_OUT" 2>/dev/null || true)"
      um_write_cache claude true "$raw" "{}" "unknown" \
        "claude: API returned no usage buckets (enterprise plan?)" \
        "http"
      return 0
      ;;
    *)
      # 2 (preconditions), 3 (network/parse), or anything unexpected → TUI.
      um_log "claude: fast path exit $rc, falling back to TUI"
      rm -f "$raw_file" 2>/dev/null || true
      _um_refresh_claude_tui
      return $?
      ;;
  esac
}

# Translate a fast-path kv block (shared format: fivehour_left=, fivehour_reset=,
# weekly_left=, weekly_reset=) into a cache write. Used by both the JSONL tier
# and the RPC tier to avoid duplicating field-extraction and summary-building.
#   $1 kv lines
#   $2 raw_file path (read for cache.raw if present)
#   $3 source label (jsonl|app-server)
_um_codex_emit_kv_to_cache() {
  local kv="$1" raw_file="$2" source="$3"
  local fields_json fivehour_left fivehour_reset decision summary raw
  fields_json="$(printf '%s\n' "$kv" | um_kv_to_json)"
  fivehour_left="$(printf '%s\n' "$kv" | awk -F= '/^fivehour_left=/{print $2}')"
  fivehour_reset="$(printf '%s\n' "$kv" | awk -F= '/^fivehour_reset=/{print $2}')"
  decision="$(decide_codex "$fivehour_left")"
  if [ -n "$fivehour_left" ]; then
    summary="codex: ${fivehour_left}% left (${decision}); ${fivehour_reset:-reset unknown}"
  else
    summary="codex: fast-path returned no pct"
    decision="unknown"
  fi
  raw=""
  [ -f "$raw_file" ] && raw="$(cat "$raw_file" 2>/dev/null || true)"
  um_write_cache codex true "$raw" "$fields_json" "$decision" "$summary" "$source"
}

_um_do_refresh_codex() {
  if [ "${USAGE_MONITOR_DISABLE_FAST:-0}" = "1" ]; then
    um_log "codex: fast path disabled by env, using TUI"
    _um_refresh_codex_tui
    return $?
  fi

  local plugin_root jsonl_fetcher rpc_fetcher
  plugin_root="$(um_resolve_root)"
  jsonl_fetcher="$plugin_root/scripts/lib/fetch-codex-jsonl.sh"
  rpc_fetcher="$plugin_root/scripts/lib/fetch-codex-rpc.sh"

  # See claude rationale: explicit cleanup at each return path instead of a
  # RETURN trap, because bash 3.2 lets the trap leak into the wrapper.
  local raw_file
  raw_file="$(um_state_dir)/.codex-fast-raw.$$.${RANDOM}"

  # Tier 1: JSONL tail. ~10ms when a recent codex session exists. Falls
  # through (rc=2) on no fresh file → tier 2 RPC. Only attempted when the
  # script is present.
  local kv rc
  if [ -f "$jsonl_fetcher" ]; then
    kv="$(UM_FETCH_RAW_OUT="$raw_file" \
      bash "$jsonl_fetcher" 2>/dev/null)" || rc=$?
    rc=${rc:-0}
    if [ "$rc" -eq 0 ] && [ -n "$kv" ]; then
      _um_codex_emit_kv_to_cache "$kv" "$raw_file" "jsonl"
      um_log "codex: jsonl path ok"
      rm -f "$raw_file" 2>/dev/null || true
      return 0
    fi
    um_log "codex: jsonl path exit ${rc:-?} (empty kv? $([ -z "$kv" ] && echo yes || echo no)), trying RPC"
    rm -f "$raw_file" 2>/dev/null || true
    raw_file="$(um_state_dir)/.codex-fast-raw.$$.${RANDOM}"
    unset rc kv
  fi

  # Tier 2: JSON-RPC via codex app-server. ~400ms typical.
  if [ ! -f "$rpc_fetcher" ]; then
    um_log "codex: rpc fetcher missing, using TUI"
    _um_refresh_codex_tui
    return $?
  fi

  kv="$(UM_FETCH_RAW_OUT="$raw_file" \
    bash "$rpc_fetcher" 2>/dev/null)" || rc=$?
  rc=${rc:-0}

  case "$rc" in
    0)
      if [ -z "$kv" ]; then
        um_log "codex: fast path exit 0 but empty kv, falling back to TUI"
        rm -f "$raw_file" 2>/dev/null || true
        _um_refresh_codex_tui
        return $?
      fi
      _um_codex_emit_kv_to_cache "$kv" "$raw_file" "app-server"
      um_log "codex: fast path ok"
      rm -f "$raw_file" 2>/dev/null || true
      return 0
      ;;
    5)
      # Codex hasn't been observed to surface rate-limits this way, but if
      # it ever does, mirror the claude behavior.
      um_log "codex: rate-limited, attempting to keep stale cache"
      rm -f "$raw_file" 2>/dev/null || true
      local file orig_ts age
      file="$(um_cache_path codex)"
      if [ -f "$file" ]; then
        orig_ts=$(um_json_get "$file" "ts" 0)
        case "$orig_ts" in
          ''|*[!0-9]*) orig_ts=0 ;;
        esac
        age=$(( $(um_now_epoch) - orig_ts ))
        if [ "$orig_ts" -gt 0 ] && [ "$age" -lt "$UM_RATELIMIT_STALE_SECONDS" ]; then
          um_cache_touch_stale codex || true
          return 0
        fi
      fi
      _um_refresh_codex_tui
      return $?
      ;;
    *)
      um_log "codex: fast path exit $rc, falling back to TUI"
      rm -f "$raw_file" 2>/dev/null || true
      _um_refresh_codex_tui
      return $?
      ;;
  esac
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

# One-shot getter: emits TAB-separated `decision<TAB>summary<TAB>session_reset`
# (claude) or `decision<TAB>summary<TAB>fivehour_reset` (codex) in a single jq
# fork instead of 3+. Used by hooks that need all three at once. Falls back to
# the per-key getters if jq is absent (preserves correctness; pays the same
# fork cost as the old call sites).
#
#   $1 vendor (claude|codex)
# Output: three TAB-separated fields. Read with `IFS=$'\t' read -r d s r`.
um_get_all() {
  local vendor="$1" file reset_key
  file="$(um_cache_path "$vendor")"
  case "$vendor" in
    claude) reset_key="session_reset" ;;
    codex)  reset_key="fivehour_reset" ;;
    *) printf 'unknown\t%s: bad vendor\t\n' "$vendor"; return 0 ;;
  esac
  if [ ! -f "$file" ]; then
    printf 'unknown\t%s: never checked\t\n' "$vendor"
    return 0
  fi
  if command -v jq >/dev/null 2>&1; then
    # @tsv would escape tabs but our values shouldn't contain any. Use raw
    # joining to keep the output simple and shell-readable.
    jq -r --arg rk "$reset_key" \
      '[(.decision // "unknown"), (.summary // "no summary"), (.fields[$rk] // "")] | join("\t")' \
      "$file" 2>/dev/null && return 0
  fi
  # Fallback: three separate gets. Slower but always correct.
  local d s r
  d=$(um_json_get "$file" "decision" "unknown")
  s=$(um_json_get "$file" "summary" "$vendor: no summary")
  # Reading nested fields without jq is unreliable (see common.sh), so omit.
  r=""
  printf '%s\t%s\t%s\n' "$d" "$s" "$r"
}

# --- Wake-marker mechanism --------------------------------------------------
#
# When PreToolUse blocks a dispatch on vendor X's pause, it records the reset
# epoch in $state_dir/wake-<vendor>.until. On every hook fire, all three hook
# scripts call um_check_wake_markers() near the top — if any marker's epoch
# has passed, the corresponding vendor's cache is force-invalidated, the
# marker is removed, and a "vendor reset" notice is printed to stdout (the
# hook then folds that notice into its inject context).
#
# This gives the "pause and continue" guarantee even when Claude's
# ScheduleWakeup directive is forgotten / ignored / not present (one-shot
# subagent). No OS-level cron/at scheduling required — the polling is
# amortized into the hook fires that are already happening.

# Parse a human-readable reset string back into an epoch. Tolerates the three
# formats we emit:
#   "06:54"                  — codex 5h (next occurrence today or tomorrow)
#   "20:29 on 5 May"         — codex weekly (next occurrence this year or next)
#   "Resets 2:40am (TZ)"     — claude session/week
#   "Resets 9am (TZ)"        — claude with minutes=00 (am/pm only)
# Returns the epoch on stdout; nothing on failure. Defaults to NOTHING (not a
# fallback) so callers can pick their own fallback policy.
_um_parse_reset_to_epoch() {
  local reset_string="$1"
  [ -z "$reset_string" ] && return 1
  command -v python3 >/dev/null 2>&1 || return 1
  python3 - "$reset_string" <<'PY' 2>/dev/null
import sys, re, time, datetime
s = sys.argv[1].strip()
now = int(time.time())

def emit(dt):
    e = int(dt.timestamp())
    print(e); sys.exit(0)

# Codex 5h: "HH:MM"
m = re.fullmatch(r'(\d{1,2}):(\d{2})', s)
if m:
    h, mn = int(m.group(1)), int(m.group(2))
    n = datetime.datetime.now()
    t = n.replace(hour=h, minute=mn, second=0, microsecond=0)
    if t.timestamp() <= now:
        t += datetime.timedelta(days=1)
    emit(t)

# Codex weekly: "HH:MM on D Mon" e.g. "20:29 on 5 May"
m = re.fullmatch(r'(\d{1,2}):(\d{2}) on (\d+) (\w{3})', s)
if m:
    h, mn = int(m.group(1)), int(m.group(2))
    day, mon = int(m.group(3)), m.group(4)
    n = datetime.datetime.now()
    for yr in (n.year, n.year + 1):
        try:
            t = datetime.datetime.strptime(f'{day} {mon} {yr} {h:02d}:{mn:02d}',
                                           '%d %b %Y %H:%M')
            if t.timestamp() > now:
                emit(t)
        except ValueError:
            pass

# Claude: "Resets 2:40am (TZ)" or "Resets 9am (TZ)"
m = re.fullmatch(r'Resets (\d{1,2})(?::(\d{2}))?(am|pm) \((.+)\)', s, re.IGNORECASE)
if m:
    h = int(m.group(1))
    mn = int(m.group(2) or 0)
    ampm = m.group(3).lower()
    if ampm == 'pm' and h < 12: h += 12
    elif ampm == 'am' and h == 12: h = 0
    tz_name = m.group(4)
    try:
        import zoneinfo  # Python 3.9+
        tz = zoneinfo.ZoneInfo(tz_name)
        n = datetime.datetime.now(tz=tz)
        t = n.replace(hour=h, minute=mn, second=0, microsecond=0)
        if t.timestamp() <= now:
            t += datetime.timedelta(days=1)
        emit(t)
    except Exception:
        # zoneinfo missing or unknown TZ: fall back to local-time interpretation
        n = datetime.datetime.now()
        t = n.replace(hour=h, minute=mn, second=0, microsecond=0)
        if t.timestamp() <= now:
            t += datetime.timedelta(days=1)
        emit(t)

sys.exit(1)
PY
}

# Write a wake marker for $1 (vendor) with reset epoch $2.
um_write_wake_marker() {
  local vendor="$1" reset_epoch="$2"
  local file
  file="$(um_state_dir)/wake-${vendor}.until"
  printf '%s\n' "$reset_epoch" > "$file" 2>/dev/null || true
}

# Invalidate a vendor's cache so the next read forces a fresh refresh.
um_invalidate_cache() {
  local vendor="$1"
  local file
  file="$(um_cache_path "$vendor")"
  [ -f "$file" ] || return 0
  # Easiest invalidation: write ts=0 with a wake-trigger source so the next
  # um_cache_fresh check returns "stale" and a refresh kicks off.
  um_write_cache "$vendor" false "" "{}" "unknown" \
    "${vendor}: wake reset detected, refresh pending" "wake-trigger" \
    2>/dev/null || true
}

# Check all wake-*.until files in the state dir. For each whose epoch has
# passed (or is malformed), invalidate the vendor's cache, remove the marker,
# and emit a one-line "vendor X reset" notice on stdout. Hooks read stdout
# and fold it into their inject context.
#
# Designed to be SAFE under failure: any unexpected condition (missing dir,
# unparseable file, missing util) results in silent no-op + cleanup. We never
# want this to wedge a hook fire.
um_check_wake_markers() {
  local state_dir now file vendor epoch
  state_dir="$(um_state_dir)"
  [ -d "$state_dir" ] || return 0
  now=$(date +%s 2>/dev/null) || return 0

  # Iterate the markers. Bash 3.2-safe: avoid `for f in glob` if glob has no
  # match (would yield literal pattern). Use a find pipeline instead.
  while IFS= read -r file; do
    [ -n "$file" ] || continue
    [ -f "$file" ] || continue
    # Extract vendor from filename: wake-<vendor>.until
    vendor="${file##*/wake-}"
    vendor="${vendor%.until}"
    [ -z "$vendor" ] && { rm -f "$file" 2>/dev/null; continue; }

    epoch=$(head -1 "$file" 2>/dev/null | tr -d '[:space:]')
    case "$epoch" in
      ''|*[!0-9]*)
        # Garbage / empty: remove silently so it doesn't haunt every fire
        rm -f "$file" 2>/dev/null
        continue
        ;;
    esac

    if [ "$epoch" -le "$now" ]; then
      # Reset window has passed: invalidate cache + remove marker + emit notice
      um_invalidate_cache "$vendor"
      rm -f "$file" 2>/dev/null
      printf 'usage-monitor: %s reset window passed — you can retry\n' "$vendor"
    fi
  done < <(find "$state_dir" -maxdepth 1 -name 'wake-*.until' -type f 2>/dev/null)

  return 0
}

if [ "${BASH_SOURCE[0]}" = "${0}" ]; then
  case "${1:-}" in
    refresh-claude) um_refresh_claude ;;
    refresh-codex)  um_refresh_codex ;;
    get-state)      um_get_state "$2" ;;
    get-decision)   um_get_decision "$2" ;;
    get-summary)    um_get_summary "$2" ;;
    check-wake)     um_check_wake_markers ;;
    *) echo "usage: $0 {refresh-claude|refresh-codex|get-state V|get-decision V|get-summary V|check-wake}" >&2; exit 64 ;;
  esac
fi
