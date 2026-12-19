#!/usr/bin/env bash
#
# block-dangerous-commands.sh — PreToolUse hook
# Blocks destructive shell commands that are hard to reverse
#
# Reads tool input from stdin (JSON with tool_name and tool_input)
#

set -euo pipefail

INPUT=$(cat)
HOOK_LIB="$(cd "$(dirname "$0")/lib" 2>/dev/null && pwd || true)"
# Fail closed: a safety hook that can't load its library must block, not
# silently no-op. Empty HOOK_LIB → lib/ missing → exit 2 (CLA-47).
if [ -z "$HOOK_LIB" ] || [ ! -f "$HOOK_LIB/json-parse.sh" ]; then
  echo "BLOCKED: $(basename "$0") cannot load .claude/hooks/lib/ — refusing to run fail-open. Reinstall kit hooks (cck init --upgrade)." >&2
  exit 2
fi
source "$HOOK_LIB/json-parse.sh"
source "$HOOK_LIB/state-counter.sh"

ROOT="${CLAUDE_PROJECT_DIR:-$PWD}"

TOOL_NAME=$(parse_json_field "tool_name")

# Only check Bash tool
[ "$TOOL_NAME" != "Bash" ] && exit 0

COMMAND=$(parse_json_field "command")
[ -z "$COMMAND" ] && exit 0

BLOCKED=false
REASON=""

# Destructive file operations — catch rm -rf, rm -r -f, rm --recursive --force, etc.
# The optional (--\s+)? handles the POSIX end-of-options separator (e.g. rm -rf -- /)
RM_RECURSIVE='rm\s+(-[a-zA-Z]*r[a-zA-Z]*\s+(-[a-zA-Z]+\s+)*|-r\s+-f\s+|-f\s+-r\s+|--recursive\s+(-f\s+|--force\s+)?|-r\s+--force\s+)(--\s+)?'

# Absolute system directories that must never be recursively deleted. Deeper,
# project-local paths (e.g. /home/u/app/node_modules, /tmp/build) stay allowed —
# only the catastrophic roots and system trees are blocked.
RM_SYS_DIRS='etc|usr|var|bin|sbin|lib|lib64|opt|boot|dev|proc|sys|root|srv|System|Library|Applications|private|Network|Volumes|cores'

# rm -rf /   or   rm -rf /*   (whole filesystem)
if grep -qE "${RM_RECURSIVE}/(\\*|[[:space:]]*($|[;&|]))" <<< "$COMMAND"; then
  BLOCKED=true
  REASON="Recursive delete on root directory"
fi

# rm -rf /etc , /usr/local , sudo rm -rf /etc/nginx — any system path
if grep -qE "${RM_RECURSIVE}/(${RM_SYS_DIRS})(/|[[:space:]]|[;&|]|$)" <<< "$COMMAND"; then
  BLOCKED=true
  REASON="Recursive delete on a system directory"
fi

# Whole home directory: ~ , ~/Documents , \$HOME , /home/<user> , /Users/<user>.
# Deeper paths (~/proj/dist, /home/u/app/node_modules) remain allowed.
if grep -qE "${RM_RECURSIVE}(~|\\\$HOME|\\\$\{HOME\})(/[^/[:space:];&|]+)?([[:space:]]|[;&|]|$)" <<< "$COMMAND"; then
  BLOCKED=true
  REASON="Recursive delete on home directory"
fi

if grep -qE "${RM_RECURSIVE}/(home|Users)(/[^/[:space:];&|]+)?([[:space:]]|[;&|]|$)" <<< "$COMMAND"; then
  BLOCKED=true
  REASON="Recursive delete on home directory"
fi

if grep -qE "${RM_RECURSIVE}\\.\s*($|[;&|])" <<< "$COMMAND"; then
  BLOCKED=true
  REASON="Recursive delete on current directory"
fi

if grep -qE "${RM_RECURSIVE}\\*" <<< "$COMMAND"; then
  BLOCKED=true
  REASON="Recursive delete with wildcard"
fi

# --no-preserve-root exists only to defeat rm's built-in root guard
if grep -qE -- '--no-preserve-root' <<< "$COMMAND"; then
  BLOCKED=true
  REASON="rm --no-preserve-root bypasses root protection"
fi

