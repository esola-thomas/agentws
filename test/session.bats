#!/usr/bin/env bats
# session.bats - agentws sessions: the artifact folder created by the first
# checkout of an agent session, its binding, checkpoints in it, retention, and
# the session-start / pre-tool-use context that points agents at it.

load helper

setup() {
  setup_sandbox 1 2 3
  unset AGENTWS_SESSION AGENTWS_HARNESS_SESSION CLAUDE_CODE_SESSION_ID CLAUDE_ENV_FILE
  SESS="$ROOT/.agentws/sessions"
  TODAY="$(date +%Y%m%d)"
}
teardown() { teardown_sandbox; }

last_json() { printf '%s' "${lines[${#lines[@]}-1]}"; }
lock_session() { sed -n 's/^session=//p' "$(lock_path "$1")"; }
meta() { sed -n "s/^$2=//p" "$SESS/$1/meta"; }
session_count() { find "$SESS" -mindepth 1 -maxdepth 1 -type d 2>/dev/null | wc -l | tr -d ' '; }
age_tree() { find "$1" -exec touch -t 202001010000 {} +; } # age_tree <path>: last used long ago

@test "the first claim creates a session named after an explicit owner's task" {
  export AGENTWS_OWNER="claude:fix-parser" CLAUDE_CODE_SESSION_ID=h-1
  run agentws claim 'Fix the parser'
  [ "$status" -eq 0 ]
  [ "$(lock_session 1)" = "$TODAY-fix-parser" ]
  [ -d "$SESS/$TODAY-fix-parser/checkpoints" ]
  [ "$(meta "$TODAY-fix-parser" owner)" = "claude:fix-parser" ]
  [ "$(meta "$TODAY-fix-parser" title)" = "Fix the parser" ]
  [ "$(meta "$TODAY-fix-parser" status)" = active ]
  [ "$(meta "$TODAY-fix-parser" harness)" = h-1 ]
  [ "$(meta "$TODAY-fix-parser" slots)" = 1 ]
  [ "$(stat -c %a "$SESS" 2>/dev/null || stat -f %Lp "$SESS")" = 700 ]
}

@test "a default owner names the session from the reason; a clash gets a suffix" {
  unset AGENTWS_OWNER
  agentws claim 'Ship the Big Feature!' >/dev/null 2>&1
  [ "$(lock_session 1)" = "$TODAY-ship-the-big-feature" ]
  mkdir -p "$SESS/$TODAY-again"
  printf 'id=x\n' > "$SESS/$TODAY-again/meta"
  agentws claim 'again' >/dev/null 2>&1
  [ "$(lock_session 2)" = "$TODAY-again-2" ]
}

@test "claims of one harness session share one agentws session, even across owners" {
  export CLAUDE_CODE_SESSION_ID=h-1
  AGENTWS_OWNER=claude:a agentws claim one >/dev/null 2>&1
  AGENTWS_OWNER=claude:b agentws claim two >/dev/null 2>&1
  [ "$(lock_session 1)" = "$(lock_session 2)" ]
  [ "$(meta "$(lock_session 1)" slots)" = "1 2" ]
  [ "$(session_count)" -eq 1 ]
}

@test "without a harness match an explicit owner resumes its open session; others get new ones" {
  AGENTWS_OWNER=claude:orch CLAUDE_CODE_SESSION_ID=h-1 agentws claim one >/dev/null 2>&1
  AGENTWS_OWNER=claude:orch CLAUDE_CODE_SESSION_ID=h-2 agentws claim two >/dev/null 2>&1
  [ "$(lock_session 1)" = "$(lock_session 2)" ]
  [ "$(meta "$(lock_session 1)" harness)" = "h-1 h-2" ]
  AGENTWS_OWNER=claude:other CLAUDE_CODE_SESSION_ID=h-3 agentws claim three >/dev/null 2>&1
  [ "$(lock_session 3)" != "$(lock_session 1)" ]
  # A closed session is not resumed by owner.
  AGENTWS_OWNER=claude:other agentws unlock 3 >/dev/null
  AGENTWS_OWNER=claude:other CLAUDE_CODE_SESSION_ID=h-3 agentws session close >/dev/null
  AGENTWS_OWNER=claude:other CLAUDE_CODE_SESSION_ID=h-4 agentws claim four >/dev/null 2>&1
  [ "$(lock_session 3)" = "$TODAY-other-2" ]
}

