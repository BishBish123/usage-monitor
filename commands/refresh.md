---
description: Force-refresh Claude + Codex usage state (drives the TUI for both, ~10-20s)
allowed-tools: Bash
---

Refresh both vendors' usage caches by driving the TUI for each. Takes ~10-20 seconds total.

!`bash "${CLAUDE_PLUGIN_ROOT}/scripts/lib/usage-cache.sh" refresh-claude && echo "claude refreshed" || echo "claude refresh FAILED"`
!`bash "${CLAUDE_PLUGIN_ROOT}/scripts/lib/usage-cache.sh" refresh-codex && echo "codex refreshed" || echo "codex refresh FAILED"`
!`bash "${CLAUDE_PLUGIN_ROOT}/scripts/lib/usage-cache.sh" get-summary claude`
!`bash "${CLAUDE_PLUGIN_ROOT}/scripts/lib/usage-cache.sh" get-summary codex`

Report the two summary lines back to the user.
