# lock.sh - THE LOCK LADDER. Ported semantically verbatim from wsctl:166-399.
#
# Do not "improve" the liveness ladder. Exit 0 = alive OR unknowable. Exit 1 =
# definitively dead. A false "dead" verdict puts two agents in one workspace,
# which is the exact failure this tool exists to prevent.
#
# Locks live in a central registry outside the workspaces, so that cleaning a
# workspace cannot destroy them. Format: one file per slot, KEY=VALUE lines,
# byte-compatible with wsctl so both tools can share a lock dir.

# Test seam: point at a fake proc tree in tests. Never set in production.
AGENTWS_PROC="${AGENTWS_PROC:-/proc}"

lock_file() { printf '%s/%s.lock' "$AGENTWS_LOCK_DIR" "$1"; }

lock_read() { # lock_read <slot> <key> -> value on stdout
  local f; f="$(lock_file "$1")"
  [ -f "$f" ] || return 1
  sed -n "s/^$2=//p" "$f" | head -1
}

# Highest lock file format this build understands. A lock with no format= line is 1.
AGENTWS_LOCK_FORMAT=1

lock_format() { # lock_format <slot> -> recorded format; "1" only when the line is missing
  if grep -q '^format=' "$(lock_file "$1")" 2>/dev/null; then
    lock_read "$1" format 2>/dev/null || true
  else
    printf '1'
  fi
}

# True unless the format is 1..AGENTWS_LOCK_FORMAT. Newer, zero, empty, or
# unparseable values are held and alive: the other fields may not mean what
# this build thinks they mean.
lock_format_unsupported() { # lock_format_unsupported <slot>
  [ -f "$(lock_file "$1")" ] || return 1
  local v; v="$(lock_format "$1")"
  case "$v" in ''|*[!0-9]*) return 0 ;; esac
  [ "${#v}" -le 9 ] || return 0
  [ "$((10#$v))" -ge 1 ] && [ "$((10#$v))" -le "$AGENTWS_LOCK_FORMAT" ] && return 1
  return 0
}

lock_format_refusal() { # lock_format_refusal <slot> -> message on stdout
  printf "%s is locked in format '%s', which this agentws does not support (1..%s). The lock is treated as held. Run: agentws update" \
    "$(slot_name "$1")" "$(lock_sanitize "$(lock_format "$1")")" "$AGENTWS_LOCK_FORMAT"
}

lock_format_json() { # lock_format_json <slot> -> JSON number, or string if unparseable
  local v; v="$(lock_format "$1")"
  case "$v" in
    ''|*[!0-9]*) jstr "$v" ;;
    *) if [ "${#v}" -le 9 ]; then printf '%d' "$((10#$v))"; else jstr "$v"; fi ;;
  esac
}

lock_age_hours() { # lock_age_hours <slot> -> integer hours, or empty
  local f ts now; f="$(lock_file "$1")"
  [ -f "$f" ] || return 1
  ts="$(lock_read "$1" epoch 2>/dev/null)"
  [ -n "$ts" ] && [[ "$ts" =~ ^[0-9]+$ ]] || return 1
  now="$(date +%s)"
  printf '%d' $(( (now - ts) / 3600 ))
}

lock_age_seconds() { # lock_age_seconds <slot> -> integer seconds, or empty
  local ts now
  ts="$(lock_read "$1" epoch 2>/dev/null || true)"
  [ -n "$ts" ] && [[ "$ts" =~ ^[0-9]+$ ]] || return 1
  now="$(date +%s)"
  printf '%d' $((now - ts))
}

# Effective TTL, floored at 1 hour. A TTL of 0 would make every lock stale the
# instant it is written, overriding a positive liveness verdict and handing a
# running agent's workspace to a second one. Reachable via --ttl 0, AGENTWS_TTL=0
# and ttl_hours: 0, none of which require --force.
lock_config_ttl_hours() {
  case "${AGENTWS_TTL_HOURS:-}" in
    ''|*[!0-9]*) printf '12'; return 0 ;;
  esac
  if [ "$AGENTWS_TTL_HOURS" -lt 1 ]; then printf '1'; else printf '%s' "$AGENTWS_TTL_HOURS"; fi
}