@test "AGENTWS_SESSION binds a claim to a named session" {
  AGENTWS_OWNER=claude:orch agentws claim one >/dev/null 2>&1
  AGENTWS_OWNER=claude:worker AGENTWS_SESSION="$(lock_session 1)" agentws lock 2 'worker task' >/dev/null
  [ "$(lock_session 2)" = "$(lock_session 1)" ]
}

@test "a worker inside a claimed slot resolves the session from the lock" {
  AGENTWS_OWNER=claude:orch CLAUDE_CODE_SESSION_ID=h-orch agentws claim one >/dev/null 2>&1
  cd "$ROOT/1_proj"
  run env CLAUDE_CODE_SESSION_ID=h-worker "$AGENTWS_BIN" session path
  [ "$status" -eq 0 ]
  [ "$output" = "$SESS/$(lock_session 1)" ]
  CLAUDE_CODE_SESSION_ID=h-worker agentws checkpoint set --phase impl >/dev/null
  [ -f "$SESS/$(lock_session 1)/checkpoints/1.checkpoint" ]
}

@test "refusals, maintenance locks, and dry runs create no session" {
  write_lock_default 1
  run agentws lock 1 mine
  [ "$status" -ne 0 ]
  [ "$(session_count)" -eq 0 ]
  agentws --dry-run claim nothing >/dev/null 2>&1
  [ "$(session_count)" -eq 0 ]
  agentws tend >/dev/null 2>&1 || true
  [ "$(session_count)" -eq 0 ]
  [ -z "$(sed -n 's/^session=//p' "$(lock_path 1)")" ]
}

@test "lock --takeover keeps the session; an old lock without one gets one" {
  export AGENTWS_PID=$$
  AGENTWS_OWNER=claude:x agentws claim one >/dev/null 2>&1
  local sid; sid="$(lock_session 1)"
  AGENTWS_OWNER=claude:x agentws lock --takeover 1 >/dev/null
  [ "$(lock_session 1)" = "$sid" ]
  write_lock_default 2 "owner=claude:y"
  AGENTWS_OWNER=claude:y agentws lock --takeover 2 >/dev/null
  [ -n "$(lock_session 2)" ]
  [ -d "$SESS/$(lock_session 2)" ]
}

@test "a stale lock of another session hands its checkpoint over as .prev and keeps its own copy" {
  AGENTWS_OWNER=claude:old agentws claim old-task >/dev/null 2>&1
  local old; old="$(lock_session 1)"
  (cd "$ROOT/1_proj" && AGENTWS_OWNER=claude:old agentws checkpoint set --phase half --next 'finish it' >/dev/null)
  # The old holder's process is gone.
  mkproc 4242 777
  printf 'owner_pid=4242\nowner_start=1\n' >> "$(lock_path 1)"
  AGENTWS_OWNER=claude:new agentws lock 1 new-task >/dev/null
  local new; new="$(lock_session 1)"
  [ "$new" != "$old" ]
  [ -f "$SESS/$old/checkpoints/1.checkpoint" ]
  [ "$(sed -n 's/^next=//p' "$SESS/$new/checkpoints/1.checkpoint.prev")" = 'finish it' ]
  run agentws checkpoint show 1 --json
  [ "$(last_json | jq -r '.data.previous.owner')" = claude:old ]
}

@test "claim output carries the session: notice, --print-env, and --json" {
  export AGENTWS_OWNER=claude:out
  run agentws claim one
  [[ "$output" == *"agentws session: $TODAY-out"* ]]
  [[ "$output" == *"Session artifacts go in $SESS/$TODAY-out:"* ]]
  [[ "$output" == *"Never write artifacts in a slot checkout or the farm root."* ]]
  run bash -c '"$1" claim --print-env two 2>/dev/null' _ "$AGENTWS_BIN"
  [[ "$output" == *"export AGENTWS_SESSION='$TODAY-out'"* ]]
  [[ "$output" == *"export AGENTWS_SESSION_DIR='$SESS/$TODAY-out'"* ]]
  run bash -c '"$1" --json claim three 2>/dev/null' _ "$AGENTWS_BIN"
  [ "$(printf '%s' "$output" | jq -r '.data.session')" = "$TODAY-out" ]
  [ "$(printf '%s' "$output" | jq -r '.data.session_dir')" = "$SESS/$TODAY-out" ]
  run bash -c '"$1" --json status 2>/dev/null' _ "$AGENTWS_BIN"
  [ "$(printf '%s' "$output" | jq -r '.data.slots[] | select(.slot=="1") | .session')" = "$TODAY-out" ]
}

