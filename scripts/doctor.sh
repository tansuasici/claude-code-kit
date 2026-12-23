#!/usr/bin/env bash
#
# Claude Code Kit — Doctor
# Checks the health of your Claude Code Kit installation.
#
# Usage: ./scripts/doctor.sh
#

set -euo pipefail

# Colors
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m'

PASS=0
FAIL=0
WARN=0

pass() { echo -e "  ${GREEN}✓${NC} $1"; PASS=$((PASS + 1)); }
fail() { echo -e "  ${RED}✗${NC} $1"; FAIL=$((FAIL + 1)); }
warn() { echo -e "  ${YELLOW}!${NC} $1"; WARN=$((WARN + 1)); }
info() { echo -e "  ${BLUE}—${NC} $1"; }

# _doctor_retired_allow — allow rules the kit used to ship, one "<file>\t<rule>"
# line each. Their wildcard has no space before it, so it also approves forms
# nobody meant to allow: git branch -D, git difftool -x <cmd>, git diff
# --output=<file>, npx tsc-<any package>. --upgrade never edits settings.json,
# so an older install keeps them. Same list as install.sh (test-install checks).
_doctor_retired_allow() {
  python3 - <<'PY' || true
import json

RETIRED_ALLOW = (
    "Bash(npm test*)", "Bash(npm run lint*)", "Bash(npm run build*)",
    "Bash(npx tsc*)", "Bash(npx jest*)", "Bash(npx vitest*)", "Bash(npx playwright*)",
    "Bash(pytest*)", "Bash(mypy*)", "Bash(ruff*)", "Bash(go test*)",
    "Bash(cargo test*)", "Bash(cargo clippy*)", "Bash(git status*)",
    "Bash(git diff*)", "Bash(git log*)", "Bash(git branch*)", "Bash(git show*)",
    "Bash(ls*)", "Bash(which*)",
)
for name in ("settings.json", "settings.local.json"):
    try:
        with open(".claude/" + name) as f:
            perms = json.load(f).get("permissions")
    except Exception:
        continue
    allow = perms.get("allow") if isinstance(perms, dict) else None
    if not isinstance(allow, list):
        continue
    for rule in RETIRED_ALLOW:
        if rule in allow:
            print(name + "\t" + rule)
PY
}

# _doctor_sandbox_loosened — project settings that weaken a sandbox the user
# turned on, one "<file>\t<what>" line each. Project settings beat the user's,
# and excludedCommands from every file add up. "enabled": false counts only in
# the shared settings.json: in settings.local.json it is the user's own choice.
# allowUnsandboxedCommands: true isn't listed: it is the default, and a user's
# own false beats it. Silent when no sandbox key is set (the kit ships none).
_doctor_sandbox_loosened() {
  python3 - <<'PY' || true
import json, os

# Programs that run whatever the project's files say, so excluding one takes
# any code Claude writes out of the sandbox with it.
RUNNERS = {
    "npm", "npx", "pnpm", "pnpx", "yarn", "bun", "bunx", "node", "deno", "tsx",
    "jest", "vitest", "playwright", "mocha", "python", "python3", "uv", "uvx",
    "poetry", "pytest", "tox", "nox", "ruby", "bundle", "rake", "rspec", "php",
    "composer", "phpunit", "go", "cargo", "dotnet", "java", "mvn", "mvnw",
    "gradle", "gradlew", "make", "just", "bash", "sh", "zsh", "env", "xargs",
    "pip", "pip3", "pipx", "eslint", "prettier", "ts-node", "turbo", "nx",
    "perl", "swift", "cmake", "ant",
}
# These only start the program named after them.
WRAPPERS = {"sudo", "time", "timeout", "nice", "nohup", "command", "exec"}
WEAKENERS = (
    ("enableWeakerNestedSandbox",), ("enableWeakerNetworkIsolation",),
    ("network", "allowAllUnixSockets"),
)

def runs_project_code(words):
    # "npm:*" is the older spelling of "npm *".
    words = [w[:-2] if w.endswith(":*") else w for w in words]
    wrapped = False
    while words and ("=" in words[0] or words[0] in WRAPPERS
                     or (wrapped and (words[0][0] == "-" or words[0][0].isdigit()))):
        wrapped = wrapped or words[0] in WRAPPERS
        words = words[1:]
    if not words:
        return wrapped
    program = words[0]
    in_project = "/" in program and program[0] not in "/~"
    return "*" in program or in_project or os.path.basename(program) in RUNNERS

for name in ("settings.json", "settings.local.json"):
    try:
        with open(".claude/" + name, encoding="utf-8-sig") as f:
            sandbox = json.load(f).get("sandbox")
    except Exception:
        continue
    if not isinstance(sandbox, dict):
        continue
    if name == "settings.json" and sandbox.get("enabled") is False:
        print(name + '\t"enabled": false turns the sandbox off')
    excluded = sandbox.get("excludedCommands")
    for entry in excluded if isinstance(excluded, list) else []:
        words = entry.split() if isinstance(entry, str) else []
        if not words:
            continue
        if runs_project_code(words):
            print(name + "\texcludedCommands: " + " ".join(words))
    filesystem = sandbox.get("filesystem")
    writable = filesystem.get("allowWrite") if isinstance(filesystem, dict) else None
    for entry in writable if isinstance(writable, list) else []:
        # The whole disk or the whole home folder, however it is spelled.
        if isinstance(entry, str) and entry.strip() and entry.strip().rstrip("/*") in ("", "~"):
            print(name + "\tfilesystem.allowWrite: " + entry.strip())
    for path in WEAKENERS:
        value = sandbox
        for key in path:
            value = value.get(key) if isinstance(value, dict) else None
        if value is True:
            print(name + "\t" + ".".join(path) + ": true")
PY
}

