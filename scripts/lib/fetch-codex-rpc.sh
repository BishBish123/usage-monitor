#!/usr/bin/env bash
# Thin shim around fetch-codex-rpc.py so the call sites in usage-cache.sh stay
# uniform (`bash $plugin_root/scripts/lib/fetch-{claude,codex}-{...}.sh`).
# Also lets us short-circuit on python3 missing without paying Python startup.
#
# Exit codes mirror fetch-codex-rpc.py: 0 ok, 2 preconditions, 3 RPC error,
# 4 unparseable response.

set -u

if ! command -v python3 >/dev/null 2>&1; then
  echo "fetch-codex-rpc: python3 not in PATH" >&2
  exit 2
fi

_FCR_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
exec python3 "$_FCR_DIR/fetch-codex-rpc.py" "$@"
