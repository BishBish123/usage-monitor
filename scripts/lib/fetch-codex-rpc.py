#!/usr/bin/env python3
"""Fast-path codex usage fetcher.

Spawns `codex app-server --listen stdio://`, performs the mandatory
JSON-RPC `initialize` handshake, then calls `account/rateLimits/read`,
prints key=value lines that match `parse_codex_status` output exactly.

Exit codes (consumed by usage-cache.sh):
  0  success — kv printed on stdout
  2  preconditions absent (codex binary missing, or `app-server` subcommand
     missing — older codex). Caller should fall through to TUI.
  3  RPC error — no response within timeout, server died, etc. Fallback.
  4  unparseable response (initialize ok, rateLimits returned but malformed).
     Fallback.

Stdout: key=value only. Stderr: brief diagnostics.

Stdlib only — no pip.
"""

from __future__ import annotations

import json
import os
import queue
import shutil
import subprocess
import sys
import threading
import time

RPC_TIMEOUT = 10.0  # per-RPC, generous; total wall budget ~3s typical
KILL_GRACE = 2.0


def err(msg: str) -> None:
    sys.stderr.write(f"fetch-codex-rpc: {msg}\n")


def find_codex() -> str | None:
    # Allow override (mostly for tests)
    override = os.environ.get("CODEX_USAGE_BIN")
    if override:
        return override if shutil.which(override) or os.path.exists(override) else None
    return shutil.which("codex")


def fmt_5h_reset(epoch: int | None) -> str | None:
    """Local HH:MM (matches codex TUI primary)."""
    if not epoch:
        return None
    try:
        return time.strftime("%H:%M", time.localtime(int(epoch)))
    except (ValueError, OSError):
        return None


def fmt_weekly_reset(epoch: int | None) -> str | None:
    """Local "HH:MM on D Mon" (matches codex TUI secondary)."""
    if not epoch:
        return None
    try:
        # %-d is GNU/BSD; falls back to %d (zero-padded) on platforms without
        # the dash modifier. The codex TUI uses single-digit day, so prefer %-d.
        return time.strftime("%H:%M on %-d %b", time.localtime(int(epoch)))
    except (ValueError, OSError):
        return None


def used_to_left(used_pct) -> int | None:
    if used_pct is None:
        return None
    try:
        return max(0, min(100, 100 - int(round(float(used_pct)))))
    except (TypeError, ValueError):
        return None


