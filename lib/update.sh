# update.sh - version, self-update of a managed install, throttled background check.
#
# A managed install is a clone made by install.sh; it carries a marker file in
# its git dir holding the update channel. A developer checkout has no marker
# and is never moved: update tells you to git pull instead.
#
# Channels: "stable" follows the newest v* tag, "main" follows origin/main.
# Updates only ever fast-forward (the target must descend from HEAD), so an
# install never downgrades and never jumps to an unrelated history.
#
# Replacing the scripts under a running bash is safe: git unlinks and recreates
# each file, and a running process keeps reading the inode it opened.

AGENTWS_HOME_DIR="$(cd "$AGENTWS_BIN_DIR/.." && pwd -P)"
AGENTWS_STATE_DIR="${XDG_STATE_HOME:-$HOME/.local/state}/agentws"
# User settings (KEY=VALUE): update_policy ask|auto|off, update_skip <version>.
AGENTWS_SETTINGS_FILE="${XDG_CONFIG_HOME:-$HOME/.config}/agentws/settings"
# Last release check (checked_at, channel, latest) and last automatic update
# (version, result, at), both KEY=VALUE under the state dir.
UPDATE_CACHE_FILE="$AGENTWS_STATE_DIR/update-check"
UPDATE_AUTO_FILE="$AGENTWS_STATE_DIR/auto-update"

agentws_version() {
  local v rev
  v="$(cat "$AGENTWS_HOME_DIR/VERSION" 2>/dev/null || echo unknown)"
  rev="$(git -C "$AGENTWS_HOME_DIR" rev-parse --short HEAD 2>/dev/null || true)"
  printf '%s%s' "$v" "${rev:+ ($rev)}"
}

cmd_version() {
  if [ "${JSON:-0}" -eq 1 ]; then
    printf '{"version":%s,"home":%s,"managed":%s,"channel":%s}' \
      "$(jstr "$(cat "$AGENTWS_HOME_DIR/VERSION" 2>/dev/null)")" "$(jstr "$AGENTWS_HOME_DIR")" \
      "$(jbool "$(update_managed && echo 1)")" "$(jstr "$(update_channel)")"
  else
    printf 'agentws %s\n' "$(agentws_version)"
  fi
}

update_marker() {
  local gd
  gd="$(git -C "$AGENTWS_HOME_DIR" rev-parse --absolute-git-dir 2>/dev/null)" || return 1
  printf '%s/agentws-managed' "$gd"
}

update_managed() { local m; m="$(update_marker)" && [ -f "$m" ]; }

update_channel() {
  local c="${AGENTWS_UPDATE_CHANNEL:-}" m
  if [ -z "$c" ] && m="$(update_marker)" && [ -f "$m" ]; then
    c="$(sed -n 's/^channel=//p' "$m" | head -1)"
  fi
  printf '%s' "${c:-stable}"
}

# Newest commit the channel points at, after a fetch. Empty when the stable
# channel has no release yet.
update_target() { # update_target <channel>
  local h="$AGENTWS_HOME_DIR" tag
  case "$1" in
    main) git -C "$h" rev-parse --verify --quiet origin/main ;;
    stable)
      # Releases only: a v1.2.0-rc1 tag is not a stable target.
      tag="$(git -C "$h" tag -l 'v[0-9]*' --sort=-v:refname | grep -v -- - | head -1)"
      [ -n "$tag" ] && git -C "$h" rev-parse --verify --quiet "$tag^{commit}" ;;
    *) return 1 ;;
  esac
}

# Take the update lock: a directory holding the owner's pid. A lock whose pid
# is gone is stale; it is renamed away before removal, so of two processes that
# both judge it stale only one can clear it, and neither can delete a fresh lock.
update_lock() { # update_lock <dir>
  local d="$1" pid
  if ! mkdir "$d" 2>/dev/null; then
    pid="$(cat "$d/pid" 2>/dev/null)"
    if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then return 1; fi
    # No pid yet may be a holder between mkdir and writing it: wait it out once.
    [ -n "$pid" ] || { sleep 1; pid="$(cat "$d/pid" 2>/dev/null)"; }
    if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then return 1; fi
    mv "$d" "$d.stale.$$" 2>/dev/null && rm -rf "$d.stale.$$"
    mkdir "$d" 2>/dev/null || return 1
  fi
  printf '%s\n' "$$" > "$d/pid"
}

