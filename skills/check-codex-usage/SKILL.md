---
name: check-codex-usage
description: Query Codex's own usage limits (5h window + weekly) by driving the interactive TUI in a detached tmux session. Use whenever you're about to dispatch a codex-rescue subagent during a long task, or right after one dies with a "limit reached" message. The codex-rescue subagent itself does not surface usage state — this skill is the only programmatic way to read it. Returns the rendered /status panel as plain text.
---

# check-codex-usage

Slash commands like `/status` are TUI-only in Codex; `codex exec` treats them as literal prompt text. This skill spawns `codex` under tmux, dismisses any update or trust prompts, waits for the input prompt row to appear (the only reliable signal that codex has finished MCP boot and is accepting keystrokes), sends `/status` followed by `C-m`, waits for the panel to render, captures the pane, and tears down.

## When to use

- Before dispatching a `codex:codex-rescue` subagent for a task that will do meaningful review work (multi-file repo, full ultrareview pass)
- After any codex-rescue agent returns with text containing `You've hit your limit · resets <time>` — to confirm and time the wake
- Once between every 2 codex-rescue dispatches as a routine checkpoint

If you've installed the full `usage-monitor` plugin, the hooks invoke this for you on SessionStart and before subagent dispatches, so the manual call is rarely necessary.

## How to invoke

```bash
${CLAUDE_PLUGIN_ROOT}/skills/check-codex-usage/scripts/check.sh
```

The captured pane will include lines of the form:

```
5h limit:     [██████████████████░░] 89% left (resets 06:54)
Weekly limit: [█████████████░░░░░░░] 65% left (resets 20:29 on 5 May)
```

Note the metric is **`% left`**, not `% used` — opposite direction from Claude's `/usage`.

## Reading the output

Use the plugin's parser:

```bash
output=$(${CLAUDE_PLUGIN_ROOT}/skills/check-codex-usage/scripts/check.sh)
eval "$(echo "$output" | ${CLAUDE_PLUGIN_ROOT}/scripts/lib/parse-usage.sh codex)"
echo "codex 5h: ${fivehour_left}% left — resets ${fivehour_reset}"
```

If reset shows just a time like `06:54`, that's local-machine time today; if a date is included (`20:29 on 5 May`), use that. Convert to UTC before computing a wake delay.

## Decision rules (also encoded in `scripts/lib/decide-action.sh`)

| 5h % left | Action |
|---|---|
| > 15% | dispatch codex normally |
| 7–15% | finish current dispatch, then pause before the next; tell the user how much you have left |
| ≤ 7% | do NOT dispatch another codex-rescue until reset; ScheduleWakeup just after the reset time |

Weekly < 7% left is also a hard stop — even with budget on the 5h window, you risk getting cut off mid-review with no recovery.

Override thresholds with env: `USAGE_MONITOR_CODEX_WARN_LEFT`, `USAGE_MONITOR_CODEX_PAUSE_LEFT`.

## Edge cases the script handles

- **"Update available" prompt** on TUI start: sends `2` + Enter to skip.
- **"Trust this folder?" prompt**: sends `y` + Enter.
- **MCP boot delay** (codex initializes its app-server connection on launch): waits for the input-prompt row (`›`) — the only signal that proves codex is ready, not the model badge which appears earlier during boot. Tunable via `CODEX_USAGE_READY_TIMEOUT` (default 25 s).
- **`/status` submission**: codex requires `C-m` (carriage return) rather than `Enter` to submit a slash command — sending `Enter` alone leaves `/status` typed but unsubmitted.
- **Box-drawing characters** in the panel: the parser matches the label substring rather than anchoring at line start, so `│  5h limit:` is handled.

## Failure modes

| Exit code | Meaning |
|---|---|
| 1 | tmux missing OR `codex` binary not in PATH OR could not spawn the session |
| 2 | TUI did not become ready in `CODEX_USAGE_READY_TIMEOUT`s — probably means MCP startup is unusually slow on this machine; rerun with `CODEX_USAGE_READY_TIMEOUT=60` |
| 3 | `/status` did not render — could mean codex was renamed or you're logged out (`codex login` to fix) |

## What NOT to do

- Don't try `echo /status \| codex exec` — codex treats the slash command as a literal prompt and will think for several minutes producing irrelevant output. Only the TUI honors slash commands.
- Don't parse the bar glyphs. The numeric `% left` is stable across versions.
- Don't run more than once per 60 s. Codex MCP initialization has a real cost. The plugin's `usage-cache.sh` wrapper enforces this for you.

## When you see a limit hit in a subagent return

If a `codex:codex-rescue` agent's returned `result` field contains the text `You've hit your limit · resets <time>`, that's the canonical signal that the dispatch died from rate limiting. Run this skill anyway to confirm and to read the more accurate reset stamp from the rendered `/status` panel — the agent message is sometimes truncated or shows a coarse time bucket.