# Git history destruction and commands that discard uncommitted work.
#
# These checks read UNQ. When the command starts with one that only carries
# text (git commit, gh pr/issue create|comment|edit|review, echo, printf, grep,
# rg), UNQ is the command with quoted text emptied, so a commit message or
# echo that only mentions a command (git commit -m "stop using git restore")
# isn't mistaken for running it. Anything else (bash -c "…", eval, ssh host
# "…") is read as is. A double-quoted string holding $( or a backtick is kept:
# the shell runs that. The scanner follows quotes across lines and escapes.
strip_inert_quotes() {
  awk -v q="'" 'BEGIN { RS = "\001"; ORS = "" } {
    s = $0; out = ""; st = 0; buf = ""; n = length(s)
    for (i = 1; i <= n; i++) {
      c = substr(s, i, 1)
      if (st == 0) {
        if (c == "\\") { out = out c substr(s, i + 1, 1); i++; continue }
        if (c == q) { st = 1; continue }
        if (c == "\"") { st = 2; buf = ""; continue }
        out = out c
      } else if (st == 1) {
        if (c == q) { st = 0; out = out q q }
      } else {
        if (c == "\\") { buf = buf c substr(s, i + 1, 1); i++; continue }
        if (c == "\"") {
          st = 0
          if (index(buf, "$(") || index(buf, "`")) out = out "\"" buf "\""
          else out = out "\"\""
          continue
        }
        buf = buf c
      }
    }
    if (st == 2) out = out "\"" buf
    print out
  }' <<< "$1"
}
TEXT_ONLY='^[[:space:]]*(git[[:space:]]+([^;&|]*[[:space:]])?commit|gh[[:space:]]+(pr|issue)[[:space:]]+(create|comment|edit|review)|echo|printf|grep|rg)([[:space:]]|$)'
if grep -qE "$TEXT_ONLY" <<< "$COMMAND"; then
  UNQ=$(strip_inert_quotes "$COMMAND")
else
  UNQ="$COMMAND"
fi
# GIT matches git as a word plus any global options before the subcommand
# (git -C dir, git -c k=v, git -p, git --no-pager, git --work-tree dir), so
# they can't hide it.
GIT='(^|[^[:alnum:]_.-])git(\s+(-C|-c)\s+[^[:space:];&|]+|\s+-[pP]|\s+--(git-dir|work-tree|namespace)\s+[^[:space:];&|]+|\s+--[a-z-]+(=[^[:space:];&|]+)?)*\s+'
# End of a word: whitespace, a separator, a redirect, a closing ) or backtick,
# or the end of the command.
EOW='([[:space:];&|<>)`]|$)'

if grep -qE "${GIT}reset\s+([^;&|]*\s)?[\"']?--hard" <<< "$UNQ"; then
  BLOCKED=true
  REASON="git reset --hard discards all uncommitted changes"
fi

if grep -qE "${GIT}clean\s+(-[a-zA-Z]*f[a-zA-Z]*d|-[a-zA-Z]*d[a-zA-Z]*f|-[a-zA-Z]*f\s+-[a-zA-Z]*d|-[a-zA-Z]*d\s+-[a-zA-Z]*f)" <<< "$UNQ"; then
  BLOCKED=true
  REASON="git clean -fd permanently deletes untracked files"
fi

# git checkout / git switch that throw away working-tree changes: a pathspec
# after --, the whole tree (.), or force (-f, -qf, --force, --discard-changes).
# Switching branches (git checkout main, git checkout -b x) stays allowed: git
# itself refuses a switch that would lose work.
# Conflict resolution (--ours / --theirs) is skipped, segment by segment.
while IFS= read -r SEG; do
  [ -z "$SEG" ] && continue
  grep -qE "\s(--ours|--theirs)${EOW}" <<< "$SEG" && continue
  if grep -qE "(checkout|switch)\s+([^;&|]*\s)?(--|-[a-zA-Z]*f[a-zA-Z]*|--force|--discard-changes|\.|\./[^[:space:];&|]*)${EOW}" <<< "$SEG"; then
    BLOCKED=true
    REASON="git checkout -- <path> / git checkout . / a forced checkout discards uncommitted changes"
  fi
done <<< "$(grep -oE "${GIT}(checkout|switch)${EOW}[^;&|]*" <<< "$UNQ" || true)"

