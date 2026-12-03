# agentws

**Run many AI coding agents on one repo without them overwriting each other.**

Two agents in one checkout is a data-loss event. `agentws` gives every agent its
own isolated checkout of your repo (a *slot*) and a lock that says who holds it.
Agents claim a free slot, work on their own branch, and hand the slot back when
the PR merges. It works with Claude Code, Codex, GitHub Copilot CLI, Cursor, and
Gemini CLI, and with anything else that can run a shell command.

- **Safe by default.** A lock is only freed when its owner is provably dead.
  Agents cannot force their way into a busy slot.
- **Nothing to run.** One bash script and a lock file per slot. No daemon, no
  server, no account, no telemetry.
- **Any git host.** Plain git only: GitHub, GitLab, Azure DevOps, Bitbucket, or
  a bare repo.

## Install

```bash
curl -fsSL https://raw.githubusercontent.com/esola-thomas/agentws/main/install.sh | bash
```

This installs the CLI into `~/.local/bin` and connects every AI tool it finds:
MCP server, agent skill, and (for Claude Code) a session-start hook that shows
the farm and a guard hook that enforces the slot contract inside a slot. The
install checks for a new release once a day and, with your approval, updates
to it.

Requirements: bash, git, and jq. Linux, macOS, or WSL2.

## Use

```bash
cd ~/code/myrepo
agentws init          # creates ~/code/myrepo-ws with 3 slots
agentws status        # who holds what
agentws sync          # fetch everywhere; park the reference slot at origin/<default>
```

`sync` updates remote-tracking refs and the reference slot only. It never
moves a work slot or your branch; `agentws refresh` advances idle slots.
Reference submodule checkout lag is repaired automatically. Submodules with
uncommitted content or HEAD commits not on any remote branch are named and
refused without discarding their work.

That is the whole setup. Start your agents as usual. They see the farm, claim a
slot, work in it, and recycle it. You never assign directories by hand.

What an agent does, whether through MCP or a shell:

```bash
eval "$(agentws claim 'fix the parser' --print-env)"   # lock a free slot
cd "$AGENTWS_WS" && git checkout -b fix/parser origin/main
# ... work, commit, push, open a PR ...
agentws recycle "$AGENTWS_SLOT"                         # after merge: reset and release
```

Chain commands that need the lock with `&&`, not `;`, so a refused claim stops
the chain. `claim --slot N` takes one specific slot; after a session restart,
`AGENTWS_PID=$$ agentws lock --takeover N` re-binds your own lock.

## Connected tools

| Tool | What `agentws setup` adds |
|---|---|
| Claude Code | MCP server (user scope), `/agentws` skill, SessionStart and PreToolUse hooks |
| Codex CLI | MCP server in `~/.codex/config.toml`, skill in `~/.agents/skills` |
| GitHub Copilot CLI | MCP server in `~/.copilot/mcp-config.json`, skill |
| Cursor | MCP server in `~/.cursor/mcp.json`, skill |
| Gemini CLI | MCP server in `~/.gemini/settings.json`, skill |
| Anything else | Reads [AGENTS.md](AGENTS.md) and calls `agentws --json` |

Installed a new tool later? Run `agentws setup`. Check the wiring with
`agentws setup --check`, and undo it with `agentws setup --remove`.

### Claude Code plugin

This repository is also a Claude Code plugin. Add its marketplace and install
the plugin in Claude Code:

```text
/plugin marketplace add esola-thomas/agentws
/plugin install agentws@agentws
```

The plugin provides `/agentws:init` for an interactive farm setup and
`/agentws:agentws` for the slot lifecycle. Installing the plugin provides
skills; its package contains no CLI executables. Install the CLI separately,
then run `agentws setup claude` to register the MCP server and hooks.

## Updates

A managed install checks for a new release once a day and never installs it
unasked: your agent sees a notice at session start and asks you to update
(`agentws update`), skip that version (`agentws update --skip <version>`), or
opt in to automatic updates applied by scheduled `tend` (`agentws update --auto
on`). `agentws update --check` reports, `agentws update --notify off` silences
it, and `agentws version` shows what you run. `AGENTWS_NO_AUTO_UPDATE=1` turns
background checks off, and `AGENTWS_UPDATE_CHANNEL=main` follows `main` instead
of releases. Updates only fast-forward and never touch a checkout you cloned
yourself.

## Optional maintenance

```bash
agentws tend --check            # report only; no updates or repairs
agentws tend --dry-run          # preview maintenance
agentws tend                    # run safe maintenance now
agentws tend schedule install   # user timer, cron fallback, or launchd
agentws tend schedule status
agentws tend schedule uninstall
```

The default interval is 15 minutes. Refresh and reaping are enabled. Reaping
recycles a slot only when its lock is stale or absent, its branch is merged or
gone upstream, its tree is clean, and nothing on it is missing from origin;
every other stale lock is reported for manual review. Environment provisioning
and self-updates require explicit config opt-ins.
For one pass, `--no-refresh`, `--reap` / `--no-reap`, `--fix-env` /
`--no-fix-env`, and `--self-update` / `--no-self-update` override config.
Active locks and real uncommitted changes are never overridden. No daemon or
provider lock access is added. See [the reference](docs/REFERENCE.md#maintenance).

## Learn more

- [AGENTS.md](AGENTS.md): the contract agents follow
- [docs/REFERENCE.md](docs/REFERENCE.md): commands, configuration, platforms, non-goals
- [docs/LOCKING.md](docs/LOCKING.md): how a lock is judged dead
- [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md): core, providers, MCP server
- [CONTRIBUTING.md](CONTRIBUTING.md)

MIT licensed.
