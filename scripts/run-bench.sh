#!/usr/bin/env bash
#
# run-bench.sh — KitBench runner
#
# Reads every scenario in bench/scenarios/*.json, runs the named hook with
# the scenario's stdin payload + env, and asserts the result matches.
# Pure-determinism eval — no LLM, no network, no shared state between scenarios
# (each runs in a fresh temp dir).
#
# A scenario is one hook run (hook, payload, env, setup_files, expect) or a
# `steps` list of those sharing one workdir — e.g. broken edit → blocked → fix →
# allowed. `setup_commands` (shell, run once in the workdir before the first
# step) prepare what files can't, such as `git init` or `git worktree add`.
# See bench/README.md → Add a scenario.
#
# Usage:
#   ./scripts/run-bench.sh                     # run all scenarios
#   ./scripts/run-bench.sh --scenario s01      # run one
#   ./scripts/run-bench.sh --filter protect    # name contains
#   ./scripts/run-bench.sh --verbose           # print stdout/stderr per scenario
#   ./scripts/run-bench.sh --json              # emit machine-readable summary
#
# Exit codes:
#   0  all scenarios passed
#   1  one or more scenarios failed
#   2  runner error (bad scenario file, missing python3, etc.)
#

set -uo pipefail

KIT_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SCENARIOS_DIR="$KIT_ROOT/bench/scenarios"

if ! command -v python3 >/dev/null 2>&1; then
  echo "run-bench: python3 is required (deterministic JSON handling)" >&2
  exit 2
fi

if [ ! -d "$SCENARIOS_DIR" ]; then
  echo "run-bench: $SCENARIOS_DIR does not exist" >&2
  exit 2
fi

SCENARIO_FILTER=""
NAME_FILTER=""
VERBOSE=0
JSON_OUT=0

while [[ $# -gt 0 ]]; do
  case $1 in
    --scenario|-s) SCENARIO_FILTER="$2"; shift 2 ;;
    --filter|-f) NAME_FILTER="$2"; shift 2 ;;
    --verbose|-v) VERBOSE=1; shift ;;
    --json) JSON_OUT=1; shift ;;
    --help|-h)
      sed -n '1,/^set -uo pipefail/p' "$0" | sed '$d' | sed 's/^# \{0,1\}//'
      exit 0
      ;;
    *) echo "Unknown option: $1" >&2; exit 2 ;;
  esac
done

KIT_ROOT="$KIT_ROOT" \
SCENARIOS_DIR="$SCENARIOS_DIR" \
SCENARIO_FILTER="$SCENARIO_FILTER" \
NAME_FILTER="$NAME_FILTER" \
VERBOSE="$VERBOSE" \
JSON_OUT="$JSON_OUT" \
exec python3 - <<'PY'
import json, os, re, sys, subprocess, tempfile, shutil, time, glob as globmod

KIT_ROOT = os.environ["KIT_ROOT"]
SCENARIOS_DIR = os.environ["SCENARIOS_DIR"]
SCENARIO_FILTER = os.environ.get("SCENARIO_FILTER", "") or ""
NAME_FILTER = os.environ.get("NAME_FILTER", "") or ""
VERBOSE = os.environ.get("VERBOSE") == "1"
JSON_OUT = os.environ.get("JSON_OUT") == "1"
HOOK_TIMEOUT = 120  # a hung hook fails its scenario instead of hanging the bench

def load_scenarios():
    out = []
    for name in sorted(os.listdir(SCENARIOS_DIR)):
        if not name.endswith(".json"):
            continue
        path = os.path.join(SCENARIOS_DIR, name)
        with open(path) as f:
            try:
                data = json.load(f)
            except json.JSONDecodeError as e:
                raise SystemExit(f"run-bench: malformed scenario {name}: {e}")
        # Each scenario file may contain one scenario (dict) or many (list)
        items = data if isinstance(data, list) else [data]
        for s in items:
            if "name" not in s:
                raise SystemExit(f"run-bench: scenario in {name} is missing 'name'")
            steps = s.get("steps")
            if steps is not None and (not isinstance(steps, list) or not steps or not all(isinstance(st, dict) and "hook" in st for st in steps)):
                raise SystemExit(f"run-bench: {s['name']}: 'steps' must be a non-empty list of objects with 'hook'")
            if steps is None and "hook" not in s:
                raise SystemExit(f"run-bench: {s['name']}: needs 'hook' or 'steps'")
            out.append((path, s))
    return out