# git checkout <path> without -- (git checkout src/app.ts, git checkout HEAD x):
# a regex can't tell a path from a branch, so look at the disk. An argument
# that names an existing file or directory, a glob or a :/ pathspec is a path.
# Creating a branch (-b, -B, --orphan) and conflict resolution (--ours,
# --theirs) are skipped; redirects and a trailing # comment aren't arguments.
# Known limit: a branch named like an existing file is treated as a path, and
# the path resolves from the session's cwd (not after cd, not git -C <dir>).
CWD=$(parse_json_field "cwd")
{ [ -n "$CWD" ] && [ -d "$CWD" ]; } || CWD="$PWD"
while IFS= read -r CHECKOUT; do
  [ -z "$CHECKOUT" ] && continue
  if grep -qE "\s(-[a-zA-Z]*[bB]|--orphan|--ours|--theirs)${EOW}" <<< "$CHECKOUT"; then
    continue
  fi
  ARGS=${CHECKOUT#*checkout}
  ARGS=${ARGS%%[<>\)\`]*}
  ARGS=${ARGS%%[[:space:]]#*}
  set -f
  for ARG in $ARGS; do
    ARG=${ARG#[\"\']}
    ARG=${ARG%[\"\']}
    case "$ARG" in
      -*|'') continue ;;
      :*|*'*'*|*'?'*) IS_PATH=true ;;
      /*) [ -e "$ARG" ] && IS_PATH=true || IS_PATH=false ;;
      *) [ -e "$CWD/$ARG" ] && IS_PATH=true || IS_PATH=false ;;
    esac
    if [ "$IS_PATH" = true ]; then
      BLOCKED=true
      REASON="git checkout $ARG overwrites that path with the committed version, discarding uncommitted changes (if $ARG is a branch, use git switch $ARG)"
      break
    fi
  done
  set +f
done <<< "$(grep -oE "${GIT}checkout${EOW}[^;&|]*" <<< "$UNQ" | sed -E 's/^[^g]*git/git/' || true)"

# git restore overwrites working-tree files unless it only unstages
# (--staged/-S without --worktree/-W). Judge each restore on its own arguments.
while IFS= read -r RESTORE; do
  [ -z "$RESTORE" ] && continue
  if grep -qE "\s(--staged|-[a-zA-Z]*S[a-zA-Z]*)${EOW}" <<< "$RESTORE" \
    && ! grep -qE "\s(--worktree|-[a-zA-Z]*W[a-zA-Z]*)${EOW}" <<< "$RESTORE"; then
    continue
  fi
  BLOCKED=true
  REASON="git restore discards uncommitted changes (git restore --staged only unstages and is allowed)"
done <<< "$(grep -oE "${GIT}restore${EOW}[^;&|]*" <<< "$UNQ" || true)"

if grep -qE "${GIT}stash\s+(drop|clear)${EOW}" <<< "$UNQ"; then
  BLOCKED=true
  REASON="git stash drop/clear deletes stashed work"
fi

# Merging a pull request is outward-facing and the user's call: gh pr merge
# (with or without -R owner/repo) and a PUT to the REST merge endpoint via gh api.
GH_REPO='(\s+(-R|--repo)\s+[^[:space:];&|]+)?'
if grep -qE "(^|[^[:alnum:]_.-])gh${GH_REPO}\s+pr${GH_REPO}\s+merge${EOW}" <<< "$UNQ" \
  || { grep -qE "(^|[^[:alnum:]_.-])gh\s+api\s[^;&|]*pulls/[0-9]+/merge" <<< "$UNQ" \
       && grep -qE "(^|[^[:alnum:]_.-])gh\s+api\s[^;&|]*(-X|--method)[[:space:]=]*[\"']?PUT" <<< "$UNQ"; }; then
  BLOCKED=true
  REASON="gh pr merge merges a pull request — leave merging to the user"
fi

# Database destruction
if grep -qiE 'DROP\s+(TABLE|DATABASE|SCHEMA)\b' <<< "$COMMAND"; then
  BLOCKED=true
  REASON="SQL DROP statement — destructive database operation"
fi

if grep -qiE 'TRUNCATE\s+TABLE\b' <<< "$COMMAND"; then
  BLOCKED=true
  REASON="SQL TRUNCATE — deletes all rows permanently"
fi

# Docker destruction
if grep -qE 'docker\s+system\s+prune\s+-a' <<< "$COMMAND"; then
  BLOCKED=true
  REASON="Docker system prune -a removes all unused images and containers"
fi

# chmod/chown -R on the filesystem root or a system directory. Recursive perms
# on app/home paths (/srv/app, /var/www, /home/u/app) stay allowed — those are
# routine for deploys and were false-positives under the old `.*\s+/` matcher.
if grep -qE '(chmod|chown)\s+-R\s+([^;&|]*\s)?/((etc|usr|bin|sbin|lib|lib64|boot|dev|proc|sys|root|System|Library)(/|[[:space:]]|[;&|]|$)|[[:space:]]*($|[;&|]))' <<< "$COMMAND"; then
  BLOCKED=true
  REASON="Recursive permission change on a system directory"
fi

if [ "$BLOCKED" = true ]; then
  bump_counter "$ROOT/.hook-state/hook-firings.json" "block-dangerous-commands"
  # stderr: on exit 2 Claude Code shows only stderr to the model.
  {
    echo "BLOCKED: $REASON"
    echo ""
    echo "Command: $COMMAND"
    echo ""
    echo "This command is potentially destructive and hard to reverse, and this"
    echo "hook has no bypass. If it is really needed, ask the user to run it"
    echo "themselves. If the command only mentions it in text read from a heredoc"
    echo "(a commit message), write the text to a file and pass it with -F."
  } >&2
  exit 2
fi

exit 0