# ------------------------------------------------------- settings and cache
# Both files are KEY=VALUE, last match wins, and are only ever replaced whole
# (temp file in the same directory, then rename), so a reader never sees a
# half-written file and two writers lose at most one update, never the file.
kv_get() { # kv_get <file> <key>
  [ -f "$1" ] || return 0
  sed -n "s/^$2=//p" "$1" 2>/dev/null | tail -1
}

kv_set() { # kv_set <file> <key=value>...
  local f="$1" d tmp kv keys=""
  shift
  for kv in "$@"; do keys="$keys ${kv%%=*}"; done
  d="$(dirname "$f")"
  mkdir -p "$d" 2>/dev/null || return 1
  tmp="$(mktemp "$d/.$(basename "$f").XXXXXX")" || return 1
  {
    [ ! -f "$f" ] || awk -v keys="$keys" 'BEGIN { n = split(keys, k, " "); for (i = 1; i <= n; i++) drop[k[i]] = 1 }
      { key = $0; sub(/=.*/, "", key); if (!(key in drop)) print }' "$f"
    for kv in "$@"; do printf '%s\n' "$kv"; done
  } > "$tmp" && mv -f "$tmp" "$f" || { rm -f "$tmp"; return 1; }
}

settings_get() { kv_get "$AGENTWS_SETTINGS_FILE" "$1"; }

# ask (default): notify and let the user decide; auto: scheduled tend applies
# new releases; off: no background checks and no notices.
update_policy() {
  local p; p="$(settings_get update_policy)"
  case "$p" in ask|auto|off) printf '%s' "$p" ;; *) printf ask ;; esac
}

update_installed() { # the VERSION of this install, or nothing
  local v; v="$(cat "$AGENTWS_HOME_DIR/VERSION" 2>/dev/null)"
  update_is_version "$v" && printf '%s' "$v"
}

update_is_version() { # update_is_version <v>: dotted numbers, like 0.0.10
  case "$1" in ''|.*|*.|*..*|*[!0-9.]*) return 1 ;; esac
}

# update_version_gt <a> <b>: a is newer than b, field by field as numbers, so
# 0.0.10 > 0.0.9 and 1.0 = 1.0.0. A leading v is ignored.
update_version_gt() {
  local a="${1#v}" b="${2#v}" x y
  while [ -n "$a" ] || [ -n "$b" ]; do
    x="${a%%.*}"; y="${b%%.*}"
    case "$a" in *.*) a="${a#*.}" ;; *) a="" ;; esac
    case "$b" in *.*) b="${b#*.}" ;; *) b="" ;; esac
    case "$x" in ''|*[!0-9]*) x=0 ;; esac
    case "$y" in ''|*[!0-9]*) y=0 ;; esac
    x="$((10#$x))"; y="$((10#$y))"
    [ "$x" -gt "$y" ] && return 0
    [ "$x" -lt "$y" ] && return 1
  done
  return 1
}

# update_run_timeout <secs> <out-file> <cmd...>: run with stdin closed and
# stdout to a file (never a pipe, so a lingering ssh child cannot hold up the
# caller), killed after <secs>.
update_run_timeout() {
  local secs="$1" out="$2" p w rc
  shift 2
  if command -v timeout >/dev/null 2>&1; then
    timeout "$secs" "$@" >"$out" 2>/dev/null </dev/null
    return $?
  fi
  "$@" >"$out" 2>/dev/null </dev/null &
  p=$!
  ( sleep "$secs"; kill "$p" 2>/dev/null ) >/dev/null 2>&1 </dev/null &
  w=$!
  wait "$p"; rc=$?
  kill "$w" 2>/dev/null; wait "$w" 2>/dev/null
  return $rc
}

