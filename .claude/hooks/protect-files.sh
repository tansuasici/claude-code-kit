#!/usr/bin/env bash
#
# protect-files.sh — PreToolUse hook
# Blocks edits to sensitive files (secrets, credentials, lock files), and reads
# of the secret ones (.env files, credential files, private keys, Java/PKCS#12
# keystores, ~/.ssh, ~/.aws, ~/.gnupg) through Read or Grep. Lock files and
# platform configs stay readable, and so do public certificates and keys: a
# .pem/.key file or a file under ~/.ssh or ~/.aws is a secret to read only when
# it holds a private key or an AWS secret, and a .pem/.key file only when its
# content is plainly public (a certificate or a public key).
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

# Writes are checked against every pattern below; reads (Read, Grep) only
# against the secret ones.
case "$TOOL_NAME" in
  Edit|Write)   MODE=write; FILE_PATH=$(parse_json_field "file_path") ;;
  NotebookEdit) MODE=write; FILE_PATH=$(parse_json_field "notebook_path")
                [ -n "$FILE_PATH" ] || FILE_PATH=$(parse_json_field "file_path") ;;
  Read)         MODE=read;  FILE_PATH=$(parse_json_field "file_path") ;;
  Grep)         MODE=read;  FILE_PATH=$(parse_json_field "path") ;;
  *) exit 0 ;;
esac

