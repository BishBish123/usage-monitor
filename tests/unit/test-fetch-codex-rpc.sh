#!/usr/bin/env bash
# Unit tests for scripts/lib/fetch-codex-rpc.{sh,py}.
#
# We replace the `codex` binary with a Python script that responds to the two
# JSON-RPC requests with canned data. This exercises the real Python client
# code (fetch-codex-rpc.py) against a controlled server.

set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
SHIM="$ROOT/scripts/lib/fetch-codex-rpc.sh"

# shellcheck source=../lib/assert.sh
. "$ROOT/tests/lib/assert.sh"

if ! command -v python3 >/dev/null 2>&1; then
  _skip "python3 not installed"
  _summary
  exit 0
fi

TMP="$(mktemp -d -t um-fcr-XXXX)"
trap 'rm -rf "$TMP"' EXIT

# Helper: install a fake `codex` binary in $1 (a stub bin dir) that, when
# invoked as `codex app-server --listen stdio://`, echoes the canned response
# script in $2. `codex app-server --help` must exit 0 (capability probe).
_install_codex_stub() {
  local stub_dir="$1" rpc_handler="$2"
  mkdir -p "$stub_dir"
  cat > "$stub_dir/codex" <<EOF
#!/usr/bin/env bash
# Fake codex binary. Two modes:
#   codex app-server --help   → exit 0 (capability probe)
#   codex app-server --listen stdio://  → run python responder
case "\$*" in
  *--help*)
    exit 0
    ;;
  *--listen*)
    exec python3 "$rpc_handler"
    ;;
  *)
    echo "fake codex: unknown args \$*" >&2
    exit 64
    ;;
esac
EOF
  chmod +x "$stub_dir/codex"
}

# Standard "happy path" responder: replies to id=1 with init result, id=2
# with a full rateLimits payload (primary + secondary).
HAPPY_RESPONDER="$TMP/happy.py"
cat > "$HAPPY_RESPONDER" <<'PY'
import json, sys, time, os
RESETS_PRIMARY = int(os.environ.get("STUB_PRIMARY_RESET", "1778391999"))
RESETS_SECONDARY = int(os.environ.get("STUB_SECONDARY_RESET", "1778642642"))
PRIMARY_USED = int(os.environ.get("STUB_PRIMARY_USED", "49"))
SECONDARY_USED = int(os.environ.get("STUB_SECONDARY_USED", "40"))
INCLUDE_SECONDARY = os.environ.get("STUB_INCLUDE_SECONDARY", "1") == "1"

def reply(obj):
    sys.stdout.write(json.dumps(obj) + "\n")
    sys.stdout.flush()

while True:
    line = sys.stdin.readline()
    if not line:
        break
    try:
        msg = json.loads(line)
    except json.JSONDecodeError:
        continue
    mid = msg.get("id")
    method = msg.get("method")
    if method == "initialize":
        reply({"jsonrpc":"2.0","id":mid,"result":{"userAgent":"fake","codexHome":"/tmp"}})
    elif method == "account/rateLimits/read":
        rate_limits = {
            "limitId": "codex",
            "limitName": None,
            "primary": {
                "usedPercent": PRIMARY_USED,
                "windowDurationMins": 300,
                "resetsAt": RESETS_PRIMARY,
            },
            "secondary": (
                {
                    "usedPercent": SECONDARY_USED,
                    "windowDurationMins": 10080,
                    "resetsAt": RESETS_SECONDARY,
                }
                if INCLUDE_SECONDARY else None
            ),
            "credits": {"hasCredits": False, "unlimited": False, "balance": "0"},
            "planType": "plus",
            "rateLimitReachedType": None,
        }
        reply({"jsonrpc":"2.0","id":mid,"result":{"rateLimits": rate_limits, "rateLimitsByLimitId": {"codex": rate_limits}}})
    else:
        reply({"jsonrpc":"2.0","id":mid,"error":{"code":-32601,"message":"unknown method"}})
PY

