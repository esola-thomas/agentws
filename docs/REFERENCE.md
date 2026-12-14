# agentws reference

## Commands

| Command | What it does |
|---|---|
| `init [repo] [--slots N] [--root DIR]` | Create a farm for a checkout: `<repo>-ws/.agentws.yml` plus N worktree slots. The first farm becomes the default. |
| `hook session-start\|pre-tool-use` | Claude Code hooks, installed by `setup`. See Hooks. |
| `setup [harness...]` | Wire AI tools to this install. For Claude Code this includes the SessionStart and PreToolUse hooks. `--check`, `--remove`. Harnesses: `claude codex copilot cursor gemini all`. With no names, every tool whose command is on PATH (Cursor: `cursor`, `cursor-agent`, or a `~/.cursor` dir). An existing `AGENTWS_OWNER_PREFIX` on the agentws MCP entry is kept. `--check` shows `mcp:stale` for an entry that needs `agentws setup` again. |
| `use [config]` | Make a farm the default, so agents find it from any directory. |
| `update` | Update a managed install now. `--check` looks up the newest release and reports installed, latest, policy, and skip; `--skip V` ignores release V; `--notify on\|off` and `--auto on\|off` set the update policy (see [Updates](#updates)). |
| `version` | Installed version. |
| `status` | Every slot: branch, dirty, lock, claimable, environment. |
| `free` | Idle slots. |
| `claim "reason"` | Lock the first claimable slot and print the claim notice to stderr (see Claim notice). `--print-env` for `eval`. `--slot N` claims that slot only, with the same refusals (held: exit 4; reference, excluded, dirty, or not parked: exit 5; unknown: exit 6) and the same output. |
| `lock <slot> "reason"` / `unlock <slot>` | Lock or release a specific slot. `lock --takeover <slot> [reason]` re-binds a lock whose owner is yours to the current `AGENTWS_PID` and, if given, a new reason, in one atomic rewrite (use it after a session restart instead of `unlock` then `lock`). It never takes another owner's lock. |
| `locks` | All locks with age and remaining TTL. |
| `checkpoint set\|show\|clear [slot]` | Record or read where the task in a slot stands. `set` merges `--phase`, `--pr`, `--next`, `--note`, and `--body-file F`. The slot defaults to the one holding the current directory. See Checkpoints. |
| `session [show\|path\|env] [id]` | The agentws session you work in (see Sessions): `show` its status, slots, and files; `path` its folder; `env` export lines for a shell. Without an id, the bound one. |
| `session list [--all]` | Open sessions, most recently used first; `--all` adds closed and archived ones. |
| `session resume <id>` | Continue an earlier session from a new agent session: binds this harness session to it, reopens it, and unpacks it if it was archived. |
| `session close [id]` | Mark a session finished; `--summary TEXT` records one line for whoever looks next. |
| `session prune` | Apply retention now: compress unused sessions, remove old archives. `--dry-run` previews. `tend` runs it on every pass. |
| `recycle <slot>` / `done <slot>` | After merge: fetch, park detached at `origin/<default>`, delete the task branch, release. Takes over another owner's lock only when it is stale and the slot is provably finished (see Maintenance). If another checkout still has the branch, it names that checkout and keeps the lock. |
| `reap` | Recycle every slot with a stale or no lock, a branch gone upstream or merged into `origin/<default>`, and a clean tree (or only submodule lag). Never touches an active lock, the reference or excluded slots, or real uncommitted changes (listed and refused). Asks once; `--yes` skips it, `--dry-run` previews, `--json` needs one of them. |
| `refresh [slot...]` | Park idle slots detached at `origin/<default>`, healing phantom dirt. |
| `sync [slot...]` | Fetch and prune in every slot, and park the reference slot detached at `origin/<default>`. It does not update work slots or your branch: `refresh` advances idle slots, and a slot you hold is yours to rebase. Exits non-zero when a fetch fails or the reference is dirty. |
| `prune [slot...]` | Delete merged local branches. |
| `create <slot>` / `destroy <slot>` | Make or remove a slot through the provider. |
| `doctor [slot...]` | Health checks. Exits 8 when any check fails, retaining checks in JSON error data. `--fix-env` provisions environments. For worktree slots it fails `common-dir` when the admin dir is gone (the reference clone was re-cloned) and `worktree-link` when the admin dir's back-link points at a missing path, each with the fix. |
| `tend [--check] [--dry-run]` | Run farm maintenance. Check mode reports only; dry-run previews changes. |
| `tend schedule install\|uninstall\|status` | Register, remove, or inspect this config's user schedule. Supports `--dry-run`, `--json`. |
| `submodules` | Update submodule pointers in a claimed slot, push, and open a PR. See below. |
| `config` | The configuration exactly as the parser read it. |

Every command takes `--json` and prints exactly one envelope line on stdout;
human narrative goes to stderr, so piping to `jq` is always safe:

```json
{"ok":true,"command":"claim","data":{"slot":"1","path":"/home/u/code/myrepo-ws/1_myrepo"},"error":null}
```

The envelope is the stable interface. MCP is a convenience on top of it.

Options a command does not take are refused with exit 2 (`EUSAGE`); they never
become a lock reason or a slot name. `--` ends the options, so a reason may
start with a dash: `agentws lock 3 -- -x flag cleanup`. Chain a command that
needs the lock with `&&`, never `;`: after a refused claim or lock, `;` runs
the next command in a slot you do not hold.

## Lock ownership

Export `AGENTWS_PID=$$` (a shell that outlives the task) and
`AGENTWS_OWNER="<harness>:<task>"` before claiming. The lock then goes stale the
moment that process dies, instead of waiting out its TTL. With no explicit
owner, the default is `user@host:s-<first 12 id chars>` when
`AGENTWS_HARNESS_SESSION` (or `CLAUDE_CODE_SESSION_ID`) holds a usable id
(non-empty, only `[A-Za-z0-9._-]`), stable across the fresh shell a harness
spawns per call, and `user@host:pid` otherwise. `--force` exists on
the CLI only, for a human who has confirmed an agent is gone. `--session ID` is
the same as `--owner ID`; the MCP server's owner for a session is
`<AGENTWS_OWNER_PREFIX>:<session>`, so pass that to share a lock between the
CLI and MCP. After a restart, `agentws lock --takeover N` re-binds your lock to
the new `AGENTWS_PID`.

## Hooks

`agentws setup claude` adds two command hooks to `~/.claude/settings.json`,
found again by their `hook session-start` and `hook pre-tool-use` commands so
re-running setup never duplicates them and `--remove` removes only them.

`hook session-start` prints the farm table and the session context: the
bound session's folder and rules, or the open sessions an agent could resume.
When the session starts inside a locked slot it prints that slot's claim
notice and checkpoint instead (see Claim notice). A bound session is appended
to `CLAUDE_ENV_FILE` as `AGENTWS_SESSION` and `AGENTWS_SESSION_DIR`, so later
Bash commands see it. It is silent with exit 0 when there is no farm.

`hook pre-tool-use` is a PreToolUse guard (matcher
`Write|Edit|MultiEdit|NotebookEdit|Bash`). It applies only when the session's
directory is inside a slot, and then denies:

- a write or edit to a path inside another slot, resolved through `..` and
  symlinks;
- a write or edit to a path inside the reference slot;
- a Bash command, or one segment of a `;`, `&&`, `||`, or `|` chain, that is
  exactly `git checkout <default-branch>`, or is `git reset --hard` with any
  arguments. Quoted strings, including ones that span lines, are blanked
  first, so a commit message that mentions either is not a match.

"Inside a slot" is decided by the session's directory, not by who holds the
lock.

For every session, inside a slot or not, a `Write` of a new file directly in
the farm root (other than `.agentws.yml`, `AGENTWS.md`, `AGENTS.md`,
`CLAUDE.md`, `README*`, `.mcp.json`, `.gitignore`), or of a session-style
name (`SESSION*`, `REPORT*`, `HANDOFF*`, `DECISIONS*`, `PLAN*`, `AUDIT*`,
`NOTES*`, `PROMPT*`, `GOAL*`, `*.log`) directly in a slot root, gets an
`additionalContext` note naming the session folder. The note carries no
`permissionDecision`, so the call still goes through the user's permission
settings; a denial above wins over it.

Anything else is allowed silently, and so is everything when there is no
farm, no `jq`, or input it cannot parse. A session outside every slot, such
as an orchestrator writing briefs into slots it claimed, is never guarded.
Command hooks fire under `--dangerously-skip-permissions` as well; this was
checked with Claude Code 2.1.325, where the hook ran with
`permission_mode: bypassPermissions` and its deny blocked the write.

Limits: it is a contract guard, not a sandbox. Bash commands that write
files, other spellings of the two git commands (`git -C`, `git reset HEAD
--hard`, aliases, `git switch`), and harnesses other than Claude Code are
not covered. An unmatched quote, or a `$'...'` string with an escaped quote,
hides the rest of the command from the guard. Paths are normalised lexically
(`a/link/../b` is `a/b`), as the editing tools do, before symlinks are
resolved.

## Configuration

Discovery order, first hit wins:

1. `--config PATH` or `$AGENTWS_CONFIG` (absolute)
2. `.agentws.yml` in the current directory or a parent, up to `$HOME`
3. `$AGENTWS_ROOT/.agentws.yml`
4. The default farm, `~/.config/agentws/default.yml` (a symlink set by `init` or `use`)

Every key is documented in [.agentws.yml.example](../.agentws.yml.example). The
parser accepts a strict subset of YAML and refuses anything else with a
`file:line` error; a key is never silently dropped.

## Maintenance

`tend` preserves the existing lock and cleanliness checks. It never forces a
busy slot, discards real changes, or lets providers access locks. `--check`
does not repair, reap, provision, or update. `--dry-run` previews mutations.
Session-start hooks only display a maintenance notice; they do not maintain
the farm.

| Config key | Default | Meaning |
|---|---|---|
| `tend_interval_minutes` | `15` | Positive integer between maintenance runs, including intervals over 59 minutes. |
| `tend_refresh` | `true` | Refresh safe idle slots. |
| `tend_reap` | `true` | Recycle a slot only when all hold: its lock is stale (owner process dead or TTL passed) or absent, its branch is merged into or gone from origin, its tree has no tracked or untracked change, and every commit is on origin or its content is already in `origin/<default>` (a squash merge). Anything else, including a stale lock that fails one of these, is reported and left for manual review with the lock untouched. |
| `tend_fix_env` | `false` | Allow provider environment provisioning. |
| `tend_self_update` | `false` | Run the managed-install update check during maintenance. |
| `session_compress_days` | `90` | Compress a session no file of which changed for this many days into `<id>.tar.gz`. `0` never compresses. |
| `session_remove_days` | `180` | Remove an archived session this many days after its last use. Must be greater than `session_compress_days`; `0` never removes. |

Booleans accept `true/false`, `yes/no`, or `1/0`. Invalid integers and booleans
are refused. Configuration JSON includes these five resolved keys.
Background release checks are suppressed for `tend` and commands using `--check`;
with `update_policy=auto`, a `tend` run that is not `--check` applies a newer
release (see [Updates](#updates)).

For one run, `--refresh` / `--no-refresh`, `--reap` / `--no-reap`,
`--fix-env` / `--no-fix-env`, and `--self-update` / `--no-self-update`
override the corresponding config switches. `--check` and `--dry-run` still
prevent mutations regardless of these overrides. `tend --install` and
`tend --uninstall` are schedule aliases; `tend --status` reports the schedule
and the last maintenance result.

`tend schedule install` chooses a systemd user timer on Linux when the user
manager is available, otherwise cron; macOS uses launchd. A checksum of the
canonical config path names `agentws-tend@<id>`, so symlink aliases reuse one
job and different farms do not replace each other's jobs. The config must
remain at that path; uninstall before moving it. The farm must be writable.
Only generated scheduler files and exactly marked cron entries are removed.
Paths are shell/systemd/XML-escaped; paths containing newlines are refused.

The default schedule wakes every 15 minutes. launchd uses the configured
interval directly. For minute intervals dividing an hour, cron and systemd
use native calendar schedules. Other cron intervals use a minute wakeup and
elapsed-time guard rather than invalid expressions such as `*/71`; systemd
uses a native monotonic timer for these intervals. Native schedules never
apply the elapsed-time guard, so jitter cannot cause skipped ticks.
The runner adds up to 30 seconds of jitter outside systemd; systemd uses
`OnCalendar`, `Persistent=true`, `RandomizedDelaySec=30`, `CPUWeight=10`, and
`IOWeight=10`. launchd uses low-priority IO and nice 10. The runner records its
last start under `<root>/.agentws` and captures the installing user's PATH.
Native cron status estimates the next calendar tick. Other cron and launchd
schedules estimate the next run from the last start or installation time;
systemd reports its next timer wakeup when available. Estimates omit jitter
and sleep recovery; `next_run` is nullable when the timing is unknown.
Systemd's persistent catch-up applies to calendar timers, not monotonic ones.
The JSON schedule data is `{installed, scheduler, next_run}`. Schedule metadata
lives at `<root>/.agentws/tend-schedule`, independently of the lock registry.
No schedule is installed by default.

The runner uses `nice` and `ionice` when available. A killed lock acquisition
can leave `<lock_dir>/<slot>.acquire`. Maintenance reports it but never removes
it. Only after confirming no acquisition is active, a human can recover it with
`agentws unlock <slot> --force`.

### Release plan for 0.0.3

Merge the maintenance changes with `VERSION` and the dated changelog section,
then run `scripts/check-release.sh v0.0.3` on the merge commit. An administrator
tags that commit `v0.0.3` and pushes only that tag; the existing release workflow
publishes its notes. Never move a published tag. Smoke-test `tend --check` and
schedule install/status/uninstall on Linux and macOS before publishing.

## Slot lifecycle

`status` and `free` report `env: ready | missing | stale`. `claim` prefers a
ready environment; `claim --require-env` refuses to fall back. Providers can
return a bootstrap hint with the claimed slot.

An idle slot is parked: HEAD detached at a commit `origin/<default_branch>`
contains. `create` and `recycle` leave it there, and only a parked, clean,
unlocked slot is claimable. Idle slots share no branch ref, so one slot's
reset cannot move another's HEAD. `refresh` moves a clean idle slot to the
current `origin/<default_branch>`. A slot still on the default branch (the
layout before parking) can go `phantom-dirty` when another worktree advances
that ref; `refresh` heals only a tree whose index matches an ancestor of
`origin/<default_branch>` with no extra changes, then parks it. All other dirt
is refused. `auto_refresh: true` runs the same repair at claim time. `doctor`
warns when a branch is checked out in more than one worktree.

`recycle` refuses untracked files unless `--clean-untracked` is explicit, and
never discards tracked changes. Claims can carry `--task-id`, `--branch`,
`--agent`, and a `--ttl` capped by `ttl_hours`. `auto_release: true` lets
`doctor` release a locked slot that stays clean and parked for
`auto_release_minutes`.

### Claim notice and slot label

Every slot has a label, `<top>_<slot>` (the config's `top` name and the slot
id) with anything outside `[A-Za-z0-9_]` replaced by `_` (`myrepo_3`). Use it
as the suffix for anything the task creates outside the checkout but on the
same machine: database names, container and compose project names, temp
dirs, and ports (your project's port base plus the slot number, for a
numeric slot). `status --json` and `claim --json` carry it as `label`;
`claim --print-env` exports `AGENTWS_LABEL`.

Every claim (plain, `--print-env`, `--json`, and MCP) then:

1. Calls the provider's `provider_slot_claimed <slot> <path>` once, in a
   subshell (not under `--dry-run`). A failure is a warning
   (`claim_warnings` in JSON, `agentws: warning:` on stderr); the lock is
   kept and the claim succeeds. A failing `provider_claim_env` or
   `provider_claim_notice`, or a notice that cannot be stored, is a warning
   the same way.
2. Evaluates `provider_claim_env`. Its `export K=V` lines go to `--print-env`
   as before and become the `claim_env` object in JSON (values are unquoted,
   never evaluated).
3. Prints the notice to stderr, returns it as `notice` in JSON, and stores it
   as `<lock_dir>/<slot>.notice` (not under `--dry-run`):

```
agentws: you hold slot 3 (myrepo_3) for "fix the parser".
Label everything you create outside this checkout with myrepo_3
(databases, containers, temp dirs). Ports: your base port + 3.
Slot environment:
  export DB_NAME=myrepo_test_3
<lines from provider_claim_notice>
Checkpoint with: agentws checkpoint set --phase ... --pr ... --next ...
```

A worker launched into the slot never claimed it, so the Claude Code
session-start hook (`agentws hook session-start`) prints that slot's notice
and checkpoint instead of the farm table when the session's directory is
inside a slot that has a lock file, stale or not. A slot locked with `lock`
rather than `claim` gets a one-line summary of the lock and label instead of
a notice. Releasing the lock deletes the notice.

### Sessions

An agentws session is the folder that holds everything one piece of agent
work writes down. It is created by the first `claim` or `lock` of an agent
session, in the farm the agent runs in:

```
<root>/.agentws/sessions/            mode 0700
  <YYYYMMDD-slug>/                   the slug is the task part of an explicit
                                     owner (claude:fix-parser -> fix-parser),
                                     else the claim reason; -2, -3 on a clash
    meta                             KEY=VALUE written by agentws: id owner
                                     title harness created updated status
                                     summary slots
    checkpoints/<slot>.checkpoint    see Checkpoints
    SESSION.md DECISIONS.md reports/ logs/ scratch/ private/   agent-written
  <id>.tar.gz                        a compressed, unused session
```

A lock records its session as `session=<id>`. A claim or lock joins an
existing session, in this order: `AGENTWS_SESSION`; the session that recorded
this harness session (`AGENTWS_HARNESS_SESSION`, else Claude Code's
`CLAUDE_CODE_SESSION_ID`, which `--resume` and `--continue` keep and `/clear`
and forks change); the session of the locked slot holding the current
directory; with an explicit owner (`AGENTWS_OWNER` or `--owner`), that
owner's most recent open session. Otherwise it creates one. Maintenance locks
(`tend`, `recycle` takeovers) and refused or dry-run claims create none.

`claim` adds the session to its notice, `session` and `session_dir` to
`--json` (and to every slot in `status --json`), and `AGENTWS_SESSION` and
`AGENTWS_SESSION_DIR` to `--print-env`.

Retention runs on every `tend` pass and on `session prune`: a session with no
file changed for `session_compress_days` is compressed to `<id>.tar.gz` (the
archive is verified before the folder is removed); an archive is removed
`session_remove_days` after the last use. A session named by any lock, live
or stale, is never touched. `session resume <id>` unpacks an archive.

Sessions are advisory, like checkpoints: no lock, claim, or staleness
decision reads them.

### Checkpoints

A checkpoint records where the task in a slot stands, so a resumed or
replacement session can pick it up. It lives in the session the lock names,
`<session>/checkpoints/<slot>.checkpoint`, outside the checkout, so it is
never a tracked file and outlives the lock. A lock without a session (taken
by an older agentws) keeps it beside the lock, in the lock directory:

```bash
agentws checkpoint set --phase review --pr https://example.invalid/pr/12 --next "address review"
agentws checkpoint show            # the slot holding the current directory
agentws checkpoint show 3 --json
```

- Fields: `phase`, `pr`, `next`, `note` (free text; newlines become spaces),
  plus `branch`, `owner` (the lock's), and `updated` (epoch), which core
  fills in. `--body-file F` stores up to 64 KiB of free text beside it.
- `set` and `clear` need the slot to be locked, and the caller to be inside
  the slot or to hold its lock. A worker launched into a slot its
  orchestrator claimed is inside it, so it can checkpoint. `show` works for
  anyone.
- `set --phase ""` (any field, empty) clears that field. `clear` removes the
  checkpoint, its body, and the previous one; the notice and the log stay.
- Exit codes: 2 usage, 4 the slot is not locked or the caller may not write
  it, 6 unknown slot or the current directory is in no slot, 9 unsupported
  lock format. `--json` data is `{slot, name, checkpoint, previous}`, each
  checkpoint `{phase, pr, next, note, branch, owner, updated, age_seconds,
  has_body, body}` or `null`.
- Writes are atomic renames; the last writer wins.
- `unlock`, `recycle`, `reap`, `destroy`, and a `doctor` auto-release release
  the slot's checkpoint: `checkpoint show` on the slot has none afterwards. A
  checkpoint in a session stays in that session's `checkpoints/` as its
  record; one in the lock directory is deleted. When a different owner takes
  over a stale lock, the old checkpoint becomes the previous one
  (`checkpoint show` prints both; JSON `previous`), one generation deep; from
  another session it is copied, so that session keeps its own. The same owner
  retaking its own lock keeps it. `tend`'s maintenance lock leaves it alone.
- `<slot>.checkpoint.log` keeps the last 50 `set` and `clear` calls, across
  tasks.
- `status` shows `phase · PR` in the note column; `status --json` has a
  `checkpoint` object or `null` per slot. MCP: `workspace_checkpoint`.

No lock, claim, or staleness decision reads a checkpoint. See
[LOCKING.md](LOCKING.md#checkpoints-and-notices).

### Orphaned slots

A slot is orphaned when its lock is stale by the existing ladder
(`process_dead` or `ttl`) and the slot still holds a task `reap` would not
recycle: its branch is neither merged nor gone, or its tree has real changes.
A stale lock on a clean slot with no task commits (parked, or still on the
default branch at a commit origin has) is not an orphan.

- `status` shows `ORPHANED (process_dead): <phase> · <next>` from the
  checkpoint, or `no checkpoint; lock by <owner>`.
- `status --json` has `orphaned` (bool) and `orphan_reason`
  (`process_dead`, `ttl`, or `null`) on every slot.
- `tend` reports each orphan as a problem (a slot with a health problem is
  reported as that instead).

Nothing releases, takes over, or resumes an orphan on its own. Taking one
over is an explicit `lock` by whoever resumes the task; the old checkpoint
then becomes the previous one.

A lock with no `owner_pid` (no `AGENTWS_PID` at claim time, or an MCP claim
without `session_pid`) can only go stale by TTL. For those, `status` adds
`last checkpoint 6h ago` to the lock note, as information for a human. It is
never a liveness input.

### Broken worktrees

An unreadable checkout is `broken` in status, with `dirty: -1` and the
`git_state_unreadable` warning in JSON. It is never clean or claimable.
`doctor <slot>` names a missing worktree admin directory. Replacing the
reference clone loses that administration, including the slots' indexes and
any local commits not pushed elsewhere. Restore the original clone if possible.
If administration still exists, try `git -C <reference> worktree repair <slot-path>`.

For a missing admin directory, a human can use:

```bash
agentws destroy <slot> --force --yes --dry-run
agentws destroy <slot> --force --yes
agentws create <slot> --yes
```

Forced orphan recovery compares all files with the locally available
`origin/<default_branch>` archive snapshot (Git export attributes apply), then moves the entire directory into
`<slot-path>.orphaned.XXXXXX/checkout` and prunes worktree registrations.
It does not discard files, including ignored files and submodules. The backup
path is printed and returned as `data.preserved_at` in JSON. Inspect it and
recover your changes by hand into the new slot; its old `.git` file is still
broken. `--dry-run` only previews, and recovery refuses if the source clone or
the default-branch snapshot is unavailable. Ordinary destroy, recycle, refresh,
and reap do not discard unreadable state. Healthy worktree destruction is unchanged.

## Providers

A provider decides what a slot physically is. It is one `.sh` file
implementing the contract in `providers/_contract.sh`, and it may never touch
the lock directory.

| Provider | A slot is | Use it when |
|---|---|---|
| `worktree` | `git worktree add` off one source repo | Default. Fast, one object store. |
| `fullclone` | An independent `git clone` | Slots need separate untracked state or build trees. |

A project-specific provider can live beside its config: set
`provider_path: "{root}/.agentws/providers"`. See
[ARCHITECTURE.md](ARCHITECTURE.md) for the hooks.

## Submodule pointer updates

`agentws submodules` claims a slot, branches `agentws/submodules-<time>` off
`origin/<base>`, and checks each direct submodule's tracking branch: the
`.gitmodules` `branch` (`.` means the base branch), else the submodule
remote's default branch. A candidate is a newer commit that fast-forwards the
recorded pointer; anything else (fetch error, unknown branch, diverged
history) is reported and left alone. For each candidate it shows the commits
and asks; then it shows the exact staged gitlink diff and asks once more before
committing only those gitlinks, pushing with `git push`, and opening the PR
with `gh` if it is installed. The slot is recycled at the end, also after
Ctrl-C. If recycling fails (for example, a submodule remote is unreachable, so
the slot cannot be resynced), the slot stays locked and the exact recovery
command, with this run's owner, is printed.

| Option | Effect |
|---|---|
| `--yes` | Take every candidate without asking per submodule. Still asks before pushing. |
| `--push` | Skip the question before pushing, for automation. |
| `--dry-run` | Report candidates; change, commit, and push nothing. |
| `--base BRANCH` | Branch from and target `BRANCH` instead of `default_branch`. |
| `--json` | On success, `data` holds `slot`, `base`, `branch`, `dry_run`, `candidates`, `errors`, `pushed`, `pr_url`, `recycled`; a failure before the push is an error envelope whose message carries the last lines of narrative. It cannot prompt, so it needs `--dry-run` or `--yes --push`. An interrupt reports `EINTR` (exit 130). |

Answers are read from stdin, so `printf 'y\nn\ny\n' | agentws submodules`
scripts it; end of input means no. Nested submodules are checked out, but only
the managed repository's own gitlinks change: a nested pointer belongs to its
parent submodule's repository. The commit is checked before pushing: if it
holds anything besides the selected gitlinks (a hook added files), nothing is
pushed. Once a branch is pushed the run reports success even if recycling then
fails, so `pushed` and `pr_url` are never lost. `AGENTWS_GH` names a different
`gh` binary.

## Updates

`install.sh` run through `curl | bash` clones into `~/.local/share/agentws` and
marks it managed. A managed install looks up the newest release at most once a
day, in a detached background process started by any command: `git ls-remote`
of the `v*` tags on `origin` (the `main` channel reads `VERSION` on
`origin/main`), bounded by a 3-second timeout. Offline is silent. The result
is cached; nothing is installed unless the user asked for it.

The update policy is the user's, in `${XDG_CONFIG_HOME:-~/.config}/agentws/settings`
(`KEY=VALUE`, replaced atomically):

| Key | Values |
|---|---|
| `update_policy` | `ask` (default): notify. `auto`: a scheduled `tend` applies new releases. `off`: no background checks, no notices. |
| `update_skip` | A version the user chose to ignore. A newer release is offered again. |

| Command | Effect |
|---|---|
| `agentws update` | Update now: fast-forward only (the target must descend from the current commit), so it never downgrades. |
| `agentws update --check [--json]` | Look up now and print `installed`, `latest`, `available`, `channel`, `managed`, `policy`, `skip`, `checked_at`, `online`. |
| `agentws update --skip V` | Set `update_skip=V`. |
| `agentws update --notify off\|on` | Set `update_policy` to `off` or `ask`. |
| `agentws update --auto on\|off` | Set `update_policy` to `auto` or `ask`. `on` asks for confirmation on a terminal and is refused (exit 2) without one, and always under `--json`, unless `--yes` is given. Agents pass `--yes` only after the user approved in conversation. |

With policy `ask`, `agentws hook session-start` appends, for a newer release
that is not skipped:

```
agentws 0.0.8 is available (installed 0.0.6). Ask the user before acting: update now (`agentws update`), skip this version (`agentws update --skip 0.0.8`), or opt in to automatic updates (`agentws update --auto on`). Never choose for the user.
```

The same line is `update_notice` in `status --json` (and MCP
`workspace_status`), `null` when there is nothing to say. With policy `auto`
the hook never updates: every `agentws tend` run that is not `--check` applies
a cached newer release (refreshing a cache older than the interval first), and
the hook says `agentws auto-updated to X.` for a day afterwards, `auto-update to
X pending` while a tend schedule exists, that no tend schedule runs it when
none is installed for the farm, or that it failed (not retried within the
interval). Files are replaced under running processes safely, because git
writes new inodes.

| Variable | Effect |
|---|---|
| `AGENTWS_NO_AUTO_UPDATE=1` | No background release checks |
| `AGENTWS_UPDATE_CHANNEL` | `stable` (newest `v*` tag, default) or `main` |
| `AGENTWS_UPDATE_INTERVAL_HOURS` | Check interval, default 24 |
| `AGENTWS_UPDATE_TIMEOUT` | Seconds a release lookup may take, default 3 |
| `AGENTWS_UPDATE_REMOTE` | Remote or URL to look up, default `origin` |

State lives in `${XDG_STATE_HOME:-~/.local/state}/agentws/`: `update-check`
(`checked_at`, `channel`, `latest`), `auto-update` (`version`, `result`, `at`),
`last-check` (background attempt stamp), and `update.log` (what updates said).
A checkout you cloned and ran `./install.sh` from is a dev install: it is
linked as is, gets no notices, and is never updated by agentws;
`update --check` still reports.

Processes from different versions can share one lock directory. A lock written
in a lock format the reading process does not support is treated as held and
alive, and every command that would take, release, or rewrite it refuses with
`ELOCKFORMAT` (exit 9) and the hint `agentws update`. See
[LOCKING.md](LOCKING.md#lock-format-version).

## Platform support

| Platform | Status | Lock liveness |
|---|---|---|
| Linux | Supported | Full, including pid-reuse detection through `/proc` |
| WSL2 | Supported | Full |
| macOS | Supported | TTL only (no `/proc`). Use `ttl_hours: 4`. |
| Git Bash / MSYS2 | Best effort | TTL only |
| Windows native | Not supported | Use WSL2 |

TTL-only is safe, not unsafe: a live lock is never freed, a dead one just waits
out its TTL. `doctor` and `locks --json` (`"liveness_supported": false`) say so.
A lock recorded on another host is always treated as alive.

The CLI runs on bash 3.2. The MCP server needs bash 4.1 or newer and `jq`
(`brew install bash jq` on macOS). `agentws setup` checks `bash` on PATH, then
`/opt/homebrew/bin/bash`, then `/usr/local/bin/bash`, and registers the server
as `<absolute path of the first bash 4.1+> <server>`, so tools launched with a
minimal PATH still get it. When no candidate is new enough, setup skips MCP
for every tool, still links the skill and the Claude hook, and
`setup --check` shows `mcp:no`.

## Non-goals

Settled decisions, not a backlog:

- No forge API integration: agentws calls no forge API and holds no tokens or
  credentials. The one hand-off is `submodules`, which runs `gh pr create`
  when `gh` is installed; without it, the pushed branch is all it produces.
- No CI/CD, build, or test orchestration.
- No GUI, TUI, dashboard, daemon, or network port.
- No authentication. Locks are advisory and assume one trusted user per machine.
- No distributed locking. Cross-host locks are never judged dead.
- No arbitrary cleanup. Tracked changes are never discarded.
- No telemetry.