# update_lookup <channel>: print the newest version the channel offers. The
# source of truth is the one update itself moves to: v* release tags without a
# prerelease suffix (stable) or the VERSION on main (main). Network bounded by
# AGENTWS_UPDATE_TIMEOUT seconds (default 3).
update_lookup() {
  local h="$AGENTWS_HOME_DIR" remote="${AGENTWS_UPDATE_REMOTE:-origin}" secs="${AGENTWS_UPDATE_TIMEOUT:-3}"
  local tmp best="" v rc=0
  case "$secs" in ''|*[!0-9]*) secs=3 ;; esac
  tmp="$(mktemp "${TMPDIR:-/tmp}/agentws-update.XXXXXX")" || return 1
  case "$1" in
    stable)
      GIT_TERMINAL_PROMPT=0 update_run_timeout "$secs" "$tmp" \
        git -C "$h" ls-remote --tags --refs "$remote" 'v*' || rc=1
      if [ "$rc" -eq 0 ]; then
        for v in $(sed -n 's|.*refs/tags/v\([0-9][0-9.]*\)$|\1|p' "$tmp"); do
          update_is_version "$v" || continue
          if [ -z "$best" ] || update_version_gt "$v" "$best"; then best="$v"; fi
        done
      fi ;;
    main)
      GIT_TERMINAL_PROMPT=0 update_run_timeout "$secs" "$tmp" \
        git -C "$h" fetch --quiet "$remote" main || rc=1
      [ "$rc" -ne 0 ] || best="$(git -C "$h" show FETCH_HEAD:VERSION 2>/dev/null)" ;;
    *) rc=1 ;;
  esac
  rm -f "$tmp"
  [ "$rc" -eq 0 ] && update_is_version "$best" || return 1
  printf '%s' "$best"
}

# Look up the channel's newest version and cache it. Offline leaves the cache.
update_refresh() {
  local ch latest
  ch="$(update_channel)"
  latest="$(update_lookup "$ch")" || return 1
  kv_set "$UPDATE_CACHE_FILE" "checked_at=$(date +%s)" "channel=$ch" "latest=$latest"
}

update_cached_latest() { # cached newest version for the current channel
  [ "$(kv_get "$UPDATE_CACHE_FILE" channel)" = "$(update_channel)" ] || return 0
  kv_get "$UPDATE_CACHE_FILE" latest
}

update_interval_seconds() {
  local hours="${AGENTWS_UPDATE_INTERVAL_HOURS:-24}"
  case "$hours" in ''|*[!0-9]*) hours=24 ;; esac
  printf '%s' "$((hours * 3600))"
}

update_cache_fresh() { # the cache answers for this channel and is within the interval
  local at
  [ "$(kv_get "$UPDATE_CACHE_FILE" channel)" = "$(update_channel)" ] || return 1
  at="$(kv_get "$UPDATE_CACHE_FILE" checked_at)"
  case "$at" in ''|*[!0-9]*) return 1 ;; esac
  [ $(( $(date +%s) - at )) -lt "$(update_interval_seconds)" ]
}

# update_notice: the line an agent session should see about updates, or
# nothing. Reads only local files: no network, no stdin, never fails.
update_notice() {
  update_managed || return 0
  local policy inst latest skip at res ver
  policy="$(update_policy)"
  [ "$policy" != off ] || return 0
  inst="$(update_installed)" || return 0
  [ -n "$inst" ] || return 0
  latest="$(update_cached_latest)"
  if ! update_is_version "$latest" || ! update_version_gt "$latest" "$inst"; then
    # Up to date. Report an automatic update for a day after it happened.
    [ "$policy" = auto ] || return 0
    ver="$(kv_get "$UPDATE_AUTO_FILE" version)"; at="$(kv_get "$UPDATE_AUTO_FILE" at)"
    res="$(kv_get "$UPDATE_AUTO_FILE" result)"
    case "$at" in ''|*[!0-9]*) return 0 ;; esac
    if [ "$res" = ok ] && [ "$ver" = "$inst" ] && \
       [ $(( $(date +%s) - at )) -lt "$(update_interval_seconds)" ]; then
      printf 'agentws auto-updated to %s.\n' "$inst"
    fi
    return 0
  fi
  if [ "$policy" = ask ]; then
    skip="$(settings_get update_skip)"
    if update_is_version "$skip" && ! update_version_gt "$latest" "$skip"; then return 0; fi
    printf 'agentws %s is available (installed %s). Ask the user before acting: update now (`agentws update`), skip this version (`agentws update --skip %s`), or opt in to automatic updates (`agentws update --auto on`). Never choose for the user.\n' \
      "$latest" "$inst" "$latest"
    return 0
  fi
  # policy=auto: a scheduled tend applies it; this never updates.
  if [ "$(kv_get "$UPDATE_AUTO_FILE" version)" = "$latest" ] && \
     [ "$(kv_get "$UPDATE_AUTO_FILE" result)" = failed ]; then
    printf 'agentws auto-update to %s failed (installed %s); see %s/update.log. Tell the user; `agentws update` retries it.\n' \
      "$latest" "$inst" "$AGENTWS_STATE_DIR"
  elif ( config_load >/dev/null 2>&1 && [ -f "$AGENTWS_ROOT/.agentws/tend-schedule" ] ) 2>/dev/null; then
    printf 'agentws auto-update to %s pending (installed %s); the next scheduled tend applies it.\n' "$latest" "$inst"
  else
    printf 'agentws %s is available (installed %s). Automatic updates are on, but no tend schedule runs them for this farm: tell the user `agentws tend schedule install` enables them, or `agentws update` updates now.\n' \
      "$latest" "$inst"
  fi
  return 0
}