def apply_filter(scenarios):
    if SCENARIO_FILTER:
        scenarios = [(p, s) for p, s in scenarios if s["name"] == SCENARIO_FILTER]
    if NAME_FILTER:
        scenarios = [(p, s) for p, s in scenarios if NAME_FILTER in s["name"]]
    return scenarios

def substitute(value, workdir):
    if isinstance(value, str):
        return value.replace("{TMPROOT}", workdir).replace("{KIT_ROOT}", KIT_ROOT)
    if isinstance(value, dict):
        return {k: substitute(v, workdir) for k, v in value.items()}
    if isinstance(value, list):
        return [substitute(v, workdir) for v in value]
    return value

def write_setup_files(workdir, files):
    for relpath, content in (files or {}).items():
        full = os.path.join(workdir, relpath)
        os.makedirs(os.path.dirname(full) or ".", exist_ok=True)
        with open(full, "w") as f:
            f.write(substitute(content, workdir) if content is not None else "")

def load_state_field(workdir, path, field):
    full = os.path.join(workdir, path)
    if not os.path.isfile(full):
        return None, f"state file missing: {path}"
    try:
        with open(full) as f:
            d = json.load(f)
    except Exception as e:
        return None, f"state file unreadable: {e}"
    cur = d
    for part in field.split("."):
        if not isinstance(cur, dict) or part not in cur:
            return None, f"state field {field!r} not present"
        cur = cur[part]
    return cur, None

def run_hook(step, workdir, base_env=None):
    """Run one hook with the step's payload + env. Returns (proc, seconds, error)."""
    hook_rel = step["hook"]
    hook_path = os.path.join(KIT_ROOT, hook_rel)
    if not os.path.isfile(hook_path):
        return None, 0.0, f"hook not found at {hook_rel}"
    env = os.environ.copy()
    # Ensure hooks resolve project root to our workdir
    env["CLAUDE_PROJECT_DIR"] = workdir
    # Apply scenario env overrides. A multi-step scenario's top-level env applies
    # to every step; a step's own env wins. {PATH} expands to the runner's PATH,
    # so a scenario can put a fake tool ahead of the real one.
    for k, v in {**(base_env or {}), **(step.get("env") or {})}.items():
        env[k] = str(substitute(v, workdir)).replace("{PATH}", os.environ.get("PATH", ""))
    cwd = os.path.join(workdir, step["cwd"]) if step.get("cwd") else workdir
    start = time.monotonic()
    try:
        proc = subprocess.run(
            ["bash", hook_path],
            input=json.dumps(substitute(step.get("payload", {}), workdir)),
            text=True,
            capture_output=True,
            cwd=cwd,
            env=env,
            timeout=HOOK_TIMEOUT,
        )
    except subprocess.TimeoutExpired:
        return None, time.monotonic() - start, f"hook did not return within {HOOK_TIMEOUT}s"
    return proc, time.monotonic() - start, None

def registered_events():
    """Hook script name -> events it is wired to in the kit's settings files."""
    events = {}
    for settings in ("settings.json", "settings.strict.json"):
        with open(os.path.join(KIT_ROOT, ".claude", settings)) as f:
            wired = json.load(f).get("hooks", {})
        for event, groups in wired.items():
            for group in groups:
                for h in group.get("hooks", []):
                    for name in re.findall(r"[\w-]+\.sh", h.get("command", "")):
                        events.setdefault(name, set()).add(event)
    return events

HOOK_EVENTS = registered_events()

# Hooks whose stderr at exit 0 is a debug trail, not a message for Claude.
STDERR_TRAIL_OK = {"stop-gate.sh", "quality-gate.sh", "notify-waiting.sh"}

def check_channel(hook, proc):
    """A hook's message must go where Claude Code delivers it. Exit 2: stderr.
    Exit 0: one JSON object with hookSpecificOutput for the hook's own event;
    plain stdout and a top-level additionalContext are dropped. A systemMessage
    alone is fine: it is for the user. Scripts that are not hooks are skipped."""
    if not hook.startswith(".claude/hooks/"):
        return []
    out = (proc.stdout or "").strip()
    if proc.returncode == 2:
        return [] if (proc.stderr or "").strip() else ["channel: exit 2 without a reason on stderr"]
    if proc.returncode != 0:
        return []
    if not out:
        if (proc.stderr or "").strip() and os.path.basename(hook) not in STDERR_TRAIL_OK:
            return ["channel: stderr at exit 0 never reaches Claude"]
        return []
    try:
        data = json.loads(out)
        if list(data) == ["systemMessage"]:
            return []
        spec = data["hookSpecificOutput"]
        event, context = spec["hookEventName"], spec["additionalContext"]
    except (ValueError, KeyError, TypeError):
        return ["channel: stdout at exit 0 is not hookSpecificOutput JSON with additionalContext"]
    want = HOOK_EVENTS.get(os.path.basename(hook))
    if want and event not in want:
        return [f"channel: hookEventName {event!r}, but the hook runs on {sorted(want)}"]
    if not isinstance(context, str) or not context.strip():
        return ["channel: additionalContext is not a non-empty string"]
    return []

