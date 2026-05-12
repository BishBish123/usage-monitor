#!/usr/bin/env bash
# Unit tests for scripts/lib/fetch-claude-http.sh.
#
# We exercise the script as a black box, with PATH overridden so that the
# `security`, `curl`, and `jq` commands are stubs we control. Each scenario
# (200/401/429/network-fail/missing-token) gets its own stub bundle.

set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
FETCHER="$ROOT/scripts/lib/fetch-claude-http.sh"

# shellcheck source=../lib/assert.sh
. "$ROOT/tests/lib/assert.sh"

TMP="$(mktemp -d -t um-fch-XXXX)"
trap 'rm -rf "$TMP"' EXIT

# Helper: write an executable script and return its containing dir. We collect
# stub dirs into a stub-PATH so we can prepend a single dir per test.
_stub() {
  local dir="$1" name="$2" body="$3"
  mkdir -p "$dir"
  printf '%s\n' "$body" > "$dir/$name"
  chmod +x "$dir/$name"
}

# Build a fixture-ready environment: real `jq` is preserved, but `security`
# and `curl` come from a per-test directory. We need `jq` for real (the
# script parses JSON with it), so we copy it forward. Same for `date`/`awk`
# which are used by formatting helpers.
REAL_JQ="$(command -v jq || true)"
if [ -z "$REAL_JQ" ]; then
  _skip "jq not installed; cannot run fetch-claude-http tests"
  _summary
  exit 0
fi

# Pre-build the realistic 200-response body. Floats, mixed null fields, and a
# Sonnet bucket so the round/format codepaths get hit.
_BODY_200='{
  "five_hour":        {"utilization": 43.7, "resets_at": "2026-05-10T06:10:00.503069+00:00"},
  "seven_day":        {"utilization": 47.0, "resets_at": "2026-05-10T13:00:00.503085+00:00"},
  "seven_day_oauth_apps": null,
  "seven_day_opus":   null,
  "seven_day_sonnet": {"utilization": 31.0, "resets_at": "2026-05-10T13:00:00.503092+00:00"},
  "seven_day_omelette": {"utilization": 0.0, "resets_at": null},
  "extra_usage":      {"is_enabled": false, "monthly_limit": null, "used_credits": null, "utilization": null, "currency": null}
}'

# Sonnet-null variant for the omitted-fields test.
_BODY_200_NO_SONNET='{
  "five_hour":        {"utilization": 12.0, "resets_at": "2026-05-10T06:10:00+00:00"},
  "seven_day":        {"utilization": 25.0, "resets_at": "2026-05-10T13:00:00+00:00"},
  "seven_day_sonnet": null,
  "extra_usage":      {"is_enabled": false}
}'

# Build a stub PATH. We always include real jq + system bin paths; the
# vendor-specific stubs go in $stub_dir which is the FIRST entry.
_with_stubs() {
  local stub_dir="$1"
  shift
  PATH="$stub_dir:/usr/bin:/bin:/usr/sbin:/sbin:$(dirname "$REAL_JQ")" \
    USER="${USER:-tester}" \
    USAGE_MONITOR_FAST_TIMEOUT=4 \
    bash "$FETCHER" "$@"
}

############################################################################
# 1. Happy path: 200 + parsed kv + correct rounding/format
############################################################################

dir="$TMP/200"
mkdir -p "$dir"
# `security` stub: emit a JSON blob with a non-null token + non-expired ts
_stub "$dir" security "#!/usr/bin/env bash
echo '{\"claudeAiOauth\":{\"accessToken\":\"sk-ant-test\",\"expiresAt\":99999999999999}}'"
# `curl` stub: ignore inputs, emit the body + HTTP 200 trailer
printf '%s\n200\n' "$_BODY_200" > "$dir/_body200"
_stub "$dir" curl "#!/usr/bin/env bash
cat \"$dir/_body200\""
# `uname` stub to force Darwin (in case the test runs in a Linux container)
_stub "$dir" uname '#!/usr/bin/env bash
case "${1:-}" in -s) echo Darwin ;; *) echo Darwin ;; esac'

