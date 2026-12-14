#!/usr/bin/env bats
# mcp_locks.bats - the read-only workspace_locks tool. It advertises no
# required arguments and no force property, returns the CLI's locks envelope
# verbatim (owner and stale state included), and answers an unlocked farm
# with an empty list instead of an error.

load helper

MCP="$AGENTWS_REPO_ROOT/mcp/agentws-mcp"

setup() {
  setup_sandbox 1 2 3
}
teardown() { teardown_sandbox; }

# One bare line-delimited request in, the reply's result object out (the
# server replies unframed when the request was unframed).
mcp_result() { # mcp_result <request-json>
  printf '%s\n' "$1" | "$MCP" 2>/dev/null | jq -c '.result'
}

# The envelope a tools/call hands the model, as text.
mcp_envelope() { # mcp_envelope <request-json>
  mcp_result "$1" | jq -r '.content[0].text'
}

@test "tools/list advertises workspace_locks with no required arguments and no force property" {
  local tools locks_schema
  tools="$(mcp_result '{"jsonrpc":"2.0","id":1,"method":"tools/list","params":{}}' | jq -c '.tools')"
  [ "$(printf '%s' "$tools" | jq -r '[.[].name] | index("workspace_locks") != null')" = true ]
  locks_schema="$(printf '%s' "$tools" | jq -c '.[] | select(.name=="workspace_locks") | .inputSchema')"
  [ "$(printf '%s' "$locks_schema" | jq -r 'has("required")')" = false ]
  [ "$(printf '%s' "$locks_schema" | jq -r '[.properties // {} | keys[]] | map(select(. == "force")) | length')" = 0 ]
}

@test "workspace_locks returns the owner of a locked slot, verbatim from the CLI" {
  agentws --owner mcp:s1 lock 1 held-by-mcp >/dev/null
  local out
  out="$(mcp_envelope '{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"workspace_locks","arguments":{"session":"s1"}}}')"
  [ "$(printf '%s' "$out" | jq -r '.ok')" = true ]
  [ "$(printf '%s' "$out" | jq -r '.error')" = null ]
  [ "$(printf '%s' "$out" | jq -r '.command')" = locks ]
  [ "$(printf '%s' "$out" | jq -r '.data.locks | length')" = 1 ]
  [ "$(printf '%s' "$out" | jq -r '.data.locks[0].owner')" = mcp:s1 ]
  [ "$(printf '%s' "$out" | jq -r '.data.locks[0].slot')" = 1 ]
  [ "$(printf '%s' "$out" | jq -r '.data.locks[0].reason')" = held-by-mcp ]
}

@test "workspace_locks on an unlocked farm returns an empty list, not an error" {
  local out
  out="$(mcp_envelope '{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"workspace_locks","arguments":{"session":"s1"}}}')"
  [ "$(printf '%s' "$out" | jq -r '.ok')" = true ]
  [ "$(printf '%s' "$out" | jq -r '.error')" = null ]
  [ "$(printf '%s' "$out" | jq -r '.data.locks | length')" = 0 ]
}

@test "workspace_locks is callable with no arguments at all" {
  local out
  out="$(mcp_envelope '{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"workspace_locks","arguments":{}}}')"
  [ "$(printf '%s' "$out" | jq -r '.ok')" = true ]
  [ "$(printf '%s' "$out" | jq -r '.error')" = null ]
  [ "$(printf '%s' "$out" | jq -r '.data.locks | length')" = 0 ]
}

@test "workspace_locks passes stale state through and touches no state" {
  write_lock_default 1 "owner=mcp:s1" "owner_pid=4242" "owner_start=777"
  local before out
  before="$(cat "$(lock_path 1)")"
  out="$(mcp_envelope '{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"workspace_locks","arguments":{}}}')"
  [ "$(printf '%s' "$out" | jq -r '.ok')" = true ]
  [ "$(printf '%s' "$out" | jq -r '.data.locks[0].stale')" = true ]
  [ "$(printf '%s' "$out" | jq -r '.data.locks[0].stale_reason')" = process_dead ]
  [ "$(cat "$(lock_path 1)")" = "$before" ]
}
