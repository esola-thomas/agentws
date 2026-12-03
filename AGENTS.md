# agentws for AI agents

This file is for the coding agent reading it: Claude Code, Codex, Copilot CLI,
Cursor, Aider, or anything else that can run a shell command. It is the whole
contract. Nothing in the rest of the repo overrides it.

## When this applies

If `agentws status` prints a table, or `AGENTWS_CONFIG` is set, you are on a
machine with a slot farm: a set of isolated checkouts, each claimable by
exactly one agent at a time. On such a machine:

- Never edit files inside a slot you do not hold the lock on.
- Never create ad-hoc `git worktree`s or clones of the farmed repository when
  a free slot exists. Claim a slot instead.
- If `agentws` is not installed at all, none of this applies; use plain git.

## The ritual

```bash
export AGENTWS_PID=$$                        # the shell that outlives the task
export AGENTWS_OWNER="<harness>:<task>"      # e.g. claude:mc7-mission-home

eval "$(agentws claim '<one-line task>' --print-env)"
cd "$AGENTWS_WS"                             # also exported: AGENTWS_SLOT, WS,
                                             # AGENTWS_LABEL (e.g. myrepo_3)

# 0. Read the claim notice (stderr). Suffix anything you create outside the
#    checkout (databases, containers, temp dirs, ports) with AGENTWS_LABEL so
#    parallel slots never share it. A Claude Code worker inside the slot
#    gets the same notice from the session-start hook (`agentws setup`).

# 1. Bootstrap BEFORE the first build or test. The claim envelope carries a
#    provider hint: agentws claim '<task>' --json | jq -r .data.bootstrap_hint
#    If it is empty, follow the project's own setup doc. A slot whose first
#    quality gate fails on missing tooling is a bootstrap you skipped.

# 2. Branch immediately. An idle slot is parked detached at origin/<default>;
#    a commit made there belongs to no branch.
git checkout -b <branch> origin/<base>

# 3. Work. Commit. Push. Open the PR the way the project says to.
#    Write every artifact of the task in your session folder (see "Session
#    artifacts"), and checkpoint at each milestone so a resumed or
#    replacement session knows where the task stands:
agentws checkpoint set --phase '<phase>' --pr '<url>' --next '<next step>'
agentws checkpoint show                      # on resume; also prints what the
                                             # previous owner left

# 4. After the PR merges (or when abandoning the task):
agentws recycle "$AGENTWS_SLOT"              # fetch, park at origin/<default>,
                                             # delete the task branch, release
```

`agentws done` is the same command as `recycle`. Untracked files block
recycling; pass `--clean-untracked` only for files you created.

To take one specific slot, `agentws claim --slot N '<task>'` has the same
refusals and output as `claim`. After your session restarts, re-bind the lock
you already own instead of unlocking and relocking:

```bash
export AGENTWS_PID=$$                        # the new long-lived shell
agentws lock --takeover "$AGENTWS_SLOT"      # same owner only; keeps the reason
```

## Session artifacts

The first claim (or lock) of an agent session creates an **agentws session**:
a folder beside the farm, `<root>/.agentws/sessions/<YYYYMMDD-slug>/`, that
owns everything the work writes down. Later claims from the same session join
it: a Claude Code session is recognised by `CLAUDE_CODE_SESSION_ID`, other
harnesses can set `AGENTWS_HARNESS_SESSION`, and `AGENTWS_SESSION=<id>` names
one outright. A worker inside a claimed slot belongs to the session of the
slot's lock. `claim` prints the folder in its notice, returns it as
`session_dir` in `--json`, and exports `AGENTWS_SESSION_DIR` with
`--print-env`; `agentws session path` prints it any time.

```
<root>/.agentws/sessions/<id>/
  SESSION.md        the resume point: goal, done, in flight, blockers, next.
                    Current state only; keep it short and overwrite it.
  DECISIONS.md      append-only decisions, each with an id you can cite
  reports/          deliverables (REPORT.md for the final one)
  logs/  scratch/   raw output and throwaway files; never paste them elsewhere
  private/          PII and data exports; never quoted, shared, or published
  checkpoints/      per-slot checkpoints, written by `agentws checkpoint`
  meta              written by agentws; do not edit
```