out=$(_with_stubs "$dir"); rc=$?
assert_exit_code "200: exit 0" 0 "$rc"
assert_match "200: rounds 43.7 → 44" "session_pct=44" "$out"
assert_match "200: emits week_all_pct" "week_all_pct=47" "$out"
assert_match "200: emits week_sonnet_pct" "week_sonnet_pct=31" "$out"
# session reset converted to local time; 06:10 UTC == 02:10 ET on 2026-05-10.
# Tz suffix depends on the host, so we just check the format shape.
assert_match "200: session_reset has Resets prefix" "session_reset=Resets " "$out"
assert_match "200: session_reset includes time-of-day with am/pm" "session_reset=Resets [0-9]+(:[0-9]{2})?(am|pm) " "$out"
assert_match "200: week_all_reset has Resets prefix" "week_all_reset=Resets " "$out"

############################################################################
# 2. 200 with seven_day_sonnet null → no week_sonnet_* lines
############################################################################

dir="$TMP/200ns"
mkdir -p "$dir"
_stub "$dir" security "#!/usr/bin/env bash
echo '{\"claudeAiOauth\":{\"accessToken\":\"sk-ant-test\",\"expiresAt\":99999999999999}}'"
printf '%s\n200\n' "$_BODY_200_NO_SONNET" > "$dir/_body"
_stub "$dir" curl "#!/usr/bin/env bash
cat \"$dir/_body\""
_stub "$dir" uname '#!/usr/bin/env bash
echo Darwin'

out=$(_with_stubs "$dir"); rc=$?
assert_exit_code "200/no-sonnet: exit 0" 0 "$rc"
assert_match "200/no-sonnet: still has session_pct" "session_pct=12" "$out"
if echo "$out" | grep -q '^week_sonnet_'; then
  _fail "200/no-sonnet: omits week_sonnet_*" "got: $(echo "$out" | grep '^week_sonnet_')"
else
  _pass "200/no-sonnet: omits week_sonnet_*"
fi

############################################################################
# 3. HTTP 401 → exit 4
############################################################################

dir="$TMP/401"
mkdir -p "$dir"
_stub "$dir" security "#!/usr/bin/env bash
echo '{\"claudeAiOauth\":{\"accessToken\":\"sk-ant-test\",\"expiresAt\":99999999999999}}'"
_stub "$dir" curl '#!/usr/bin/env bash
printf "{\"error\":\"unauthorized\"}\n401\n"'
_stub "$dir" uname '#!/usr/bin/env bash
echo Darwin'

out=$(_with_stubs "$dir" 2>/dev/null); rc=$?
assert_exit_code "401: exit 4" 4 "$rc"

############################################################################
# 4. HTTP 429 → exit 5
############################################################################

dir="$TMP/429"
mkdir -p "$dir"
_stub "$dir" security "#!/usr/bin/env bash
echo '{\"claudeAiOauth\":{\"accessToken\":\"sk-ant-test\",\"expiresAt\":99999999999999}}'"
_stub "$dir" curl '#!/usr/bin/env bash
printf "{\"error\":\"rate_limit\"}\n429\n"'
_stub "$dir" uname '#!/usr/bin/env bash
echo Darwin'

out=$(_with_stubs "$dir" 2>/dev/null); rc=$?
assert_exit_code "429: exit 5" 5 "$rc"

############################################################################
# 5. Network failure (curl returns non-zero) → exit 3
############################################################################

dir="$TMP/neterr"
mkdir -p "$dir"
_stub "$dir" security "#!/usr/bin/env bash
echo '{\"claudeAiOauth\":{\"accessToken\":\"sk-ant-test\",\"expiresAt\":99999999999999}}'"
_stub "$dir" curl '#!/usr/bin/env bash
exit 7'
_stub "$dir" uname '#!/usr/bin/env bash
echo Darwin'

out=$(_with_stubs "$dir" 2>/dev/null); rc=$?
assert_exit_code "network error: exit 3" 3 "$rc"

############################################################################
# 6. Missing token (security returns null) → exit 2
############################################################################

dir="$TMP/notoken"
mkdir -p "$dir"
_stub "$dir" security "#!/usr/bin/env bash
echo '{\"claudeAiOauth\":{\"accessToken\":null}}'"
_stub "$dir" curl '#!/usr/bin/env bash
echo "should-not-be-called"; exit 0'
_stub "$dir" uname '#!/usr/bin/env bash
echo Darwin'

