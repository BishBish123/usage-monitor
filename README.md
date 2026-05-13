# claude-usage-monitor

A Claude Code plugin that **automatically** monitors your Claude Code and Codex usage limits during long sessions, warns you when you're getting close, and **blocks subagent dispatches** before you blow past the cap.

The plugin's internal name is `usage-monitor` (slash commands appear as `/usage-monitor:status`); the GitHub repo is `claude-usage-monitor` for clarity.

## What problem this solves

Claude Code and Codex both have rolling 5-hour and weekly usage caps. When a long task — multiple subagent dispatches, sequential reviews, large refactors — starts approaching those limits, the typical failure mode is:

1. You forget to check `/usage`.
2. A subagent hits the cap mid-run.
3. Work is half-done, context is poisoned, you have no idea when the window resets.

This plugin makes Claude check its own budget without being asked, and **forces a pause** when usage crosses the danger threshold.

## How it works

Three Claude Code hooks do the heavy lifting:

| Hook | Fires | What it does |
|---|---|---|
| `SessionStart` | session opens | Runs both Claude `/usage` and Codex `/status` in parallel. **Silent on the ok-state common case** (since v0.2.2). Injects a status block when any vendor is in warn or pause band. |
| `PreToolUse` | before `Agent`, `Task`, `Bash` calls | Per-tool vendor routing (v0.2.2): `Agent`/`Task` → claude; `Bash` whose first word is `claude`/`codex` → that vendor; everything else passes through. If the resolved vendor is in pause, **blocks the call** with a `ScheduleWakeup` directive and writes a wake-marker file. Cache refresh if stale. |
| `UserPromptSubmit` | every user turn | Reads cached state. Pause-band throttled to 5 min (v0.2.2 — was every-message before); warn-band still 15 min. Wake-marker hits inject regardless of throttle. |

Under the hood, each "refresh" goes through a layered fallback chain — fastest first, slowest as last resort:

**Codex** (three tiers):
1. **JSONL tail** (~10–60 ms) — reads the most recent `rate_limits` line from `~/.codex/sessions/YYYY/MM/DD/rollout-*.jsonl`, which Codex writes on every assistant turn. No subprocess spawn, no auth, no network.
2. **JSON-RPC** (~400 ms) — spawns `codex app-server --listen stdio://` and calls `account/rateLimits/read`.
3. **TUI scrape** (~12–20 s) — last resort: drives the real `codex` TUI in tmux and screen-scrapes `/status`.

**Claude** (two tiers):
1. **HTTP fast-path** (~250 ms) — reads the OAuth token from the macOS keychain and hits `https://api.anthropic.com/api/oauth/usage` directly. Distinct exit codes for HTTP 401/429/empty-buckets so the cache layer can react appropriately.
2. **TUI scrape** (~12–20 s) — last resort.

Per-vendor refresh is wrapped in an atomic `mkdir`-based stampede lock, so N concurrent SessionStart hooks (multi-terminal resume) collapse to one upstream call. Cache TTL defaults to 60 s. On HTTP 429 with no usable cache, the cache layer writes a synthetic `rate-limited` entry rather than retrying the (same-endpoint) TUI.

**Pause-and-continue (v0.2.2):** When a tool dispatch gets blocked on pause, the hook writes `$state_dir/wake-<vendor>.until` containing the reset epoch. Every subsequent hook fire (cheap — one stat + numeric compare per file) checks whether any wake marker's reset window has passed. When it does, the corresponding cache is force-invalidated, the marker is removed, and a "vendor X reset — you can retry" notice is folded into the next inject. This makes the auto-resume work even when Claude doesn't obey the `ScheduleWakeup` directive (e.g., for one-shot subagents without the discipline).

## What gets installed

```
usage-monitor/
├── .claude-plugin/plugin.json
├── skills/
│   ├── check-claude-usage/    # SKILL.md + scripts/check.sh — driveable skill
│   └── check-codex-usage/     # SKILL.md + scripts/check.sh
├── hooks/hooks.json           # Wires the three hook scripts
├── scripts/
│   ├── hook-session-start.sh
│   ├── hook-pre-tool.sh          # per-tool vendor gating + wake-marker write
│   ├── hook-user-prompt.sh
│   └── lib/
│       ├── common.sh             # state dir, json helpers, rotating debug log
│       ├── parse-usage.sh        # pure parsers for both TUI panel formats
│       ├── decide-action.sh      # threshold logic → ok / warn / pause
│       ├── usage-cache.sh        # cache + per-vendor refresh stampede lock
│       ├── fetch-claude-http.sh  # tier-1 claude: keychain → /api/oauth/usage
│       ├── fetch-codex-jsonl.sh  # tier-1 codex: tail rollout-*.jsonl
│       ├── fetch-codex-rpc.sh    # tier-2 codex: shim around the python RPC
│       └── fetch-codex-rpc.py    # tier-2 codex: app-server JSON-RPC client
├── commands/
│   ├── status.md              # /usage-monitor:status
│   └── refresh.md             # /usage-monitor:refresh
└── tests/
    ├── unit/                  # 187 tests across 8 files, no TUI, <5s
    ├── integration/           # 76 tests across 5 files, hooks + real TUI
    └── run-all.sh
```

