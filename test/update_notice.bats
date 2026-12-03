#!/usr/bin/env bats
# update_notice.bats - release check cache, user update settings, the
# session-start update notice, and policy=auto applied by tend.
#
# The install under test is a managed copy of this checkout whose "origin" is
# a local bare repository, so release lookups never touch the network. A git
# wrapper on PATH logs every ls-remote, which is how the cache TTL is checked.

load helper

setup() {
  SANDBOX="$(mktemp -d "${TMPDIR:-/tmp}/agentws-upd.XXXXXX")"
  SANDBOX="$(cd "$SANDBOX" && pwd -P)"
  export HOME="$SANDBOX/home"
  export XDG_CONFIG_HOME="$HOME/.config" XDG_STATE_HOME="$HOME/.local/state"
  export AGENTWS_NO_AUTO_UPDATE=1
  export GIT_CONFIG_GLOBAL="$SANDBOX/gitconfig"
  git config --file "$GIT_CONFIG_GLOBAL" user.email t@example.invalid
  git config --file "$GIT_CONFIG_GLOBAL" user.name tester
  git config --file "$GIT_CONFIG_GLOBAL" init.defaultBranch main
  unset AGENTWS_CONFIG AGENTWS_ROOT AGENTWS_PID AGENTWS_OWNER AGENTWS_UPDATE_CHANNEL \
    AGENTWS_UPDATE_REMOTE AGENTWS_UPDATE_TIMEOUT AGENTWS_UPDATE_INTERVAL_HOURS
  mkdir -p "$HOME"

  REAL_GIT="$(command -v git)"
  mkdir -p "$SANDBOX/stubs"
  cat > "$SANDBOX/stubs/git" <<'SH'
#!/usr/bin/env bash
case "$*" in
  *ls-remote*)
    printf 'ls-remote\n' >> "$GIT_TRACE_TEST"
    [ "${HANG_REMOTE:-0}" = 1 ] && sleep 20 ;;
esac
exec "$REAL_GIT" "$@"
SH
  chmod +x "$SANDBOX/stubs/git"
  export REAL_GIT GIT_TRACE_TEST="$SANDBOX/git.trace"
  export PATH="$SANDBOX/stubs:$PATH"

  # A managed install at 0.0.6, released from a local origin.
  INST="$SANDBOX/inst"
  REL="$SANDBOX/rel.git"
  mkdir -p "$INST"
  cp -R "$AGENTWS_REPO_ROOT/bin" "$AGENTWS_REPO_ROOT/lib" "$AGENTWS_REPO_ROOT/providers" "$INST/"
  printf '0.0.6\n' > "$INST/VERSION"
  git -C "$INST" init -q
  git -C "$INST" add -A
  git -C "$INST" commit -q -m v0.0.6
  git -C "$INST" tag v0.0.6
  git init -q --bare "$REL"
  git -C "$INST" remote add origin "$REL"
  git -C "$INST" push -q origin HEAD:main v0.0.6
  git -C "$INST" checkout -q --detach
  printf 'channel=stable\n' > "$INST/.git/agentws-managed"
  AW="$INST/bin/agentws"
  SETTINGS="$XDG_CONFIG_HOME/agentws/settings"
  CACHE="$XDG_STATE_HOME/agentws/update-check"
  cd "$SANDBOX"
}

teardown() {
  pkill -f "$INST/bin/agentws update" 2>/dev/null || true
  teardown_sandbox
}

release() { # release <version>: a fast-forward commit on main, tagged v<version>
  local w="$SANDBOX/work"
  [ -d "$w" ] || git clone -q "$REL" "$w"
  git -C "$w" pull -q origin main
  printf '%s\n' "$1" > "$w/VERSION"
  git -C "$w" commit -q -am "v$1"
  git -C "$w" tag "v$1"
  git -C "$w" push -q origin HEAD:main "v$1"
}