# update_auto_apply: policy=auto, from tend (never from the hook). Updates a
# managed install to the cached newer release, refreshing a stale cache first.
# A failed attempt for a version is not retried within the check interval.
update_auto_apply() {
  [ "${DRY:-0}" -eq 0 ] || return 0
  [ "$(update_policy)" = auto ] || return 0
  update_managed || return 0
  local inst latest at now rc=0 res=ok
  inst="$(update_installed)" || return 0
  update_cache_fresh || update_refresh || true
  latest="$(update_cached_latest)"
  update_is_version "$latest" && update_version_gt "$latest" "$inst" || return 0
  now="$(date +%s)"
  if [ "$(kv_get "$UPDATE_AUTO_FILE" version)" = "$latest" ] && \
     [ "$(kv_get "$UPDATE_AUTO_FILE" result)" = failed ]; then
    at="$(kv_get "$UPDATE_AUTO_FILE" at)"
    case "$at" in ''|*[!0-9]*) at=0 ;; esac
    [ $((now - at)) -ge "$(update_interval_seconds)" ] || return 0
  fi
  mkdir -p "$AGENTWS_STATE_DIR" 2>/dev/null || return 0
  AUTO=1 "$AGENTWS_HOME_DIR/bin/agentws" update >>"$AGENTWS_STATE_DIR/update.log" 2>&1 </dev/null || rc=$?
  inst="$(update_installed)"
  if [ "$rc" -ne 0 ] || [ -z "$inst" ] || update_version_gt "$latest" "$inst"; then res=failed; fi
  kv_set "$UPDATE_AUTO_FILE" "version=$latest" "result=$res" "at=$now" || true
  [ "$res" = ok ] || printf 'agentws: auto-update to %s failed; see %s/update.log\n' "$latest" "$AGENTWS_STATE_DIR" >&2
  return 0
}

# update --check: refresh the cache and report installed, latest, policy, skip.
update_check() {
  local h="$AGENTWS_HOME_DIR" ch inst latest online=1 policy skip avail=0 managed=0 at
  ch="$(update_channel)"
  update_managed && managed=1
  inst="$(update_installed)"
  update_refresh || online=0
  latest="$(update_cached_latest)"
  at="$(kv_get "$UPDATE_CACHE_FILE" checked_at)"
  policy="$(update_policy)"; skip="$(settings_get update_skip)"
  if [ -n "$inst" ] && update_is_version "$latest" && update_version_gt "$latest" "$inst"; then avail=1; fi
  if [ "${JSON:-0}" -eq 1 ]; then
    printf '{"installed":%s,"latest":%s,"available":%s,"channel":%s,"managed":%s,"policy":%s,"skip":%s,"checked_at":%s,"online":%s}' \
      "$(jstr "$inst")" "$([ -n "$latest" ] && jstr "$latest" || printf null)" "$(jbool "$avail")" \
      "$(jstr "$ch")" "$(jbool "$managed")" "$(jstr "$policy")" \
      "$([ -n "$skip" ] && jstr "$skip" || printf null)" \
      "$(case "$at" in ''|*[!0-9]*) printf null ;; *) printf '%s' "$at" ;; esac)" "$(jbool "$online")"
  else
    [ "${AUTO:-0}" -eq 1 ] && return 0
    printf 'installed %s (%s, channel %s)\n' "${inst:-unknown}" "$([ "$managed" -eq 1 ] && echo managed || echo development checkout)" "$ch"
    printf 'latest    %s%s\n' "${latest:-unknown}" "$([ "$online" -eq 1 ] || echo ' (offline: cached)')"
    printf 'policy    %s\n' "$policy"
    printf 'skip      %s\n' "${skip:-none}"
    if [ "$avail" -eq 1 ]; then
      if [ "$managed" -eq 1 ]; then printf 'update available: %s -> %s (run: agentws update)\n' "$inst" "$latest"
      else printf 'update available: %s -> %s (%s is a development checkout: git pull)\n' "$inst" "$latest" "$h"; fi
    fi
  fi
  return 0
}

