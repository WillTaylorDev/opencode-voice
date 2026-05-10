#!/usr/bin/env bash
# Inner script: runs inside the new Terminal window.
# Drops directly into the opencode TUI with the prompt as the first message.
# The TUI does the actual work — no separate `opencode run` headless phase.
#
# Args: $1 = prompt text, $2 = working directory
# Env:  OPENCODE_BIN, OPENCODE_MODEL (optional)

set -uo pipefail

PROMPT="${1:-}"
WORKDIR="${2:-$HOME}"
OPENCODE_BIN="${OPENCODE_BIN:-$HOME/.opencode/bin/opencode}"
OPENCODE_MODEL="${OPENCODE_MODEL:-}"

cd "$WORKDIR" || { echo "could not cd to $WORKDIR"; sleep 5; exit 1; }

# Brief header before the TUI takes over the screen. Visible only for ~1s.
clear
printf '\033[1;36m╭─ voice-prompt ─────────────────────────────────────╮\033[0m\n'
printf '\033[1;36m│\033[0m \033[1mprompt:\033[0m %s\n' "$PROMPT"
printf '\033[1;36m╰────────────────────────────────────────────────────╯\033[0m\n'

if [[ -z "$PROMPT" ]]; then
  echo "no prompt provided. dropping into TUI..."
  sleep 1
  exec "$OPENCODE_BIN"
fi

# TUI mode with the prompt pre-submitted. opencode's `--prompt` flag injects
# the prompt as the first user message and starts processing it inside the TUI.
OC_ARGS=()
[[ -n "$OPENCODE_MODEL" ]] && OC_ARGS+=(--model "$OPENCODE_MODEL")
OC_ARGS+=(--prompt "$PROMPT")

# Replace this shell with the TUI. When you exit (Ctrl+C / Ctrl+D), the tab closes.
exec "$OPENCODE_BIN" "${OC_ARGS[@]}"
