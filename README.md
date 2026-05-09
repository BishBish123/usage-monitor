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
| `SessionStart` | session opens | Runs both Claude `/usage` and Codex `/status` in parallel, injects a status line into the session context |
| `PreToolUse(Agent)` | before every subagent dispatch | Reads the cached state (refresh if >60s old). If Claude is `>93% used` or Codex is `≤7% left`, **blocks the dispatch** with a directive telling Claude to `ScheduleWakeup` until the reset |
| `UserPromptSubmit` | every user turn | Throttled (15 min). Injects a status line if either vendor is in `warn` or `pause` band. Always re-injects on `pause` (ignores throttle) |

The actual `/usage` and `/status` panels live behind interactive TUIs that can't be queried from a non-TTY shell. The plugin works around this by spawning each tool in a detached `tmux` session, dismissing any blocking prompts, sending the slash command, and capturing the rendered pane. Cached results have a 60 s TTL so we don't spin up tmux more than once per minute.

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
│   ├── hook-pre-agent.sh
│   ├── hook-user-prompt.sh
│   └── lib/
│       ├── common.sh          # state dir, json helpers
│       ├── parse-usage.sh     # pure parsers for both panel formats
│       ├── decide-action.sh   # threshold logic → ok / warn / pause
│       └── usage-cache.sh     # cached refresh wrapper
├── commands/
│   ├── status.md              # /usage-monitor:status
│   └── refresh.md             # /usage-monitor:refresh
└── tests/
    ├── unit/                  # 64 tests, no TUI, <2s
    ├── integration/           # 31 tests, hooks + real TUI
    └── run-all.sh
```

## Requirements

- `tmux` (`brew install tmux` / `apt install tmux`)
- `claude` (Claude Code CLI) for the Claude check
- `codex` (Codex CLI) for the Codex check
- `python3` (preferred) or basic POSIX tools for JSON output construction
- `jq` is used opportunistically; the plugin falls back to grep/sed if absent

## Install

### Manual install (current)

Clone the repo to a location of your choice:

```bash
git clone https://github.com/BishBish123/claude-usage-monitor ~/projects/usage-monitor
```

Then register it in your `~/.claude/settings.json` under `plugins`:

```json
{
  "plugins": {
    "usage-monitor": {
      "path": "/Users/<you>/projects/usage-monitor"
    }
  }
}
```

Restart Claude Code (or run `/plugin reload`) and the hooks/skills/commands become active.

### Via plugin marketplace (planned)

A `marketplace.json` manifest will be added in a future release so users can install via:

```
/plugin marketplace add BishBish123/claude-usage-monitor
/plugin install usage-monitor
```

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
| `USAGE_MONITOR_PROMPT_THROTTLE` | `900` (15 min, for UserPromptSubmit) |
| `USAGE_MONITOR_SESSION_START_TIMEOUT` | `30` (cap on parallel refresh wait) |
| `USAGE_MONITOR_PRE_AGENT_TIMEOUT` | `25` |
| `USAGE_MONITOR_STATE_DIR` | `~/.claude/usage-monitor-state` |
| `USAGE_MONITOR_DEBUG` | `0` (set `1` to log to `<state-dir>/debug.log`) |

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