lock_claim_ttl_hours() {
  local requested max
  max="$(lock_config_ttl_hours)"
  requested="${TTL_OVERRIDE:-$max}"
  case "$requested" in ''|*[!0-9]*) requested="$max" ;; esac
  [ "$requested" -lt 1 ] && requested=1
  [ "$requested" -gt "$max" ] && requested="$max"
  printf '%s' "$requested"
}

lock_ttl_hours() { # lock_ttl_hours [slot]
  local stored=""
  if [ -n "${1-}" ]; then stored="$(lock_read "$1" ttl 2>/dev/null || true)"; fi
  case "$stored" in ''|*[!0-9]*) lock_config_ttl_hours ;; *)
    if [ "$stored" -lt 1 ]; then printf '1'; else printf '%s' "$stored"; fi ;;
  esac
}

lock_remaining_minutes() { # lock_remaining_minutes <slot>
  local age remain
  age="$(lock_age_seconds "$1" 2>/dev/null || echo 0)"
  remain=$(( $(lock_ttl_hours "$1") * 3600 - age ))
  [ "$remain" -lt 0 ] && remain=0
  printf '%d' $(( (remain + 59) / 60 ))
}

lock_remaining_display() { # lock_remaining_display <slot>
  local minutes hours rest
  minutes="$(lock_remaining_minutes "$1")"
  hours=$((minutes / 60)); rest=$((minutes % 60))
  if [ "$hours" -gt 0 ]; then printf '%sh%02sm' "$hours" "$rest"; else printf '%sm' "$rest"; fi
}

# Strip anything that could forge a KEY=VALUE record in the lock file. lock_read
# takes the first match, so an injected line ahead of the real one wins.
lock_sanitize() { printf '%s' "$1" | tr '\n\r' '  '; }

# True when this platform can answer the liveness question at all.
lock_liveness_supported() { [ -d "$AGENTWS_PROC" ]; }

# Is the process that took the lock still running?
#
# Exit 0 = alive, OR we cannot tell (conservative: keep the lock).
# Exit 1 = definitively dead.
#
# Every uncertain case - lock taken on another host, no pid recorded, no /proc,
# unreadable /proc - returns "alive".
lock_owner_alive() { # lock_owner_alive <slot>
  [ "${IGNORE_PID:-0}" -eq 1 ] && return 0

  local h p st cur me
  h="$(lock_read "$1" host        2>/dev/null || true)"
  p="$(lock_read "$1" owner_pid   2>/dev/null || true)"
  st="$(lock_read "$1" owner_start 2>/dev/null || true)"

  # Different host (or host not recorded): the pid refers to another machine's
  # process table and means nothing here. Cannot verify.
  me="$(hostname -s 2>/dev/null || true)"
  [ -n "$h" ] && [ -n "$me" ] && [ "$h" = "$me" ] || return 0

  # No owner_pid recorded. The plain pid= field is deliberately NOT used here -
  # it is the agentws process itself, which has already exited, and testing it
  # would mark every lock dead.
  [ -n "$p" ] && [[ "$p" =~ ^[0-9]+$ ]] || return 0

  # No /proc to consult. Cannot verify.
  [ -d "$AGENTWS_PROC" ] || return 0

  # Same host, /proc present, pid absent -> definitively dead.
  [ -e "$AGENTWS_PROC/$p" ] || return 1

  # The pid exists, but it may be a different process that reused the number.
  # stat field 22 is the process start time in clock ticks since boot; it is
  # stable for the life of a process and differs across reuse.
  if [ -n "$st" ]; then
    cur="$(awk '{print $22}' "$AGENTWS_PROC/$p/stat" 2>/dev/null || true)"
    if [ -n "$cur" ] && [ "$cur" != "$st" ]; then
      return 1
    fi
  fi
  return 0
}

