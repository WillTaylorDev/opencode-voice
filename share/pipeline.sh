#!/usr/bin/env bash
# opencode-voice pipeline:
#   1. open a new Terminal window with "transcribing..." status
#      (so the window pops right away, not after whisper finishes)
#   2. transcribe WAV with whisper-cpp (local, free)
#   3. write transcript to a file the Terminal window is watching for
#   4. Terminal window picks up the prompt and exec's into the opencode TUI
#
# No external LLM, no API tokens. opencode handles its own auth.

set -uo pipefail

# --------------------------------------------------------------------
# config (override via env or edit here)
# --------------------------------------------------------------------
: "${WAV_FILE:=/tmp/voice-prompt.wav}"
: "${WHISPER_MODEL:=$HOME/.local/share/whisper-cpp/ggml-large-v3-turbo-q5_0.bin}"
: "${LOG_DIR:=$HOME/voice-prompts}"
: "${OPENCODE_BIN:=$HOME/.opencode/bin/opencode}"
: "${OPENCODE_DIR:=$HOME/voice-prompts}"
: "${OPENCODE_MODEL:=}"
: "${RUN_IN_TERMINAL:=$HOME/.local/share/voice-prompt/run-in-terminal.sh}"

mkdir -p "$LOG_DIR"
TS=$(date +%Y%m%d-%H%M%S)
SESSION_LOG="$LOG_DIR/$TS.log"

log() { printf '[%s] %s\n' "$(date '+%H:%M:%S')" "$*" >> "$SESSION_LOG"; }
notify() {
  local title="$1" msg="$2"
  osascript -e "display notification \"${msg//\"/\\\"}\" with title \"${title//\"/\\\"}\"" \
    >/dev/null 2>&1 || true
}
fail_in_terminal() {
  # write a fail marker the watcher will surface; also notify
  printf 'ERROR: %s' "$1" > "$PROMPT_FILE.error"
  log "ERROR: $1"
  notify "voice-prompt failed" "$1"
  exit 1
}

# --------------------------------------------------------------------
# preflight
# --------------------------------------------------------------------
[[ -f "$WAV_FILE" ]] || { log "no WAV at $WAV_FILE"; notify "voice-prompt failed" "no WAV file"; exit 1; }
[[ $(stat -f%z "$WAV_FILE") -gt 44 ]] || { log "WAV empty"; notify "voice-prompt failed" "no audio"; exit 1; }
[[ -f "$WHISPER_MODEL" ]] || { log "no whisper model"; notify "voice-prompt failed" "missing whisper model"; exit 1; }

# --------------------------------------------------------------------
# 1. open Terminal window IMMEDIATELY with a watcher
# --------------------------------------------------------------------
PROMPT_FILE=$(mktemp -t voice-prompt-msg)
LAUNCHER=$(mktemp -t voice-prompt-run)
rm -f "$PROMPT_FILE"  # mktemp creates it; we want absence-as-pending signal

# Launcher: prints status, polls for the prompt file, then exec's the inner
# script with the transcribed text. If the .error sibling appears, surfaces it.
cat > "$LAUNCHER" <<LAUNCHER_EOF
#!/usr/bin/env bash
export OPENCODE_BIN="$OPENCODE_BIN"
export OPENCODE_MODEL="$OPENCODE_MODEL"

clear
printf '\033[1;36m╭─ voice-prompt ─────────────────────────────────────╮\033[0m\n'
printf '\033[1;36m│\033[0m %s\n' "\$(date '+%Y-%m-%d %H:%M:%S')"
printf '\033[1;36m│\033[0m \033[1;33m🎙 transcribing...\033[0m\n'
printf '\033[1;36m╰────────────────────────────────────────────────────╯\033[0m\n\n'

# Spinner while we wait for the prompt file (or an error file)
SPINNER='⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏'
i=0
WAITED=0
while [[ ! -f "$PROMPT_FILE" && ! -f "$PROMPT_FILE.error" ]]; do
  printf '\r%s whisper running... %.1fs ' "\${SPINNER:\$i:1}" "\$(echo "scale=1; \$WAITED/10" | bc 2>/dev/null || echo "\$WAITED")"
  sleep 0.1
  i=\$(( (i + 1) % \${#SPINNER} ))
  WAITED=\$((WAITED + 1))
  if [[ \$WAITED -gt 600 ]]; then
    printf '\n\033[1;31mwhisper timed out (60s)\033[0m\n'
    sleep 3
    rm -f "$LAUNCHER"
    exit 1
  fi
done
printf '\r                                          \r'

# Did we get an error?
if [[ -f "$PROMPT_FILE.error" ]]; then
  ERR=\$(cat "$PROMPT_FILE.error")
  rm -f "$PROMPT_FILE.error" "$LAUNCHER"
  printf '\033[1;31m%s\033[0m\n\nPress any key to close.\n' "\$ERR"
  read -n 1 -s
  exit 1
fi

# Got the prompt — exec the runner. It clears state and starts opencode.
PROMPT=\$(cat "$PROMPT_FILE")
rm -f "$PROMPT_FILE" "$LAUNCHER"
exec "$RUN_IN_TERMINAL" "\$PROMPT" "$OPENCODE_DIR"
LAUNCHER_EOF
chmod +x "$LAUNCHER"

# Open the Terminal window NOW, before whisper runs.
log "opening Terminal window (watcher mode)"
osascript <<APPLESCRIPT 2>>"$SESSION_LOG"
tell application "Terminal"
  activate
  do script ""
  delay 0.2
  do script "clear; exec $LAUNCHER" in front window
end tell
APPLESCRIPT

# --------------------------------------------------------------------
# 2. transcribe (the Terminal window is now showing "transcribing...")
# --------------------------------------------------------------------
log "transcribing $WAV_FILE"
RAW=$(whisper-cli -m "$WHISPER_MODEL" -f "$WAV_FILE" -np -nt 2>>"$SESSION_LOG") || {
  fail_in_terminal "whisper-cli failed (see $SESSION_LOG)"
}

# strip whisper bracket annotations like [BLANK_AUDIO], (music), and collapse whitespace
RAW=$(printf '%s' "$RAW" | sed -E 's/\[[^]]*\]//g; s/\([^)]*\)//g' | tr -s ' \n\t' ' ' | sed 's/^ //; s/ $//')
log "transcript: $RAW"

if [[ -z "$RAW" ]]; then
  fail_in_terminal "no speech detected"
fi

# --------------------------------------------------------------------
# 3. drop the prompt file — Terminal watcher picks it up and runs opencode
# --------------------------------------------------------------------
# Atomic write: write to a temp file, then rename. Avoids the watcher seeing
# a half-written file.
printf '%s' "$RAW" > "$PROMPT_FILE.tmp"
mv "$PROMPT_FILE.tmp" "$PROMPT_FILE"

log "prompt delivered to Terminal watcher"