# Malformed responder: replies to init but returns garbage to id=2.
MALFORMED="$TMP/malformed.py"
cat > "$MALFORMED" <<'PY'
import json, sys
while True:
    line = sys.stdin.readline()
    if not line: break
    try: msg = json.loads(line)
    except: continue
    mid = msg.get("id")
    method = msg.get("method")
    if method == "initialize":
        sys.stdout.write(json.dumps({"jsonrpc":"2.0","id":mid,"result":{}})+"\n"); sys.stdout.flush()
    else:
        # Reply with id but no `result` key — triggers exit 3 path
        sys.stdout.write(json.dumps({"jsonrpc":"2.0","id":mid,"error":{"code":-1,"message":"oops"}})+"\n"); sys.stdout.flush()
PY

############################################################################
# 1. Happy path: primary + secondary present
############################################################################

dir="$TMP/happy_bin"
_install_codex_stub "$dir" "$HAPPY_RESPONDER"

out=$(STUB_PRIMARY_USED=49 STUB_SECONDARY_USED=40 \
  PATH="$dir:$PATH" bash "$SHIM" 2>/dev/null); rc=$?

assert_exit_code "happy: exit 0" 0 "$rc"
assert_match "happy: fivehour_left=51 (100-49)" "fivehour_left=51" "$out"
assert_match "happy: weekly_left=60 (100-40)"   "weekly_left=60"   "$out"
assert_match "happy: fivehour_reset HH:MM"      "fivehour_reset=[0-9]{2}:[0-9]{2}" "$out"
assert_match "happy: weekly_reset HH:MM on D Mon" "weekly_reset=[0-9]{2}:[0-9]{2} on [0-9]+ [A-Za-z]+" "$out"

############################################################################
# 2. usedPercent edge cases (0, 100)
############################################################################

out=$(STUB_PRIMARY_USED=0 STUB_SECONDARY_USED=100 \
  PATH="$dir:$PATH" bash "$SHIM" 2>/dev/null); rc=$?
assert_exit_code "edge: exit 0" 0 "$rc"
assert_match "edge: 0 used → 100 left"   "fivehour_left=100" "$out"
assert_match "edge: 100 used → 0 left"   "weekly_left=0"     "$out"

############################################################################
# 3. Only primary present (no secondary)
############################################################################

out=$(STUB_INCLUDE_SECONDARY=0 STUB_PRIMARY_USED=25 \
  PATH="$dir:$PATH" bash "$SHIM" 2>/dev/null); rc=$?
assert_exit_code "no-secondary: exit 0" 0 "$rc"
assert_match "no-secondary: still emits fivehour_left" "fivehour_left=75" "$out"
if echo "$out" | grep -q '^weekly_'; then
  _fail "no-secondary: omits weekly_*" "got: $(echo "$out" | grep '^weekly_')"
else
  _pass "no-secondary: omits weekly_*"
fi

############################################################################
# 4. codex binary missing → exit 2
############################################################################

dir_empty="$TMP/empty_bin"
mkdir -p "$dir_empty"
# Force PATH to ONLY contain the empty stub dir + sysbins WITHOUT real codex.
# Important: strip any path entries that include 'codex' or homebrew dirs.
out=$(PATH="$dir_empty:/usr/bin:/bin:/usr/sbin:/sbin" \
  CODEX_USAGE_BIN="" \
  bash "$SHIM" 2>/dev/null); rc=$?
assert_exit_code "missing binary: exit 2" 2 "$rc"

############################################################################
# 5. app-server subcommand absent (older codex)
############################################################################

dir_old="$TMP/old_bin"
mkdir -p "$dir_old"
# Stub `codex` that exits 64 on `app-server --help` (subcommand unrecognized).
cat > "$dir_old/codex" <<'EOF'
#!/usr/bin/env bash
case "$*" in
  *--help*) exit 64 ;;
  *) exit 64 ;;
esac
EOF
chmod +x "$dir_old/codex"

out=$(PATH="$dir_old:/usr/bin:/bin:/usr/sbin:/sbin" \
  bash "$SHIM" 2>/dev/null); rc=$?
assert_exit_code "old codex (no app-server): exit 2" 2 "$rc"

############################################################################
# 6. Malformed response (initialize ok, rateLimits returns no result key)
############################################################################

dir_mal="$TMP/mal_bin"
_install_codex_stub "$dir_mal" "$MALFORMED"