# Why is this lock stale? -> "" (not stale) | "process_dead" | "ttl"
lock_stale_reason() { # lock_stale_reason <slot>
  [ -f "$(lock_file "$1")" ] || return 0
  # An unknown format may store epoch or ttl differently, so not even TTL applies.
  lock_format_unsupported "$1" && return 0
  if ! lock_owner_alive "$1"; then printf 'process_dead'; return 0; fi
  local age; age="$(lock_age_seconds "$1" 2>/dev/null || true)"
  [ -n "$age" ] || return 0
  [ "$age" -ge "$(( $(lock_ttl_hours "$1") * 3600 ))" ] && printf 'ttl'
  return 0
}

lock_is_stale() { # lock_is_stale <slot>
  [ -n "$(lock_stale_reason "$1")" ]
}

lock_active() { # lock_active <slot> - true if locked and not stale
  [ -f "$(lock_file "$1")" ] || return 1
  lock_is_stale "$1" && return 1
  return 0
}

# A lock in an unsupported format is never "mine": its owner field cannot be
# trusted to mean the same thing.
lock_mine() { # lock_mine <slot>
  lock_format_unsupported "$1" && return 1
  local o; o="$(lock_read "$1" owner 2>/dev/null)" || return 1
  [ "$o" = "$OWNER" ]
}

# Refuse to mutate a workspace someone else holds. Returns 1 to skip.
lock_guard() { # lock_guard <slot> <action-description>
  lock_active "$1" || return 0
  lock_mine "$1"   && return 0
  local o r age
  o="$(lock_read "$1" owner)"; r="$(lock_read "$1" reason)"; age="$(lock_age_hours "$1")"
  if [ "${FORCE:-0}" -eq 1 ]; then
    printf '  %s %s is locked by %s (%sh ago): %s - proceeding due to --force\n' \
      "$(c_yel WARN)" "$(slot_name "$1")" "$o" "$age" "$r"
    return 0
  fi
  printf '  %s %s is locked by %s (%sh ago): %s\n' \
    "$(c_red SKIP)" "$(slot_name "$1")" "$o" "$age" "$r"
  if lock_format_unsupported "$1"; then
    printf '        %s\n' "$(c_dim "$2 skipped. $(lock_format_refusal "$1")")"
  else
    printf '        %s\n' "$(c_dim "$2 skipped. Use --force to override.")"
  fi
  return 1
}

# Warn once per day, per portability contract, when liveness cannot be judged.
lock_warn_no_liveness() {
  lock_liveness_supported && return 0
  local stampdir stampfile
  stampdir="$AGENTWS_LOCK_DIR/.warn"
  stampfile="$stampdir/noliveness.$(date '+%Y%m%d')"
  [ -f "$stampfile" ] && return 0
  mkdir -p "$stampdir" 2>/dev/null
  : > "$stampfile" 2>/dev/null || true
  printf 'agentws: no %s on this platform; locks expire by TTL only (ttl_hours=%s). To reclaim early: agentws unlock <slot> --force\n' \
    "$AGENTWS_PROC" "$(lock_config_ttl_hours)" >&2
}