# classify <path> — sets BLOCKED, SECRET, REASON and KIND for one path.
# Names are compared lowercased: the default macOS volume is case-insensitive,
# so .ENV is the same file as .env. Two kinds need the file itself to decide a
# read: KIND=keyfile (.pem/.key) is a secret unless its content is plainly
# public; KIND=content (a file under ~/.ssh or ~/.aws) is a secret when its
# content holds a private key or an AWS secret.
classify() {
  local lower base
  lower=$(printf '%s' "$1" | LC_ALL=C tr 'A-Z' 'a-z')
  base=$(basename -- "$lower")
  BLOCKED=false
  SECRET=false
  REASON=""
  KIND=""

  case "$base" in
    .env|.env.local|.env.production|.env.staging|.env.development)
      BLOCKED=true
      REASON="Environment file with secrets"
      SECRET=true
      KIND=env
      ;;
    .env.example|.env.template|.env.sample|.env.test|.env.dist|.env.defaults|.env.schema|.env.*.example|.env.*.sample|.env.*.template)
      ;; # Allow these — templates, they don't contain real secrets
    .env.*)
      BLOCKED=true
      REASON="Environment file with secrets"
      SECRET=true
      KIND=env
      ;;
    credentials.json|service-account.json|serviceaccountkey.json)
      BLOCKED=true
      REASON="Credential file"
      SECRET=true
      ;;
    id_rsa|id_ed25519|id_ecdsa)
      BLOCKED=true
      REASON="Private key file"
      SECRET=true
      ;;
    *.pem|*.key)
      BLOCKED=true
      REASON="Private key file"
      SECRET=true
      KIND=keyfile
      ;;
    *.p12|*.pfx)
      BLOCKED=true
      REASON="Certificate file"
      SECRET=true
      ;;
    *.jks)
      BLOCKED=true
      REASON="Java keystore file"
      SECRET=true
      ;;
    firebase-adminsdk*.json)
      BLOCKED=true
      REASON="Firebase Admin SDK credential file"
      SECRET=true
      ;;
    google-services.json)
      BLOCKED=true
      REASON="Android Google services config"
      ;;
    googleservice-info.plist)
      BLOCKED=true
      REASON="iOS Google services config"
      ;;
    package-lock.json|yarn.lock|pnpm-lock.yaml|gemfile.lock|poetry.lock|cargo.lock|composer.lock|pipfile.lock)
      BLOCKED=true
      REASON="Lock file (should be auto-generated)"
      ;;
  esac

  # Directory patterns — the path itself too, so a Grep over ~/.ssh counts.
  # ~/.gnupg holds nothing that is safe to read; ~/.ssh and ~/.aws mix secrets
  # with plain config (known_hosts, *.pub, config), so a file there that the
  # name rules above didn't already call secret is judged by content.
  case "$lower" in
    .gnupg|.gnupg/*|*/.gnupg|*/.gnupg/*|'~/.gnupg'|'~/.gnupg/'*)
      BLOCKED=true
      SECRET=true
      REASON="Sensitive config directory"
      KIND=""
      ;;
    .ssh|.ssh/*|*/.ssh|*/.ssh/*|.aws|.aws/*|*/.aws|*/.aws/*|'~/.ssh'|'~/.ssh/'*|'~/.aws'|'~/.aws/'*)
      BLOCKED=true
      if [ "$SECRET" != true ]; then
        SECRET=true
        REASON="Sensitive config directory"
        KIND=content
      fi
      ;;
  esac
}

# read_secret <path> — whether a read of a KIND=keyfile / KIND=content path
# would expose a secret. A directory (a Grep over all of it) always would; a
# path that doesn't exist has nothing to leak. Only the first MiB is looked at,
# so a huge file can't run the hook into its timeout (which fails open).
read_secret() {
  local p="$1" text
  case "$p" in
    '~') p="$HOME" ;;
    '~/'*) p="$HOME/${p#'~/'}" ;;
  esac
  [ -d "$p" ] && return 0
  [ -f "$p" ] || return 1
  # Lowercased, NULs dropped; matched in-process (a quiet grep fed by a pipe
  # breaks under pipefail).
  text=$(head -c 1048576 -- "$p" 2>/dev/null | LC_ALL=C tr -d '\000' | LC_ALL=C tr 'A-Z' 'a-z') || true
  case "$text" in *"private key"*) return 0 ;; esac
  if [ "$KIND" = keyfile ]; then
    # A secret unless plainly public: a certificate or a public key, and no
    # private key in it. A raw key (Rails master.key, DER) has neither.
    case "$text" in
      *"begin certificate"*|*"begin trusted certificate"*|*"begin public key"*|*"begin rsa public key"*|*"begin pgp public key block"*|*"begin x509 crl"*) return 1 ;;
    esac
    return 0
  fi
  case "$text" in
    *aws_secret_access_key*|*aws_session_token*|*secretaccesskey*|*sessiontoken*|*accesstoken*) return 0 ;;
  esac
  return 1
}

block() {
  bump_counter "$ROOT/.hook-state/hook-firings.json" "protect-files"
  {
    echo "BLOCKED: $REASON — $1"
    echo ""
    if [ "$MODE" = write ]; then
      echo "If you need to modify this file, ask the user to do it manually"
      echo "or get explicit approval first."
    elif [ "$KIND" = env ]; then
      echo "Reading it would put its secrets into the conversation. If you need a"
      echo "value from it, ask the user (or read the .env.example / template instead)."
    else
      echo "Reading it would put a secret into the conversation. If you need"
      echo "something from it, ask the user."
    fi
  } >&2
  exit 2
}

if [ -n "$FILE_PATH" ]; then
  classify "$FILE_PATH"
  if [ "$MODE" = write ]; then
    [ "$BLOCKED" = true ] && block "$FILE_PATH"
  elif [ "$SECRET" = true ]; then
    if { [ "$KIND" != content ] && [ "$KIND" != keyfile ]; } || read_secret "$FILE_PATH"; then
      block "$FILE_PATH"
    fi
  fi
fi

# Grep over a directory can still land on a secret file through its glob
# filter. Judged as file names: a literal name (".env", "**/.env.local"), an
# extension glob ("*.pem"), ".env*", and {a,b} groups — nested or several,
# expanded innermost first ("*.{pem,key}", ".env{,.local}", "{src,lib}/{.env,x}").
# A negated glob ("!*.pem") excludes files, so it is not judged. Broader
# wildcards ("*", ".*") are not judged either. A glob has no file behind it, so
# "*.pem" is judged by name: blocked even where every .pem is a public cert.
judge_glob() {
  classify "$1"
  if [ "$SECRET" != true ]; then
    case "$(basename -- "$(printf '%s' "$1" | LC_ALL=C tr 'A-Z' 'a-z')")" in
      .env\**|.env.\**)
        SECRET=true
        KIND=env
        REASON="Glob that matches environment files with secrets"
        ;;
    esac
  fi
  if [ "$SECRET" = true ]; then
    block "glob $GLOB"
  fi
  return 0
}

# expand_glob <glob> — judges every expansion of its {a,b} groups. The
# innermost group is the last "{" before the first "}"; an unbalanced brace is
# judged as written. No real glob has more than 256 expansions, so one that
# does is blocked rather than half-judged.
CANDIDATES=0
expand_glob() {
  local g="$1" upto before alts after alt
  CANDIDATES=$((CANDIDATES + 1))
  if [ "$CANDIDATES" -gt 256 ]; then
    REASON="Glob with more than 256 brace expansions"
    KIND=""
    block "glob $GLOB"
  fi
  case "$g" in
    *\{*\}*) ;;
    *) judge_glob "$g"; return 0 ;;
  esac
  upto=${g%%\}*}
  case "$upto" in
    *\{*) ;;
    *) judge_glob "$g"; return 0 ;;
  esac
  before=${upto%\{*}
  alts=${upto##*\{}
  after=${g#*\}}
  while :; do
    alt=${alts%%,*}
    expand_glob "$before$alt$after"
    [ "$alt" = "$alts" ] && break
    alts=${alts#*,}
  done
  return 0
}

if [ "$TOOL_NAME" = Grep ]; then
  GLOB=$(parse_json_field "glob")
  case "$GLOB" in
    ''|'!'*) ;;
    *) expand_glob "$GLOB" ;;
  esac
fi

exit 0
