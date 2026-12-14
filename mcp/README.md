# agentws MCP server

`agentws-mcp` is a JSON-RPC 2.0 stdio server that exposes the full agentws
lifecycle to an MCP client. It contains no workspace logic. Every tool shells
out to `agentws <cmd> --json`, the same interface a human uses at the terminal,
and returns that envelope unchanged. If the server and the CLI ever disagree,
the server is wrong.

## Requirements

- bash 4.1 or newer (the framing reader uses `read -r -N`). The agentws CLI
  itself still runs on bash 3.2; only this server needs 4.1. `agentws setup`
  looks for one (see Wiring). On a 3.2-only host it skips MCP; call
  `agentws --json` from a shell tool instead.
- `jq` on PATH.
- `agentws` on PATH, or `AGENTWS_BIN` set to its absolute path.

## Environment

| Variable | Meaning |
|---|---|
| `AGENTWS_BIN` | Absolute path to the agentws CLI. Defaults to `../bin/agentws` next to this script, then PATH. |
| `AGENTWS_CONFIG` | Path to the `.agentws.yml` to serve. |
| `AGENTWS_OWNER_PREFIX` | Prefix for lock owner strings. Default `mcp`. Owners are `<prefix>:<session>`. |

## Tools

Fourteen tools cover acquisition, inspection, checkpoints, maintenance,
creation, and end-of-task cleanup.

| Tool | Required arguments |
|---|---|
| `workspace_status` | `session` |
| `workspace_locks` | none (optional `session`; read-only, lists every lock) |
| `workspace_claim` | `session`, `reason` (optional `session_pid`, `ttl`, `task_id`, `branch`, `agent`, `require_env`, `slot`). The result carries `label` and `claim_warnings`; provider environment values, bootstrap hints, and notices are kept out of MCP responses. |
| `workspace_lock` | `session`, `slot`, `reason` (optional `session_pid`, `ttl`, and structured metadata) |
| `workspace_release` | `session`, `slot` |
| `workspace_sync` | `session` (optional `slot`) |
| `workspace_doctor` | `session` (optional `slot`, `fix_env`) |
| `workspace_refresh` | `session` (optional `slot`) |
| `workspace_prune` | `session` (optional `slot`, `confirm`) |
| `workspace_create` | `session`, `slot` (optional `with_env`) |
| `workspace_recycle` | `session`, `slot` (optional `branch`, `clean_untracked`) |
| `workspace_reap` | `session` (optional `confirm`; false previews) |
| `workspace_done` | same as `workspace_recycle` |
| `workspace_checkpoint` | `session`, `action` (`set`, `show`, `clear`; optional `slot`, and for `set`: `phase`, `pr`, `next`, `note`, `body`) |

`workspace_checkpoint` without `slot` acts on the slot holding the server's
working directory, which is the directory the harness started the server in.
`set` and `clear` succeed when this session holds the slot's lock or the
server runs inside the slot; see `checkpoint` in
[REFERENCE.md](../docs/REFERENCE.md#checkpoints).

Each returns one text content block holding the exact agentws envelope:

```json
{"ok":true,"command":"claim","data":{"slot":"1","path":"/ws/1_demo", ...},"error":null}
```

`isError` is true whenever the envelope says `ok:false`.

### `session` is required everywhere

One server process can serve several agent sessions. Without a caller-supplied
identity they would all share one lock owner string, and session B's release
would silently free session A's lock. So every call carries a `session` string,
the lock owner is `<prefix>:<session>`, and `workspace_release` re-reads the
lock and refuses with `not_owner` when the recorded owner is not this session's.
Use one stable value for the whole session. The read-only `workspace_locks`
is the one exception: it scopes nothing and changes nothing, so it takes no
required arguments.

### `session_pid` is optional and rarely needed

The server never records its own pid as the lock's `owner_pid`. It clears
`AGENTWS_PID` for every child invocation. If it did not, a server restart would
make every live lock read as process-dead and become takeover-able, and a
surviving server would make a dead agent's lock look alive.

The default is therefore TTL-only expiry. A caller that has a genuinely
long-lived process of its own may pass its pid as `session_pid`, and the lock
will then also expire the moment that process dies. Passing the pid of a shell
spawned for a single command is worse than passing nothing.

### There is no force

No tool takes a force flag, and a `busy` result is never retried. Taking over
another agent's lock stays a human action at the CLI (`agentws unlock --force`).
A `busy` answer is final; pick another slot or wait.

### Exit trap

On shutdown the server releases locks it recorded as taken by its sessions.
This is an optimisation, not a correctness dependency: a lock that outlives the
trap is still correct, it just waits out its TTL.

## Wiring

`agentws setup` registers this server with every AI tool it finds, by absolute
path into the install, so `agentws update` upgrades every tool at once:

| Tool | Registered with |
|---|---|
| Claude Code | `claude mcp add agentws --scope user --env AGENTWS_OWNER_PREFIX=claude -- <bash> <path>` |
| Codex CLI | `codex mcp add agentws --env AGENTWS_OWNER_PREFIX=codex -- <bash> <path>` |
| Copilot CLI | `mcpServers.agentws` in `~/.copilot/mcp-config.json` (`type: local`) |
| Cursor | `mcpServers.agentws` in `~/.cursor/mcp.json` (`type: stdio`) |
| Gemini CLI | `mcpServers.agentws` in `~/.gemini/settings.json` |

`<bash>` is the absolute path of a bash 4.1+, and the JSON entries use it as
`command` with `args: [<path>]`. Setup takes the first of `bash` on PATH,
`/opt/homebrew/bin/bash`, and `/usr/local/bin/bash` that is 4.1 or newer.
The path is absolute because a tool launched from a GUI gets a minimal PATH
(`/usr/bin:/bin`) and would otherwise run the server with macOS bash 3.2. If
no candidate qualifies, setup registers no server and says so.

`agentws setup --check` shows `mcp:stale` for an entry that does not run this
server with that bash, such as one written by an older setup. Run
`agentws setup` to rewrite it.

The prefix shown is the default. Re-running setup keeps the
`AGENTWS_OWNER_PREFIX` already on an agentws entry, because changing it
orphans the locks held under the old prefix. If the prefix is present but
setup cannot read it, setup leaves that tool's entry unchanged and says so.

No `AGENTWS_CONFIG` is needed: the server finds the farm from its working
directory, or falls back to the default farm set by `agentws init` or
`agentws use`. Set `AGENTWS_CONFIG` in the server's env only to pin one farm.

For any other MCP client, the entry is:

```json
{"mcpServers":{"agentws":{"command":"/opt/homebrew/bin/bash","args":["/home/you/.local/share/agentws/mcp/agentws-mcp"],"env":{"AGENTWS_OWNER_PREFIX":"mytool"}}}}
```

Smoke test: have the agent call `workspace_status`, then run
`agentws status --json | jq .` in a terminal. They must agree field for field,
because they are the same exec.

## Fallback: no MCP required

Nothing in agentws is reachable only through MCP. Any tool that can run a shell
command uses the CLI directly:

```bash
agentws status --json
agentws claim --json "fp legality migration"
eval "$(agentws claim --print-env 'fp legality migration')"
agentws unlock 2 --json
```

stdout under `--json` is exactly one line of valid JSON; narrative goes to
stderr.

## Manual smoke test

```bash
printf 'Content-Length: 72\r\n\r\n{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}' | ./agentws-mcp
```

The server also accepts bare line-delimited JSON when no `Content-Length`
header is present, and replies in whichever framing the peer used.