cmd_lock() (
  [ $# -ge 1 ] || die "lock needs a slot, e.g. agentws lock 1 \"fp migration\""
  local slot="$1"; shift
  local has_reason=0; [ $# -eq 0 ] || has_reason=1
  local reason; reason="$(lock_sanitize "${*:-unspecified}")"
  local f; f="$(lock_file "$slot")"
  local prev_owner="" prev_session="" sid="" sid_new=0 sid_line=""
  provider_slot_exists "$slot" || die "$(slot_name "$slot") does not exist"

  mkdir -p "$AGENTWS_LOCK_DIR" 2>/dev/null
  local acquisition="$AGENTWS_LOCK_DIR/$slot.acquire"
  mkdir "$acquisition" 2>/dev/null || {
    printf '%s acquisition in progress for %s\n' "$(c_red BUSY)" "$(slot_name "$slot")"
    return 1
  }
  trap 'rmdir "$acquisition" 2>/dev/null || true' EXIT
  trap 'exit 130' INT TERM HUP
  lock_warn_no_liveness

  if [ -f "$f" ]; then
    if lock_format_unsupported "$slot"; then
      printf '%s %s\n' "$(c_red REFUSE)" "$(lock_format_refusal "$slot")"
      return 9
    elif [ "${TAKEOVER:-0}" -eq 1 ] && lock_mine "$slot"; then
      lock_rebind "$slot" "$has_reason" "$reason"
      return
    elif lock_is_stale "$slot"; then
      printf '%s stale lock from %s (%sh old), taking over\n' \
        "$(c_yel NOTE)" "$(lock_read "$slot" owner)" "$(lock_age_hours "$slot")"
      prev_owner="$(lock_read "$slot" owner)"
      prev_session="$(lock_read "$slot" session)"
      run rm -f "$f"
    elif lock_mine "$slot"; then
      printf '%s you already hold %s\n' "$(c_grn OK)" "$(slot_name "$slot")"
      return 0
    else
      printf '%s %s is held by %s: %s\n' "$(c_red BUSY)" "$(slot_name "$slot")" \
        "$(lock_read "$slot" owner)" "$(lock_read "$slot" reason)"
      [ "${TAKEOVER:-0}" -eq 0 ] || \
        printf '   --takeover only re-binds a lock whose owner is %s\n' "$OWNER"
      return 1
    fi
  fi

  if [ "${DRY:-0}" -eq 1 ]; then
    printf '  [dry-run] would lock %s as %s\n' "$(slot_name "$slot")" "$OWNER"
    return 0
  fi

  # atomic create: noclobber makes a concurrent second writer fail rather than win
  #
  # pid= is the short-lived agentws process, kept for forensics only.
  # owner_pid=/owner_start= describe the LONG-LIVED session and are the only
  # fields liveness is judged on. They are written only when the caller exports
  # AGENTWS_PID (or legacy WSCTL_PID); without it the lock falls back to TTL
  # expiry, because the agentws process itself exits immediately and must never
  # be used as a liveness proxy.
  # A checkout by an agent (claim, lock; SESSION_BIND=1) belongs to a session,
  # created here the first time. Maintenance locks (tend, recycle) have none.
  if [ "${SESSION_BIND:-0}" -eq 1 ]; then
    # The same owner retaking its own stale lock stays in that lock's session.
    if [ -n "$prev_session" ] && [ "$prev_owner" = "$OWNER" ] && session_exists "$prev_session"; then
      sid="$prev_session"
    elif sid_line="$(session_for_lock "$reason")"; then
      sid="${sid_line#* }"
      [ "${sid_line%% *}" != new ] || sid_new=1
    else
      printf '%s could not create a session in %s; locking without one\n' "$(c_yel WARN)" "$(sessions_dir)"
    fi
  fi
  local record
  record="$(lock_record "$reason" "${CLAIM_TASK_ID:-}" "${CLAIM_BRANCH:-}" "${CLAIM_AGENT:-}" "$sid")"
  if ( set -o noclobber; printf '%s\n' "$record" > "$f" ) 2>/dev/null; then
    printf '%s locked %s as %s\n' "$(c_grn OK)" "$(slot_name "$slot")" "$OWNER"
    printf '   reason: %s\n' "$reason"
    if [ -n "$sid" ]; then
      session_touch "$sid" "$slot" || true
      printf '   session: %s\n' "$(session_dir "$sid")"
    fi
    checkpoint_on_acquire "$slot" "$prev_owner" "$prev_session"
  else
    [ "$sid_new" -eq 0 ] || session_discard_new "$sid"
    printf '%s lost race for %s, now held by %s\n' "$(c_red BUSY)" "$(slot_name "$slot")" \
      "$(lock_read "$slot" owner 2>/dev/null)"
    return 1
  fi
)

# One lock record on stdout, for the current OWNER, AGENTWS_PID, and TTL.
lock_record() { # lock_record <reason> <task_id> <branch> <agent> [session]
  local opid ostart extra=""
  opid="${AGENTWS_PID:-${WSCTL_PID:-}}"
  if [ -n "$opid" ] && [[ "$opid" =~ ^[0-9]+$ ]] && [ -e "$AGENTWS_PROC/$opid" ]; then
    ostart="$(awk '{print $22}' "$AGENTWS_PROC/$opid/stat" 2>/dev/null || true)"
    extra="$(printf 'owner_pid=%s\nowner_start=%s' "$opid" "$ostart")"
  fi
  printf 'format=%s\nowner=%s\nreason=%s\ntask_id=%s\nbranch=%s\nagent=%s\nsession=%s\nepoch=%s\nstamp=%s\nhost=%s\npid=%s\nttl=%s\n%s\n' \
    "$AGENTWS_LOCK_FORMAT" "$(lock_sanitize "$OWNER")" "$1" \
    "$(lock_sanitize "$2")" "$(lock_sanitize "$3")" "$(lock_sanitize "$4")" "$(lock_sanitize "${5-}")" \
    "$(date +%s)" "$(date '+%Y-%m-%d %H:%M:%S')" \
    "$(hostname -s 2>/dev/null)" "$$" "$(lock_claim_ttl_hours)" "$extra"
}

# Re-bind a lock this owner holds to the current session pid, and optionally a
# new reason, in one rename. Runs inside cmd_lock's acquisition mutex, so no
# claim can interleave. Task metadata not given again is kept.
lock_rebind() { # lock_rebind <slot> <has_reason 0|1> <reason>
  local slot="$1" f tmp reason="$3" task branch agent sid
  f="$(lock_file "$slot")"
  [ "$2" -eq 1 ] || reason="$(lock_read "$slot" reason)"
  # The lock keeps its session; one taken before sessions existed gets one.
  sid="$(lock_read "$slot" session)"
  if [ -z "$sid" ] && [ "${SESSION_BIND:-0}" -eq 1 ] && [ "${DRY:-0}" -ne 1 ]; then
    sid="$(session_for_lock "$reason")" && sid="${sid#* }" || sid=""
  fi
  task="${CLAIM_TASK_ID:-$(lock_read "$slot" task_id)}"
  branch="${CLAIM_BRANCH:-$(lock_read "$slot" branch)}"
  agent="${CLAIM_AGENT:-$(lock_read "$slot" agent)}"
  if [ "${DRY:-0}" -eq 1 ]; then
    printf '  [dry-run] would re-bind %s to pid %s\n' "$(slot_name "$slot")" "${AGENTWS_PID:-${WSCTL_PID:-none}}"
    return 0
  fi
  tmp="$f.rebind.$$"
  lock_record "$reason" "$task" "$branch" "$agent" "$sid" > "$tmp" && mv -f "$tmp" "$f" || {
    rm -f "$tmp"; printf '%s could not rewrite the lock for %s\n' "$(c_red FAIL)" "$(slot_name "$slot")"; return 1
  }
  [ -z "$sid" ] || session_touch "$sid" "$slot" || true
  printf '%s re-bound %s as %s, pid %s\n' "$(c_grn OK)" "$(slot_name "$slot")" "$OWNER" \
    "$(lock_read "$slot" owner_pid 2>/dev/null || true)"
  printf '   reason: %s\n' "$reason"
}

cmd_unlock() {
  [ $# -ge 1 ] || die "unlock needs a slot"
  local slot="$1"; local f; f="$(lock_file "$slot")"
  if [ "${FORCE:-0}" -eq 1 ] && [ -d "$AGENTWS_LOCK_DIR/$slot.acquire" ]; then
    run rmdir "$AGENTWS_LOCK_DIR/$slot.acquire" || return 1
  fi
  [ -f "$f" ] || { printf '%s is not locked\n' "$(slot_name "$slot")"; return 0; }
  if lock_format_unsupported "$slot" && [ "${FORCE:-0}" -eq 0 ]; then
    printf '%s %s\n' "$(c_red REFUSE)" "$(lock_format_refusal "$slot")"
    printf '   Use --force only if you are certain that agent is gone.\n'
    return 9
  fi
  if ! lock_mine "$slot" && [ "${FORCE:-0}" -eq 0 ]; then
    printf '%s %s is held by %s, not you (%s).\n' "$(c_red REFUSE)" "$(slot_name "$slot")" \
      "$(lock_read "$slot" owner)" "$OWNER"
    printf '   Use --force if you are certain that agent is gone.\n'
    return 1
  fi
  # Advisory files go first, while the lock still keeps the next holder out.
  checkpoint_drop "$slot"
  run rm -f "$f" && printf '%s unlocked %s\n' "$(c_grn OK)" "$(slot_name "$slot")"
}

cmd_locks() {
  mkdir -p "$AGENTWS_LOCK_DIR" 2>/dev/null
  local live
  if lock_liveness_supported; then live=1; else live=0; fi
  if [ "${JSON:-0}" -eq 1 ]; then
    local s sr objs=()
    for s in $AGENTWS_SLOTS; do
      [ -f "$(lock_file "$s")" ] || continue
      sr="$(lock_stale_reason "$s")"
      objs+=("$(printf '{"slot":%s,"name":%s,"owner":%s,"reason":%s,"task_id":%s,"branch":%s,"agent":%s,"age_hours":%s,"ttl_hours":%s,"remaining_minutes":%s,"remaining_ttl":%s,"epoch":%s,"host":%s,"stale":%s,"stale_reason":%s,"mine":%s,"liveness_supported":%s,"format":%s,"format_supported":%s}' \
        "$(jstr "$s")" "$(jstr "$(slot_name "$s")")" \
        "$(jstr "$(lock_read "$s" owner  2>/dev/null || true)")" \
        "$(jstr "$(lock_read "$s" reason 2>/dev/null || true)")" \
        "$(jstr "$(lock_read "$s" task_id 2>/dev/null || true)")" \
        "$(jstr "$(lock_read "$s" branch 2>/dev/null || true)")" \
        "$(jstr "$(lock_read "$s" agent 2>/dev/null || true)")" \
        "$(jnum "$(lock_age_hours "$s" 2>/dev/null || echo 0)")" \
        "$(jnum "$(lock_ttl_hours "$s")")" \
        "$(jnum "$(lock_remaining_minutes "$s")")" \
        "$(jstr "$(lock_remaining_display "$s")")" \
        "$(jnum "$(lock_read "$s" epoch 2>/dev/null || echo 0)")" \
        "$(jstr "$(lock_read "$s" host   2>/dev/null || true)")" \
        "$(jbool "$(if [ -n "$sr" ]; then echo 1; else echo 0; fi)")" \
        "$(if [ -n "$sr" ]; then jstr "$sr"; else printf 'null'; fi)" \
        "$(jbool "$(lock_mine "$s" && echo 1 || echo 0)")" \
        "$(jbool "$live")" "$(lock_format_json "$s")" \
        "$(jbool "$(lock_format_unsupported "$s" && echo 0 || echo 1)")")")
    done
    printf '{"ttl_hours":%s,"owner":%s,"liveness_supported":%s,"locks":[%s]}\n' \
      "$(jnum "$(lock_config_ttl_hours)")" "$(jstr "$OWNER")" "$(jbool "$live")" \
      "$(jjoin "${objs[@]+"${objs[@]}"}")"
    return 0
  fi
  local found=0 newer=0 s f age state
  printf '%-12s %-28s %-8s %-8s %s\n' "WORKSPACE" "OWNER" "AGE" "REMAIN" "REASON"
  printf '%s\n' "-------------------------------------------------------------------------------"
  for s in $AGENTWS_SLOTS; do
    f="$(lock_file "$s")"
    [ -f "$f" ] || continue
    found=1
    age="$(lock_age_hours "$s")"
    if lock_format_unsupported "$s"; then state="${age}h NEWER"; newer=1
    elif lock_is_stale "$s"; then state="${age}h STALE"; else state="${age}h"; fi
    printf '%-12s %-28s %-8s %-8s %s\n' "$(slot_name "$s")" "$(lock_read "$s" owner)" \
      "$state" "$(lock_remaining_display "$s")" "$(lock_read "$s" reason)"
  done
  [ $found -eq 0 ] && printf '%s\n' "$(c_dim 'no active locks')"
  [ $newer -eq 1 ] && printf '\n%s\n' "$(c_yel "NEWER: lock format not supported by this agentws, treated as held. Run: agentws update")"
  printf '\n%s\n' "$(c_dim "default ttl $(lock_config_ttl_hours)h; each claim may request a shorter ttl")"
  return 0
}
