# Changelog

All notable changes to this project are recorded here. Format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/). Versions follow
[Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Fixed

- Without an explicit owner, every command died with `USER: unbound variable`
  when `USER` was unset (cron, systemd, a stripped headless environment). The
  owner now falls back to `id -un`.

## [0.0.10] - 2026-12-14

### Added

- MCP `workspace_locks`: a read-only tool listing every lock with owner, age
  and orphan state. It is the one tool that needs no `session`.

### Changed

- The default CLI lock owner is `user@host:s-<12-char session id>` when the
  harness exports `CLAUDE_CODE_SESSION_ID` (or `AGENTWS_HARNESS_SESSION`), so
  `unlock` and `recycle` from a later shell no longer refuse as "not you". Without
  a session id it is still `user@host:pid`.
- MCP `workspace_checkpoint` infers `action` when it is omitted: `set` if any
  field is given, `show` otherwise. An unknown action is still an error.

## [0.0.9] - 2026-12-03

0.0.7 and 0.0.8 were never tagged, so this is the first release since 0.0.6
that `agentws update` installs. It includes their changes, listed under
0.0.8 and 0.0.7 in CHANGELOG.md.

### Added

- Sessions: the first `claim` or `lock` of an agent session creates
  `<root>/.agentws/sessions/<YYYYMMDD-slug>/`, the folder for everything that
  work writes down (`SESSION.md`, `DECISIONS.md`, `reports/`, `logs/`,
  `scratch/`, `private/`). Later claims of the same agent session join it
  (`AGENTWS_SESSION`, the harness session id from `CLAUDE_CODE_SESSION_ID` or
  `AGENTWS_HARNESS_SESSION`, the slot holding the current directory, or the
  explicit owner's open session). Locks record `session=<id>`; `claim` prints
  the folder in its notice and returns `session`/`session_dir` in `--json`
  and `status --json`, and `--print-env` exports `AGENTWS_SESSION` and
  `AGENTWS_SESSION_DIR`.
- `session [show|path|env|list|resume|close|prune]`.
- Retention: `session_compress_days` (90) compresses an unused session to
  `<id>.tar.gz`, `session_remove_days` (180) removes it; `tend` applies it on
  every pass and reports it as `sessions` in its JSON. A session named by any
  lock is never touched.
- `hook session-start` shows the bound session's folder and rules or the open
  sessions, and exports the bound session through `CLAUDE_ENV_FILE`.
- `hook pre-tool-use` adds a note (never a decision) to a `Write` of a
  session-style artifact into the farm root or a slot root, for every
  session, pointing at the session folder.
- AGENTS.md, the skill, and the MCP instructions describe the session layout
  and the artifact rules.
- Update notice. A managed install caches the newest release (one
  `git ls-remote` a day, 3-second timeout, silent offline) and
  `agentws hook session-start` tells the agent when a newer one exists, asking
  it to put the choice to the user: update, skip that version, or opt in to
  automatic updates. The same line is `update_notice` in `status --json` and
  MCP `workspace_status`.
- User settings file `${XDG_CONFIG_HOME:-~/.config}/agentws/settings` with
  `update_policy` (`ask` default, `auto`, `off`) and `update_skip`, set by
  `agentws update --skip V`, `--notify on|off`, and `--auto on|off`. `--auto on`
  needs a terminal confirmation or `--yes`, which agents pass only after the
  user approved.
- `update_policy=auto`: `agentws tend` (not `--check`) applies a cached newer
  release; the hook reports it as done, pending, failed, or not scheduled.

### Changed

- Checkpoints live in the lock's session (`<session>/checkpoints/`) and
  outlive the lock: release leaves them as the session's record instead of
  deleting them. A lock without a session keeps the old lock-directory
  behaviour, and a same-owner takeover moves that checkpoint into the new
  session. A takeover from another session copies its checkpoint as `.prev`.
- The once-a-day background job only checks for a release; it no longer
  installs it. Updating needs the user's approval (`agentws update`) or their
  opt-in to `update_policy=auto`.
- `agentws update --check` reports installed, latest, policy, and skip
  (`--json`: `installed`, `latest`, `available`, `channel`, `managed`,
  `policy`, `skip`, `checked_at`, `online`) from a tag lookup instead of a
  full fetch, and works in a development checkout.

## [0.0.8] - 2026-11-17

### Added

- `claim --slot N` claims one specific slot with claim's refusals and output;
  `workspace_claim` takes `slot`.
- `lock --takeover N [reason]` re-binds a lock you already own to the current
  `AGENTWS_PID` (and a new reason, if given) in one atomic rewrite, replacing
  `unlock N; lock N` after a session restart; `workspace_lock` takes
  `takeover`. It never takes another owner's lock.
- `--session ID` is an alias of `--owner ID`.
- `checkpoint set|show|clear [slot]` records where a slot's task stands
  (`--phase`, `--pr`, `--next`, `--note`, `--body-file`) in
  `<lock_dir>/<slot>.checkpoint`, beside the lock and outside the checkout.
  The slot defaults to the one holding the current directory, so a worker
  that did not claim its slot can still checkpoint it. Releasing the lock
  deletes it; a takeover by a different owner keeps it as the previous
  checkpoint; the last 50 calls are kept in `<slot>.checkpoint.log`.
  `status` shows `phase · PR`, `status --json` has a `checkpoint` object, and
  MCP has `workspace_checkpoint`. No lock or claim decision reads it.
- Every slot has a label, `<top>_<slot>` (`label` in JSON,
  `AGENTWS_LABEL` from `claim --print-env`), for naming databases,
  containers, temp dirs, and ports outside the checkout.
- Every claim prints a notice (label, port base, provider env and lines, how
  to checkpoint) to stderr, returns it as `notice` in `claim --json`, and
  stores it as `<lock_dir>/<slot>.notice`. Inside a locked slot,
  `agentws hook session-start` prints that notice and the checkpoint instead
  of the farm table, so a worker that never claimed sees them.
- Orphan state: a slot whose lock is stale by the existing ladder and whose
  task is unfinished (branch neither merged nor gone, or real changes; see
  REFERENCE.md for the exact rule) shows `ORPHANED (<reason>): <phase> ·
  <next>` in `status`, `orphaned` and `orphan_reason` in `status --json`,
  and a `tend` problem. Nothing is released or taken over. A lock without `owner_pid` shows its checkpoint
  age in `status`, as information only.
- `agentws hook pre-tool-use`, a Claude Code PreToolUse guard that
  `agentws setup` installs next to the session-start hook. For a session
  inside a slot it denies writes to another slot or the reference slot, and
  `git checkout <default-branch>` and `git reset --hard`. Sessions outside
  every slot are not guarded; no farm or no `jq` allows silently.
- Provider hooks `provider_slot_claimed` (run once per claim; a failure is a
  claim warning and never releases the lock) and `provider_claim_notice`
  (extra notice lines). Both have defaults, so the provider API stays 1.
- `doctor` fails `worktree-link` when a worktree's admin dir points back at a
  missing path, which the next `git worktree prune` would orphan, and prints
  the `git worktree repair` command.

### Changed

- `provider_claim_env` is evaluated on every claim, not only `--print-env`,
  and its `export K=V` lines are returned as the `claim_env` object of
  `claim --json`.
- Unknown options are refused with exit 2 (`EUSAGE`) instead of being kept as
  arguments, where `claim` made them the lock reason. `--` ends options, so a
  reason may start with a dash. The MCP server always passes `--` before free
  text.
- `tend` reaps by default (`tend_reap: true`), and only a provably finished
  slot: stale or no lock, branch merged into or gone from origin, no tracked or
  untracked change, and every commit on origin or its content already in
  `origin/<default>`, so squash-merged branches qualify. A stale lock that
  fails any of these is left byte-for-byte as it was, and the tend problem
  names the reason.
- `recycle` takes over another owner's stale lock under the same rule;
  `workspace_recycle` passes stale locks to it instead of refusing them.
- When `recycle` cannot delete the task branch because another checkout has it,
  it names that checkout (and its slot) and the command that frees it.
- The Claude plugin skill reads claim details from JSON instead of evaluating
  generated shell output or running a provider-supplied bootstrap hint.
- The plugin documentation clarifies that Git handles remote authentication
  locally and the separately installed MCP server omits provider environment
  values, bootstrap hints, and notices from claim responses.

## [0.0.7] - 2026-11-13

### Changed

- The Claude plugin's `agentws` skill meets the plugin directory's policy
  review: it no longer gives a headless dispatch recipe that skips permission
  prompts, no longer forbids Claude's own tools, and no longer defers to a
  contract fetched by URL; the parts of the contract an agent needs are in the
  skill itself. The CLI-installed skill under `skills/` is unchanged.
- The plugin README links the CLI install instructions instead of showing a
  `curl | bash` line, and shows the one-step marketplace install command.

## [0.0.6] - 2026-10-28

### Changed

- The Claude plugin's listing icon is now a vector `icon.svg` instead of a
  PNG, so the plugin ships no binary files for the directory to hold for review.

## [0.0.5] - 2026-10-28

### Changed

- Claude skills direct users to install the CLI separately instead of running
  the remote installer from a skill.

## [0.0.4] - 2026-10-13

### Added

- The Claude plugin is ready for Anthropic's plugin directory: its folder now
  carries its own README (what the skills run, fetch, send, and store), the MIT
  license, and a listing icon, and the manifest declares `license`,
  `repository`, `keywords`, `icon`, and `supportUrl`.

### Changed

- `scripts/check-release.sh` fails when the plugin manifest or the marketplace
  entry version differs from `VERSION`.
- The `agentws` skill links the contract by URL instead of a path outside the
  plugin, and tells the agent what to do when the CLI is not installed.

## [0.0.3] - 2026-10-10

### Added

- `agentws tend` for safe farm maintenance, with `--check`, `--dry-run`,
  machine-readable results, and opt-in reap, environment repair, and update checks.
  Session-start hooks show maintenance notices without running maintenance.
- `agentws tend schedule install|uninstall|status` registers one user job per
  canonical config path: systemd user timers, cron fallback, or launchd on
  macOS. Arbitrary positive minute intervals, jitter, and independent farm
  schedules are supported. Existing unrelated jobs are preserved. (#34)

### Changed

- Automatic update checks are suppressed for `tend` and `--check`. Maintenance
  update checks require `tend_self_update: true`.

## [0.0.2] - 2026-10-06

### Added

- `agentws reap [--dry-run] [--yes] [--json]` and the `workspace_reap` MCP tool
  recycle every slot whose branch is gone upstream or merged into
  `origin/<default>`, has a stale or no lock, and is clean or only lagging in
  submodules. Active locks, the reference and excluded slots, and slots with
  real uncommitted changes are never touched; the last are listed. `status`
  notes such a slot with `merged/gone: run agentws recycle N`, and `claim` and
  `free` name the reapable slots when none is claimable. (#24)

### Changed

- Idle slots are parked detached at `origin/<default>` instead of sharing the
  default branch. `create` (worktree and fullclone), `recycle`, and `refresh`
  leave a slot there, and `claim`, `free`, and `status` call a slot claimable
  only when it is clean and detached at a commit `origin/<default>` contains.
  With no shared ref, recycling or refreshing one slot no longer re-creates
  phantom dirt in its siblings. The worktree provider no longer uses
  `worktree add --force` and needs `origin/<default>` in the source repo.
  `recycle --json` reports `parked_at` in place of `branch`. After updating,
  run `agentws refresh` once: it parks idle slots still on the default branch.
  (#21)
- `refresh` also moves a clean parked slot to the current `origin/<default>`,
  and refuses a detached slot with commits `origin/<default>` lacks.
  `auto_refresh` runs it on every unlocked work slot that is not claimable.
- `sync` parks the reference slot detached at `origin/<default>` instead of
  fast-forwarding the default branch, so it never needs a branch another
  worktree has checked out, and heals its phantom dirt first. It exits `EGIT`
  (8) when a fetch fails, the reference is dirty (the dirty paths are
  printed), or the reference could not be parked. It never moves a work slot.
  (#22)
- `status`, `free`, and the slot JSON show a detached HEAD as
  `detached@<short-sha>` instead of `?` or an empty string. A detached slot is
  measured against `origin/<default>` as its upstream, so parked slots no
  longer warn `no_upstream`.

### Fixed

- `doctor` passes a slot with a detached HEAD instead of reporting
  `HEAD unresolvable`, and warns (`shared_branch`) when a slot's branch is
  checked out in more than one worktree.
- `doctor` printed `upstream` and `worktree` twice, once from the core and
  once from the provider. The bundled providers now report only their own
  checks. A reference slot that is neither parked nor on the default branch
  is a `branch` WARN. (#22)
- `agentws prune`: `--dry-run` says `would delete` instead of `deleted`; each
  repo is scanned once instead of once per slot; any branch checked out in any
  worktree is never a candidate. `--json` records gain `would_delete`. (#23)

## [0.0.1] - 2026-10-01

### Added

- `agentws submodules`: in a claimed slot, find submodules whose tracking
  branch has moved ahead of the recorded pointer, ask per submodule (`--yes`
  for all), show the staged gitlink diff, ask before pushing (`--push` skips
  that), then commit only those gitlinks, `git push`, open the PR with `gh`
  when installed, and recycle the slot. `--dry-run`, `--base`, `--json`.
  (#12)
- `--json` envelopes report an interrupt as `EINTR` (exit 130) instead of
  printing nothing: the command's own cleanup runs first.

### Fixed

- `agentws update` failed for good once a release tag had moved on the remote
  (`would clobber existing tag`). Tags are now force-fetched; the move is
  still taken only when it fast-forwards. Re-running the install one-liner
  heals an install that still has the old update code.

## [0.0.0] - 2026-10-01

First release. Extracted from an internal tool in daily use coordinating agents
across several workspaces.

### Added

- **Install and updates.** `curl -fsSL .../install.sh | bash` clones a managed
  install into `~/.local/share/agentws`, links the CLI, and wires every detected
  AI harness. The install updates itself: every command starts a detached,
  once-a-day check that fast-forwards to the newest `v*` tag (or `origin/main`
  with `AGENTWS_UPDATE_CHANNEL=main`), never downgrades, and refuses a dirty
  install. `agentws update` runs it now; `AGENTWS_NO_AUTO_UPDATE=1` turns it
  off. Running `install.sh` from a checkout links that checkout and never
  updates it.
- **Harness wiring.** `agentws setup [harness...]` registers the MCP server and
  links the skill for Claude Code, Codex CLI, Copilot CLI, Cursor, and Gemini
  CLI, plus a Claude Code SessionStart hook (`agentws hook session-start`).
  `--check` and `--remove`. Skills go to `~/.claude/skills` and the cross-tool
  `~/.agents/skills`. Harnesses are detected by their command on PATH. The MCP
  server is registered as `<absolute bash 4.1+> <server>`, so a harness started
  with a minimal PATH (a macOS GUI app) cannot fall back to bash 3.2; with no
  such bash, MCP registration is skipped with instructions, and `--check` marks
  an entry that cannot start as `mcp:stale`. An existing `AGENTWS_OWNER_PREFIX`
  is kept, so locks taken over MCP are never orphaned.
- **One-step farms.** `agentws init [repo]` writes `<repo>-ws/.agentws.yml`
  beside the checkout, creates the slots as worktrees of it (`--slots N`,
  default 3; `--root DIR`), and makes it the default farm
  (`~/.config/agentws/default.yml`, switchable with `agentws use`), so an MCP
  server or hook finds it from any directory.
- **CLI.** `bin/agentws`, pure bash 3.2: `status`, `free`, `claim`, `lock`,
  `unlock`, `locks`, `sync`, `prune`, `refresh`, `recycle`/`done`, `create`,
  `destroy`, `doctor`, `config`, `version`. `--json` on every command emits one
  envelope line on stdout with stable error and exit codes; narrative goes to
  stderr.
- **Locking.** Advisory lock files created with `noclobber`, atomic against
  concurrent acquirers, in a registry outside the workspaces. A conservative
  liveness ladder: every uncertain case resolves to alive, and pid reuse is
  detected on Linux through process start time. Locks record `format=1`; a lock
  in a newer or unreadable format is treated as held and alive and refused with
  `ELOCKFORMAT` (exit 9), so an older install never releases a newer one's
  lock. See `docs/LOCKING.md`.
- **Slot lifecycle.** Environment-aware claims (`--require-env`,
  `create --with-env`, `doctor --fix-env`), provider bootstrap hints, safe
  phantom-dirty healing (`refresh`, opt-in `auto_refresh`), per-lock TTLs,
  structured task metadata, and opt-in finished-slot auto-release. `recycle`
  resyncs submodules, verifies the slot is claimable before releasing, and
  keeps the lock if it is not.
- **Providers.** A twelve-function contract with core defaults; `worktree`
  (default) and `fullclone`; `provider_path` for private, project-specific
  providers. Providers may not touch the lock directory.
- **Configuration.** A strict-subset YAML parser: unrecognised syntax is a
  `file:line` error, never a silently dropped key. `root` and `lock_dir` are
  canonicalised, so symlinked paths cannot produce two lock files.
- **MCP server.** `mcp/agentws-mcp`, bash and jq, eleven `workspace_*` tools,
  each one `exec` of `agentws --json`. No force parameter, per-session lock
  owners, lifecycle `instructions`, protocol version negotiation (2025-06-18,
  2025-03-26, 2024-11-05).
- **Agent docs.** `AGENTS.md`, the harness-neutral contract, and the
  `skills/agentws` skill with the same ritual plus headless-worker rules.
- **Tests and CI.** bats suite (liveness matrix over a faked `/proc`, a 20-way
  acquisition race, slot lifecycle, lock format, onboarding and self-update),
  shellcheck, and `scripts/check-release.sh` (VERSION, CHANGELOG, and tag
  agree) run on every pull request. Pushing a `v*` tag runs the check and
  publishes the GitHub release from this file.

### Known limitations

- macOS, Git Bash, and MSYS2 have no `/proc`, so locks expire by TTL only.
  `ttl_hours: 4` is recommended there. `doctor` and `locks --json`
  (`"liveness_supported": false`) report it.
- Git Bash and MSYS2 are best-effort; `noclobber` atomicity on NTFS is
  unverified. Windows is supported through WSL2 only.
- The MCP server needs bash 4.1 or newer and `jq`; the CLI needs neither.
  bash 3.2 compatibility of the CLI is checked by review, not yet by CI.
- `agentws setup` has been run against Claude Code and Codex CLI. The Copilot
  CLI, Cursor, and Gemini CLI entries follow their documented formats and have
  not been run here.

[Unreleased]: https://github.com/esola-thomas/agentws/compare/v0.0.1...HEAD
[0.0.1]: https://github.com/esola-thomas/agentws/releases/tag/v0.0.1
[0.0.0]: https://github.com/esola-thomas/agentws/releases/tag/v0.0.0
