---
name: check-claude-usage
description: Query Claude Code's own usage limits (5h window + weekly) by driving the interactive TUI in a detached tmux session. Use when starting or in the middle of long-running tasks (multiple subagent dispatches, sequential reviews, large refactors) to know how much budget remains before the 5h window resets. Also use after any subagent failure to confirm whether the failure was a usage limit. Returns the rendered /usage panel as plain text.
---

# check-claude-usage

There is no programmatic `/status` for Claude Code from a non-TTY shell — slash commands only work inside the interactive TUI. This skill works around that by spawning `claude` in a detached tmux session, dismissing any blocking startup prompts (workspace trust, update banner), sending `/usage`, waiting for the panel to render, capturing the pane, and tearing the session down.

## When to use

- Before kicking off a task that will dispatch ≥3 subagents or run for ≥30 min
- Every ~30 min during such a task as a checkpoint
- Immediately after any subagent dies with a "limit reached" message — to confirm and to read the reset time

If you've installed the full `usage-monitor` plugin, the `SessionStart` and `PreToolUse(Agent)` hooks already invoke this script for you and surface the results in your context — you may not need to call it manually at all.

## How to invoke

Run the script directly via Bash:

```bash
${CLAUDE_PLUGIN_ROOT}/skills/check-claude-usage/scripts/check.sh
```

Output is the rendered `/usage` panel — typically three sections:

- **Current session**: the rolling 5-hour window. The percent here is what you watch when sequencing long tasks.
- **Current week (all models)**: the weekly cap.
- **Current week (Sonnet only)**: separate Sonnet bucket.

Each section reports a `Resets <time> (<tz>)` line you can use to schedule a wakeup if you decide to pause.

## Reading the output

Parsing helpers ship with the plugin. Prefer them over re-rolling your own awk:

```bash
output=$(${CLAUDE_PLUGIN_ROOT}/skills/check-claude-usage/scripts/check.sh)
eval "$(echo "$output" | ${CLAUDE_PLUGIN_ROOT}/scripts/lib/parse-usage.sh claude)"
echo "5h-window used: ${session_pct}% — ${session_reset}"
```

If you must inline-grep, the canary is `% used` after each `Current ...` section header. The reset string is human-formatted (e.g. `Resets 7am (America/Toronto)`). Convert to UTC before comparing against `date +%s` if you need to compute a wake delay.

## Decision rules (also encoded in `scripts/lib/decide-action.sh`)

| 5h % used | Action |
|---|---|
| < 85% | proceed normally |
| 85–93% | finish the in-flight subagent, then checkpoint with the user before dispatching another |
| > 93% | pause: do not dispatch more subagents; record reset time; ScheduleWakeup just past the reset; resume on wake |

Weekly limits are slower to refill and bumping into them is rare for sub-day work; treat >90% weekly as the same hard pause condition as >93% session.

Override thresholds with env: `USAGE_MONITOR_CLAUDE_WARN_PCT`, `USAGE_MONITOR_CLAUDE_PAUSE_PCT`.

## Edge cases the script handles

- **Workspace trust prompt** (first invocation in a directory): sends `1` + Enter to accept.
- **Update available banner**: sends `2` + Enter to skip.
- **TUI takes 5–10 s to come up**: ready timeout defaults to 25 s, tunable via `CLAUDE_USAGE_READY_TIMEOUT`.
- **`/usage` panel slow to render under load**: panel timeout 15 s, tunable via `CLAUDE_USAGE_PANEL_TIMEOUT`.

## Failure modes

| Exit code | Meaning |
|---|---|
| 1 | tmux missing OR `claude` binary not in PATH OR could not spawn the session |
| 2 | TUI did not become ready within timeout — likely an unrecognized prompt; rerun with `CLAUDE_USAGE_READY_TIMEOUT=60` and capture stderr to see the last pane snapshot |
| 3 | `/usage` did not render — possible if the user is unauthenticated or the slash command was renamed; check stderr |

If the script hangs longer than ~45 s, kill the parent — the trap will tear the tmux session down.

## What NOT to do

- Don't run this in a tight loop. The TUI startup is several seconds; the plugin's `usage-cache.sh` wrapper already enforces a 60 s TTL.
- Don't parse the percent bar (`█▌` characters) — read the explicit `% used` numeric.
- Don't rely on the script's exit code alone. Always inspect stdout for the actual numbers.
