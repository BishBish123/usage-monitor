#!/usr/bin/env bash
# Tier-1 codex usage fetcher: tail the most-recent rollout-*.jsonl for the
# rate_limits payload that codex writes on every assistant turn. ~10ms vs
# ~400ms for the JSON-RPC path (40x faster), no subprocess spawn beyond
# `find` + `python3`, no auth, no network.
#
# Falls through (exit 2) if no fresh file is available, letting the cache
# layer try the next tier (RPC → TUI).
#
# Exit codes (consumed by usage-cache.sh):
#   0  success — kv printed on stdout
#   2  preconditions absent: no codex sessions dir, no rollout files, newest
#      rollout is older than USAGE_MONITOR_CODEX_JSONL_MAX_STALE seconds, or
#      the file has no rate_limits line. Caller should fall through to RPC.
#   3  parse error (rate_limits line found but malformed). Fallback.
#
# Stdout: key=value lines (matching parse_codex_status output) on success.
# Stderr: brief diagnostic on non-zero exit.
#
# Knobs:
#   CODEX_HOME                              — codex state dir (default ~/.codex)
#   USAGE_MONITOR_CODEX_JSONL_MAX_STALE    — max file age in seconds; 0 = no limit
#                                            (default 600 = 10 min)
#   UM_FETCH_RAW_OUT                        — if set, write the raw rate_limits
#                                            line to this path (for cache.raw)
#   USAGE_MONITOR_DEBUG=1                   — log via um_log

set -u

_FCJ_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=common.sh
. "$_FCJ_DIR/common.sh"

um_fetch_codex_jsonl() {
  local codex_home="${CODEX_HOME:-$HOME/.codex}"
  local max_stale="${USAGE_MONITOR_CODEX_JSONL_MAX_STALE:-600}"

  if [ ! -d "$codex_home/sessions" ]; then
    echo "fetch-codex-jsonl: no $codex_home/sessions dir" >&2
    return 2
  fi

  # Find the newest rollout-*.jsonl file across all date subdirs. We use stat's
  # %m (mtime epoch) + %N (path) format so we can sort by mtime numerically.
  # Important: -print0 + xargs -0 to survive paths with spaces/newlines.
  local latest mtime now age
  latest=$(find "$codex_home/sessions" -name 'rollout-*.jsonl' -type f -print0 2>/dev/null \
    | xargs -0 stat -f '%m %N' 2>/dev/null \
    | sort -rn | head -1 | cut -d' ' -f2-)

  if [ -z "$latest" ] || [ ! -f "$latest" ]; then
    echo "fetch-codex-jsonl: no rollout files under $codex_home/sessions" >&2
    return 2
  fi

  if [ "$max_stale" -gt 0 ]; then
    mtime=$(stat -f '%m' "$latest" 2>/dev/null) || mtime=0
    now=$(date +%s)
    age=$((now - mtime))
    if [ "$age" -gt "$max_stale" ]; then
      echo "fetch-codex-jsonl: newest rollout is ${age}s old (>${max_stale}s)" >&2
      return 2
    fi
  fi

  # Reverse-iterate the file looking for the most recent rate_limits line.
  # tail -r is BSD; tac is GNU. We have neither in pure bash, so prefer tail -r
  # (macOS stock) and fall back to a pure-python reverse-read for portability.
  local line
  if command -v tail >/dev/null 2>&1 && tail -r </dev/null >/dev/null 2>&1; then
    line=$(tail -r "$latest" 2>/dev/null | grep -m1 '"rate_limits"') || line=""
  elif command -v tac >/dev/null 2>&1; then
    line=$(tac "$latest" 2>/dev/null | grep -m1 '"rate_limits"') || line=""
  else
    # Pure-python fallback: read in reverse (still cheap on small files).
    line=$(python3 -c '
import sys
with open(sys.argv[1], "rb") as f:
    for raw in reversed(f.readlines()):
        s = raw.decode("utf-8", "replace")
        if "\"rate_limits\"" in s:
            sys.stdout.write(s); break
' "$latest" 2>/dev/null) || line=""
  fi

  if [ -z "$line" ]; then
    echo "fetch-codex-jsonl: no rate_limits line in $latest" >&2
    return 2
  fi

  # Side-channel: if requested, dump the raw line for cache.raw before parsing.
  if [ -n "${UM_FETCH_RAW_OUT:-}" ]; then
    printf '%s' "$line" > "$UM_FETCH_RAW_OUT" 2>/dev/null || true
  fi

  # Parse + emit kv. Schema is snake_case in jsonl (vs camelCase in RPC):
  #   rate_limits.primary.{used_percent, window_minutes, resets_at}
  #   rate_limits.secondary.{used_percent, window_minutes, resets_at}
  # Output format mirrors fetch-codex-rpc.py emit_kv exactly.
  python3 -c '
import json, sys, time
try:
    msg = json.loads(sys.argv[1])
except Exception as e:
    sys.stderr.write(f"fetch-codex-jsonl: json parse failed: {e}\n")
    sys.exit(3)

# Tolerate both top-level rate_limits (rare) and the canonical nested form.
rl = msg.get("rate_limits")
if rl is None:
    payload = msg.get("payload") or {}
    rl = payload.get("rate_limits")
if not isinstance(rl, dict):
    sys.stderr.write("fetch-codex-jsonl: rate_limits not an object\n")
    sys.exit(3)

def used_to_left(p):
    if p is None: return None
    try: return max(0, min(100, 100 - int(round(float(p)))))
    except (TypeError, ValueError): return None

def fmt_5h(t):
    if not t: return None
    try: return time.strftime("%H:%M", time.localtime(int(t)))
    except (TypeError, ValueError, OSError): return None

def fmt_weekly(t):
    if not t: return None
    try: return time.strftime("%H:%M on %-d %b", time.localtime(int(t)))
    except (TypeError, ValueError, OSError): return None

for bucket_name, prefix, fmt in [("primary","fivehour",fmt_5h),("secondary","weekly",fmt_weekly)]:
    b = rl.get(bucket_name)
    if not isinstance(b, dict): continue
    left = used_to_left(b.get("used_percent"))
    if left is not None: print(f"{prefix}_left={left}")
    reset = fmt(b.get("resets_at"))
    if reset: print(f"{prefix}_reset={reset}")
' "$line"
  local rc=$?

  if [ "$rc" -ne 0 ]; then
    return 3
  fi
  return 0
}

# CLI entry: `bash fetch-codex-jsonl.sh` runs the fetcher.
if [ "${BASH_SOURCE[0]}" = "${0}" ]; then
  um_fetch_codex_jsonl
  exit $?
fi
