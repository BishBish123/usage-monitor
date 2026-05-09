---
description: Show current Claude + Codex usage state (refreshing if cache stale)
allowed-tools: Bash
---

Run the plugin's status helper. Cache is refreshed if older than 60 seconds; otherwise the cached read is instant.

!`bash "${CLAUDE_PLUGIN_ROOT}/scripts/lib/usage-cache.sh" get-state claude | python3 -c "import sys,json; d=json.load(sys.stdin); print('CLAUDE:', d.get('summary','?'))"`
!`bash "${CLAUDE_PLUGIN_ROOT}/scripts/lib/usage-cache.sh" get-state codex | python3 -c "import sys,json; d=json.load(sys.stdin); print('CODEX:', d.get('summary','?'))"`

Report the two summary lines back to the user. If either says "check failed" or "never checked", offer to run a manual refresh via:

`bash "${CLAUDE_PLUGIN_ROOT}/scripts/lib/usage-cache.sh" refresh-claude`
`bash "${CLAUDE_PLUGIN_ROOT}/scripts/lib/usage-cache.sh" refresh-codex`
