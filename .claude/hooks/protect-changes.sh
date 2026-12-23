#!/usr/bin/env bash
#
# protect-changes.sh — PreToolUse hook
#
# Blocks edits to architectural files (dependency manifests, migrations,
# auth/security paths) and to Claude Code's own hooks and settings files and
# the kit's gate config without explicit approval. Enforces CLAUDE.md
# "Protected Changes (Approval Required)" rule deterministically — prompt
# alone is not enough because the agent can decide to proceed silently.
#
# Distinct from protect-files.sh (which blocks secret-bearing files like
# .env and private keys). This hook is about *architectural* protection.
#
# Bypass: set CLAUDE_APPROVED=1 in the environment for the duration of the
# session, or pass it explicitly to the hook subshell. Reasoning behind the
# approval must be recorded in tasks/decisions.md (ADR template).
#
# Project exemptions: .claude/protect-changes.allow lists globs (one per line,
# relative to the project root, `#` comments) for paths this project doesn't
# want blocked — say docs pages under security/. A path that matches one is let
# through, except the gate config below: the allow file itself, hooks and
# settings never are. The allow file sits under that config, so only the user
# edits it. Documentation (*.md, *.mdx) under auth/security paths isn't blocked
# in the first place.
#
# Build configs (tsconfig, next.config, tailwind.config, Dockerfile, …) only
# hard-block when CCK_PROTECT_BUILD_CONFIGS=1 (set by the strict profile). In
# the standard profile they emit a non-blocking heads-up instead, since they are
# edited routinely. Dependency manifests, migrations, auth logic, and CI
# workflows always block regardless of profile.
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

case "$TOOL_NAME" in
  Edit|Write|NotebookEdit) ;;
  *) exit 0 ;;
esac

FILE_PATH=$(parse_json_field "file_path")
[ -z "$FILE_PATH" ] && FILE_PATH=$(parse_json_field "notebook_path")
[ -z "$FILE_PATH" ] && exit 0

# Escape hatch
if [ "${CLAUDE_APPROVED:-0}" = "1" ]; then
  exit 0
fi

BASENAME=$(basename -- "$FILE_PATH")
# Normalise the path for prefix matching (strip leading ./ and leading slash for comparison)
NORM=$(echo "$FILE_PATH" | sed 's|^\./||')

BLOCKED=false
REASON=""

# Claude Code's own config and the kit's gate config: hook scripts, settings
# files (project and ~/.claude), the MCP allowlist, commands.json and the
# recorded gate state in .hook-state/ (*.json, *.jsonl, *.tsv, quality-gate-*;
# the handoff and journal .md files stay editable), and this hook's own allow file.
# Editing any of them can switch off
# every other gate — unregister or rewrite a hook, set CLAUDE_APPROVED=1 in the
# settings env, allow any MCP server, point a check at `true`, fake a pass.
# Claude Code prompts for writes under .claude/ in default mode (until the user
# allows .claude edits for the session); in auto mode its classifier decides and
# in bypassPermissions it allows them. This blocks Edit/Write in every mode.
#
# The path is matched lowercased, with \ read as /, // and /./ collapsed and
# .. resolved; when its directory exists, the physical path (symlinks
# resolved) is matched too.
config_path() {
  case "$1" in
    .claude/hooks/*|*/.claude/hooks/*|.claude/settings*.json|*/.claude/settings*.json) return 0 ;;
    .claude/mcp-allowlist.txt|*/.claude/mcp-allowlist.txt|.claude/commands.json|*/.claude/commands.json) return 0 ;;
    .claude/protect-changes.allow|*/.claude/protect-changes.allow) return 0 ;;
    .hook-state/*.json|*/.hook-state/*.json|.hook-state/*.jsonl|*/.hook-state/*.jsonl|.hook-state/*.tsv|*/.hook-state/*.tsv|.hook-state/quality-gate-*|*/.hook-state/quality-gate-*) return 0 ;;
  esac
  return 1
}
lexical_path() {
  printf '%s' "$1" | tr '\\' '/' | tr '[:upper:]' '[:lower:]' | sed -E '
    s#^[[:space:]]+##; s#[[:space:]]+$##
    s#/+#/#g
    :dot
    s#/\./#/#g
    t dot
    s#^\./##
    :up
    s#(^|/)[^/]+/\.\./#\1#
    t up'
}
CONFIG_EDIT=false
if config_path "$(lexical_path "$FILE_PATH")"; then
  CONFIG_EDIT=true
else
  CFG_DIR=$(dirname -- "$FILE_PATH")
  # A relative path is relative to the session's cwd, not the hook's.
  case "$CFG_DIR" in
    /*) ;;
    *) SESSION_CWD=$(parse_json_field "cwd"); [ -n "$SESSION_CWD" ] && CFG_DIR="$SESSION_CWD/$CFG_DIR" ;;
  esac
  if PHYS_DIR=$(cd -P -- "$CFG_DIR" 2>/dev/null && pwd -P); then
    config_path "$(lexical_path "$PHYS_DIR/$(basename -- "$FILE_PATH")")" && CONFIG_EDIT=true
  fi
fi
if [ "$CONFIG_EDIT" = true ]; then
  BLOCKED=true
  REASON="Claude Code hook/settings file or the kit's gate config — editing it can switch off the kit's gates"
fi

# Dependency manifests — adding/removing dependencies is a protected change
if [ "$BLOCKED" = false ]; then
case "$BASENAME" in
  package.json|pyproject.toml|requirements.txt|requirements-*.txt|Pipfile|Gemfile|Cargo.toml|go.mod|composer.json|build.gradle|build.gradle.kts|pom.xml|*.csproj|*.fsproj|*.vbproj|Directory.Packages.props|packages.lock.json|packages.config)
    BLOCKED=true
    REASON="dependency manifest — new dependencies require explicit approval (CLAUDE.md → Protected Changes)"
    ;;
esac
fi

# Migrations & schema files
if [ "$BLOCKED" = false ]; then
  case "$NORM" in
    */migrations/*|migrations/*|*/migrate/*|migrate/*|*/schema.sql|schema.sql|*/schema.prisma|schema.prisma)
      BLOCKED=true
      REASON="database migration/schema — confirm rollback plan and production impact"
      ;;
  esac
