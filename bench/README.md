# KitBench

Reproducible eval harness for the kit's behavioural claims.

The kit makes deterministic-enforcement promises (e.g. *"protected changes are blocked"*, *"completion is gated on quality"*, *"Tier 1 boot context is injected"*). KitBench turns those promises into pass/fail scenarios so they can be verified on every PR — no LLM, no network, no hand-waving.

## Run it

```bash
./scripts/run-bench.sh                  # all scenarios
./scripts/run-bench.sh --scenario s01   # one
./scripts/run-bench.sh --filter protect # name contains
./scripts/run-bench.sh --verbose        # print stdout/stderr per scenario
./scripts/run-bench.sh --json           # machine-readable summary
```

Exit codes: `0` all pass, `1` one or more fail, `2` runner error.

Each scenario runs in a **fresh temp directory** — no shared state between scenarios.

## What's covered

| # | Scenario | What it asserts |
|---|---|---|
| s01 | `protect-files-blocks-env` | Edit to `.env` → exit 2 |
| s02 | `protect-files-blocks-composer-lock` | Edit to `composer.lock` → exit 2 *(regression: lock-file bug from v1.10.0 review)* |
| s03 | `protect-changes-blocks-package-json` | Edit to `package.json` → exit 2 |
| s04 | `protect-changes-allows-with-claude-approved` | `CLAUDE_APPROVED=1` + edit `package.json` → exit 0 |
| s05 | `protect-changes-blocks-ci-workflow` | Edit `.github/workflows/ci.yml` → exit 2 *(regression: basename-with-slash bug)* |
| s06 | `protect-changes-blocks-auth-path` | Edit `src/auth/login.ts` → exit 2 |
| s07 | `quality-gate-passes-on-good-py` | Valid `.py` → state status `passed` |
| s08 | `quality-gate-fails-on-broken-py` | Syntax-error `.py` → state status `failed` *(regression: `EXIT_CODE=$?` after `\|\| true` bug)* |
| s09 | `stop-gate-blocks-on-failed-state` | Failed state → exit 2 |
| s10 | `stop-gate-allows-on-passed-state` | Passed state → exit 0 |
| s11 | `stop-gate-bypassed-with-skip-env` | `SKIP_QUALITY_GATE=1` + failed state → exit 0 |
| s12 | `prompt-router-injects-on-auth-inflection` | "authentication" → `additionalContext` non-empty *(regression: word-boundary bug)* |
| s13 | `prompt-router-quiet-on-neutral` | Neutral prompt → empty stdout |
| s14 | `session-start-injects-tier1` | Outputs valid JSON with `additionalContext` referencing `CODEBASE_MAP.md` |
| s15 | `session-end-writes-audit-line` | Appends one line to `reports/session-audit.log` |
| s16 | `session-start-working-tree-silent-on-clean` | Working Tree block stays out of `additionalContext` on a fresh-checkout (no `.git`) session — CLA-28 silent-on-clean guarantee |
| s17 | `lesson-resurface-smoke` | `scripts/lesson-resurface.sh` emits the pointer for an archived lesson matching the query vocabulary AND does NOT leak the lesson body's sentinel phrases — CLA-25 / CLA-32 pointer-only contract |
| s18 | `journal-fold-creates-handoff` | `.claude/hooks/journal-fold.sh` folds a `/note`-populated `.hook-state/session-journal.md` (with findings + decisions) into `tasks/handoff-<session-id>.md` at session end — CLA-33 |
| s19 | `journal-fold-folds-agent-handoff` | `journal-fold.sh` folds a non-empty `.hook-state/agent-handoff.md` (the inter-agent scratchpad) into `tasks/handoff-<session-id>.md` even with no journal present — CLA-37 |
| s20 | `subagent-pre-logs-invocation` | `subagent-pre.sh` (PreToolUse on Task) appends an open telemetry row to `.hook-state/agent-invocations.jsonl` — CLA-38 |
| s21 | `subagent-post-closes-invocation` | `subagent-post.sh` (PostToolUse on Task) closes the latest open telemetry row with `finished_at` + `duration_seconds` — CLA-38 |
| s22 | `session-start-prior-session-verdict-kept` | A prior session's failing verdict doesn't block a new session's stop, and `session-start.sh` keeps it — the prior session's own stop still blocks *(multi-step)* |
| s23 | `protect-changes-build-config-blocks-in-strict` | `CCK_PROTECT_BUILD_CONFIGS=1` + edit `tsconfig.json` → exit 2 — CLA-48 |
| s24 | `protect-changes-build-config-warns-in-standard` | Edit `tsconfig.json` without the env → exit 0 (advisory, no block) — CLA-48 |
| s25 | `protect-changes-allows-ui-component` | Edit `src/components/auth/LoginForm.tsx` → not blocked (UI ≠ auth logic) — CLA-48 |
| s26 | `block-dangerous-rm-system-path` | `sudo rm -rf /etc/nginx` → exit 2 (system path) |
| s27 | `block-dangerous-rm-no-preserve-root` | `rm -rf --no-preserve-root /` → exit 2 |
| s28 | `block-dangerous-allows-project-rm` | `rm -rf node_modules dist` → exit 0 (project-local, allowed) |
| s29 | `block-dangerous-chmod-system` | `chmod -R 777 /etc` → exit 2 (system path) |
| s30 | `block-dangerous-allows-chown-app` | `chown -R deploy:deploy /srv/app` → exit 0 (app path, allowed) |
| s31 | `branch-protect-blocks-push-u-main` | `git push -u origin main` → exit 2 |
| s32 | `branch-protect-blocks-refspec-dest-main` | `git push origin feature:main` → exit 2 (refspec destination is `main`) |
| s33 | `branch-protect-blocks-git-c-push-main` | `git -c color.ui=always push origin main` → exit 2 (`-c` flag can't smuggle past the matcher) |
| s34 | `branch-protect-allows-feature-branch` | `git push -u origin feat/search` → exit 0 (feature branch, allowed) |
| s35 | `conventional-commit-blocks-am-badmsg` | `git commit -am "updated stuff"` → exit 2 (non-conventional message) |
| s36 | `conventional-commit-allows-am-goodmsg` | `git commit -am "feat: add search endpoint"` → exit 0 (conventional message) |
| s37 | `loop-detect-blocks-on-repeated-edit` | Repeated `Edit` to `src/foo.ts` (pre-seeded loop log) → exit 2 |
| s38 | `loop-detect-quiet-on-first-edit` | First `Edit` to `src/bar.ts` → exit 0 (no loop yet) |
| s39 | `mcp-gate-blocks-unlisted-server` | Allowlist present, `mcp__github__*` not listed → exit 2 (blocked) |
| s40 | `mcp-gate-allows-listed-server` | `github` on the allowlist → `mcp__github__*` exit 0 (allowed) |
| s41 | `mcp-gate-inert-without-allowlist` | No allowlist file → exit 0, only the untrusted-input reminder fires |
| s42 | `quality-gate-uses-declared-lint-fail` | `.claude/commands.json` declares `lint: false` → gate runs it, records `failed` |
| s43 | `quality-gate-uses-declared-lint-pass` | `.claude/commands.json` declares `lint: true` → gate runs it, records `passed` |
| s44 | `journal-fold-redacts-secrets` | `journal-fold.sh` masks secret values (`api_key=…`, `Bearer …`) before folding notes into the durable `tasks/handoff-*.md`, leaving prose intact — TAN-4733 |
| s45 | `notify-waiting-noops-when-unconfigured` | No notifier configured → exit 0, nothing sent |
| s46 | `notify-waiting-handles-empty-payload` | Empty Notification payload → exit 0, no crash |
| s47 | `notify-waiting-ntfy-remote-configured` | `ntfy` topic configured → the remote notifier is selected |
| s48 | `notify-waiting-pushover-remote-configured` | Pushover credentials configured → the remote notifier is selected |
| s49 | `session-start-top-rules-clean` | Top Rules inject the rule itself, not the `AUTO-GENERATED` marker comments around it |
| s50 | `session-start-no-top-rules` | Empty Top Rules section → no "Top rules" block at all, not the "*No top rules yet*" placeholder |
| s51 | `quality-gate-worktree-isolation` | A broken edit inside a git worktree is stored in that worktree (not the main checkout) and still blocks the session's stop from either checkout; another session's stop is allowed *(multi-step, real `git worktree add`)* |
| s52 | `quality-gate-fix-unblocks-stop` | Broken edit → stop blocked → file fixed → gate passes → stop allowed *(multi-step)* |
| s53 | `quality-gate-timeout-kills-check` | A hanging declared check is killed at `CCK_QUALITY_GATE_TIMEOUT` together with its background child → status `timeout`, no process left running |
| s54 | `quality-gate-unrelated-pass-keeps-failure` | `a.py` fails, then `b.py` passes → the verdict stays `failed` and stop is blocked on `a.py` *(multi-step)* |
| s55 | `stop-gate-reverifies-stale-file` | A passing file changes without an Edit → stop re-runs its check: broken content blocks, fixed content is allowed *(multi-step)* |
| s56 | `compaction-keeps-failing-verdict` | `session-start` with `source: compact` keeps the per-file state → a failing file still blocks stop *(multi-step)* |
| s57 | `quality-gate-missing-declared-command-errors` | Declared lint isn't installed (exit 127) → status `error`, not `failed`, and stop is blocked *(multi-step)* |
| s58 | `quality-gate-unsupported-file-unverified` | `.rb` after a passing `.py` → recorded `skipped`, Claude told it is NOT verified, listed in `unverified_files`, stop names it without blocking *(multi-step)* |
| s59 | `quality-gate-docs-edit-not-gated` | A Markdown-only edit records nothing and never blocks *(multi-step)* |
| s60 | `quality-gate-shell-syntax` | A broken `.sh` fails `bash -n` |
| s61 | `quality-gate-invalid-commands-json-errors` | Malformed `commands.json` → status `error` and stop blocked; once fixed, stop re-verifies with the declared check and allows *(multi-step)* |
| s62 | `quality-gate-dotnet-build` | `.cs` edit builds the nearest `.csproj` (fake `dotnet` on PATH): good passes, broken fails and blocks stop *(multi-step)* |
| s63 | `quality-gate-dotnet-declared-command` | A declared `typecheck` runs for `.cs` edits instead of the gate's own `dotnet build` |
| s64 | `quality-gate-dotnet-missing-skipped` | No `dotnet` on PATH → `.cs` edit `skipped` (tool-unavailable), reported as NOT verified, never passed *(multi-step)* |
| s65 | `protect-changes-blocks-csproj` | Edit to a `.csproj` → exit 2 (dependency manifest) |
| s66 | `quality-gate-commands-json-unknown-key` | A mistyped key (`typcheck`) in `commands.json` → config `error` naming the key, stop blocked *(multi-step)* |
| s67 | `quality-gate-declared-check-disabled` | `lint: ""` → edit recorded `skipped` (disabled), NOT verified — no guessed check runs |
| s68 | `quality-gate-declared-timeout` | `timeout` in `commands.json` cuts off a slow declared check → status `timeout` |
| s69 | `stop-gate-worktree-cwd-keeps-main-failure` | A failure in the main checkout still blocks a stop whose `cwd` is a git worktree — stop-gate checks `CLAUDE_PROJECT_DIR`'s state and the worktree's *(multi-step, real `git worktree add`)* |
| s70 | `quality-gate-late-pass-keeps-newer-failure` | A slow scope-wide check that passes after a later run of its scope failed doesn't overwrite that failure or re-hash the broken file as verified |
| s71 | `quality-gate-concurrent-runs-keep-every-record` | Twelve concurrent gate runs on broken files → all twelve failures recorded (locked state, unique temp files) and listed at stop |
| s72 | `stop-gate-unreadable-state-blocks` | A torn `quality-gate-state.json` blocks stop with reset instructions instead of reading as empty; a later gate run exits 2 saying it can't record *(multi-step)* |
| s73 | `stop-gate-broken-python3-still-blocks` | A `python3` stub that exits 1 counts as absent: the jq / bash readers see the failed summary and stop is blocked *(multi-step)* |
| s74 | `quality-gate-leftover-process-bounded` | A declared check that exits but leaves a process holding its output: the hook returns within the limit (output goes to a file) |
| s75 | `stop-gate-non-ascii-path-blocks` | A failing file under `Çalışma proj/` with `PYTHONIOENCODING=ascii` still blocks — UTF-8 helper I/O, helper failures fail closed *(multi-step)* |
| s76 | `quality-gate-declared-command-skips-outside-file` | A declared command doesn't verify `../sibling/util.py`: files outside the project root are auto-detected, fail and block *(multi-step)* |
| s77 | `quality-gate-perl-timeout-kills-group` | No python3 / `timeout` on PATH: the perl fallback kills the check's whole process group at the limit → `timeout`, no process left |
| s78 | `quality-gate-commands-json-infinite-timeout` | `"timeout": Infinity` in `commands.json` → config `error`, not a silent 30s default |
| s79 | `quality-gate-commands-json-bom` | A `commands.json` saved with a UTF-8 BOM is valid: the declared lint runs |
| s80 | `quality-gate-unrecorded-result-blocks` | The gate state can't be written → the run is `error`, the hook exits 2 so Claude hears it, and stop blocks on the file until a result is recorded *(multi-step)* |
| s81 | `quality-gate-broken-python3-skips-py` | A `python3` stub and no ruff: a valid `.py` edit is `skipped (tool-unavailable)` — NOT verified, never failed — and stop isn't blocked *(multi-step)* |
| s82 | `quality-gate-unwritable-state-dir-blocks` | A read-only `.hook-state`: the gate exits 2 saying the result can't be recorded, notes the file outside the project, and stop blocks *(multi-step)* |
| s83 | `quality-gate-unrecordable-noted-outside-project` | Nothing can be created in the project: an unedited project stops fine; an edit is noted in `$TMPDIR` and blocks stop *(multi-step)* |
| s84 | `stop-gate-no-python-keeps-every-failure` | No python3 and no jq: `a.sh` fails, `b.sh` passes → stop still blocks on `a.sh` (plain per-file log) *(multi-step)* |
| s85 | `stop-gate-no-python-reverifies-stale-file` | No python3: a passing file changed without an Edit is re-verified at stop — broken blocks, fixed is allowed *(multi-step)* |
| s86 | `stop-gate-no-python-per-file-state-fail-closed` | A per-file state that needs python3, read without it: blocks the session it holds records for, not a later session *(multi-step)* |
| s87 | `stop-gate-sees-edits-in-other-worktrees` | The session edits a file in another git worktree by absolute path: its stop (cwd = main) blocks on it; another session's doesn't *(multi-step)* |
| s88 | `stop-gate-renamed-file-keeps-scope-failure` | A scope-wide declared check fails, then the file is renamed: the failure still blocks stop |
| s89 | `stop-gate-deleted-file-clears-file-check` | A per-file check's failure goes away with the deleted file (guard for s88) |
| s90 | `session-start-keeps-other-sessions-failures` | Session B's SessionStart keeps session A's failure: B's stop is allowed, A's is blocked *(multi-step)* |
| s91 | `quality-gate-leftover-not-waited-for` | A finished check leaves a SIGTERM-ignoring process: the hook doesn't wait out a kill grace (the group is killed only on timeout) |
| s92 | `quality-gate-sigterm-ends-check` | SIGTERM to the gate mid-check ends the check and leaves no output file; stop re-verifies the run |
| s93 | `stop-gate-reverify-budget` | Two stale files, a 3s check, `CCK_STOP_REVERIFY_BUDGET=2`: re-verification stops at the budget and both files block *(multi-step)* |
| s94 | `stop-gate-no-python-mixed-sessions-fail-closed` | Without python3 or jq, a failing record with no session (or `"-"`) alongside another session's passing record still blocks *(multi-step)* |
| s95 | `session-start-clears-pre-v2-summary` | A pre-v2 `last_quality_gate.json` (no session_id) doesn't block a fresh session's first stop *(multi-step)* |
| s96 | `quality-gate-sigterm-spares-caller` | SIGTERM to the gate ends only the check: the caller's process group, which the hook shares, survives *(multi-step)* |
| s97 | `test-first-nudges-source-without-test` | A source file written with no test anywhere is recorded in `test-first-pending.tsv` and nudged once |
| s98 | `test-first-nudges-once-per-file` | The same file edited again stays silent — one nudge per file, not one per edit *(multi-step)* |
| s99 | `test-first-clears-when-test-written` | Writing the matching test file drops the pending line *(multi-step)* |
| s100 | `test-first-quiet-when-test-exists` | A sibling test already on disk: nothing recorded, nothing said |
| s101 | `test-first-gate-quiet-by-default` | A pending file with no `CCK_TEST_FIRST`: the stop is allowed and silent — advisory by default |
| s102 | `test-first-gate-blocks-in-strict` | `CCK_TEST_FIRST=strict`: the stop is blocked, naming the file and the escape *(multi-step)* |
| s103 | `test-first-gate-skip-env` | Strict plus `SKIP_TEST_FIRST=1`: the stop is allowed |
| s104 | `test-first-gate-other-session-pending` | Strict, but the pending line belongs to another session: this stop is allowed |
| s105 | `test-first-ignores-non-source` | A `.md` and a `.sh` edit: no language convention to ask about, so nothing is recorded *(multi-step)* |
| s106 | `test-first-gate-clears-when-test-appears` | Strict, and the test appeared without an Edit (Bash, codegen): the disk settles the record, so the stop is allowed |
| s107 | `test-first-gate-unreadable-state-blocks` | Strict, and the pending list exists but can't be read: an unreadable list is not an empty one, so the stop is blocked |
| s108 | `test-first-gate-unreadable-state-quiet-by-default` | The same broken state without the strict profile: the hook returns before it can block |
| s109 | `commands-json-test-file-key-accepted` | `test-file` validates as a declared command like the others, not as a typo *(multi-step)* |
| s110 | `commands-json-test-file-needs-placeholder` | `test-file` without `{file}` is a config error naming the placeholder: it would run the whole suite on every edit |
| s111 | `test-run-runs-related-test` | A source edit runs the declared `test-file` command on the related test, and the pass is logged with both paths |
| s112 | `test-run-records-failure` | A failing related test is logged as `failed` and said out loud — the red bar the edit earned |
| s113 | `test-run-no-related-test-logs-nothing` | No test for the edited file: nothing is run and nothing is logged (`test-first.sh` already owns that case) |
| s114 | `test-run-absent-key-is-off` | No `test-file` key: the hook is off, and no command is guessed |
| s115 | `test-run-key-off-logs-nothing` | `test-file` declared as `""`: the project turned the per-edit run off, and the log stays absent |
| s116 | `test-run-on-test-file-edit` | Editing the test itself runs it too, with no source path — otherwise a test's first run could never be red |
| s117 | `test-run-does-not-touch-quality-gate-state` | A test run does not overwrite the quality gate's record for the same file: its failing typecheck still blocks the stop *(multi-step)* |
| s118 | `test-run-path-with-spaces` | A test path with a space and a quote reaches the command intact |
| s119 | `test-run-timeout-logged-as-timeout` | A command past `CCK_TEST_RUN_TIMEOUT` is killed, logged as `timeout`, and leaves no process behind |
| s120 | `red-evidence-first-run-green-warns` | A test that passed the first time it ran this session is called out: never red is never trusted |
| s121 | `red-evidence-red-then-green-is-quiet` | The same test after a red run: the loop closed, so nothing is said |
| s122 | `test-first-gate-failed-test-blocks-in-strict` | `CCK_TEST_FIRST=strict` and a red run in the log: the stop is blocked, naming the test and the escape |
| s123 | `test-first-gate-failed-test-quiet-by-default` | The same red run without the strict profile: the stop is allowed — advisory by default |
| s124 | `test-first-gate-unreadable-run-log-blocks` | Strict, and the run log exists but can't be read: an unreadable log is not an empty one, so the stop is blocked |
| s125 | `test-first-gate-latest-run-wins` | Strict, and a test that went red then green: the latest line is the verdict, so the stop is allowed |
| s126 | `test-first-gate-other-session-red-run` | Strict, but the red run belongs to another session in the same checkout: this stop is allowed |
| s127 | `test-run-placeholder-less-key-is-off` | A `test-file` command with no `{file}`: nothing runs and nothing is logged — the config error is the quality gate's to report |
| s128 | `commit-gate-passes-other-bash` | A Bash command that isn't a commit (`git status`, a test run) under strict: the gate never looks at it |
| s129 | `commit-gate-silent-when-clean` | A commit with every check passed and no red test: not one word, by design |
| s130 | `commit-gate-warns-on-failed-check` | Default profile, a failed check on an edited file: the commit goes through with a warning naming the file |
| s131 | `commit-gate-blocks-failed-check-strict` | The same failed check under `CCK_TEST_FIRST=strict`: the commit is blocked, naming the file and `SKIP_QUALITY_GATE=1` |
| s132 | `commit-gate-warns-on-red-test` | Default profile, a red run in the log: the commit goes through with a warning naming the test |
| s133 | `commit-gate-blocks-red-test-strict` | The same red run under strict: the commit is blocked, naming the test and `SKIP_TEST_FIRST=1` |
| s134 | `commit-gate-green-after-red-passes` | Strict, and a test that went red then green: the latest line is the verdict, so the commit passes |
| s135 | `commit-gate-stale-record-never-blocks` | Strict, and a file changed since its last check: stale is mentioned and never blocks — re-verifying is `stop-gate.sh`'s job, with a budget |
| s136 | `commit-gate-skip-env-bypasses` | `SKIP_QUALITY_GATE=1` over a failed check under strict: the commit passes, which is also how a scripted commit gets through |
| s137 | `commit-gate-other-session-record-passes` | Strict, but the failed check belongs to another session in the same checkout: this commit is allowed |
| s138 | `commit-gate-unreadable-state-blocks-strict` | Gate state that exists and can't be read: a warning by default, a block under strict — unreadable is not clean |
| s139 | `commit-gate-amend-is-gated` | `git commit --amend --no-edit` over a red test: an amend is a check-in too, so it is gated the same way |
| s140 | `next-red-test-writes-handoff` | A session ending on red: the handoff names the test, its status, and the command that re-runs it |
| s141 | `next-red-test-silent-when-green` | A session ending green: no handoff file is written, so "a handoff exists" still means "the session was interrupted" |
| s142 | `next-red-test-redacts-detail` | A test whose output carried a key: the handoff line is redacted before it is written |
| s143 | `next-red-test-no-session-id-still-writes` | A SessionEnd payload with no `session_id`: the handoff gets a timestamp name and the red record still counts — a missing id counts everywhere |
| s144 | `branch-protect-allows-pr-base-after-push` | `git push -u origin feat/x && gh pr create --base main` → exit 0 (the `--base main` of a later command is not the push target) |
| s145 | `branch-protect-blocks-plain-push-main` | `git push origin main` → exit 2 |
| s146 | `branch-protect-blocks-push-main-after-cd` | `cd x && git push origin main` → exit 2 (each push is judged in its own segment) |
| s147 | `branch-protect-blocks-head-refspec-main` | `git push origin HEAD:main` → exit 2 |
| s148 | `branch-protect-blocks-force-push` | `git push --force origin feat/x` → exit 2 |
| s149 | `branch-protect-allows-force-with-lease` | `git push --force-with-lease origin feat/x` → exit 0 |
| s150 | `branch-protect-allows-rm-f-after-push` | `git push origin feat/x && rm -f tmp.log` → exit 0 (the `-f` of a later command is not a force push) |
| s151 | `branch-protect-blocks-force-after-lease` | A lease push then `git push --force` in the next segment → exit 2 (one lease doesn't exempt another push) |
| s152 | `branch-protect-blocks-git-C-push-main` | `git -C ../web push origin main` → exit 2 (`-C dir` can't smuggle past the matcher) |
| s153 | `branch-protect-blocks-main-after-quoted-separator` | `git push -o 'ci.skip;x' origin main` → exit 2 (a quoted `;` doesn't cut the push) |
| s154 | `branch-protect-blocks-main-after-redirect` | `git push 2>&1 origin main` → exit 2 (the `&` of `2>&1` doesn't cut the push) |
| s155 | `branch-protect-allows-pr-base-after-redirected-push` | `git push origin feat/x 2>&1 && gh pr create --base main` → exit 0 |
| s156 | `protect-files-blocks-env-read` | Read of `.env` → exit 2 (reads of secret files are blocked, not just edits) |
| s157 | `protect-files-allows-env-example-read` | Read of `.env.example` → exit 0 |
| s158 | `protect-files-allows-lockfile-read` | Read of `package-lock.json` → exit 0 (lock files are write-protected only) |
| s159 | `protect-files-blocks-grep-env-glob` | Grep with glob `.env*` → exit 2 (a glob filter can reach `.env` without a path) |
| s160 | `protect-files-blocks-grep-ssh-dir` | Grep over `.ssh/` → exit 2 |
| s161 | `protect-files-blocks-grep-brace-glob` | Grep with glob `*.{pem,key}` → exit 2 (each `{a,b}` alternative is judged) |
| s162 | `protect-files-allows-grep-negated-glob` | Grep with glob `!*.pem` → exit 0 (a negated glob excludes those files) |
| s163 | `protect-files-allows-grep-source-glob` | Grep over `src/` with glob `*.{ts,tsx}` → exit 0 |
| s164 | `protect-files-allows-public-cert-read` | Read of a `.pem` holding only a certificate → exit 0 |
| s165 | `protect-files-blocks-private-key-pem-read` | Read of a `.pem` holding a private key → exit 2 |
| s166 | `protect-files-allows-ssh-pub-read` | Read of `.ssh/id_ed25519.pub` → exit 0 |
| s167 | `protect-files-blocks-ssh-private-key-read` | Read of a private key under `.ssh/` with a non-`id_*` name → exit 2 |
| s168 | `protect-files-blocks-relative-ssh-edit` | Edit of relative `.ssh/config` → exit 2 *(regression: the directory check needed a leading slash)* |
| s169 | `protect-files-blocks-raw-key-read` | Read of a `.key` with no PEM armor (Rails `master.key`) → exit 2 |
| s170 | `protect-files-blocks-grep-nested-brace-glob` | Grep with glob `{src,lib}/{.env,x}` → exit 2 (every brace group is expanded) |
| s171 | `block-dangerous-checkout-discard` | `git checkout -- .` → exit 2 (discards uncommitted changes) |
| s172 | `block-dangerous-restore-file` | `git restore src/app.ts` → exit 2 (overwrites the working-tree file) |
| s173 | `block-dangerous-allows-restore-staged` | `git restore --staged src/app.ts` → exit 0 (only unstages) |
| s174 | `block-dangerous-stash-drop` | `git stash drop stash@{0}` → exit 2 (deletes stashed work) |
| s175 | `block-dangerous-gh-pr-merge` | `gh pr merge 42 --squash` → exit 2 (merging is the user's call) |
| s176 | `block-dangerous-allows-branch-switch` | `git checkout -b feat/x && git checkout main` → exit 0 (switching branches is allowed) |
| s177 | `block-dangerous-git-global-option` | `git -C packages/api reset --hard` → exit 2 (a global option before the subcommand doesn't hide it) |
| s178 | `block-dangerous-checkout-bare-path` | `git checkout src/app.ts` with the file on disk → exit 2 (a path, not a branch) |
| s179 | `block-dangerous-allows-quoted-mention` | `git commit -m "… git checkout -- . …"` → exit 0 (a quoted mention isn't a run) |
| s180 | `block-dangerous-switch-discard-changes` | `git switch --discard-changes main` → exit 2 (same effect as checkout -f) |
| s181 | `protect-changes-blocks-settings-json` | Edit `.claude/settings.json` → exit 2 (Claude Code config) |
| s182 | `protect-changes-blocks-hook-script` | Write `.claude/hooks/project/my-gate.sh` → exit 2 (hook script) |
| s183 | `protect-changes-blocks-user-settings-mixed-case` | Edit `~/.Claude/Settings.Local.json` → exit 2 (user settings, any case) |
| s184 | `protect-changes-allows-settings-with-claude-approved` | Edit `.claude/settings.json` with `CLAUDE_APPROVED=1` → exit 0 |
| s185 | `protect-changes-allows-claude-agents` | Edit `.claude/agents/reviewer.md` → exit 0 (not a hook or settings file) |
| s186 | `protect-changes-blocks-settings-path-variant` | Edit `.claude/skills/..//settings.json` → exit 2 (path normalised before matching) |
| s187 | `protect-changes-blocks-commands-json` | Write `.claude/commands.json` → exit 2 (the gates' own commands) |
| s188 | `protect-changes-allows-agent-handoff` | Write `.hook-state/agent-handoff.md` → exit 0 (handoff notes stay editable) |
| s189 | `stop-gate-gives-up-after-retry-cap` | Same stop-gate block 3× while continuing → the 4th stop is let through with a systemMessage, once |
| s190 | `stop-gate-new-turn-blocks-again` | After giving up, the next turn's first stop (`stop_hook_active` false) blocks again |
| s191 | `stop-gate-retry-cap-off` | `CCK_STOP_RETRY_CAP=0` → no cap: every repeat blocks |
| s192 | `test-first-gate-gives-up-after-retry-cap` | Strict test-first-gate: same block 3× while continuing → let through, handoff note written |
| s193 | `protect-changes-allows-security-doc-page` | Edit `security/threat-model.md` → exit 0 (docs under auth/security paths aren't auth logic) |
| s194 | `protect-changes-still-blocks-security-code` | Edit `security/auth/login.ts` and `src/security/Policy.java` → exit 2 |
| s195 | `protect-changes-allow-file-exempts-glob` | `.claude/protect-changes.allow` with `security/*.yml`: `security/config.yml` → 0, `src/auth/session.ts` still → 2 |
| s196 | `protect-changes-allow-file-never-exempts-config` | Allow file with `*`: the allow file itself and `.claude/hooks/**` still → 2 |
| s197 | `secret-scan-warns-claude` | Connection string in the written file → exit 0, warning as `additionalContext` |
| s198 | `unicode-scan-warns-claude` | Zero-width space in the written file → exit 0, warning as `additionalContext` |
| s199 | `bash-budget-warns-claude` | Bash output over the threshold → exit 0, warning as `additionalContext` |
| s200 | `read-budget-warns-claude` | Read output over the threshold → exit 0, warning as `additionalContext` |
| s201 | `loop-detect-warns-claude` | 4th edit of the same file → exit 0, warning as `additionalContext` |
| s202 | `glob-guidance-merges-nudges` | Test file under `migrations/` → both nudges in one JSON object |
| s203 | `session-start-context-survives-special-chars` | Compaction with a long journal → valid JSON, journal cut, closing line kept |
| s204 | `prompt-router-output-is-valid-json` | Several reminders at once → one valid JSON object |
| s205 | `skill-reminders-reach-claude` | The optional skill-compliance and skill-extract-reminder hooks reach Claude |

## Add a scenario

Drop a JSON file in `bench/scenarios/sNN-<name>.json`:

```json
{
  "name": "sNN-short-descriptive-slug",
  "hook": ".claude/hooks/<your-hook>.sh",
  "setup_files": {
    "<relpath inside temp dir>": "<file content>"
  },
  "env": { "VAR": "value" },
  "payload": { "tool_name": "Edit", "tool_input": { "file_path": "{TMPROOT}/x" } },
  "expect": {
    "exit_code": 2,
    "stderr_contains": ["BLOCKED"],
    "stdout_contains": [],
    "stdout_not_contains": [],
    "stdout_empty": false,
    "stderr_not_contains": [],
    "state": [
      { "file": ".hook-state/<state>.json", "field": "status", "equals": "failed" }
    ],
    "file_grew": ["reports/session-audit.log"]
  },
  "notes": "Optional human-readable context — especially useful for regression scenarios."
}
```

Variables, substituted in `payload`, `env` values, `setup_files` contents and `setup_commands`:
- `{TMPROOT}` — the per-scenario temp directory (e.g. for absolute paths inside payload)
- `{KIT_ROOT}` — the kit checkout root

Every scenario also checks where a hook sends its message: at exit 2 the reason must be on stderr, and at exit 0 stdout must be one `hookSpecificOutput` object for the event the hook is wired to (or a lone `systemMessage` for the user). Stderr at exit 0 fails too, except in the hooks listed in `STDERR_TRAIL_OK`, which use it as a debug trail. Anything else never reaches Claude.

All `expect.*` keys are optional. The minimum useful assertion is `exit_code`. Two more exist for bounded runs: `max_seconds` (the hook returned within N seconds) and `no_process` (no process whose command line matches these `pgrep -f` patterns is still running).

The file assertions — `file_grew`, `file_absent`, `file_contains`, `file_not_contains` — take a path relative to the workdir, and a path containing `*`, `?` or `[` is matched as a glob instead: `tasks/handoff-*.md` for a file a hook names after something the scenario deliberately left out of the payload. A glob is satisfied by any match (and `file_absent` by no match at all); a path without a wildcard means exactly the file it names, as before.

### Multi-step scenarios

When behavior spans several hook runs — a failed gate blocking stop until the file is fixed — replace the top-level `hook` / `payload` / `env` / `expect` with a `steps` list of them. Steps share one workdir and run in order; each can add `setup_files` (written just before it runs) and `cwd` (relative to the workdir). `setup_commands` run once in the workdir before the first step, for what files can't express:

```json
{
  "name": "sNN-short-descriptive-slug",
  "setup_commands": ["git init -q ."],
  "steps": [
    {
      "hook": ".claude/hooks/quality-gate.sh",
      "setup_files": { "src/app.py": "def hello(\n" },
      "payload": { "tool_name": "Edit", "tool_input": { "file_path": "{TMPROOT}/src/app.py" } },
      "expect": { "exit_code": 0 }
    },
    { "hook": ".claude/hooks/stop-gate.sh", "payload": {}, "expect": { "exit_code": 2 } }
  ]
}
```

Failures are reported per step (`step 2: exit_code: want 2, got 0`). A multi-step scenario's top-level `env` applies to every step (a step's own `env` wins), and `{PATH}` in an env value expands to the runner's `PATH` — so `"PATH": "{TMPROOT}/bin:{PATH}"` puts a fake tool from `setup_files` ahead of the real one (make it executable in `setup_commands`).

## What it deliberately does not do

- **No LLM-graded evals.** Hooks are deterministic shell scripts; their behaviour is grounded in exit codes and state-file content. LLM grading would re-introduce non-determinism.
- **No session replay.** The harness invokes hooks directly — one, or a short `steps` sequence — not a full Claude Code session.
- **No cross-tool coverage.** Adapters for Cursor/Codex/Devin are out of scope.
- **No remote scoreboard.** The bench prints results to stdout; CI's check status is the scoreboard.

## Why this exists

The kit's commitment is *"deterministic enforcement"* (ADR-003). Without a bench, that commitment is a vibe. KitBench turns the commitment into a contract — and every PR that touches a hook re-asserts it.

Past bugs that KitBench would have caught (and that several scenarios above directly regression-cover):

- v1.10.0: `composer.lock` slipped through `protect-files` (s02)
- v1.10.0: `EXIT_CODE=$?` after `|| true` always reported "passed" (s08)
- v1.10.0: basename-only match missed `.github/workflows/ci.yml` (s05)
- v1.10.0: word-boundary regex in `prompt-router.sh` rejected "authentication" (s12)