- Never write artifacts in a slot checkout (it is a repository; a stray
  `SESSION.md` there is someone else's tracked file) or in the farm root.
- Fixed names, no version suffixes: overwrite `SESSION.md`, do not create
  `SESSION-v2.md` or `REPORT.DRAFT.md`. Never move or rename a session.
- One writer per file: an orchestrator owns the session files; a worker
  writes under `logs/<task>/` or `reports/<task>.md` and its checkpoint.
- Look before you start: `agentws session list` shows open sessions;
  `agentws session resume <id>` continues one from a new agent session.
- On resume read `SESSION.md`, then `DECISIONS.md` and `checkpoints/`, then
  verify the real state (git, PRs, `agentws status`) before acting.
- Reference another session's file as `sessions/<id>/<file>`.
- Finish with `agentws session close --summary '<one line>'`.
- Retention: a session nobody used for `session_compress_days` (90) is
  compressed to `<id>.tar.gz`; `session_remove_days` (180) after its last
  use it is removed. `tend` does this; `agentws session prune` does it now.
  A session named by any lock is never touched. Anything that must outlive
  that belongs in the repository or the project's own docs.

## Refusals are final

- A busy slot, a stale-lock refusal, or a "not claimable" answer is the
  answer. Report it and stop, or claim a different slot. Never retry the same
  claim in a loop, never pass `--force`, never ask a human to force it for you.
  The MCP server has no force parameter by design.
- Chain anything that needs the lock with `&&`, never `;`. After a refused
  claim or lock, `agentws lock 3 work; cd ...` carries on in a slot you do not
  hold. An unknown option is refused with exit 2, never kept as the reason;
  put `--` before a reason that starts with a dash.
- Never `git worktree remove`, `rm -rf`, or `git reset --hard` a slot. Slots
  are permanent; `recycle` is the only reset you run, and only on your own.
- Never `git checkout <default-branch>` inside a slot to "clean up". It puts
  the slot on a ref other worktrees share, and git refuses it when another
  worktree has the branch. `recycle` handles it.

## Things that look like your problem and are not

- `phantom-dirty` on an idle slot left on the default branch is shared-ref
  drift, not uncommitted work. `agentws refresh` heals it and parks the slot
  detached; it refuses anything that is real dirt.
- A slot showing `N files dirty` that you do not hold belongs to someone
  else's in-flight task. Leave it.
- `ORPHANED` in `status` (or `"orphaned": true`) is a stale lock on a slot
  with unfinished work. It is reported, never cleaned up for you. Resume it
  only if that task is yours to resume: `agentws lock <slot>` takes the stale
  lock, and `agentws checkpoint show` prints where the previous task stopped.
- Lock liveness is tied to `AGENTWS_PID`. If you fork a subprocess to do the
  work, the lock still belongs to the shell you exported.
- A stale lock on a finished slot (branch merged or gone, clean tree, nothing
  unpushed) is not yours to clean up by hand: `tend` reaps it, and `recycle`
  takes it over. Any other stale lock stays for a human to review.
- Submodules left on your branch's commits are not your cleanup. `recycle` and
  `refresh` resync them to the revision they reset to. If one cannot be
  restored, the command fails and keeps your lock instead of handing on a dirty
  slot; that refusal is final like any other.

## Orchestrator vs worker

An **orchestrator** claims one slot per worker, launches each worker with
`cwd` set to that slot, and recycles the slot after the worker's PR merges.
A **worker** is already inside its slot when it starts: it does not claim,
lock, or recycle unless its brief says so. It bootstraps, branches, works,
and ends with a PR URL or `STATUS: BLOCKED`.

Both read `agentws status --json`; the JSON envelope (`ok`, `command`, `data`,
`error`) is the stable interface. Human text goes to stderr, so piping to `jq`
is always safe.

## Harness integration

`agentws setup` gives each installed harness the MCP server (`workspace_*`
tools) and `skills/agentws/SKILL.md`, the same ritual plus headless-worker
rules: `~/.claude/skills/agentws` for Claude Code, `~/.agents/skills/agentws`
for Codex, Copilot, Cursor, and Gemini. Every path runs the same CLI.

For Claude Code it also installs two hooks in `~/.claude/settings.json`:

- SessionStart, `agentws hook session-start`: the farm table and the open
  sessions, or the bound session's folder and rules; inside a locked slot,
  that slot's claim notice and checkpoint. A bound session is exported to
  later Bash commands as `AGENTWS_SESSION` and `AGENTWS_SESSION_DIR` through
  `CLAUDE_ENV_FILE`.
- PreToolUse, `agentws hook pre-tool-use`, for a session whose directory is
  inside a slot. It denies `Write`, `Edit`, `MultiEdit`, and `NotebookEdit`
  to a path in another slot or in the reference slot, and a Bash command (or
  one segment of a `;`, `&&`, `||`, `|` chain) that is exactly
  `git checkout <default-branch>`, or is `git reset --hard` with any
  arguments. A session outside every slot, such as an orchestrator at the
  farm root, is not guarded. With no farm or no `jq` it allows silently. It
  also fires under `--dangerously-skip-permissions`. For every session, a
  `Write` of what looks like a session artifact into the farm root or a slot
  root gets a note pointing at the session folder. A note decides nothing: the
  write goes through your normal permission settings.

## Updates

The session-start hook (and `data.update_notice` in `status --json` and MCP
`workspace_status`) may say a newer agentws is available. Relay it to the
user and ask what they want: update now (`agentws update`), skip that version
(`agentws update --skip <version>`), or opt in to automatic updates
(`agentws update --auto on`). Never update, skip, or opt in on your own: each
needs the user's explicit approval in the conversation. `--auto on` refuses
without a terminal prompt; pass `--yes` only after the user said yes to
automatic updates. A notice that an automatic update happened or is pending
is information to pass on, not an action for you.