fi

# Auth / security paths. Presentational components under */components/* are UI,
# not auth logic — skip them so login forms / auth widgets don't trip the gate
# on every edit (CLA-48). Backend auth logic (src/auth/, lib/auth/, middleware)
# still blocks.
if [ "$BLOCKED" = false ]; then
  case "$NORM" in
    */components/*) ;; # presentational — not an auth-logic change
    *.md|*.mdx) ;;     # documentation — a threat-model page isn't auth logic
    */auth/*|auth/*|*/security/*|security/*|*/permissions/*|permissions/*|*/middleware/auth*|*/lib/auth/*)
      BLOCKED=true
      REASON="auth/security path — verify threat model and add tests before editing"
      ;;
  esac
fi

# Build system / core architecture configs (basename match). Blocking these is
# opt-in: the strict profile sets CCK_PROTECT_BUILD_CONFIGS=1, but in the standard
# profile they are edited routinely, so we advise without blocking (CLA-48).
if [ "$BLOCKED" = false ]; then
  case "$BASENAME" in
    Dockerfile|docker-compose.yml|docker-compose.yaml|Makefile|tsconfig.json|tsconfig.*.json|vite.config.ts|vite.config.js|next.config.js|next.config.mjs|next.config.ts|webpack.config.js|rollup.config.js|tailwind.config.js|tailwind.config.ts|Directory.Build.props|Directory.Build.targets|global.json|*.sln|*.slnx|nuget.config|NuGet.Config)
      if [ "${CCK_PROTECT_BUILD_CONFIGS:-0}" = "1" ]; then
        BLOCKED=true
        REASON="build config — core architecture change, requires plan and approval"
      else
        emit_context PreToolUse "protect-changes: heads-up — '$FILE_PATH' is a build config. Treat structural changes (toolchain, build target, module system) as a Protected Change per CLAUDE.md. Set CCK_PROTECT_BUILD_CONFIGS=1 (strict profile) to enforce a hard stop."
      fi
      ;;
  esac
fi

# CI workflows (path match — basename alone won't catch e.g. ci.yml under .github/workflows/)
if [ "$BLOCKED" = false ]; then
  case "$NORM" in
    .github/workflows/*.yml|.github/workflows/*.yaml|*/.github/workflows/*.yml|*/.github/workflows/*.yaml)
      BLOCKED=true
      REASON="CI workflow — pipeline change, requires plan and approval"
      ;;
  esac
fi

# Project exemptions (.claude/protect-changes.allow). Never for the gate config.
# Globs are matched against the path relative to the project root, as bash
# `case` patterns: `*` also crosses `/`.
if [ "$BLOCKED" = true ] && [ "$CONFIG_EDIT" = false ] && [ -f "$ROOT/.claude/protect-changes.allow" ]; then
  REL="$FILE_PATH"
  case "$REL" in
    /*) ;;
    *) SESSION_CWD=$(parse_json_field "cwd"); REL="${SESSION_CWD:-$PWD}/$REL" ;;
  esac
  REL=$(printf '%s' "$REL" | sed -E 's#/+#/#g; :d
    s#/\./#/#g
    t d
    s#^\./##
    :u
    s#(^|/)[^/]+/\.\./#\1#
    t u')
  ROOT_N="$ROOT"
  while [ "${ROOT_N%/}" != "$ROOT_N" ]; do ROOT_N="${ROOT_N%/}"; done
  case "$REL" in
    "$ROOT_N"/*) REL="${REL#"$ROOT_N"/}" ;;
    *) REL="" ;;  # outside the project (or unresolvable): no exemption applies
  esac
  if [ -n "$REL" ]; then
    while IFS= read -r glob || [ -n "$glob" ]; do
      glob="${glob%%#*}"
      glob="${glob#"${glob%%[![:space:]]*}"}"
      glob="${glob%"${glob##*[![:space:]]}"}"
      [ -n "$glob" ] || continue
      # shellcheck disable=SC2254  # the glob is the pattern
      case "$REL" in
        $glob) exit 0 ;;
      esac
    done <"$ROOT/.claude/protect-changes.allow"
  fi
fi

if [ "$BLOCKED" = true ]; then
  bump_counter "$ROOT/.hook-state/hook-firings.json" "protect-changes"
  if [ "$CONFIG_EDIT" = true ]; then
    cat <<EOF >&2
BLOCKED by protect-changes.sh: $FILE_PATH
Reason: $REASON

To proceed, the user either makes the edit themselves, or restarts the
session with CLAUDE_APPROVED=1 (e.g. CLAUDE_APPROVED=1 claude). Claude can't
set it: the settings env is one of the files this blocks. Show the user the
exact change you want and why.
EOF
    exit 2
  fi
  cat <<EOF >&2
BLOCKED by protect-changes.sh: $FILE_PATH
Reason: $REASON

To proceed:
  1. Stop and present 2+ approaches with tradeoffs (per CLAUDE.md → Protected Changes)
  2. Record the decision in tasks/decisions.md using the ADR template
  3. Re-run with CLAUDE_APPROVED=1 in the environment

If this path should never need approval in this project (docs, say), the user
can list a glob for it in .claude/protect-changes.allow (see hooks.md). Don't
write that file yourself, by any means: suggest the line to the user.
EOF
  exit 2
fi

exit 0
