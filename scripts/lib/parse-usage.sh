#!/usr/bin/env bash
# Pure parsers for Claude /usage and Codex /status TUI output. Stateless —
# read input on stdin or as $1, emit a flat key=value block on stdout.
#
# Why pure: lets us unit-test against fixtures without spinning up tmux.

# parse_claude_usage — input: full /usage panel text. Output: key=value lines.
# Keys: session_pct, session_reset, week_all_pct, week_all_reset,
#       week_sonnet_pct, week_sonnet_reset
# Missing fields are simply omitted; consumers must tolerate absence.
parse_claude_usage() {
  local input
  if [ -n "${1:-}" ]; then
    input="$1"
  else
    input="$(cat)"
  fi

  # Each "Current ..." section is followed by a percent bar then a "% used"
  # line then a "Resets ..." line. We walk sections by literal name (using
  # awk's index() for substring match — passing regex with parens through
  # an awk -v variable does not escape correctly across awk implementations).
  _emit_section() {
    local section_label="$1" prefix="$2"
    local pct reset
    pct=$(printf '%s\n' "$input" \
      | awk -v label="$section_label" '
          index($0, label) > 0 { found=1; next }
          found && /% used/ {
            for (i=1; i<=NF; i++) {
              if ($i ~ /^[0-9]+%$/) { gsub("%","",$i); print $i; exit }
            }
            exit
          }
        ')
    reset=$(printf '%s\n' "$input" \
      | awk -v label="$section_label" '
          index($0, label) > 0 { found=1; next }
          found && /Resets/ {
            sub(/^[[:space:]]+/, "")
            print
            exit
          }
        ')
    [ -n "$pct" ] && printf '%s_pct=%s\n' "$prefix" "$pct"
    [ -n "$reset" ] && printf '%s_reset=%s\n' "$prefix" "$reset"
  }

  _emit_section "Current session" "session"
  _emit_section "Current week (all models)" "week_all"
  _emit_section "Current week (Sonnet only)" "week_sonnet"
  return 0
}

# parse_codex_status — input: full /status panel text from Codex. Output:
# key=value lines.
# Keys: fivehour_left, fivehour_reset, weekly_left, weekly_reset
parse_codex_status() {
  local input
  if [ -n "${1:-}" ]; then
    input="$1"
  else
    input="$(cat)"
  fi

  # Codex format example:
  #   5h limit:     [██████████████████░░] 89% left (resets 06:54)
  #   Weekly limit: [█████████████░░░░░░░] 65% left (resets 20:29 on 5 May)
  _extract() {
    local label="$1" prefix="$2"
    # Codex wraps the status panel in box-drawing chars (│), so the line may
    # start with "│  5h limit:" — match the label anywhere on the line, not
    # just at the start.
    local line
    line=$(printf '%s\n' "$input" | grep -E "${label}:" | head -1)
    [ -z "$line" ] && return 0
    local pct reset
    pct=$(printf '%s\n' "$line" | grep -oE '[0-9]+% left' | head -1 | grep -oE '[0-9]+')
    reset=$(printf '%s\n' "$line" | grep -oE 'resets [^)]+' | head -1 | sed 's/^resets //')
    [ -n "$pct" ] && printf '%s_left=%s\n' "$prefix" "$pct"
    [ -n "$reset" ] && printf '%s_reset=%s\n' "$prefix" "$reset"
  }

  _extract "5h limit" "fivehour"
  _extract "Weekly limit" "weekly"
  return 0
}

# CLI entry: ./parse-usage.sh claude < panel.txt   →  emits key=value
#            ./parse-usage.sh codex  < panel.txt   →  emits key=value
if [ "${BASH_SOURCE[0]}" = "${0}" ]; then
  case "${1:-}" in
    claude) parse_claude_usage ;;
    codex)  parse_codex_status ;;
    *) echo "usage: $0 {claude|codex} < panel.txt" >&2; exit 64 ;;
  esac
fi