def check_expect(expect, proc, workdir, elapsed):
    failures = []

    # exit_code
    if "exit_code" in expect:
        want = expect["exit_code"]
        if proc.returncode != want:
            failures.append(f"exit_code: want {want}, got {proc.returncode}")

    # stderr_contains
    for needle in expect.get("stderr_contains", []):
        if needle not in (proc.stderr or ""):
            failures.append(f"stderr missing substring {needle!r}")

    # stderr_not_contains
    for needle in expect.get("stderr_not_contains", []):
        if needle in (proc.stderr or ""):
            failures.append(f"stderr unexpectedly contains {needle!r}")

    # stdout_contains
    for needle in expect.get("stdout_contains", []):
        if needle not in (proc.stdout or ""):
            failures.append(f"stdout missing substring {needle!r}")

    # stdout_not_contains
    for needle in expect.get("stdout_not_contains", []):
        if needle in (proc.stdout or ""):
            failures.append(f"stdout unexpectedly contains {needle!r}")

    # stdout_empty
    if expect.get("stdout_empty", False):
        if (proc.stdout or "").strip() != "":
            failures.append(f"stdout expected empty, got {len(proc.stdout)} chars")

    # state_assertions (list of {file, field, value})
    for assertion in expect.get("state", []):
        value, err = load_state_field(
            workdir, assertion["file"], assertion["field"]
        )
        if err:
            failures.append(f"state {assertion['file']}.{assertion['field']}: {err}")
            continue
        # {TMPROOT} in the expected value, e.g. a recorded absolute path
        want = substitute(assertion["equals"], workdir) if "equals" in assertion else None
        if "equals" in assertion and value != want:
            failures.append(
                f"state {assertion['file']}.{assertion['field']}: want {want!r}, got {value!r}"
            )
        if "gte" in assertion and not (isinstance(value, int) and value >= assertion["gte"]):
            failures.append(
                f"state {assertion['file']}.{assertion['field']}: want >= {assertion['gte']}, got {value!r}"
            )

    # A path a hook derives from the payload — a handoff named after the
    # session id, say — is only knowable as a pattern when the scenario
    # deliberately leaves that id out. A plain path without a wildcard resolves
    # to itself, so every existing scenario means exactly what it did before.
    def matches(relpath):
        full = os.path.join(workdir, relpath)
        if not any(ch in relpath for ch in "*?["):
            return [full]
        return sorted(globmod.glob(full))

    # file_grew (audit log line added)
    for fg in expect.get("file_grew", []):
        found = [m for m in matches(fg) if os.path.isfile(m)]
        if not found:
            failures.append(f"file expected to exist: {fg}")
            continue
        if not any(os.path.getsize(m) > 0 for m in found):
            failures.append(f"file expected non-empty: {fg}")

    # file_absent (state cleared / never created)
    for fa in expect.get("file_absent", []):
        present = [m for m in matches(fa) if os.path.exists(m)]
        if present:
            failures.append(f"file expected absent: {fa}")

    # file_contains (a written file has a substring — e.g. a redaction marker)
    for fc in expect.get("file_contains", []):
        found = [m for m in matches(fc["file"]) if os.path.isfile(m)]
        if not found:
            failures.append(f"file expected to exist: {fc['file']}")
            continue
        if not any(
            fc["substr"] in open(m, encoding="utf-8", errors="replace").read()
            for m in found
        ):
            failures.append(f"file {fc['file']} missing substring {fc['substr']!r}")

    # file_not_contains (a written file must NOT leak a substring — e.g. a secret)
    for fc in expect.get("file_not_contains", []):
        for m in matches(fc["file"]):
            if not os.path.isfile(m):
                continue
            if fc["substr"] in open(m, encoding="utf-8", errors="replace").read():
                failures.append(f"file {fc['file']} unexpectedly contains {fc['substr']!r}")

    # max_seconds (the hook returned within a bound — e.g. a check was cut off)
    if "max_seconds" in expect and elapsed > expect["max_seconds"]:
        failures.append(f"hook took {elapsed:.1f}s, want <= {expect['max_seconds']}s")

    # no_process (nothing the hook started is still running — matched with pgrep -f)
    patterns = [substitute(p, workdir) for p in expect.get("no_process", [])]
    if patterns:
        time.sleep(0.3)  # let killed processes finish exiting
    for pattern in patterns:
        found = subprocess.run(["pgrep", "-f", pattern], capture_output=True, text=True)
        if found.returncode == 0:
            failures.append(f"process still running: {pattern!r} (pids {' '.join(found.stdout.split())})")
            subprocess.run(["pkill", "-9", "-f", pattern])  # don't leak into later scenarios

    return failures