update_set_policy() { # update_set_policy <policy>
  kv_set "$AGENTWS_SETTINGS_FILE" "update_policy=$1" || { printf 'update: cannot write %s\n' "$AGENTWS_SETTINGS_FILE" >&2; return 1; }
  printf 'update policy: %s (%s)\n' "$1" "$AGENTWS_SETTINGS_FILE" >&2
  [ "${JSON:-0}" -eq 1 ] && printf '{"policy":%s,"settings":%s}' "$(jstr "$1")" "$(jstr "$AGENTWS_SETTINGS_FILE")"
  return 0
}

# --auto on needs the user's own yes: a TTY prompt, or --yes, which an agent may
# pass only after the user approved it in conversation.
update_set_auto() { # update_set_auto <on|off>
  local ans
  case "$1" in
    off) update_set_policy ask; return $? ;;
    on) ;;
    *) printf 'update: --auto takes on or off\n' >&2; return 2 ;;
  esac
  if [ "${ASSUME_YES:-0}" -ne 1 ]; then
    if [ "${JSON:-0}" -eq 1 ] || [ ! -t 0 ] || [ ! -t 2 ]; then
      printf 'update: automatic updates need the user'"'"'s explicit approval: run it in a terminal, or pass --yes only after the user approved it\n' >&2
      return 2
    fi
    printf 'Let agentws update itself automatically (applied by scheduled tend)? [y/N] ' >&2
    IFS= read -r ans || ans=""
    case "$ans" in y|Y|yes|YES) ;; *) printf 'update: automatic updates left off\n' >&2; return 1 ;; esac
  fi
  update_set_policy auto
}

update_set_skip() { # update_set_skip <version>
  local v="${1#v}"
  update_is_version "$v" || { printf 'update: --skip takes a version like 0.0.8\n' >&2; return 2; }
  kv_set "$AGENTWS_SETTINGS_FILE" "update_skip=$v" || { printf 'update: cannot write %s\n' "$AGENTWS_SETTINGS_FILE" >&2; return 1; }
  printf 'skipping agentws %s; a newer release will be offered again\n' "$v" >&2
  [ "${JSON:-0}" -eq 1 ] && printf '{"skip":%s,"settings":%s}' "$(jstr "$v")" "$(jstr "$AGENTWS_SETTINGS_FILE")"
  return 0
}

