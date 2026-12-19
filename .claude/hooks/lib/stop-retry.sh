#!/usr/bin/env bash
#
# stop-retry.sh — retry cap for the kit's Stop gates (stop-gate.sh, test-first-gate.sh)
#
# Usage (after INPUT is set and json-parse.sh is sourced):
#
#   source "$HOOK_LIB/stop-retry.sh"
#   stop_block stop-gate "$ROOT" "$SID" "$MESSAGE"    # never returns
#
# A Stop hook's exit 2 sends Claude back to work. When Claude can't fix what the
# gate reports — a broken toolchain, a test it has no way to make pass — it is
# sent back with the same message until Claude Code's own cap (8 continuations in
# a row, CLAUDE_CODE_STOP_HOOK_BLOCK_CAP) ends the turn without a word about why.
#
# stop_block counts, per hook and session, how many times in a row the same
# block has been repeated while Claude Code was already continuing because of a
# Stop hook (the payload's stop_hook_active). The first stop of a turn always
# blocks and starts the count at 1; a different message — something was fixed,
# or broke — starts it again. Once the same block has been sent
# CCK_STOP_RETRY_CAP times (default 3; 0 = no cap), this gate stops blocking it:
# the user is told once, through systemMessage, that the gate stopped blocking
# and nothing it reported is verified, and the block goes into
# tasks/handoff-<session>.md (tasks/handoff.md without a session id). Repeats
# after that pass quietly. The other Stop gate still decides for itself, and the
# next turn's first stop blocks again — giving up lasts one turn.
#
# Whether Claude Code keeps stop_hook_active true after Claude calls a tool is
# not documented; if it does, Claude working between the blocks still counts.
#
# Count state: .hook-state/stop-retries.tsv
# (hook<TAB>session<TAB>signature<TAB>count<TAB>epoch; pruned by session-start.sh).
# Anything wrong with it reads as "no count", which blocks: the cap can only
# ever let a stop through on a state it could read and write.

# stop_block HOOK ROOT SESSION MESSAGE — print MESSAGE to stderr and exit 2, or
# give up (exit 0) when the cap is reached.
stop_block() {
  local hook="$1" root="$2" sid="${3:--}" msg="$4"
  local cap="${CCK_STOP_RETRY_CAP:-3}"
  case "$cap" in ''|*[!0-9]*) cap=3 ;; esac

  local active state sig count=1 tab=$'\t'
  active=$(parse_json_field "stop_hook_active" 2>/dev/null) || active=""
  state="$root/.hook-state/stop-retries.tsv"
  # The project root is in the message (state paths); a signature without it
  # stays the same for the same block wherever the project lives.
  sig=$(printf '%s' "${msg//"$root"/.}" | cksum | tr -d ' \t')

  if [ "$cap" != 0 ] && [ "$active" = "true" ] && [ -f "$state" ]; then
    local h s g c _
    while IFS="$tab" read -r h s g c _; do
      if [ "$h" = "$hook" ] && [ "$s" = "$sid" ] && [ "$g" = "$sig" ]; then
        case "$c" in ''|*[!0-9]*) ;; *) count=$((c + 1)) ;; esac
      fi
    done <"$state" 2>/dev/null
  fi

  if [ "$cap" != 0 ] && [ "$count" -gt "$cap" ] && _stop_retry_record "$state" "$hook" "$sid" "$sig" "$count"; then
    # Say it once per block; later repeats of the same block pass quietly.
    [ "$count" = $((cap + 1)) ] && _stop_retry_give_up "$hook" "$root" "$sid" "$cap" "$msg"
    exit 0
  fi
  _stop_retry_record "$state" "$hook" "$sid" "$sig" "$count" || true
  printf '%s\n' "$msg" >&2
  if [ "$cap" != 0 ] && [ "$count" -gt 1 ]; then
    echo "(Same block $count of $cap in a row. If you can't fix this, stop and tell the user what is failing and why, rather than retrying.)" >&2
  fi
  exit 2
}

# Replace this hook+session's line; keep everyone else's. Fails (1) when the state
# can't be written — the caller then blocks instead of giving up.
_stop_retry_record() {
  local state="$1" hook="$2" sid="$3" sig="$4" count="$5" dir tmp tab=$'\t'
  dir=$(dirname "$state")
  mkdir -p "$dir" 2>/dev/null || return 1
  [ -f "$dir/.gitignore" ] || printf '*\n!.gitignore\n' >"$dir/.gitignore" 2>/dev/null || true
  tmp="$state.$$.tmp"
  {
    if [ -f "$state" ]; then
      local h s g c e
      while IFS="$tab" read -r h s g c e; do
        [ -n "$h" ] || continue
        [ "$h" = "$hook" ] && [ "$s" = "$sid" ] && continue
        printf '%s\t%s\t%s\t%s\t%s\n' "$h" "$s" "$g" "$c" "${e:-0}"
      done <"$state"
    fi
    printf '%s\t%s\t%s\t%s\t%s\n' "$hook" "$sid" "$sig" "$count" "$(date +%s)"
  } >"$tmp" 2>/dev/null && mv -f "$tmp" "$state" 2>/dev/null && return 0
  rm -f "$tmp" 2>/dev/null
  return 1
}

_stop_retry_give_up() {
  local hook="$1" root="$2" sid="$3" cap="$4" msg="$5" note now handoff
  note="$hook stopped blocking after the same block $cap times in a row — what it reports is NOT passed or verified: ${msg%%$'\n'*}"
  printf '{"systemMessage": "%s"}\n' "$(json_str "$note")"
  now=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  handoff="$root/tasks/handoff-${sid}.md"
  [ "$sid" = "-" ] && handoff="$root/tasks/handoff.md"
  if mkdir -p "$root/tasks" 2>/dev/null; then
    {
      echo ""
      echo "## $hook stopped blocking — $now"
      echo ""
      echo "The same block was sent $cap times in a row and Claude could not clear it,"
      echo "so the stop was let through (CCK_STOP_RETRY_CAP). Nothing it reported is"
      echo "verified. Start here:"
      echo ""
      printf '%s\n' "$msg" | sed 's/^/    /'
    } >>"$handoff" 2>/dev/null || true
  fi
}