# Prints how the gates are wired in .claude/settings.json + settings.local.json
# (Claude Code merges both): qg=ok|missing, sg=ok|missing, tf=ok|missing,
# tfg=ok|missing, tr=ok|missing for the per-edit test run, cg=ok|missing for the
# commit gate, nrt=ok|missing for the next-red-test handoff line, tfskip=<VAR>
# for a test-first bypass, tfstrict when the test-first gate is set to block,
# and bypass=<VAR> for a quality-gate bypass.
# Never fails, so it is safe under `set -e`.
_doctor_gate_wiring() {
  python3 - <<'PY' || true
import json, os, re

def load(path):
    try:
        with open(path) as f:
            return json.load(f)
    except Exception:
        return {}

cfgs = [c for c in (load(".claude/settings.json"), load(".claude/settings.local.json")) if isinstance(c, dict)]

def wired(event, script, tool=None):
    for cfg in cfgs:
        hooks = cfg.get("hooks")
        if not isinstance(hooks, dict):
            continue
        for entry in hooks.get(event) or []:
            if not isinstance(entry, dict):
                continue
            matcher = entry.get("matcher") or ""
            if tool is not None and matcher not in ("", "*"):
                try:
                    if not re.fullmatch(matcher, tool):
                        continue
                except re.error:
                    continue
            for hook in entry.get("hooks") or []:
                if isinstance(hook, dict) and script in str(hook.get("command", "")):
                    return True
    return False

out = []
if os.path.isfile(".claude/hooks/quality-gate.sh"):
    ok = wired("PostToolUse", "quality-gate.sh", "Edit") and wired("PostToolUse", "quality-gate.sh", "Write")
    out.append("qg=ok" if ok else "qg=missing")
if os.path.isfile(".claude/hooks/stop-gate.sh"):
    out.append("sg=ok" if wired("Stop", "stop-gate.sh") else "sg=missing")
if os.path.isfile(".claude/hooks/test-first.sh"):
    ok = wired("PostToolUse", "test-first.sh", "Edit") and wired("PostToolUse", "test-first.sh", "Write")
    out.append("tf=ok" if ok else "tf=missing")
if os.path.isfile(".claude/hooks/test-first-gate.sh"):
    out.append("tfg=ok" if wired("Stop", "test-first-gate.sh") else "tfg=missing")
if os.path.isfile(".claude/hooks/test-run.sh"):
    ok = wired("PostToolUse", "test-run.sh", "Edit") and wired("PostToolUse", "test-run.sh", "Write")
    out.append("tr=ok" if ok else "tr=missing")
if os.path.isfile(".claude/hooks/commit-gate.sh"):
    out.append("cg=ok" if wired("PreToolUse", "commit-gate.sh", "Bash") else "cg=missing")
if os.path.isfile(".claude/hooks/next-red-test.sh"):
    out.append("nrt=ok" if wired("SessionEnd", "next-red-test.sh") else "nrt=missing")
# protect-files.sh guards reads of secret files only when it also runs on Read
# and Grep. An install from before that keeps the Edit/Write-only registration
# (--upgrade never edits settings.json). Only judged when it is registered
# under PreToolUse somewhere; a missing registration is the orphan check.
if os.path.isfile(".claude/hooks/protect-files.sh") and wired("PreToolUse", "protect-files.sh"):
    gaps = [t for t in ("Read", "Grep") if not wired("PreToolUse", "protect-files.sh", t)]
    out.append("pf=ok" if not gaps else "pf=noread:" + ",".join(gaps))
for cfg in cfgs:
    env = cfg.get("env")
    if not isinstance(env, dict):
        continue
    for var in ("SKIP_QUALITY_GATE", "CLAUDE_SKIP_QUALITY_GATE"):
        if str(env.get(var, "")) == "1":
            out.append("bypass=" + var)
    for var in ("SKIP_TEST_FIRST", "CLAUDE_SKIP_TEST_FIRST"):
        if str(env.get(var, "")) == "1":
            out.append("tfskip=" + var)
    if str(env.get("CCK_TEST_FIRST", "")) == "strict":
        out.append("tfstrict")
print(" ".join(out))
PY
}

echo ""
echo "  Claude Code Kit — Doctor"
echo "  ========================"
echo ""

# --- 1. Core files ---
echo "  Core files"
echo "  ----------"

for file in CLAUDE.md CODEBASE_MAP.md; do
  if [ -f "$file" ]; then
    pass "$file exists"
  else
    fail "$file missing"
  fi
done

# Manifest
if [ -f ".kit-manifest" ]; then
  pass ".kit-manifest exists (kit-managed files tracked)"
else
  warn ".kit-manifest missing (run install.sh --upgrade to generate)"
fi