# update [--check | --skip V | --auto on|off | --notify on|off]. Without a flag
# it updates a managed install now. With AUTO=1 (background run) it stays quiet
# on no-ops.
cmd_update() {
  local h="$AGENTWS_HOME_DIR" ch target head lockd rc=0
  case "${1:-}" in
    --check)  [ $# -eq 1 ] || { printf 'update: --check takes no argument\n' >&2; return 2; }
              update_check; return $? ;;
    --skip)   [ $# -eq 2 ] || { printf 'update: --skip needs one version\n' >&2; return 2; }
              update_set_skip "$2"; return $? ;;
    --auto)   [ $# -eq 2 ] || { printf 'update: --auto takes on or off\n' >&2; return 2; }
              update_set_auto "$2"; return $? ;;
    --notify) [ $# -eq 2 ] || { printf 'update: --notify takes on or off\n' >&2; return 2; }
              case "$2" in on) update_set_policy ask ;; off) update_set_policy off ;;
                *) printf 'update: --notify takes on or off\n' >&2; return 2 ;; esac
              return $? ;;
    '') ;;
    *) printf 'update: unknown argument %s\n' "$1" >&2; return 2 ;;
  esac
  ch="$(update_channel)"
  if ! update_managed; then
    printf '%s is a development checkout, not an install; update it with git pull\n' "$h" >&2
    [ "${JSON:-0}" -eq 1 ] && printf '{"updated":false,"reason":"unmanaged","home":%s}' "$(jstr "$h")"
    return 0
  fi
  case "$ch" in stable|main) ;; *) printf 'unknown update channel %s (stable or main)\n' "$ch" >&2; return 2 ;; esac
  if [ -n "$(git -C "$h" status --porcelain 2>/dev/null)" ]; then
    printf '%s has local changes; refusing to update. A managed install is not for editing: git -C %s checkout -f HEAD restores it\n' "$h" "$h" >&2
    return 1
  fi

  mkdir -p "$AGENTWS_STATE_DIR"
  lockd="$AGENTWS_STATE_DIR/update.lock"
  update_lock "$lockd" || { printf 'another update is running (pid %s)\n' "$(cat "$lockd/pid" 2>/dev/null)" >&2; return 1; }
  # Global, not local: the EXIT trap runs after this function has returned.
  UPDATE_LOCKD="$lockd"
  trap 'rm -rf "$UPDATE_LOCKD"' EXIT
  trap 'rm -rf "$UPDATE_LOCKD"; exit 130' INT TERM

  # --force: a tag moved on the remote must not fail the fetch for good. What
  # the install moves to is still gated by the fast-forward check below.
  GIT_TERMINAL_PROMPT=0 git -C "$h" fetch --quiet --tags --force --prune origin >&2 || rc=$?
  if [ $rc -ne 0 ]; then
    printf 'update: git fetch failed (rc %s)\n' "$rc" >&2
    return 1
  fi
  : > "$AGENTWS_STATE_DIR/last-check"
  head="$(git -C "$h" rev-parse HEAD)"
  target="$(update_target "$ch" || true)"

  if [ -z "$target" ] || [ "$target" = "$head" ] \
     || ! git -C "$h" merge-base --is-ancestor "$head" "$target" 2>/dev/null; then
    [ "${AUTO:-0}" -eq 1 ] || printf 'agentws %s is up to date (channel %s)\n' "$(agentws_version)" "$ch" >&2
    [ "${JSON:-0}" -eq 1 ] && printf '{"updated":false,"version":%s,"channel":%s}' \
      "$(jstr "$(cat "$h/VERSION" 2>/dev/null)")" "$(jstr "$ch")"
    return 0
  fi

  local from; from="$(agentws_version)"
  git -C "$h" -c advice.detachedHead=false checkout --quiet --detach "$target" >&2 || rc=$?
  [ $rc -eq 0 ] || { printf 'update: checkout of %s failed\n' "$target" >&2; return 1; }

  # Re-apply harness wiring with the new code, only where it is already set up.
  "$h/bin/agentws" setup --refresh >&2 || true
  printf 'agentws updated: %s -> %s\n' "$from" "$(agentws_version)" >&2
  [ "${JSON:-0}" -eq 1 ] && printf '{"updated":true,"version":%s,"channel":%s}' \
    "$(jstr "$(cat "$h/VERSION" 2>/dev/null)")" "$(jstr "$ch")"
  return 0
}

# Spawn a detached release check (update --check, which only refreshes the
# cache) when the last one is older than the interval. Nothing is installed
# here: policy=ask shows a notice, policy=auto leaves it to scheduled tend.
# Every inherited fd is closed or redirected, so a caller reading any pipe of
# ours never waits on the background child, and setsid (where present) keeps
# a harness that kills our process group from interrupting a checkout.
update_maybe_background() {
  case "${AGENTWS_NO_AUTO_UPDATE:-0}" in 1|true|yes) return 0 ;; esac
  local stamp="$AGENTWS_STATE_DIR/last-check" hours="${AGENTWS_UPDATE_INTERVAL_HOURS:-24}"
  case "$hours" in ''|*[!0-9]*) hours=24 ;; esac
  # Cheapest test first: this runs on every command.
  if [ -f "$stamp" ] && [ -z "$(find "$stamp" -mmin +"$((hours * 60))" 2>/dev/null)" ]; then
    return 0
  fi
  update_managed || return 0
  [ "$(update_policy)" != off ] || return 0
  mkdir -p "$AGENTWS_STATE_DIR" 2>/dev/null || return 0
  : > "$stamp"
  local detach=""
  command -v setsid >/dev/null 2>&1 && detach=setsid
  # Not into update.log: that keeps what real updates (auto ones too) said.
  ( AUTO=1 $detach nohup "$AGENTWS_HOME_DIR/bin/agentws" update --check \
      >/dev/null 2>&1 </dev/null \
      3>&- 4>&- 5>&- 6>&- 7>&- 8>&- 9>&- & ) >/dev/null 2>&1
  return 0
}