## Requirements

- `claude` (Claude Code CLI) — required
- `codex` (Codex CLI) — required for the Codex check
- `python3` — required (drives the codex JSON-RPC fast-path and JSON encoding)
- `jq` — recommended (used by the cache layer; required by some test paths)
- `curl` — required for the Claude HTTP fast-path (preinstalled on macOS/most Linux)
- `tmux` — only required for the slow-path TUI fallback (`brew install tmux` / `apt install tmux`)

The plugin works on macOS today. The Claude fast-path reads OAuth credentials from the macOS keychain; on Linux it falls back to the TUI scrape until a `~/.claude/.credentials.json` reader is added.

## Install

### Recommended: via plugin marketplace

In any Claude Code session, run:

```
/plugin marketplace add BishBish123/claude-usage-monitor
/plugin install usage-monitor
```

That's it. Hooks, skills, and slash commands become active immediately — no settings.json edits required, no restart needed.

To update later: `/plugin update usage-monitor`. To remove: `/plugin uninstall usage-monitor`.

### Try without installing (per-session)

If you just want to evaluate it without committing to a permanent install, clone the repo and pass `--plugin-dir` once:

```bash
git clone https://github.com/BishBish123/claude-usage-monitor ~/projects/claude-usage-monitor
claude --plugin-dir ~/projects/claude-usage-monitor
```

The plugin loads for that session only — no changes to `~/.claude/settings.json`.

### Hand-edit settings.json (legacy / advanced)

Only needed if you want a permanent install but cannot use `/plugin install`:

```bash
git clone https://github.com/BishBish123/claude-usage-monitor ~/projects/claude-usage-monitor
```

Then add to your `~/.claude/settings.json`:

```json
{
  "plugins": {
    "usage-monitor": {
      "path": "/Users/<you>/projects/claude-usage-monitor"
    }
  }
}
```

Restart Claude Code (or run `/plugin reload`).

## Use

After install, the plugin runs automatically. You don't need to do anything.

The first signal you'll see is at session start — Claude's context will receive a one-line summary like:

```
usage-monitor
- claude: 33% used (ok); Resets 12:50am (America/Toronto)
- codex: 24% left (warn); 23:33
Both vendors within safe budget.
```

If you ever want to check on demand:

```
/usage-monitor:status         # cached read (instant)
/usage-monitor:refresh        # force re-check (~10-20s)
```

You can also invoke the bare skills directly:

```
Use the check-claude-usage skill
Use the check-codex-usage skill
```

## Vendor selection (claude-only / codex-only / both)

By default the plugin monitors both Claude and Codex. If you only use one, the other's noise is filtered out two ways:

1. **Auto-detect** (codex side, default on): if your newest `~/.codex/sessions/*/rollout-*.jsonl` is more than 6 hours old, codex is treated as "inactive" — its decision doesn't contribute to the combined state, and its summary is omitted from the injected status line. The moment you start using codex again (a fresh rollout appears), it's back in the rotation.
2. **Explicit override**: set `USAGE_MONITOR_VENDORS=claude` (or `=codex`) to hard-disable a vendor regardless of activity.

This means a claude-only user gets clean injections like `usage-monitor (ok): claude: 32% used (ok); Resets 9am`, no `codex: 0% left (pause)` in sight, and PreToolUse(Agent) won't be blocked by codex's quota — only claude's.

## Decision rules

| Vendor | Metric | warn band | pause band |
|---|---|---|---|
| Claude | `% used` (session) | 85 ≤ x < 93 | x ≥ 93 |
| Codex | `% left` (5h) | 7 < x ≤ 15 | x ≤ 7 |

Override defaults via env vars (set in your shell profile or `.claude/settings.json`):