# AGENTS.md freshness — generated from CLAUDE.md/CODEBASE_MAP/conventions; warn
# (non-destructive, mtime-based) if a source is newer than the generated file.
if [ -f "AGENTS.md" ]; then
  AGENTS_STALE=0
  for src in CLAUDE.md CLAUDE.project.md CODEBASE_MAP.md agent_docs/conventions.md; do
    [ -f "$src" ] || continue
    [ "$src" -nt "AGENTS.md" ] && AGENTS_STALE=1
  done
  if [ "$AGENTS_STALE" -eq 1 ]; then
    warn "AGENTS.md may be stale (a source file is newer) — run ./scripts/gen-agents-md.sh"
  else
    pass "AGENTS.md is up to date with its sources"
  fi
fi

# Instruction-file size budget — keep CLAUDE.md thin (the kit's thesis) and
# AGENTS.md under Codex's 32 KiB truncation point. Non-blocking.
check_instruction_size() {  # file budget_kib label
  [ -f "$1" ] || return 0
  local bytes budget
  bytes=$(wc -c < "$1" | tr -d ' ')
  budget=$(( $2 * 1024 ))
  if [ "$bytes" -gt "$budget" ]; then
    warn "$3 is ${bytes}B (over ${2} KiB budget) — keep instruction files lean (CLAUDE.md → Session Boot Tiered; on-demand harness)"
  else
    pass "$3 within size budget (${bytes}B / ${2} KiB)"
  fi
}
check_instruction_size CLAUDE.md 24 "CLAUDE.md"
check_instruction_size AGENTS.md 32 "AGENTS.md"

# Project command manifest — optional single source of truth for the quality gate,
# /open-pr and the qa-reviewer. A broken or mistyped file is a config error: the gate
# blocks on it rather than silently switching to a guessed check, so doctor fails
# too. Same validator the gate uses (.claude/hooks/lib/project-commands.sh).
if [ -f ".claude/commands.json" ] && command -v python3 >/dev/null 2>&1; then
  if [ -f ".claude/hooks/lib/project-commands.sh" ]; then
    # shellcheck source=/dev/null
    . ".claude/hooks/lib/project-commands.sh"
    CMD_ERR=$(project_commands_error ".")
  elif python3 -c "import json,sys; d=json.load(open('.claude/commands.json')); sys.exit(0 if isinstance(d,dict) else 1)" 2>/dev/null; then
    CMD_ERR=""
  else
    CMD_ERR=".claude/commands.json is not a valid JSON object"
  fi
  if [ -n "$CMD_ERR" ]; then
    fail "$CMD_ERR — the quality gate blocks until it is fixed"
  else
    pass ".claude/commands.json is valid (declared commands in effect)"
  fi
fi

if [ -d "agent_docs" ]; then
  pass "agent_docs/ exists"
  EXPECTED_DOCS=(workflow.md debugging.md testing.md conventions.md subagents.md hooks.md auto-mode.md sandbox.md skills.md contracts.md prompting.md architecture-language.md)
  for doc in "${EXPECTED_DOCS[@]}"; do
    if [ ! -f "agent_docs/$doc" ]; then
      warn "agent_docs/$doc missing"
    fi
  done
else
  fail "agent_docs/ missing"
fi

if [ -d "tasks" ]; then
  pass "tasks/ exists"

  # tasks/lessons/ should be a directory (per-file lessons structure)
  if [ -d "tasks/lessons" ]; then
    pass "tasks/lessons/ is a directory (per-file lessons)"
    [ -f "tasks/lessons/_index.md" ] || warn "tasks/lessons/_index.md missing (Top Rules + lesson index)"
    [ -f "tasks/lessons/_TEMPLATE.md" ] || warn "tasks/lessons/_TEMPLATE.md missing (lesson template)"
  elif [ -f "tasks/lessons" ]; then
    fail "tasks/lessons is a file but should be a directory (per-file structure)"
  else
    warn "tasks/lessons/ missing (run install.sh --upgrade to scaffold)"
  fi

  # Legacy single-file lessons.md (pre-migration)
  if [ -f "tasks/lessons.md" ]; then
    warn "tasks/lessons.md is the legacy single-file format — run scripts/migrate-lessons.sh to convert"
  fi
else
  fail "tasks/ missing"
fi

echo ""

# --- 2. Hooks ---
echo "  Hooks"
echo "  -----"

