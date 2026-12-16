#!/bin/bash
# Relays a hook payload (JSON on stdin) to the Roost app's unix
# socket. Claude Code runs it, and so does Grok, which also reads
# ~/.claude/settings.json. Exits 0 no matter what — a missing or stopped app
# should never break your session.
#
# It runs on every tool call, so it starts as few processes as it can: bash
# builtins only, plus nc. The terminal lookup is cached per parent process.
DIR="$HOME/.roost"
SOCKET="$DIR/roost.sock"

# Read stdin without starting `cat`.
IFS= read -r -d '' INPUT
# Drop trailing newlines and spaces, as $(cat) would.
INPUT="${INPUT%"${INPUT##*[![:space:]]}"}"

# Start the app in the background when a Claude session starts and it
# isn't running, then hand it this event once it's listening. Detached, so
# the session never waits for it.
start_app() {
  case "$INPUT" in *'"SessionStart"'*) ;; *) return ;; esac
  (
    /usr/bin/open -g -b com.frasirfan.roost || exit 0
    for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
      sleep 0.25
      printf '%s' "$INPUT" | /usr/bin/nc -U -w 1 "$SOCKET" 2>/dev/null && exit 0
    done
  ) </dev/null >/dev/null 2>&1 &
}

if [ "${INPUT: -1}" = "}" ]; then
  EXTRA=""
  # Which app this session runs in (Terminal, Cursor, VS Code…), so the
  # buttons type into the right place.
  [ -n "$__CFBundleIdentifier" ] && EXTRA="$EXTRA,\"touchbar_host\":\"$__CFBundleIdentifier\""
  # Grok sets GROK_HOOK_EVENT for its hooks: keep its sessions apart from Claude's.
  [ -n "$GROK_HOOK_EVENT" ] && EXTRA="$EXTRA,\"touchbar_agent\":\"grok\""

  # The terminal tab the session runs in. Hooks have no terminal of their
  # own: walk up to the first parent (Claude Code, Grok) that has one. The
  # answer can't change while that parent lives, so cache it by its pid.
  CACHE="$DIR/tty/$PPID"
  TTY=""
  if [ -f "$CACHE" ]; then
    read -r TTY < "$CACHE"
  else
    PID=$PPID
    for _ in 1 2 3 4 5; do
      read -r NEXT T < <(/bin/ps -o ppid=,tty= -p "$PID" 2>/dev/null)
      case "$T" in ""|"?"|"??") ;; *) TTY=$T; break ;; esac
      [ -z "$NEXT" ] || [ "$NEXT" -le 1 ] && break
      PID=$NEXT
    done
    [ -d "$DIR/tty" ] || mkdir -p "$DIR/tty"
    printf '%s\n' "$TTY" > "$CACHE"
  fi
  [ -n "$TTY" ] && EXTRA="$EXTRA,\"touchbar_tty\":\"/dev/$TTY\""
  # The process that ran this hook (Claude Code itself), so the app notices
  # when it dies without a SessionEnd.
  EXTRA="$EXTRA,\"touchbar_pid\":\"$PPID\""
  INPUT="${INPUT%\}}$EXTRA}"
fi

# No app listening (not running, or a socket left behind): start it.
if [ ! -S "$SOCKET" ] || ! printf '%s' "$INPUT" | /usr/bin/nc -U -w 1 "$SOCKET" 2>/dev/null; then
  start_app
fi
exit 0
