# Sandbox and Cloud Sessions

> For people setting the kit up. It says where the kit's guards stop, and what covers the rest.

The kit's hooks and `deny` rules look at a command **before** it runs. They match text, so a script that Claude writes and then runs, or a test that shells out, gets past them. Claude Code's sandbox works one level down: the operating system limits what a Bash command, and everything it starts, can write and which hosts it can reach. The two add up; neither replaces the other.

---

## Turn it on for yourself

The sandbox is off by default, and the kit doesn't turn it on: it needs extra packages on Linux, doesn't run on native Windows, and breaks some tools (Docker, most database drivers). It's a choice per person, so it goes in your own `~/.claude/settings.json`, where it covers every project:

```json
{
  "sandbox": {
    "enabled": true,
    "allowUnsandboxedCommands": false,
    "credentials": {
      "files": [{ "path": "~/.npmrc", "mode": "deny" }],
      "envVars": [{ "name": "GITHUB_TOKEN", "mode": "deny" }]
    }
  }
}
```

- **`allowUnsandboxedCommands: false`**: a command the sandbox blocks can't be retried outside it. The default is `true`. Set here, your `false` also beats a project's `true` (Claude Code 2.1.285 or later).
- **`credentials`**: SSH keys and the main cloud logins are hidden already (2.1.341 or later). npm, `gh` and Docker logins and your exported variables are not, so list the ones you have. A command that needs one of them (`npm publish`, `gh pr create`) then has to be run by you.
- **`failIfUnavailable: true`** (optional): Claude Code refuses to start when the sandbox can't. Without it, commands run unsandboxed.

To try it in one project first, run `/sandbox`; it writes to that project's `.claude/settings.local.json`. Linux and WSL2 need `bubblewrap` and `socat`.

**Check that it works.** In Manual mode, in a project that isn't your home folder, ask Claude to run `touch ~/sandbox-probe`. It should fail with `Operation not permitted` (macOS) or `Read-only file system` (Linux).

---

## What stays outside it

The sandbox covers commands Claude runs through the shell. These run with your full access:

| Outside the sandbox | What covers it |
|---|---|
| Read, Edit, Write, WebFetch, WebSearch | Permission rules, `protect-files`, `protect-changes` |
| MCP servers on your machine | `/mcp-audit` and the MCP allowlist |
| Commands you type with `!` | You |
| Hooks, **including the kit's own**, and the status line command | Next section |

Claude Code's docs say it isn't a security boundary. For code you don't trust, use a container or a VM.

### The kit's hooks run your project's code

Some hooks run the project's own tools, and hooks aren't sandboxed. A test, a lint config or a build script that Claude has just edited then runs with your full access:

| Hook | Runs | Turn it off |
|---|---|---|
| `quality-gate` (after an edit), `stop-gate` (re-checks at stop) | Type check, lint or build: `typecheck` / `lint` in `.claude/commands.json`, or a per-language default | Set `"typecheck": ""` and `"lint": ""` |
| `test-run` (after an edit to a test file, or to a source file that has one) | `test-file` in `.claude/commands.json` | Leave `test-file` out, or set it to `""` |
| `auto-lint`, `auto-format` | The project's linter or formatter | On in the strict profile only. Remove them from `.claude/settings.json` |

An empty value turns the check off, and the edit is recorded as not verified, so run the checks through Claude's shell instead, where they are sandboxed. Shell files keep their syntax check (`bash -n`), which doesn't run the file. An edit outside the project folder, in another worktree for example, ignores these values and still uses the per-language default.

Several hooks also call `git`. A sandboxed command can write to parts of `.git`, and a file planted there can make a later `git` run a program outside the sandbox. Listing `.git` under `sandbox.filesystem.denyWrite` closes that, but then Claude can't commit.

For most projects the default is the right trade: you'd run the same tests yourself. Turn the hooks off when you work on code you don't trust.

---

## A project can loosen it

Project settings beat yours, so a repository can weaken a sandbox you turned on. `./scripts/doctor.sh` warns about these:

- **`"enabled": false` in `.claude/settings.json`**: turns the sandbox off for everyone who opens the project, unless their own `.claude/settings.local.json` turns it on.
- **`excludedCommands` that can run any code**: `npm *`, `pytest *`, `bash *`, `make *`, `./script.sh`. Whatever Claude writes into a test or a script then runs outside. Keep entries narrow and about a tool that can't work inside, such as `docker compose *`.
- **`filesystem.allowWrite` with `/` or `~`**: opens the whole disk or home folder, including the shell startup files that run outside the sandbox later.
- **`enableWeakerNestedSandbox`, `enableWeakerNetworkIsolation`, `network.allowAllUnixSockets`**: each lowers the isolation itself.

It can't judge a single folder in `allowWrite` or a host in `network.allowedDomains`, so read those yourself.

---

## Cloud sessions

The kit's hooks and permission rules live in `.claude/settings.json`. Not every cloud session reads it:

| Where Claude runs | `CLAUDE.md` | Hooks, `deny` / `ask` rules |
|---|---|---|
| Your machine, including a Remote Control session | Yes | Yes |
| Cloud session with one repository, none added later | Yes | Yes (`allow` rules don't apply) |
| Cloud session with several repositories | Yes | **No** |
| Cloud thread in a Project | Yes | **No** |

In the last two, nothing blocks an edit to a protected file, and nothing stops a turn that ends on a failing check. Only the written rules in `CLAUDE.md` are left, so:

- Put the checks that matter in CI and branch protection, and review the PR yourself.
- To have the hooks in a Project, run the thread as a Remote Control session on your own computer.

---

## References

Setting names and defaults change between versions; the official pages are the source:

- [Sandboxing](https://code.claude.com/docs/en/sandboxing) and [sandbox settings](https://code.claude.com/docs/en/settings-reference)
- [What cloud environments load](https://code.claude.com/docs/en/cloud-environments)
- [What Project threads load](https://code.claude.com/docs/en/claude-projects)