@test "session show, list, close, and resume" {
  export AGENTWS_OWNER=claude:life CLAUDE_CODE_SESSION_ID=h-1
  agentws claim 'the work' >/dev/null 2>&1
  run agentws session
  [ "$status" -eq 0 ]
  [[ "$output" == *"session $TODAY-life (active), owner claude:life"* ]]
  [[ "$output" == *"slots:   1"* ]]
  run agentws session list
  [[ "$output" == *"$TODAY-life"*"active"*"the work"* ]]
  run agentws --json session close --summary 'shipped'
  [ "$(last_json | jq -r '.data.status')" = closed ]
  [ "$(last_json | jq -r '.data.summary')" = shipped ]
  run agentws session list
  [[ "$output" != *"$TODAY-life"* ]]
  run agentws session list --all
  [[ "$output" == *"$TODAY-life"*closed* ]]
  # A new harness session continues it.
  CLAUDE_CODE_SESSION_ID=h-2 run agentws session resume "$TODAY-life"
  [ "$status" -eq 0 ]
  [[ "$output" == *"Read first: SESSION.md"* ]]
  [ "$(meta "$TODAY-life" status)" = active ]
  [ "$(meta "$TODAY-life" harness)" = "h-1 h-2" ]
}

@test "session usage errors: unbound, bad ids, unknown actions, --summary elsewhere" {
  run agentws session
  [ "$status" -eq 6 ]
  [[ "$output" == *"no agentws session is bound here"* ]]
  run agentws session show ../etc
  [ "$status" -eq 6 ]
  run agentws session show nope
  [ "$status" -eq 6 ]
  run agentws session frob
  [ "$status" -eq 2 ]
  run agentws session resume
  [ "$status" -eq 2 ]
  run agentws status --summary x
  [ "$status" -eq 2 ]
  run agentws session list --bogus
  [ "$status" -eq 2 ]
}

@test "prune compresses unused sessions, removes old archives, and never touches a held one" {
  AGENTWS_OWNER=claude:held agentws claim held >/dev/null 2>&1
  AGENTWS_OWNER=claude:idle agentws claim idle >/dev/null 2>&1
  AGENTWS_OWNER=claude:fresh agentws claim fresh >/dev/null 2>&1
  AGENTWS_OWNER=claude:idle agentws unlock 2 >/dev/null
  AGENTWS_OWNER=claude:fresh agentws unlock 3 >/dev/null
  mkdir -p "$SESS/$TODAY-idle/logs" && printf 'x\n' > "$SESS/$TODAY-idle/logs/w.log"
  age_tree "$SESS/$TODAY-idle"
  age_tree "$SESS/$TODAY-held"

  run agentws --dry-run session prune
  [[ "$output" == *"would compress session $TODAY-idle"* ]]
  [ -d "$SESS/$TODAY-idle" ]

  run agentws session prune
  [ "$status" -eq 0 ]
  [[ "$output" == *"compressed session $TODAY-idle"* ]]
  [ ! -e "$SESS/$TODAY-idle" ]
  [ -f "$SESS/$TODAY-idle.tar.gz" ]
  tar -tzf "$SESS/$TODAY-idle.tar.gz" | grep -q "$TODAY-idle/logs/w.log"
  [ -d "$SESS/$TODAY-held" ]
  [ -d "$SESS/$TODAY-fresh" ]
  [ -z "$(find "$SESS" -name '.*.tmp')" ]

  # Archived sessions are listed and can be resumed.
  run agentws session list --all
  [[ "$output" == *"$TODAY-idle"*archived* ]]

  # remove_days - compress_days after compression, the archive goes.
  touch -t 202001010000 "$SESS/$TODAY-idle.tar.gz"
  run agentws session prune
  [[ "$output" == *"removed archived session $TODAY-idle"* ]]
  [ ! -e "$SESS/$TODAY-idle.tar.gz" ]
}