| Env var | Default |
|---|---|
| `USAGE_MONITOR_CLAUDE_WARN_PCT` | `85` |
| `USAGE_MONITOR_CLAUDE_PAUSE_PCT` | `93` |
| `USAGE_MONITOR_CODEX_WARN_LEFT` | `15` |
| `USAGE_MONITOR_CODEX_PAUSE_LEFT` | `7` |
| `USAGE_MONITOR_CACHE_TTL` | `60` (seconds) |
| `USAGE_MONITOR_PROMPT_THROTTLE` | `900` (warn-band UserPromptSubmit throttle in seconds; 15 min) |
| `USAGE_MONITOR_PAUSE_THROTTLE` | `300` (pause-band UserPromptSubmit throttle in seconds; 5 min) |
| `USAGE_MONITOR_SESSION_START_TIMEOUT` | `30` (cap on parallel refresh wait) |
| `USAGE_MONITOR_PRE_AGENT_TIMEOUT` | `25` |
| `USAGE_MONITOR_STATE_DIR` | `~/.claude/usage-monitor-state` |
| `USAGE_MONITOR_DEBUG` | `0` (set `1` to log to `<state-dir>/debug.log`) |
| `USAGE_MONITOR_DEBUG_LOG_MAX_BYTES` | `1048576` (1 MiB rotation threshold) |
| `USAGE_MONITOR_DISABLE_FAST` | `0` (set `1` to skip HTTP/RPC/JSONL paths and force the slow TUI scrape) |
| `USAGE_MONITOR_FAST_TIMEOUT` | `5` (seconds; curl `--max-time` for the claude HTTP path) |
| `USAGE_MONITOR_RATELIMIT_STALE_SECONDS` | `600` (after a 429, keep the existing cache up to this age before writing a synthetic entry) |
| `USAGE_MONITOR_REFRESH_LOCK_WAIT` | `30` (per-vendor stampede lock — max wait for a sibling refresh) |
| `USAGE_MONITOR_REFRESH_LOCK_STALE` | `60` (lock dirs older than this are stolen — assumes holder died) |
| `USAGE_MONITOR_CODEX_JSONL_MAX_STALE` | `600` (max age in seconds of the newest rollout-*.jsonl before falling through to RPC) |
| `USAGE_MONITOR_VENDORS` | `claude,codex` (which vendors to monitor — set to `claude` if you don't use codex; set to `codex` if you only use codex via the codex CLI) |
| `USAGE_MONITOR_CODEX_INACTIVE_THRESHOLD` | `21600` (6 hours; if your newest codex `rollout-*.jsonl` is older than this, codex auto-deactivates and won't pollute the status line. Set to `0` to disable auto-detect.) |

You can also override the underlying check scripts:

| Env var | Default |
|---|---|
| `CLAUDE_USAGE_BIN` | `claude` |
| `CLAUDE_USAGE_READY_TIMEOUT` | `25` |
| `CLAUDE_USAGE_PANEL_TIMEOUT` | `15` |
| `CODEX_USAGE_BIN` | `codex` |
| `CODEX_USAGE_READY_TIMEOUT` | `25` |
| `CODEX_USAGE_STATUS_TIMEOUT` | `20` |

## What happens when you hit the pause threshold

The `PreToolUse(Agent)` hook exits with code `2` and a stderr directive. Claude Code surfaces stderr from a blocked PreToolUse to the model as a system reminder. The directive says, in summary:

> USAGE-MONITOR PAUSE: blocking subagent dispatch.
> 1. Save a checkpoint via TodoWrite.
> 2. Use ScheduleWakeup(delaySeconds=`<seconds-until-reset+60>`, ...) — pick the earliest reset.
> 3. Post one short status line to the user.
> 4. On wake, this same hook will recheck and allow the dispatch.

Claude is trained to obey blocking directives like this. Combined with the user's CLAUDE.md rules (which already say "ScheduleWakeup on hard pause"), the auto-resume loop closes itself: the next subagent attempt either succeeds (window has reset) or gets blocked again (and the wakeup is rescheduled).

## Testing

```bash
# Fast unit tests only (~1s, no external tools)
bash tests/run-all.sh unit

# All tests including hook integration (~2s)
USAGE_MONITOR_SKIP_TUI=1 bash tests/run-all.sh

# Full suite including real TUI calls (~30s, requires claude + codex installed)
bash tests/run-all.sh
```

Currently:

- **64** unit tests covering parser, decision logic, cache state machine
- **24** integration tests covering hook behavior across ok / warn / pause paths
- **7** TUI integration tests covering real `claude` + `codex` invocations

## Troubleshooting

**Hooks aren't firing:** Confirm the plugin is enabled via `/plugin list`. Hooks need to be registered through the plugin's `hooks/hooks.json`.

**SessionStart takes too long:** The two TUI checks run in parallel and are capped at 30 s total. Lower it via `USAGE_MONITOR_SESSION_START_TIMEOUT=15` if you want faster startup at the cost of less reliable initial state.

**Codex check fails with exit 3:** The `/status` panel didn't render. Most common cause is an unusually slow MCP startup. Try `CODEX_USAGE_READY_TIMEOUT=60`. Set `USAGE_MONITOR_DEBUG=1` and inspect `~/.claude/usage-monitor-state/debug.log`.

**Claude check fails with exit 2:** The TUI didn't reach a known ready state. Most likely an unrecognized startup prompt (new theme picker, etc.). Capture stderr and file an issue.

**You want to verify the auto-pause logic works without waiting to hit a real limit:** Inject a fake pause state:

```bash
cat > ~/.claude/usage-monitor-state/claude.json <<'EOF'
{"ts":9999999999,"ok":true,"raw":"sim","fields":{"session_pct":"95","session_reset":"Resets 7am"},"decision":"pause","summary":"claude: 95% used (pause)"}
EOF
```

Then ask Claude to dispatch any subagent — the hook will block.

## Prior art

The closest thing to this is [Loveforkeeps/claude-code-rate-limit-retry](https://github.com/Loveforkeeps/claude-code-rate-limit-retry), which retries after a 429. Several other plugins display usage on a statusline (canack, Harsh1210, KyleNesium) but none proactively gate subagent dispatches and none span both vendors.

## License

MIT — see `LICENSE`.