def main() -> int:
    binary = find_codex()
    if not binary:
        err("codex binary not in PATH (or CODEX_USAGE_BIN points nowhere)")
        return 2

    # Quick capability check: `codex app-server --help` exits 0 when the
    # subcommand exists. Cheap (~80ms cold). If it errors, this is an older
    # codex without app-server — fall back to the TUI scrape.
    # Bound by a hard timeout because a network-mounted home or an unhealthy
    # codex install can stall the probe for tens of seconds; we'd rather fall
    # through to the TUI than hang the entire hook fire.
    try:
        probe = subprocess.run(
            [binary, "app-server", "--help"],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            timeout=5.0,
        )
    except (subprocess.TimeoutExpired, OSError) as exc:
        err(f"`codex app-server --help` probe failed/timed out: {exc}")
        return 2
    if probe.returncode != 0:
        err("`codex app-server` subcommand not available (codex too old?)")
        return 2

    try:
        p = subprocess.Popen(
            [binary, "app-server", "--listen", "stdio://"],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
        )
    except OSError as exc:
        err(f"failed to launch app-server: {exc}")
        return 3

    # Drain stdout on a background thread into a queue. Mixing select() with
    # the buffered readline() on subprocess.PIPE is fragile: select fires on
    # the kernel fd while readline reads from Python's internal buffer, so
    # cached lines never wake select up. A reader thread + Queue.get(timeout)
    # is the boring portable fix and only needs stdlib.
    line_q: "queue.Queue[bytes | None]" = queue.Queue()

    def _drain():
        try:
            assert p.stdout is not None
            for raw in p.stdout:
                line_q.put(raw)
        except (OSError, ValueError):
            pass
        finally:
            line_q.put(None)  # sentinel: EOF

    reader = threading.Thread(target=_drain, daemon=True)
    reader.start()

    def send(msg: dict) -> None:
        if p.stdin is None:
            raise RuntimeError("stdin closed")
        p.stdin.write((json.dumps(msg) + "\n").encode())
        p.stdin.flush()

    def read_until(target_id: int, timeout: float = RPC_TIMEOUT):
        # The server emits unsolicited notifications between request and reply
        # — we filter on `id`, dropping anything else. Per-line waits on the
        # queue rather than the file object so a buffered prefetched line
        # doesn't strand us.
        deadline = time.time() + timeout
        while True:
            remaining = deadline - time.time()
            if remaining <= 0:
                return None
            try:
                line = line_q.get(timeout=remaining)
            except queue.Empty:
                return None
            if line is None:
                return None  # EOF
            try:
                msg = json.loads(line)
            except json.JSONDecodeError:
                continue
            if msg.get("id") == target_id:
                return msg

    rc = 0
    try:
        send({
            "jsonrpc": "2.0",
            "id": 1,
            "method": "initialize",
            "params": {"clientInfo": {"name": "usage-monitor-fast", "version": "0.1.0"}},
        })
        if read_until(1) is None:
            err("initialize handshake produced no response")
            rc = 3
        else:
            send({
                "jsonrpc": "2.0",
                "id": 2,
                "method": "account/rateLimits/read",
                "params": None,
            })
            res = read_until(2)
            if res is None or "result" not in res:
                err("account/rateLimits/read failed or returned no result")
                rc = 3
            else:
                rc = emit_kv(res["result"])
    except (BrokenPipeError, RuntimeError) as exc:
        err(f"RPC channel error: {exc}")
        rc = 3
    finally:
        try:
            if p.stdin and not p.stdin.closed:
                p.stdin.close()
        except OSError:
            pass
        try:
            p.wait(timeout=KILL_GRACE)
        except subprocess.TimeoutExpired:
            p.kill()
            try:
                p.wait(timeout=KILL_GRACE)
            except subprocess.TimeoutExpired:
                pass

    return rc


def emit_kv(result: dict) -> int:
    """Print kv lines to stdout. Returns 0 on success, 4 on parse failure."""
    if not isinstance(result, dict):
        err(f"result is not an object (got {type(result).__name__})")
        return 4

    rl = result.get("rateLimits")
    if not isinstance(rl, dict):
        # Could also be in rateLimitsByLimitId.codex per discovery report; try
        # that as a fallback. Enterprise/edu plans may legitimately have null
        # buckets — emit nothing in that case but still exit 0; the caller
        # treats no-pct as "unknown" which is the right behavior.
        by_id = result.get("rateLimitsByLimitId") or {}
        if isinstance(by_id, dict) and "codex" in by_id and isinstance(by_id["codex"], dict):
            rl = by_id["codex"]
        else:
            err("no rateLimits object in result")
            return 4

    primary = rl.get("primary") if isinstance(rl, dict) else None
    secondary = rl.get("secondary") if isinstance(rl, dict) else None

    emitted_any = False

    if isinstance(primary, dict):
        used = primary.get("usedPercent")
        left = used_to_left(used)
        if left is not None:
            print(f"fivehour_left={left}")
            emitted_any = True
        reset = fmt_5h_reset(primary.get("resetsAt"))
        if reset:
            print(f"fivehour_reset={reset}")
            emitted_any = True

    if isinstance(secondary, dict):
        used = secondary.get("usedPercent")
        left = used_to_left(used)
        if left is not None:
            print(f"weekly_left={left}")
            emitted_any = True
        reset = fmt_weekly_reset(secondary.get("resetsAt"))
        if reset:
            print(f"weekly_reset={reset}")
            emitted_any = True

    # If both buckets were null we emitted nothing. That's a valid response on
    # enterprise plans — surface as success so the cache JSON shows
    # "fields":{} and the decision logic returns "unknown".
    if not emitted_any:
        # Side-channel: if asked to dump raw, do it so the caller can save it.
        # No-op otherwise. We still exit 0 because nothing was actually wrong.
        pass

    raw_path = os.environ.get("UM_FETCH_RAW_OUT")
    if raw_path:
        try:
            with open(raw_path, "w", encoding="utf-8") as fh:
                json.dump(result, fh)
        except OSError:
            pass

    return 0


if __name__ == "__main__":
    sys.exit(main())