@test "resume restores an archived session" {
  AGENTWS_OWNER=claude:old agentws claim old >/dev/null 2>&1
  AGENTWS_OWNER=claude:old agentws unlock 1 >/dev/null
  printf 'state\n' > "$SESS/$TODAY-old/SESSION.md"
  age_tree "$SESS/$TODAY-old"
  agentws session prune >/dev/null
  [ -f "$SESS/$TODAY-old.tar.gz" ]
  run agentws session resume "$TODAY-old"
  [ "$status" -eq 0 ]
  [ "$(cat "$SESS/$TODAY-old/SESSION.md")" = state ]
  [ ! -e "$SESS/$TODAY-old.tar.gz" ]
}

@test "retention days are configurable, 0 turns a step off, and must be ordered" {
  printf 'session_compress_days: 0\n' >> "$CONFIG"
  AGENTWS_OWNER=claude:keep agentws claim keep >/dev/null 2>&1
  AGENTWS_OWNER=claude:keep agentws unlock 1 >/dev/null
  age_tree "$SESS/$TODAY-keep"
  run agentws session prune
  [ -d "$SESS/$TODAY-keep" ]
  [ "$(agentws --json config | jq -r '.data.session_compress_days')" = 0 ]
  [ "$(agentws --json config | jq -r '.data.sessions_dir')" = "$SESS" ]

  printf 'session_compress_days: 30\nsession_remove_days: 10\n' >> "$CONFIG"
  run agentws status
  [ "$status" -ne 0 ]
  [[ "$output" == *"session_remove_days (10) must be greater than session_compress_days (30)"* ]]
}

@test "tend prunes sessions and reports it; tend --check only reports" {
  AGENTWS_OWNER=claude:idle agentws claim idle >/dev/null 2>&1
  AGENTWS_OWNER=claude:idle agentws unlock 1 >/dev/null
  age_tree "$SESS/$TODAY-idle"
  run agentws --json tend --check
  [[ "$(last_json | jq -r '.data.sessions[0]')" == "[dry-run] would compress session $TODAY-idle"* ]]
  [ -d "$SESS/$TODAY-idle" ]
  run agentws --json tend
  [[ "$(last_json | jq -r '.data.sessions[0]')" == "compressed session $TODAY-idle"* ]]
  [ -f "$SESS/$TODAY-idle.tar.gz" ]
}

@test "session-start: bound session context and CLAUDE_ENV_FILE export; open sessions when unbound" {
  AGENTWS_OWNER=claude:orch CLAUDE_CODE_SESSION_ID=h-1 agentws claim 'orchestrate' >/dev/null 2>&1
  cd "$ROOT"
  : > "$SANDBOX/envfile"
  run env CLAUDE_CODE_SESSION_ID=h-1 CLAUDE_ENV_FILE="$SANDBOX/envfile" "$AGENTWS_BIN" hook session-start
  [ "$status" -eq 0 ]
  [[ "$output" == *"agentws session $TODAY-orch (active): orchestrate"* ]]
  [[ "$output" == *"Session artifacts go in $SESS/$TODAY-orch:"* ]]
  grep -qx "export AGENTWS_SESSION='$TODAY-orch'" "$SANDBOX/envfile"
  grep -qx "export AGENTWS_SESSION_DIR='$SESS/$TODAY-orch'" "$SANDBOX/envfile"

  : > "$SANDBOX/envfile"
  run env CLAUDE_CODE_SESSION_ID=h-new CLAUDE_ENV_FILE="$SANDBOX/envfile" "$AGENTWS_BIN" hook session-start
  [ "$status" -eq 0 ]
  [[ "$output" == *"one is created when you claim a slot"* ]]
  [[ "$output" == *"Open sessions (continue one with: agentws session resume <id>):"* ]]
  [[ "$output" == *"$TODAY-orch  orchestrate"* ]]
  [ ! -s "$SANDBOX/envfile" ]

  # Inside the claimed slot a worker sees the notice with its session.
  cd "$ROOT/1_proj"
  : > "$SANDBOX/envfile"
  run env CLAUDE_CODE_SESSION_ID=h-worker CLAUDE_ENV_FILE="$SANDBOX/envfile" "$AGENTWS_BIN" hook session-start
  [[ "$output" == *"agentws session: $TODAY-orch"* ]]
  grep -qx "export AGENTWS_SESSION='$TODAY-orch'" "$SANDBOX/envfile"
}

