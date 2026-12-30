#!/usr/bin/env bats
# owner_identity.bats - the identity of the DEFAULT CLI lock owner.
#
# A harness session (Claude Code and friends) spawns a fresh shell for every
# command, so the old user@host:$$ default changed on every call and unlock
# refused the caller's own lock. With a harness session id the default is
# user@host:s-<first 12 id chars> and survives that shell churn; without a
# usable id the $$ default stands. helper.bash exports AGENTWS_OWNER=tester,
# so each test unsets the owner vars first: these tests are about the
# fallback, never the explicit case.

load helper

setup()    { setup_sandbox 1 2 3; unset AGENTWS_OWNER WSCTL_OWNER AGENTWS_HARNESS_SESSION CLAUDE_CODE_SESSION_ID; }
teardown() { teardown_sandbox; }

@test "lock then unlock from two separate calls share a session-derived owner" {
  # Each run is its own process, so $$ differs between the two calls; only a
  # session-stable owner lets the second call release the first one's lock.
  export CLAUDE_CODE_SESSION_ID="abc123def456ghi789"
  run agentws lock 1 "work"
  [ "$status" -eq 0 ]
  grep -q '^owner=.*:s-abc123def456$' "$(lock_path 1)"
  run agentws unlock 1
  [ "$status" -eq 0 ]
  [ ! -f "$(lock_path 1)" ]
}

@test "a different session id is refused as not you" {
  export CLAUDE_CODE_SESSION_ID="aaaa1111bbbb2222"
  run agentws lock 1 "work"
  [ "$status" -eq 0 ]
  grep -q '^owner=.*:s-aaaa1111bbbb$' "$(lock_path 1)"
  export CLAUDE_CODE_SESSION_ID="cccc3333dddd4444"
  run agentws unlock 1
  [ "$status" -eq 1 ]
  [[ "$output" == *"not you"* ]]
  [ -f "$(lock_path 1)" ]
}

@test "no session id variables keep the :pid default" {
  run agentws lock 1 "work"
  [ "$status" -eq 0 ]
  grep -Eq "^owner=${USER}@[A-Za-z0-9._-]+:[0-9]+$" "$(lock_path 1)"
}

@test "an unset USER falls back to the login name" {
  unset USER
  run agentws lock 1 "work"
  [ "$status" -eq 0 ]
  grep -Eq "^owner=$(id -un)@[A-Za-z0-9._-]+:[0-9]+$" "$(lock_path 1)"
  run agentws status
  [ "$status" -eq 0 ]
}

@test "AGENTWS_OWNER wins over a session id" {
  export AGENTWS_OWNER="harness:task-7"
  export CLAUDE_CODE_SESSION_ID="ffff0000eeee1111"
  run agentws lock 1 "work"
  [ "$status" -eq 0 ]
  grep -q '^owner=harness:task-7$' "$(lock_path 1)"
}

@test "AGENTWS_HARNESS_SESSION takes precedence over CLAUDE_CODE_SESSION_ID" {
  export AGENTWS_HARNESS_SESSION="hhhh1111iiii2222"
  export CLAUDE_CODE_SESSION_ID="cccc3333dddd4444"
  run agentws lock 1 "work"
  [ "$status" -eq 0 ]
  grep -q '^owner=.*:s-hhhh1111iiii$' "$(lock_path 1)"
}

@test "a session id with unusable characters falls back to the pid form" {
  export CLAUDE_CODE_SESSION_ID="bad sid/with:chars"
  run agentws lock 1 "work"
  [ "$status" -eq 0 ]
  grep -Eq "^owner=${USER}@[A-Za-z0-9._-]+:[0-9]+$" "$(lock_path 1)"
}