def run_scenario(scenario):
    name = scenario["name"]
    workdir = tempfile.mkdtemp(prefix=f"kitbench-{name}-")
    # Provide a "project root" marker so hooks that walk up to find one stop here
    open(os.path.join(workdir, "package.json"), "w").close()

    try:
        write_setup_files(workdir, scenario.get("setup_files"))

        for cmd in scenario.get("setup_commands", []):
            done = subprocess.run(
                ["bash", "-c", substitute(cmd, workdir)],
                cwd=workdir, capture_output=True, text=True,
            )
            if done.returncode != 0:
                return False, [f"setup command failed ({done.returncode}): {cmd}: {done.stderr.strip()[-300:]}"], "", ""

        # A single-hook scenario is a one-step sequence; its setup_files are
        # already written above.
        multi = "steps" in scenario
        steps = scenario["steps"] if multi else [scenario]
        failures, outs, errs = [], [], []
        for i, step in enumerate(steps, 1):
            label = f"step {i}: " if multi else ""
            if multi:
                write_setup_files(workdir, step.get("setup_files"))
            proc, elapsed, err = run_hook(step, workdir, scenario.get("env") if multi else None)
            if err:
                failures.append(label + err)
                break
            outs.append(label + (proc.stdout or ""))
            errs.append(label + (proc.stderr or ""))
            failures += [label + f for f in check_channel(step["hook"], proc)]
            failures += [label + f for f in check_expect(step.get("expect", {}), proc, workdir, elapsed)]

        return (not failures), failures, "\n".join(outs).strip(), "\n".join(errs).strip()
    finally:
        shutil.rmtree(workdir, ignore_errors=True)

scenarios = apply_filter(load_scenarios())
if not scenarios:
    msg = "no scenarios matched"
    if SCENARIO_FILTER or NAME_FILTER:
        msg += f" (filter: scenario={SCENARIO_FILTER!r} name={NAME_FILTER!r})"
    print(msg, file=sys.stderr)
    sys.exit(2)

results = []
for path, scenario in scenarios:
    ok, failures, out, err = run_scenario(scenario)
    results.append({
        "name": scenario["name"],
        "ok": ok,
        "failures": failures,
        "stdout": out,
        "stderr": err,
    })

pad = max(len(r["name"]) for r in results) + 2

if JSON_OUT:
    summary = {
        "total": len(results),
        "passed": sum(1 for r in results if r["ok"]),
        "failed": sum(1 for r in results if not r["ok"]),
        "results": [{k: v for k, v in r.items() if k != "stdout" and k != "stderr"} for r in results],
    }
    print(json.dumps(summary, indent=2))
else:
    print("KitBench")
    print("=" * 40)
    for r in results:
        status = "PASS" if r["ok"] else "FAIL"
        print(f"  {r['name']:<{pad}} {status}")
        if not r["ok"]:
            for line in r["failures"]:
                print(f"    - {line}")
            if VERBOSE:
                if r["stdout"]:
                    print("    stdout:", r["stdout"].rstrip())
                if r["stderr"]:
                    print("    stderr:", r["stderr"].rstrip())
        elif VERBOSE and (r["stdout"] or r["stderr"]):
            if r["stdout"]:
                print("    stdout:", r["stdout"].rstrip())
            if r["stderr"]:
                print("    stderr:", r["stderr"].rstrip())
    print("=" * 40)
    passed = sum(1 for r in results if r["ok"])
    failed = sum(1 for r in results if not r["ok"])
    print(f"  {passed}/{len(results)} PASS  {failed} FAIL")

sys.exit(0 if all(r["ok"] for r in results) else 1)
PY