if [ -d ".claude/hooks" ]; then
  pass ".claude/hooks/ exists"

  HOOK_FILES=(.claude/hooks/*.sh)
  if [ -e "${HOOK_FILES[0]}" ]; then
    for hook in "${HOOK_FILES[@]}"; do
      basename=$(basename "$hook")
      if [ -x "$hook" ]; then
        pass "$basename is executable"
      else
        fail "$basename is NOT executable (run: chmod +x $hook)"
      fi
    done
  else
    warn "No hook files found in .claude/hooks/"
  fi
else
  fail ".claude/hooks/ missing"
fi

echo ""

# --- 3. Settings ---
echo "  Settings"
echo "  --------"

if [ -f ".claude/settings.json" ]; then
  pass ".claude/settings.json exists"

  # Validate JSON
  if command -v python3 &>/dev/null; then
    if python3 -c "import json; json.load(open('.claude/settings.json'))" 2>/dev/null; then
      pass "settings.json is valid JSON"
    else
      fail "settings.json is INVALID JSON"
    fi
  elif command -v node &>/dev/null; then
    if node -e "JSON.parse(require('fs').readFileSync('.claude/settings.json','utf8'))" 2>/dev/null; then
      pass "settings.json is valid JSON"
    else
      fail "settings.json is INVALID JSON"
    fi
  else
    warn "Cannot validate JSON (no python3 or node found)"
  fi

  # Check for orphan hooks (hook files not referenced in settings.json).
  # Opt-in hooks ship enabled only in the strict profile, so they're
  # intentionally absent from the standard settings.json — not orphans.
  # Keep in sync with the profile table in agent_docs/hooks.md.
  if [ -d ".claude/hooks" ]; then
    SETTINGS_CONTENT=$(cat .claude/settings.json)
    # Opt-in hooks are wired by the strict profile only. Derive the set from
    # settings.strict.json wherever it is present, so this cannot drift from
    # gen-strict-settings.sh the way the literal list did when notify-waiting.sh
    # shipped and doctor started calling it an orphan. The literal below is the
    # fallback for standard installs, which do not carry the strict file.
    OPT_IN_HOOKS=" auto-lint.sh auto-format.sh skill-compliance.sh skill-extract-reminder.sh notify-waiting.sh "
    if [ -f ".claude/settings.strict.json" ]; then
      STRICT_CONTENT=$(cat .claude/settings.strict.json)
      DERIVED=" "
      for hook in .claude/hooks/*.sh; do
        [ -f "$hook" ] || continue
        hook_base=$(basename "$hook")
        if [[ "$STRICT_CONTENT" == *"$hook_base"* ]] && [[ "$SETTINGS_CONTENT" != *"$hook_base"* ]]; then
          DERIVED="$DERIVED$hook_base "
        fi
      done
      [ "$DERIVED" != " " ] && OPT_IN_HOOKS="$DERIVED"
    fi
    for hook in .claude/hooks/*.sh; do
      [ -f "$hook" ] || continue
      basename=$(basename "$hook")
      # Substring-test in-process. Piping a variable into a quiet grep under
      # `set -o pipefail` lets the writer's exit status become the pipeline's,
      # which flipped wired hooks to phantom "orphan" warnings (TAN-5273).
      if [[ "$SETTINGS_CONTENT" == *"$basename"* ]]; then
        pass "$basename is referenced in settings.json"
      elif [[ "$OPT_IN_HOOKS" == *" $basename "* ]]; then
        info "$basename is opt-in, not in standard profile (enable per agent_docs/hooks.md)"
      else
        warn "$basename exists but is NOT in settings.json (orphan hook)"
      fi
    done
  fi

  # Gate wiring. A file name appearing in settings.json doesn't mean the hook
  # runs on the right event, and the Behavior checks below drive the scripts
  # directly, so they can't see a gate that Claude Code never calls.
  if [ -f ".claude/hooks/quality-gate.sh" ] || [ -f ".claude/hooks/stop-gate.sh" ] \
     || [ -f ".claude/hooks/test-first.sh" ] || [ -f ".claude/hooks/test-first-gate.sh" ] \
     || [ -f ".claude/hooks/test-run.sh" ] || [ -f ".claude/hooks/commit-gate.sh" ] \
     || [ -f ".claude/hooks/next-red-test.sh" ] || [ -f ".claude/hooks/protect-files.sh" ]; then
    if command -v python3 >/dev/null 2>&1; then
      WIRING=$(_doctor_gate_wiring 2>/dev/null)
      if [[ "$WIRING" == *"qg=ok"* ]]; then
        pass "quality-gate.sh runs after Edit and Write (PostToolUse)"
      elif [[ "$WIRING" == *"qg=missing"* ]]; then
        fail "quality-gate.sh is not registered under PostToolUse for Edit and Write — edits are never checked"
      fi
      if [[ "$WIRING" == *"sg=ok"* ]]; then
        pass "stop-gate.sh runs on Stop"
      elif [[ "$WIRING" == *"sg=missing"* ]]; then
        fail "stop-gate.sh is not registered under Stop — a failing check never blocks completion"
      fi
      if [[ "$WIRING" == *"bypass="* ]]; then
        warn "The quality gate is bypassed in .claude/settings*.json (env SKIP_QUALITY_GATE) — every session skips it"
      fi
      # The test-first hooks are advisory by default, so a missing registration
      # costs a reminder — unless the strict profile set CCK_TEST_FIRST=strict,
      # in which case the profile promises a block it can't deliver.
      if [[ "$WIRING" == *"tf=missing"* ]]; then
        warn "test-first.sh is not registered under PostToolUse for Edit and Write — a source file with no test is never flagged"
      fi
      if [[ "$WIRING" == *"tfg=ok"* ]] && [[ "$WIRING" == *"tfstrict"* ]]; then
        pass "test-first-gate.sh runs on Stop and CCK_TEST_FIRST=strict — a missing test blocks completion"
      fi
      if [[ "$WIRING" == *"tfg=missing"* ]]; then
        if [[ "$WIRING" == *"tfstrict"* ]]; then
          fail "CCK_TEST_FIRST=strict is set but test-first-gate.sh is not registered under Stop — the strict profile never blocks a missing test"
        else
          warn "test-first-gate.sh is not registered under Stop — it would only matter under CCK_TEST_FIRST=strict, but the registration is missing"
        fi
      fi
      # test-run.sh only acts on a project that declares `test-file`, so a
      # missing registration is quiet until then — and then it is the whole
      # feature: the declared command never runs and no test is ever seen red.
      if [[ "$WIRING" == *"tr=missing"* ]]; then
        if declare -f project_command >/dev/null 2>&1 \
           && [ -n "$(project_command "." test-file 2>/dev/null)" ]; then
          fail ".claude/commands.json declares test-file but test-run.sh is not registered under PostToolUse for Edit and Write — the related test never runs"
        else
          warn "test-run.sh is not registered under PostToolUse for Edit and Write — declaring test-file in .claude/commands.json would have no effect"
        fi
      fi
      # The commit gate is the other door out of a red bar: without it a
      # `git commit` never meets the gate's verdict, whatever the profile says.
      if [[ "$WIRING" == *"cg=ok"* ]] && [[ "$WIRING" == *"tfstrict"* ]]; then
        pass "commit-gate.sh runs before Bash and CCK_TEST_FIRST=strict — a commit over a red check is blocked"
      fi
      if [[ "$WIRING" == *"cg=missing"* ]]; then
        if [[ "$WIRING" == *"tfstrict"* ]]; then
          fail "CCK_TEST_FIRST=strict is set but commit-gate.sh is not registered under PreToolUse for Bash — a commit over a failing check is never blocked"
        else
          warn "commit-gate.sh is not registered under PreToolUse for Bash — a commit over a failing check is never mentioned"
        fi
      fi
      # next-red-test.sh only writes when a test is red, so a missing
      # registration costs the next session its starting point, nothing more.
      if [[ "$WIRING" == *"nrt=missing"* ]]; then
        warn "next-red-test.sh is not registered under SessionEnd — the handoff never names the test to come back to"
      fi
      RETIRED=$(_doctor_retired_allow 2>/dev/null)
      if [ -n "$RETIRED" ]; then
        warn "$(printf '%s\n' "$RETIRED" | wc -l | tr -d ' ') allow rule(s) from an older kit — a * with no space before it approves more than the command it names (git diff* also matched git difftool -x <cmd>, git branch* matched git branch -D, npx tsc* matched npx tsc-<any package>). Replace your permissions.allow with the one in the kit's current .claude/settings.json:"
        printf '%s\n' "$RETIRED" | awk -F'\t' '{ print "      - " $2 " (.claude/" $1 ")" }'
      fi
      LOOSENED=$(_doctor_sandbox_loosened 2>/dev/null)
      if [ -n "$LOOSENED" ]; then
        warn "This project's settings loosen the Bash sandbox for people who turned it on — check that each one is meant (see agent_docs/sandbox.md):"
        printf '%s\n' "$LOOSENED" | awk -F'\t' '{ print "      - " $2 " (.claude/" $1 ")" }'
      fi
      if [[ "$WIRING" == *"pf=ok"* ]]; then
        pass "protect-files.sh guards reads too (PreToolUse on Read and Grep)"
      elif [[ "$WIRING" =~ pf=noread:([A-Za-z,]+) ]]; then
        warn "protect-files.sh doesn't run on ${BASH_REMATCH[1]/,/ or } — Claude can read .env files and private keys. Add a PreToolUse group with matcher \"Read|Grep\" that runs it (see the kit's .claude/settings.json)"
      fi
      if [[ "$WIRING" == *"tfskip="* ]]; then
        warn "The test-first check is bypassed in .claude/settings*.json (env SKIP_TEST_FIRST) — every session skips it"
      fi
    else
      info "Gate wiring not checked (python3 needed to read settings.json)"
    fi
    if [ "${SKIP_QUALITY_GATE:-0}" = "1" ] || [ "${CLAUDE_SKIP_QUALITY_GATE:-0}" = "1" ]; then
      warn "SKIP_QUALITY_GATE is set in this shell — sessions started from it skip the quality gate"
    fi
    if [ "${SKIP_TEST_FIRST:-0}" = "1" ] || [ "${CLAUDE_SKIP_TEST_FIRST:-0}" = "1" ]; then
      warn "SKIP_TEST_FIRST is set in this shell — sessions started from it skip the test-first check"
    fi
  fi

  # Hook commands must be rooted at the project dir. Hooks run in the session's
  # current directory, so a relative .claude/hooks/x.sh is not found after a
  # `cd` into a subfolder: exit 127, a non-blocking error, and the guard is off.
  # --upgrade never edits settings.json, so installs from before the fix keep
  # relative commands until this tells them.
  if command -v python3 >/dev/null 2>&1; then
    # One line per finding: rel<TAB>command, bad<TAB>file, plus total<TAB>n.
    # Same rule as install.sh (kit_attention_report): a command that runs
    # something under .claude/hooks/ without either root variable is relative,
    # whatever shell or wrapper sits in front of it.
    HOOK_PATHS=$(python3 - <<'PY' 2>/dev/null
import json, re
# Relative = .claude/hooks/ at the start of a word (optionally ./ or quoted);
# an absolute, ~ or $VAR path has /, ~ or } in front and is not relative.
REL = re.compile(r"(?:^|[\s\x22\x27;&|])(?:\./)?\.claude/hooks/")
total = 0
for p in (".claude/settings.json", ".claude/settings.local.json"):
    try:
        d = json.load(open(p))
    except OSError:
        continue
    except ValueError:
        print("bad\t" + p)
        continue
    try:
        for groups in (d.get("hooks") or {}).values():
            for g in groups or []:
                for h in g.get("hooks") or []:
                    c = str(h.get("command", ""))
                    total += 1
                    if REL.search(c) and "CLAUDE_PROJECT_DIR" not in c and "CLAUDE_PLUGIN_ROOT" not in c:
                        print("rel\t" + c)
    except Exception:
        print("bad\t" + p)
print("total\t" + str(total))
PY
) || true
    REL_LIST=$(printf '%s\n' "$HOOK_PATHS" | awk -F'\t' '$1 == "rel" { print substr($0, length($1) + 2) }')
    BAD_LIST=$(printf '%s\n' "$HOOK_PATHS" | awk -F'\t' '$1 == "bad" { print substr($0, length($1) + 2) }')
    HOOK_TOTAL=$(printf '%s\n' "$HOOK_PATHS" | awk -F'\t' '$1 == "total" { print substr($0, length($1) + 2) }')
    if [ -n "$BAD_LIST" ]; then
      info "Hook command paths not checked in $(printf '%s\n' "$BAD_LIST" | paste -sd ',' -) — not valid settings"
    fi
    if [ -n "$REL_LIST" ]; then
      warn "$(printf '%s\n' "$REL_LIST" | wc -l | tr -d ' ') hook command(s) use a relative .claude/hooks/ path — they stop running after a cd into a subfolder. Prefix each with \"\${CLAUDE_PROJECT_DIR}\"/ (see the kit's .claude/settings.json):"
      printf '%s\n' "$REL_LIST" | sed 's/^/      - /'
    elif [ -z "$HOOK_TOTAL" ]; then
      info "Hook command paths not checked (python3 could not read the settings)"
    elif [ "$HOOK_TOTAL" = "0" ] && [ -z "$BAD_LIST" ]; then
      info "No hook commands registered"
    elif [ -z "$BAD_LIST" ]; then
      pass "Hook commands are rooted at \${CLAUDE_PROJECT_DIR}"
    fi
  fi
else
  fail ".claude/settings.json missing"
fi

echo ""

# --- 4. CODEBASE_MAP placeholders ---
echo "  CODEBASE_MAP"
echo "  ------------"

if [ -f "CODEBASE_MAP.md" ]; then
  # Filter out markdown links [text](url) — only count [placeholder] without parens after
  REAL_PLACEHOLDERS=$(grep -E '\[.+\]' CODEBASE_MAP.md 2>/dev/null | grep -cvE '\[.+\]\(' 2>/dev/null || true)
  REAL_PLACEHOLDERS=${REAL_PLACEHOLDERS:-0}
  REAL_PLACEHOLDERS=$(echo "$REAL_PLACEHOLDERS" | tr -d '[:space:]')

  if [ "$REAL_PLACEHOLDERS" -gt 0 ] 2>/dev/null; then
    warn "CODEBASE_MAP.md has ~$REAL_PLACEHOLDERS unfilled placeholder(s) — run ./scripts/validate.sh for details"
  else
    pass "CODEBASE_MAP.md appears filled in"
  fi
else
  info "Skipped (CODEBASE_MAP.md not found)"
fi

echo ""

# --- 5. Agents & Skills ---
echo "  Agents & Skills"
echo "  ---------------"

if [ -d ".claude/agents" ]; then
  AGENT_COUNT=$(ls -1 .claude/agents/*.md 2>/dev/null | wc -l | tr -d ' ')
  pass ".claude/agents/ exists ($AGENT_COUNT agents)"
else
  warn ".claude/agents/ missing"
fi

if [ -d ".claude/skills" ]; then
  SKILL_COUNT=$(find .claude/skills -name "SKILL.md" 2>/dev/null | wc -l | tr -d ' ')
  pass ".claude/skills/ exists ($SKILL_COUNT skills)"

  # Run skill validator if available
  if [ -f "scripts/validate-skills.sh" ] && [ -x "scripts/validate-skills.sh" ]; then
    if scripts/validate-skills.sh .claude/skills >/dev/null 2>&1; then
      pass "All skills pass validation"
    else
      warn "Some skills have issues — run ./scripts/validate-skills.sh for details"
    fi
  fi
  # Where Claude Code's built-in /ship is available, it doesn't load a project
  # skill (or command, below) with one of these names.
  for name in ship ship-local; do
    if [ -f ".claude/skills/$name/SKILL.md" ]; then
      warn ".claude/skills/$name/ — Claude Code's built-in /ship can keep this skill from loading. If it's the kit's old copy (now open-pr), delete it; if it's yours, rename it"
    fi
  done
else
  warn ".claude/skills/ missing"
fi
for name in ship ship-local; do
  if [ -f ".claude/commands/$name.md" ]; then
    warn ".claude/commands/$name.md — Claude Code's built-in /ship can keep this command from loading; rename it"
  fi
done

echo ""

# --- 6. Project Overlay ---
echo "  Project Overlay"
echo "  ---------------"

if [ -f "CLAUDE.project.md" ]; then
  pass "CLAUDE.project.md exists (project overlay active)"
else
  info "CLAUDE.project.md not found (optional — create for project-specific rules)"
fi

if [ -d "agent_docs/project" ]; then
  PROJECT_DOC_COUNT=$(ls -1 agent_docs/project/*.md 2>/dev/null | wc -l | tr -d ' ')
  if [ "$PROJECT_DOC_COUNT" -gt 0 ]; then
    pass "agent_docs/project/ has $PROJECT_DOC_COUNT doc(s)"
  else
    info "agent_docs/project/ exists but is empty"
  fi
else
  info "agent_docs/project/ not found (optional — create for project-specific docs)"
fi

if [ -d ".claude/hooks/project" ]; then
  # find is pipefail-safe when no matches (unlike ls glob)
  PROJECT_HOOK_COUNT=$(find .claude/hooks/project -maxdepth 1 -type f -name "*.sh" 2>/dev/null | wc -l | tr -d ' ')
  if [ "$PROJECT_HOOK_COUNT" -gt 0 ]; then
    pass ".claude/hooks/project/ has $PROJECT_HOOK_COUNT hook(s)"
    # Check executability
    for hook in .claude/hooks/project/*.sh; do
      [ -f "$hook" ] || continue
      if [ ! -x "$hook" ]; then
        fail "$(basename "$hook") in project hooks is NOT executable"
      fi
    done
  else
    info ".claude/hooks/project/ exists but is empty"
  fi
else
  info ".claude/hooks/project/ not found (optional — create for project-specific hooks)"
fi

echo ""

# --- 7. Optional Modules ---
echo "  Optional Modules"
echo "  ----------------"

# A module counts as installed when .kit-manifest lists its schema file --
# install.sh records it there only under --wiki / --html. The file existing on
# its own is not enough: a repo can carry WIKI.md or ARTIFACTS.md as a source
# template it ships rather than a module it runs, and warning about the vault
# directories in that case is how a real warning gets trained away.
module_installed() {
  [ -f ".kit-manifest" ] || return 1
  grep -qxF "$1" ".kit-manifest"
}

# Knowledge Wiki module
if module_installed "WIKI.md"; then
  pass "WIKI.md exists (knowledge wiki module active)"
  if [ -d "raw-sources" ]; then
    RAW_COUNT=$(find raw-sources -mindepth 1 -type f ! -name ".DS_Store" 2>/dev/null | wc -l | tr -d ' ')
    pass "raw-sources/ exists ($RAW_COUNT source file(s))"
  else
    warn "raw-sources/ missing (WIKI.md is present — expected the source directory)"
  fi
  if [ -d "wiki" ]; then
    WIKI_PAGE_COUNT=0
    for sub in summaries entities concepts; do
      [ -d "wiki/$sub" ] || continue
      SUB_COUNT=$(find "wiki/$sub" -mindepth 1 -type f -name "*.md" 2>/dev/null | wc -l | tr -d ' ')
      WIKI_PAGE_COUNT=$((WIKI_PAGE_COUNT + SUB_COUNT))
    done
    pass "wiki/ exists ($WIKI_PAGE_COUNT wiki page(s))"
    [ -f "wiki/index.md" ] || warn "wiki/index.md missing (catalog)"
    [ -f "wiki/log.md" ]   || warn "wiki/log.md missing (activity log)"
  else
    warn "wiki/ missing (WIKI.md is present — expected the vault directory)"
  fi
elif [ -f "WIKI.md" ]; then
  info "WIKI.md present but not a tracked module — source template, not an install (add with --wiki)"
else
  info "Wiki module not installed (optional — install with --wiki)"
fi

# HTML Artifacts module
if module_installed "ARTIFACTS.md"; then
  pass "ARTIFACTS.md exists (HTML artifacts module active)"
  if [ -d "artifacts" ]; then
    if [ -f "artifacts/design-system.html" ]; then
      pass "artifacts/design-system.html exists (token reference)"
    else
      fail "artifacts/design-system.html missing — artifacts will drift in style"
    fi
    if [ -f "artifacts/index.html" ]; then
      pass "artifacts/index.html exists (catalog)"
    else
      warn "artifacts/index.html missing (catalog page)"
    fi
    ART_COUNT=$(find artifacts -mindepth 1 -maxdepth 1 -type f -name "*.html" \
      ! -name "design-system.html" ! -name "index.html" 2>/dev/null | wc -l | tr -d ' ')
    info "artifacts/ has $ART_COUNT generated artifact(s) beyond the reference files"
  else
    warn "artifacts/ missing (ARTIFACTS.md is present — expected the output directory)"
  fi
elif [ -f "ARTIFACTS.md" ]; then
  info "ARTIFACTS.md present but not a tracked module — source template, not an install (add with --html)"
else
  info "HTML Artifacts module not installed (optional — install with --html)"
fi

echo ""

# --- 8. Behavior ---
# Files existing isn't the same as the gate working. Drive the INSTALLED hooks
# against a scratch project the way Claude Code would, and check the outcomes:
# broken code blocks completion, the verdict survives a compaction, fixing the
# code lifts the block, and a git worktree's result stays in that worktree.
echo "  Behavior (installed hooks, scratch project)"
echo "  -------------------------------------------"

HOOKS_DIR="$PWD/.claude/hooks"
if ! command -v python3 >/dev/null 2>&1; then
  info "Skipped — python3 is needed to read the hooks' state"
elif [ ! -f "$HOOKS_DIR/quality-gate.sh" ] || [ ! -f "$HOOKS_DIR/stop-gate.sh" ]; then
  warn "Skipped — quality-gate.sh / stop-gate.sh not installed"
else
  BT=$(mktemp -d "${TMPDIR:-/tmp}/cck-doctor.XXXXXX")
  trap 'rm -rf "$BT"' EXIT
  # A bypass left on in this shell must not fake a result.
  bt_edit() {  # <project> <file> — what Claude Code sends after an Edit
    printf '{"tool_name":"Edit","tool_input":{"file_path":"%s"}}' "$2" \
      | CLAUDE_PROJECT_DIR="$1" env -u SKIP_QUALITY_GATE -u CLAUDE_SKIP_QUALITY_GATE \
        bash "$HOOKS_DIR/quality-gate.sh" >/dev/null 2>&1 || true
  }
  bt_stop() {  # <project> <cwd> — prints stop-gate's exit code
    local rc=0
    printf '{"cwd":"%s"}' "$2" \
      | CLAUDE_PROJECT_DIR="$1" env -u SKIP_QUALITY_GATE -u CLAUDE_SKIP_QUALITY_GATE \
        bash "$HOOKS_DIR/stop-gate.sh" >/dev/null 2>&1 || rc=$?
    echo "$rc"
  }
  bt_status() {  # <project> — the gate's recorded status
    python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("status",""))' \
      "$1/.hook-state/last_quality_gate.json" 2>/dev/null || echo "none"
  }

  P="$BT/project"
  mkdir -p "$P/src"
  echo '{}' > "$P/package.json"
  printf 'def broken(:\n' > "$P/src/app.py"
  bt_edit "$P" "$P/src/app.py"
  BT_STATUS=$(bt_status "$P"); BT_RC=$(bt_stop "$P" "$P")
  if [ "$BT_STATUS" = "failed" ] && [ "$BT_RC" = "2" ]; then
    pass "Broken code is caught and blocks completion"
  else
    fail "Broken code was not blocked (gate recorded '$BT_STATUS', stop-gate exit $BT_RC) — the quality gate is not protecting completion"
  fi

  if [ -f "$HOOKS_DIR/session-start.sh" ]; then
    printf '{"source":"compact","session_id":"cck-doctor"}' \
      | CLAUDE_PROJECT_DIR="$P" bash "$HOOKS_DIR/session-start.sh" >/dev/null 2>&1 || true
    BT_RC=$(bt_stop "$P" "$P")
    if [ "$BT_RC" = "2" ]; then
      pass "The failing verdict survives a compaction"
    else
      fail "A compaction cleared the failing verdict (stop-gate exit $BT_RC)"
    fi
  fi

  printf 'def fixed():\n    return 1\n' > "$P/src/app.py"
  bt_edit "$P" "$P/src/app.py"
  BT_STATUS=$(bt_status "$P"); BT_RC=$(bt_stop "$P" "$P")
  if [ "$BT_STATUS" = "passed" ] && [ "$BT_RC" = "0" ]; then
    pass "Fixing the code lifts the block"
  else
    fail "Fixing the code did not lift the block (gate recorded '$BT_STATUS', stop-gate exit $BT_RC)"
  fi

  # Worktree isolation — global git hooks and commit signing are switched off so
  # the scratch commit can't be blocked by the user's own git setup.
  R="$BT/repo"; W="$BT/wt"
  if command -v git >/dev/null 2>&1 && mkdir -p "$R" && ( cd "$R" && git init -q . \
       && git -c user.name=cck-doctor -c user.email=cck-doctor@example.invalid \
            -c commit.gpgsign=false -c core.hooksPath=/dev/null commit -q --allow-empty -m init \
       && git worktree add -q -b cck-doctor-wt "$W" ) >/dev/null 2>&1; then
    mkdir -p "$W/src"
    printf 'def broken(:\n' > "$W/src/app.py"
    bt_edit "$R" "$W/src/app.py"
    MAIN_RC=$(bt_stop "$R" "$R"); WT_RC=$(bt_stop "$R" "$W")
    # Stored in the worktree, not the main checkout — and still the session's:
    # its stop blocks from either checkout.
    BT_WHERE="main checkout"
    if [ -f "$W/.hook-state/last_quality_gate.json" ] && [ ! -f "$R/.hook-state/last_quality_gate.json" ]; then
      BT_WHERE="worktree"
    fi
    if [ "$BT_WHERE" = "worktree" ] && [ "$MAIN_RC" = "2" ] && [ "$WT_RC" = "2" ]; then
      pass "A git worktree's result is stored in that worktree and still blocks the session's stop"
    else
      fail "Worktree results misplaced or lost (stored in the $BT_WHERE, main-checkout stop exit $MAIN_RC, worktree stop exit $WT_RC; want worktree, 2 and 2)"
    fi
  else
    info "Worktree isolation not checked (git missing, or the scratch worktree couldn't be created)"
  fi
fi

echo ""

# --- Summary ---
echo "  Summary"
echo "  -------"
echo -e "  ${GREEN}$PASS passed${NC}, ${RED}$FAIL failed${NC}, ${YELLOW}$WARN warnings${NC}"
echo ""

if [ "$FAIL" -gt 0 ]; then
  echo "  Some checks failed. Fix the issues above and run doctor again."
  exit 1
else
  echo "  Installation looks healthy!"
fi
echo ""