# nudge <cwd> <file_path> [tool]: run the pre-tool-use hook for a write
nudge() {
  jq -cn --arg cwd "$1" --arg p "$2" --arg t "${3:-Write}" \
    '{session_id:"x",cwd:$cwd,hook_event_name:"PreToolUse",tool_name:$t,tool_input:{file_path:$p,content:"x"}}' > "$SANDBOX/in.json"
  run bash -c '"$1" hook pre-tool-use < "$2"' _ "$AGENTWS_BIN" "$SANDBOX/in.json"
}

@test "pre-tool-use nudges artifact writes at the farm root and slot roots, never deciding" {
  export CLAUDE_CODE_SESSION_ID=x
  AGENTWS_OWNER=claude:orch agentws claim one >/dev/null 2>&1
  nudge "$ROOT" "$ROOT/REPORT-audit.md"
  [ "$status" -eq 0 ]
  [ "$(printf '%s' "$output" | jq -r '.hookSpecificOutput.permissionDecision')" = null ]
  [[ "$(printf '%s' "$output" | jq -r '.hookSpecificOutput.additionalContext')" == *"is in the farm root. Session artifacts"*"belong in $SESS/$TODAY-orch."* ]]
  nudge "$ROOT" "SESSION-x.md"
  [[ "$output" == *additionalContext* ]]
  nudge "$ROOT/1_proj" "$ROOT/1_proj/SESSION.md"
  [[ "$(printf '%s' "$output" | jq -r '.hookSpecificOutput.additionalContext')" == *"is in the root of slot 1 (1_proj)"* ]]
  [ "$(printf '%s' "$output" | jq -r '.hookSpecificOutput.permissionDecision')" = null ]

  # Not artifacts: farm config and docs, repo files below a slot root, Edits.
  nudge "$ROOT" "$ROOT/AGENTWS.md"
  [ -z "$output" ]
  nudge "$ROOT/1_proj" "$ROOT/1_proj/docs/REPORT.md"
  [ -z "$output" ]
  nudge "$ROOT/1_proj" "$ROOT/1_proj/main.py"
  [ -z "$output" ]
  nudge "$ROOT" "$ROOT/REPORT-audit.md" Edit
  [ -z "$output" ]
  nudge "$ROOT" "$SESS/$TODAY-orch/REPORT.md"
  [ -z "$output" ]

  # A denial still wins over a nudge.
  nudge "$ROOT/1_proj" "$ROOT/2_proj/SESSION.md"
  [ "$(printf '%s' "$output" | jq -r '.hookSpecificOutput.permissionDecision')" = deny ]
}

@test "unbound nudge names where sessions are created" {
  nudge "$ROOT" "$ROOT/NOTES.md"
  [[ "$(printf '%s' "$output" | jq -r '.hookSpecificOutput.additionalContext')" == *"$SESS/<id> (created by your first agentws claim"* ]]
}

@test "harness ids match whole words only, dots literal" {
  AGENTWS_OWNER=claude:a CLAUDE_CODE_SESSION_ID=ab.c agentws claim one >/dev/null 2>&1
  local a; a="$(lock_session 1)"
  CLAUDE_CODE_SESSION_ID=abxc run agentws session path
  [ "$status" -eq 6 ]
  CLAUDE_CODE_SESSION_ID=ab run agentws session path
  [ "$status" -eq 6 ]
  CLAUDE_CODE_SESSION_ID=ab.c run agentws session path
  [ "$output" = "$SESS/$a" ]
}

@test "the same owner retaking its own stale lock stays in that lock's session" {
  AGENTWS_OWNER=claude:x CLAUDE_CODE_SESSION_ID=h-1 agentws claim one >/dev/null 2>&1
  local sid; sid="$(lock_session 1)"
  AGENTWS_OWNER=claude:x CLAUDE_CODE_SESSION_ID=h-1 agentws session close >/dev/null
  mkproc 4242 777
  printf 'owner_pid=4242\nowner_start=1\n' >> "$(lock_path 1)"
  AGENTWS_OWNER=claude:x CLAUDE_CODE_SESSION_ID=h-9 agentws lock 1 again >/dev/null
  [ "$(lock_session 1)" = "$sid" ]
}