out=$(_with_stubs "$dir" 2>/dev/null); rc=$?
assert_exit_code "missing token: exit 2" 2 "$rc"

############################################################################
# 7. Non-Darwin platform → exit 2 immediately (no curl call)
############################################################################

dir="$TMP/nonmac"
mkdir -p "$dir"
_stub "$dir" security "#!/usr/bin/env bash
echo 'should-not-be-called'"
_stub "$dir" curl '#!/usr/bin/env bash
exit 99'
_stub "$dir" uname '#!/usr/bin/env bash
echo Linux'

out=$(_with_stubs "$dir" 2>/dev/null); rc=$?
assert_exit_code "non-Darwin: exit 2" 2 "$rc"

############################################################################
# 8. Expired token → exit 2
############################################################################

dir="$TMP/expired"
mkdir -p "$dir"
_stub "$dir" security "#!/usr/bin/env bash
echo '{\"claudeAiOauth\":{\"accessToken\":\"sk-ant-test\",\"expiresAt\":1}}'"
_stub "$dir" curl '#!/usr/bin/env bash
echo "should-not-be-called"; exit 0'
_stub "$dir" uname '#!/usr/bin/env bash
echo Darwin'

out=$(_with_stubs "$dir" 2>/dev/null); rc=$?
assert_exit_code "expired token: exit 2" 2 "$rc"

############################################################################
# 9. HTTP 500 (other non-200) → exit 3
############################################################################

dir="$TMP/500"
mkdir -p "$dir"
_stub "$dir" security "#!/usr/bin/env bash
echo '{\"claudeAiOauth\":{\"accessToken\":\"sk-ant-test\",\"expiresAt\":99999999999999}}'"
_stub "$dir" curl '#!/usr/bin/env bash
printf "internal error\n500\n"'
_stub "$dir" uname '#!/usr/bin/env bash
echo Darwin'

out=$(_with_stubs "$dir" 2>/dev/null); rc=$?
assert_exit_code "HTTP 500: exit 3" 3 "$rc"

############################################################################
# 10. UM_FETCH_RAW_OUT side-channel writes raw body to disk
############################################################################

dir="$TMP/raw"
mkdir -p "$dir"
_stub "$dir" security "#!/usr/bin/env bash
echo '{\"claudeAiOauth\":{\"accessToken\":\"sk-ant-test\",\"expiresAt\":99999999999999}}'"
printf '%s\n200\n' "$_BODY_200" > "$dir/_body"
_stub "$dir" curl "#!/usr/bin/env bash
cat \"$dir/_body\""
_stub "$dir" uname '#!/usr/bin/env bash
echo Darwin'

raw_out="$TMP/raw.json"
PATH="$dir:/usr/bin:/bin:/usr/sbin:/sbin:$(dirname "$REAL_JQ")" \
  USER="${USER:-tester}" \
  UM_FETCH_RAW_OUT="$raw_out" \
  bash "$FETCHER" >/dev/null 2>&1
if [ -s "$raw_out" ] && grep -q "five_hour" "$raw_out"; then
  _pass "raw side-channel: wrote body to disk"
else
  _fail "raw side-channel: no body written" "$(ls -la "$raw_out" 2>&1)"
fi

############################################################################
# 11. HTTP 200 with all buckets null (enterprise plan) → exit 6
############################################################################

dir="$TMP/empty200"
mkdir -p "$dir"
_stub "$dir" security "#!/usr/bin/env bash
echo '{\"claudeAiOauth\":{\"accessToken\":\"sk-ant-test\",\"expiresAt\":99999999999999}}'"
printf '%s\n200\n' '{"five_hour":null,"seven_day":null,"seven_day_sonnet":null}' > "$dir/_body"
_stub "$dir" curl "#!/usr/bin/env bash
cat \"$dir/_body\""
_stub "$dir" uname '#!/usr/bin/env bash
echo Darwin'

out=$(_with_stubs "$dir" 2>/dev/null); rc=$?
assert_exit_code "200 + all-null buckets: exit 6 (enterprise plan signal)" 6 "$rc"
if [ -z "$out" ]; then
  _pass "200 + all-null buckets: empty stdout"
else
  _fail "200 + all-null buckets: stdout should be empty" "got: $out"
fi

_summary