lookups() { [ -f "$GIT_TRACE_TEST" ] && wc -l < "$GIT_TRACE_TEST" | tr -d ' ' || echo 0; }

hook() { "$AW" hook session-start; }

# A one-slot worktree farm, for tend and status.
make_farm() {
  ROOT="$SANDBOX/ws"
  local src="$ROOT/0_proj" remote="$SANDBOX/proj.git"
  mkdir -p "$ROOT" "$SANDBOX/locks"
  git init -q --bare "$remote"
  git init -q "$src"
  : > "$src/file"
  git -C "$src" add file
  git -C "$src" commit -q -m init
  git -C "$src" remote add origin "$remote"
  git -C "$src" push -q -u origin main
  git -C "$src" checkout -q --detach
  CONFIG="$SANDBOX/.agentws.yml"
  {
    printf 'version: 1\nroot: %s\ntop: proj\nprovider: worktree\n' "$ROOT"
    printf 'default_branch: main\nslots: [0]\nreference_slot: 0\n'
    printf 'lock_dir: %s\n' "$SANDBOX/locks"
  } > "$CONFIG"
  export AGENTWS_CONFIG="$CONFIG" AGENTWS_OWNER=tester
}

@test "version order is numeric per field" {
  run bash -c ". '$AGENTWS_REPO_ROOT/lib/core.sh'; AGENTWS_BIN_DIR='$AGENTWS_REPO_ROOT/bin'
    . '$AGENTWS_REPO_ROOT/lib/update.sh'
    gt() { if update_version_gt \"\$1\" \"\$2\"; then echo y; else echo n; fi; }
    printf '%s' \"\$(gt 0.0.10 0.0.9)\$(gt 0.0.9 0.0.10)\$(gt 0.1.0 0.0.99)\$(gt 1.0 1.0.0)\$(gt v0.0.8 0.0.7)\$(gt 0.0.8 0.0.8)\$(gt 10.0.0 9.9.9)\""
  [ "$status" -eq 0 ]
  [ "$output" = "ynynyny" ]
}

@test "the newest release wins by version, not by string: 0.0.10 over 0.0.9" {
  release 0.0.9
  release 0.0.10
  run "$AW" update --check --json
  [ "$status" -eq 0 ]
  [ "$(printf '%s' "$output" | jq -r '.data.latest')" = 0.0.10 ]
  [ "$(printf '%s' "$output" | jq -r '.data.available')" = true ]
}

@test "up to date: no notice" {
  run "$AW" update --check
  [ "$status" -eq 0 ]
  [[ "$output" == *"latest    0.0.6"* ]]
  [[ "$output" != *"update available"* ]]
  run hook
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "a newer release shows the notice; the hook never installs it" {
  release 0.0.8
  run "$AW" update --check
  [[ "$output" == *"update available: 0.0.6 -> 0.0.8"* ]]
  [ "$(sed -n 's/^latest=//p' "$CACHE")" = 0.0.8 ]
  run hook
  [ "$status" -eq 0 ]
  [[ "$output" == *"agentws 0.0.8 is available (installed 0.0.6). Ask the user before acting"* ]]
  [[ "$output" == *'`agentws update --skip 0.0.8`'* ]]
  [[ "$output" == *'`agentws update --auto on`'* ]]
  [[ "$output" == *"Never choose for the user."* ]]
  [ "$(cat "$INST/VERSION")" = 0.0.6 ]
}

@test "skip hides that version; a newer release shows again" {
  release 0.0.8
  "$AW" update --check >/dev/null
  run "$AW" update --skip 0.0.8
  [ "$status" -eq 0 ]
  grep -qx 'update_skip=0.0.8' "$SETTINGS"
  run hook
  [ -z "$output" ]
  release 0.0.9
  "$AW" update --check >/dev/null
  run hook
  [[ "$output" == *"agentws 0.0.9 is available"* ]]
}

@test "skip rejects a non-version" {
  run "$AW" update --skip latest
  [ "$status" -eq 2 ]
  [ ! -f "$SETTINGS" ]
}

@test "notify off silences the notice and the background check; on restores it" {
  release 0.0.8
  "$AW" update --check >/dev/null
  run "$AW" update --notify off
  [ "$status" -eq 0 ]
  grep -qx 'update_policy=off' "$SETTINGS"
  run hook
  [ -z "$output" ]
  # Off means no background lookups either.
  unset AGENTWS_NO_AUTO_UPDATE
  : > "$GIT_TRACE_TEST"
  "$AW" version >/dev/null
  sleep 1
  [ "$(lookups)" = 0 ]
  "$AW" update --notify on >/dev/null 2>&1
  grep -qx 'update_policy=ask' "$SETTINGS"
  [ "$(grep -c '^update_policy=' "$SETTINGS")" = 1 ]
  run hook
  [[ "$output" == *"agentws 0.0.8 is available"* ]]
}

@test "auto on is refused without a TTY or --yes, and under --json" {
  run "$AW" update --auto on < /dev/null
  [ "$status" -eq 2 ]
  [[ "$output" == *"explicit approval"* ]]
  [ ! -f "$SETTINGS" ]
  run "$AW" update --auto on --json < /dev/null
  [ "$status" -eq 2 ]
  [ "$(printf '%s\n' "$output" | tail -1 | jq -r '.error.code')" = EUSAGE ]
  [ ! -f "$SETTINGS" ]
  run "$AW" update --auto on --yes < /dev/null
  [ "$status" -eq 0 ]
  grep -qx 'update_policy=auto' "$SETTINGS"
  run "$AW" update --auto off
  [ "$status" -eq 0 ]
  grep -qx 'update_policy=ask' "$SETTINGS"
}

@test "settings writes keep other keys and leave no temp files" {
  "$AW" update --skip 0.0.7 >/dev/null 2>&1
  "$AW" update --notify off >/dev/null 2>&1
  "$AW" update --skip 0.0.8 >/dev/null 2>&1
  [ "$(cat "$SETTINGS")" = "$(printf 'update_policy=off\nupdate_skip=0.0.8')" ]
  [ "$(ls -A "$XDG_CONFIG_HOME/agentws")" = settings ]
}

@test "the background check runs at most once per interval and never installs" {
  release 0.0.8
  unset AGENTWS_NO_AUTO_UPDATE
  : > "$GIT_TRACE_TEST"
  "$AW" version >/dev/null
  local i
  for i in $(seq 1 50); do [ -f "$CACHE" ] && break; sleep 0.2; done
  [ "$(sed -n 's/^latest=//p' "$CACHE")" = 0.0.8 ]
  [ "$(lookups)" = 1 ]
  [ "$(cat "$INST/VERSION")" = 0.0.6 ]

  # Within the interval: no second lookup, the newer release is not seen.
  release 0.0.9
  "$AW" version >/dev/null
  hook >/dev/null
  sleep 1
  [ "$(lookups)" = 1 ]
  [ "$(sed -n 's/^latest=//p' "$CACHE")" = 0.0.8 ]

  # Past the interval: one more lookup.
  touch -t 202001010000 "$XDG_STATE_HOME/agentws/last-check"
  "$AW" version >/dev/null
  for i in $(seq 1 50); do [ "$(sed -n 's/^latest=//p' "$CACHE")" = 0.0.9 ] && break; sleep 0.2; done
  [ "$(sed -n 's/^latest=//p' "$CACHE")" = 0.0.9 ]
  [ "$(lookups)" = 2 ]
  [ "$(cat "$INST/VERSION")" = 0.0.6 ]
}

@test "offline: the hook is silent and exits 0; check reports offline" {
  git -C "$INST" remote set-url origin "$SANDBOX/missing.git"
  unset AGENTWS_NO_AUTO_UPDATE
  run hook
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  run "$AW" update --check
  [ "$status" -eq 0 ]
  [[ "$output" == *"offline"* ]]
  [ ! -f "$CACHE" ]
}

@test "a hanging remote never holds up the hook, and check gives up after the timeout" {
  export HANG_REMOTE=1 AGENTWS_UPDATE_TIMEOUT=1
  unset AGENTWS_NO_AUTO_UPDATE
  local t0 t1
  t0="$(date +%s)"
  run bash -c "'$AW' hook session-start | cat"
  t1="$(date +%s)"
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  [ $((t1 - t0)) -lt 3 ]
  t0="$(date +%s)"
  run "$AW" update --check
  t1="$(date +%s)"
  [ "$status" -eq 0 ]
  [[ "$output" == *"offline"* ]]
  [ $((t1 - t0)) -lt 5 ]
}

@test "a development checkout gets no notice" {
  rm -f "$INST/.git/agentws-managed"
  release 0.0.8
  "$AW" update --check >/dev/null
  run hook
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "auto without a tend schedule says so; with one it is pending" {
  release 0.0.8
  "$AW" update --auto on --yes >/dev/null 2>&1
  "$AW" update --check >/dev/null
  run hook
  [ "$status" -eq 0 ]
  [[ "$output" == *"Automatic updates are on, but no tend schedule"* ]]
  [[ "$output" == *'`agentws tend schedule install`'* ]]
  make_farm
  mkdir -p "$ROOT/.agentws"
  printf 'installed=1\nscheduler=cron\n' > "$ROOT/.agentws/tend-schedule"
  run hook
  [[ "$output" == *"agentws auto-update to 0.0.8 pending (installed 0.0.6)"* ]]
  [ "$(cat "$INST/VERSION")" = 0.0.6 ]
}

@test "tend applies a newer release only under policy auto, then the hook reports it" {
  release 0.0.8
  make_farm
  "$AW" update --check >/dev/null
  "$AW" tend >/dev/null 2>&1 || true
  [ "$(cat "$INST/VERSION")" = 0.0.6 ]
  "$AW" update --auto on --yes >/dev/null 2>&1
  "$AW" tend >/dev/null 2>&1 || true
  [ "$(cat "$INST/VERSION")" = 0.0.8 ]
  grep -qx 'result=ok' "$XDG_STATE_HOME/agentws/auto-update"
  run hook
  [[ "$output" == *"agentws auto-updated to 0.0.8."* ]]
  # tend --check changes nothing.
  release 0.0.9
  "$AW" update --check >/dev/null
  "$AW" tend --check >/dev/null 2>&1 || true
  [ "$(cat "$INST/VERSION")" = 0.0.8 ]
}

@test "a failed auto-update is reported and not retried within the interval" {
  release 0.0.8
  make_farm
  "$AW" update --auto on --yes >/dev/null 2>&1
  "$AW" update --check >/dev/null
  printf 'local edit\n' >> "$INST/VERSION.local"
  git -C "$INST" add VERSION.local
  "$AW" tend >/dev/null 2>&1 || true
  [ "$(cat "$INST/VERSION")" = 0.0.6 ]
  grep -qx 'result=failed' "$XDG_STATE_HOME/agentws/auto-update"
  run hook
  [[ "$output" == *"agentws auto-update to 0.0.8 failed"* ]]
  local n; n="$(grep -c 'local changes' "$XDG_STATE_HOME/agentws/update.log")"
  "$AW" tend >/dev/null 2>&1 || true
  [ "$(grep -c 'local changes' "$XDG_STATE_HOME/agentws/update.log")" = "$n" ]
}

@test "status --json carries the update notice" {
  release 0.0.8
  make_farm
  run "$AW" status --json
  [ "$(printf '%s' "$output" | jq -r '.data.update_notice')" = null ]
  "$AW" update --check >/dev/null
  run "$AW" status --json
  [[ "$(printf '%s' "$output" | jq -r '.data.update_notice')" == "agentws 0.0.8 is available"* ]]
}