out=$(PATH="$dir_mal:$PATH" bash "$SHIM" 2>/dev/null); rc=$?
# When the second RPC has no `result`, fetch-codex-rpc.py returns rc=3
# (categorized as RPC-error not parse-error, since we didn't actually parse).
assert_exit_code "malformed (no result): exit 3" 3 "$rc"

############################################################################
# 7. Result has wrong shape (rateLimits is a string) → exit 4
############################################################################

WRONGSHAPE="$TMP/wrongshape.py"
cat > "$WRONGSHAPE" <<'PY'
import json, sys
while True:
    line = sys.stdin.readline()
    if not line: break
    try: msg = json.loads(line)
    except: continue
    mid = msg.get("id"); method = msg.get("method")
    if method == "initialize":
        sys.stdout.write(json.dumps({"jsonrpc":"2.0","id":mid,"result":{}})+"\n"); sys.stdout.flush()
    else:
        sys.stdout.write(json.dumps({"jsonrpc":"2.0","id":mid,"result":{"rateLimits":"oops"}})+"\n"); sys.stdout.flush()
PY

dir_ws="$TMP/ws_bin"
_install_codex_stub "$dir_ws" "$WRONGSHAPE"
out=$(PATH="$dir_ws:$PATH" bash "$SHIM" 2>/dev/null); rc=$?
assert_exit_code "wrong shape: exit 4" 4 "$rc"

############################################################################
# 8. Notifications interleaved with replies — ensure read_until filters by id
############################################################################

NOISY="$TMP/noisy.py"
cat > "$NOISY" <<'PY'
import json, sys, os
INCLUDE_SECONDARY = True
PRIMARY_USED = int(os.environ.get("STUB_PRIMARY_USED", "12"))

def emit(obj):
    sys.stdout.write(json.dumps(obj)+"\n"); sys.stdout.flush()

# Pre-emit a notification BEFORE any request (server-push)
emit({"jsonrpc":"2.0","method":"remoteControl/status/changed","params":{"status":"idle"}})

while True:
    line = sys.stdin.readline()
    if not line: break
    try: msg = json.loads(line)
    except: continue
    mid = msg.get("id"); method = msg.get("method")
    # Sprinkle notifications between request+reply
    emit({"jsonrpc":"2.0","method":"account/updated","params":{}})
    if method == "initialize":
        emit({"jsonrpc":"2.0","id":mid,"result":{}})
    elif method == "account/rateLimits/read":
        rate_limits = {
            "limitId":"codex","limitName":None,
            "primary":{"usedPercent":PRIMARY_USED,"windowDurationMins":300,"resetsAt":1778391999},
            "secondary":{"usedPercent":33,"windowDurationMins":10080,"resetsAt":1778642642},
            "credits":{"hasCredits":False,"unlimited":False,"balance":"0"},
            "planType":"plus","rateLimitReachedType":None,
        }
        emit({"jsonrpc":"2.0","id":mid,"result":{"rateLimits":rate_limits}})
    emit({"jsonrpc":"2.0","method":"some/notification","params":{}})
PY

dir_noisy="$TMP/noisy_bin"
_install_codex_stub "$dir_noisy" "$NOISY"
out=$(STUB_PRIMARY_USED=12 PATH="$dir_noisy:$PATH" bash "$SHIM" 2>/dev/null); rc=$?
assert_exit_code "noisy: exit 0 despite notifications" 0 "$rc"
assert_match "noisy: still extracts fivehour_left=88" "fivehour_left=88" "$out"

############################################################################
# 9. UM_FETCH_RAW_OUT side-channel writes raw result to disk
############################################################################

raw_out="$TMP/codex-raw.json"
PATH="$dir:$PATH" UM_FETCH_RAW_OUT="$raw_out" \
  STUB_PRIMARY_USED=49 STUB_SECONDARY_USED=40 \
  bash "$SHIM" >/dev/null 2>&1
if [ -s "$raw_out" ] && grep -q "rateLimits" "$raw_out"; then
  _pass "raw side-channel: wrote result to disk"
else
  _fail "raw side-channel: no result written" "$(ls -la "$raw_out" 2>&1; cat "$raw_out" 2>&1)"
fi

_summary
