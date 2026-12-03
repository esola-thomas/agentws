# commands.sh - status, claim, refresh, recycle, environment, maintenance, and
# lifecycle command implementations.
#
# Ported from wsctl: claim 388-428, status 512-570, sync 573-601,
# prune 604-616, create 640-664, free 667-704, doctor 707-762.
#
# Contract for every function here: under --json, human narrative goes to
# stderr via say/sayf and the single JSON value goes to stdout, where
# envelope_run picks it up as the envelope's `data`.

# ------------------------------------------------------------------- status
cmd_status() {
  local s objs=() missing=()

  if [ "${JSON:-0}" -eq 1 ]; then
    for s in $AGENTWS_SLOTS; do
      if provider_slot_exists "$s"; then
        objs+=("$(json_slot_obj "$s")")
      else
        missing+=("$(jstr "$(slot_name "$s")")")
      fi
    done
    printf '{"root":%s,"top":%s,"provider":%s,"default_branch":%s,"ttl_hours":%s,"owner":%s,"liveness_supported":%s,"slots":[%s],"missing":[%s],"update_notice":%s}' \
      "$(jstr "$AGENTWS_ROOT")" "$(jstr "$AGENTWS_TOP")" "$(jstr "$AGENTWS_PROVIDER")" \
      "$(jstr "$AGENTWS_DEFAULT_BRANCH")" "$(jnum "$AGENTWS_TTL_HOURS")" "$(jstr "$OWNER")" \
      "$(jbool "$(lock_liveness_supported && echo 1 || echo 0)")" \
      "$(jjoin "${objs[@]+"${objs[@]}"}")" "$(jjoin "${missing[@]+"${missing[@]}"}")" \
      "$(n="$(update_notice)"; if [ -n "$n" ]; then jstr "$n"; else printf null; fi)"
    return 0
  fi

  local d br dirty dirty_state env ab ahead behind note dirty_disp cps cpa orphan missing_names=""
  printf '%-16s %-28s %-14s %-8s %-7s %s\n' "WORKSPACE" "BRANCH" "DIRTY" "ENV" "AHEAD" "NOTE"
  printf '%s\n' "------------------------------------------------------------------------------------------------"
  for s in $AGENTWS_SLOTS; do
    if ! provider_slot_exists "$s"; then
      missing_names="${missing_names:+$missing_names }$(slot_name "$s")"
      continue
    fi
    d="$(provider_slot_path "$s")"
    br="$(slot_branch "$s")"; [ -n "$br" ] || br="?"
    dirty="$(slot_dirty_count "$s")"
    dirty_state="$(slot_dirty_state "$s")"
    env="$(slot_env_state "$s")"
    ab="$(slot_ahead_behind "$s")"; ahead="${ab%% *}"; behind="${ab##* }"
    note=""; orphan=""
    [ -z "$(slot_upstream "$s")" ] && note="no upstream"

    if slot_is_reference "$s"; then
      note="reference (read-only)"
      slot_reference_on_default "$s" || note="$(c_red 'OFF DEFAULT BRANCH')"
      [ "$dirty" != "0" ]                    && note="$(c_red 'REFERENCE IS DIRTY')"
    fi
    [ "$behind" != "0" ] && note="${note:+$note, }${behind} behind"

    if lock_format_unsupported "$s"; then
      note="${note:+$note, }$(c_yel "LOCKED by $(lock_read "$s" owner), lock format $(lock_sanitize "$(lock_format "$s")") is not supported; run agentws update")"
    elif lock_active "$s"; then
      note="${note:+$note, }$(c_yel "LOCKED by $(lock_read "$s" owner), $(lock_remaining_display "$s") left")"
      # Without owner_pid only the TTL can end this lock; the checkpoint age
      # is shown for a human to judge, and never read as liveness.
      if [ -z "$(lock_read "$s" owner_pid 2>/dev/null || true)" ] && \
         cpa="$(checkpoint_age_seconds "$s")"; then
        note="$note, last checkpoint $(_cp_age "$cpa") ago"
      fi
    elif [ -f "$(lock_file "$s")" ]; then
      orphan="$(slot_orphan_reason "$s" || true)"
      if [ -n "$orphan" ]; then
        cps="$(checkpoint_summary "$s" next)"
        note="${note:+$note, }$(c_red "ORPHANED ($orphan)"): ${cps:-no checkpoint; lock by $(lock_read "$s" owner)}"
      else
        note="${note:+$note, }$(c_dim "stale lock ($(lock_read "$s" owner))")"
      fi
    fi
    if [ -z "$orphan" ]; then
      cps="$(checkpoint_summary "$s")"
      [ -z "$cps" ] || note="${note:+$note, }$cps"
    fi
    [ "$(slot_reap_state "$s")" = "reap" ] && \
      note="${note:+$note, }$(c_yel "merged/gone: run agentws recycle $s")"

    if [ "$dirty_state" = "clean" ]; then dirty_disp="clean"
    elif [ "$dirty_state" = "broken" ]; then
      dirty_disp="broken"
      note="${note:+$note, }unreadable git state; run agentws doctor $s"
    elif [ "$dirty_state" = "phantom-dirty" ]; then dirty_disp="phantom-dirty"
    else dirty_disp="${dirty} files"; fi
    printf '%-16s %-28s %-14s %-8s %-7s %s\n' "$(slot_name "$s")" "$br" "$dirty_disp" "$env" "$ahead" "$note"
  done
  [ -n "$missing_names" ] && printf '\n%s\n' "$(c_dim "not created: $missing_names")"
  tend_notice
  update_notice
  return 0
}

# --------------------------------------------------------------------- free
# Idle slots: exists, unlocked, clean, on the default branch. Skips only the
# reference slot. `claimable` is the stricter set that also skips
# exclude_from_claim; the two lists differ on purpose.
cmd_free() {
  local s objs=() free=() claim=()

  if [ "${JSON:-0}" -eq 1 ]; then
    for s in $AGENTWS_SLOTS; do
      provider_slot_exists "$s" || continue
      slot_is_reference "$s" && continue
      objs+=("$(json_slot_obj "$s")")
      slot_free "$s"      && free+=("$(jstr "$(slot_name "$s")")")
      slot_claimable "$s" && claim+=("$(jstr "$(slot_name "$s")")")
    done
    printf '{"free":[%s],"claimable":[%s],"slots":[%s]}' \
      "$(jjoin "${free[@]+"${free[@]}"}")" \
      "$(jjoin "${claim[@]+"${claim[@]}"}")" \
      "$(jjoin "${objs[@]+"${objs[@]}"}")"
    return 0
  fi

  local any=0 br dirty env reapable
  for s in $AGENTWS_SLOTS; do
    provider_slot_exists "$s" || continue
    slot_is_reference "$s" && continue
    br="$(slot_branch "$s")"
    dirty="$(slot_dirty_count "$s")"
    env="$(slot_env_state "$s")"
    if [ "$dirty" = "-1" ]; then
      br="unreadable git state; run agentws doctor $s"
      lock_active "$s" && br="$br; locked by $(lock_read "$s" owner)"
      printf '%s  %-16s %s\n' "$(c_red BROKEN)" "$(slot_name "$s")" "$br"
    elif lock_active "$s"; then
      printf '%s  %-16s locked by %s: %s\n' "$(c_red HELD)" "$(slot_name "$s")" \
        "$(lock_read "$s" owner)" "$(lock_read "$s" reason)"
    elif slot_free "$s"; then
      if slot_claimable "$s"; then
        printf '%s  %-16s env: %s\n' "$(c_grn FREE)" "$(slot_name "$s")" "$env"
      else
        printf '%s  %-16s idle, excluded from claim\n' "$(c_grn FREE)" "$(slot_name "$s")"
      fi
      any=1
    else
      if [ "$dirty" != "0" ]; then
        printf '%s  %-16s %s (%s dirty)\n' "$(c_yel BUSY)" "$(slot_name "$s")" "$br" "$dirty"
      else
        printf '%s  %-16s %s\n' "$(c_yel BUSY)" "$(slot_name "$s")" "$br"
      fi
    fi
  done
  [ $any -eq 0 ] && printf '\n%s\n' "$(c_yel 'no free slots - finish or stash something first')"
  if [ $any -eq 0 ]; then
    reapable="$(slot_reapable_names)"
    [ -n "$reapable" ] && printf '%s\n' "$(c_dim "reapable (finished branch, stale or no lock): $reapable; run agentws reap")"
  fi
  return 0
}

# -------------------------------------------------------------------- claim
# Print why one named slot cannot be claimed, and return the exit code claim
# uses for it. A lock this owner already holds does not count against it.
_claim_slot_refusal() { # _claim_slot_refusal <slot>
  local s="$1"
  if ! provider_slot_exists "$s"; then
    printf '%s does not exist\n' "$(slot_name "$s")"; return 6
  fi
  case "$(slot_role "$s")" in
    reference) printf '%s is the reference slot; it is never claimed\n' "$(slot_name "$s")"; return 5 ;;
    excluded)  printf '%s is excluded from claim; agentws lock %s takes it explicitly\n' "$(slot_name "$s")" "$s"; return 5 ;;
  esac
  if lock_format_unsupported "$s"; then
    lock_format_refusal "$s"; printf '\n'; return 9
  fi
  if lock_active "$s" && ! lock_mine "$s"; then
    printf '%s is held by %s: %s\n' "$(slot_name "$s")" "$(lock_read "$s" owner)" "$(lock_read "$s" reason)"
    return 4
  fi
  if [ "$(slot_dirty_count "$s")" != "0" ]; then
    printf '%s is not clean (%s); it is not claimable\n' "$(slot_name "$s")" "$(slot_dirty_state "$s")"; return 5
  fi
  if ! slot_parked "$s"; then
    printf '%s is on %s, not parked at origin/%s; it is not claimable\n' \
      "$(slot_name "$s")" "$(slot_branch "$s")" "$AGENTWS_DEFAULT_BRANCH"
    return 5
  fi
  if [ "${REQUIRE_ENV:-0}" -eq 1 ] && [ "$(slot_env_state "$s")" != "ready" ]; then
    printf '%s environment is %s, and --require-env was given\n' "$(slot_name "$s")" "$(slot_env_state "$s")"
    return 5
  fi
  return 0
}

# Lock <slot> for a claim and print the claim's stdout (path, env, or JSON).
# Once the lock is written nothing here releases it or fails the claim: a
# provider hook that fails becomes a warning.
_claim_take() { # _claim_take <slot> <reason>
  local s="$1" reason="$2" d rc envlines extra="" notice warns=() w
  d="$(provider_slot_path "$s")"
  if [ "${PRINT_ENV:-0}" -eq 1 ] || [ "${JSON:-0}" -eq 1 ]; then
    cmd_lock "$s" "$reason" >&2 || return
  else
    cmd_lock "$s" "$reason" || return
  fi

  rc=0
  # A subshell, so a hook that exits or dies still cannot end the claim.
  [ "${DRY:-0}" -eq 1 ] || ( provider_slot_claimed "$s" "$d" ) >&2 || rc=$?
  [ "$rc" -eq 0 ] || warns+=("provider $AGENTWS_PROVIDER: provider_slot_claimed failed (rc $rc); the lock is kept")
  rc=0
  envlines="$(provider_claim_env "$s" "$d")" || rc=$?
  [ "$rc" -eq 0 ] || warns+=("provider $AGENTWS_PROVIDER: provider_claim_env failed (rc $rc)")
  rc=0
  extra="$(provider_claim_notice "$s" "$d")" || { rc=$?; extra=""; }
  [ "$rc" -eq 0 ] || warns+=("provider $AGENTWS_PROVIDER: provider_claim_notice failed (rc $rc); its lines are left out")
  notice="$(claim_notice "$s" "$envlines" "$extra")"
  if [ "${DRY:-0}" -ne 1 ]; then
    _cp_install "$AGENTWS_LOCK_DIR/$s.notice" printf '%s\n' "$notice" \
      || warns+=("could not store the claim notice in $AGENTWS_LOCK_DIR")
  fi
  printf '%s\n' "$notice" >&2
  for w in "${warns[@]+"${warns[@]}"}"; do printf 'agentws: warning: %s\n' "$w" >&2; done

  if [ "${JSON:-0}" -eq 1 ]; then
    w="$(json_slot_obj "$s")"
    printf '%s,"notice":%s,"claim_env":%s,"claim_warnings":[%s]}' "${w%?}" "$(jstr "$notice")" \
      "$(claim_env_json "$envlines")" "$(_jstr_list "${warns[@]+"${warns[@]}"}")"
  elif [ "${PRINT_ENV:-0}" -eq 1 ]; then
    printf 'export AGENTWS_SLOT=%s\n' "$(sq "$s")"
    printf 'export AGENTWS_OWNER=%s\n' "$(sq "$OWNER")"
    printf 'export AGENTWS_WS=%s\n'    "$(sq "$d")"
    printf 'export WS=%s\n'            "$(sq "$d")"
    printf 'export AGENTWS_LABEL=%s\n' "$(sq "$(slot_label "$s")")"
    w="$(lock_read "$s" session 2>/dev/null || true)"
    if [ -n "$w" ] && session_exists "$w"; then session_env_lines "$w"; fi
    [ -z "$envlines" ] || printf '%s\n' "$envlines"
  else
    printf '%s\n' "$d"
  fi
}

# Lock the first claimable slot and report which one.
#
# stdout by default is the workspace path. With --print-env it is shell
# assignments for eval; with --json it is the slot object. Human confirmation
# always goes to stderr in those two modes so stdout stays machine-readable.
# On failure stdout is empty and the exit code is ENOSLOT, so a bare
# eval of empty output is harmless.
cmd_claim() {
  local reason="${*:-unspecified}"
  local s pass env rc

  if [ -n "${CLAIM_SLOT:-}" ]; then
    s="$(slot_resolve "$CLAIM_SLOT")" || { printf 'unknown slot %s\n' "$CLAIM_SLOT" >&2; return 6; }
    if [ "${AGENTWS_AUTO_REFRESH:-0}" -eq 1 ] && ! lock_active "$s"; then
      _refresh_slot "$s" auto >/dev/null 2>&1 || true
    fi
    rc=0
    _claim_slot_refusal "$s" >&2 || rc=$?
    [ "$rc" -eq 0 ] || return "$rc"
    rc=0
    _claim_take "$s" "$reason" || rc=$?
    [ "$rc" -eq 0 ] && return 0
    [ "$rc" -eq 9 ] && return 9
    return 4
  fi

  if [ "${AGENTWS_AUTO_REFRESH:-0}" -eq 1 ]; then
    for s in $AGENTWS_SLOTS; do
      [ "$(slot_role "$s")" = "work" ] || continue
      lock_active "$s" && continue
      slot_claimable "$s" && continue
      # _refresh_slot refuses anything that is not provably idle.
      _refresh_slot "$s" auto >/dev/null 2>&1 || true
    done
  fi

  for pass in ready fallback; do
    [ "$pass" = "fallback" ] && [ "${REQUIRE_ENV:-0}" -eq 1 ] && break
    for s in $AGENTWS_SLOTS; do
      slot_claimable "$s" || continue
      env="$(slot_env_state "$s")"
      if [ "$pass" = "ready" ]; then
        [ "$env" = "ready" ] || continue
      else
        [ "$env" != "ready" ] || continue
      fi
      _claim_take "$s" "$reason" || continue
      return 0
    done
  done

  local reapable
  reapable="$(slot_reapable_names)"
  if [ -n "$reapable" ]; then
    printf 'no claimable slot, but %s can be reaped: run agentws reap\n' "$reapable" >&2
    return 5
  fi

  if [ "${JSON:-0}" -ne 1 ]; then
    if [ "${REQUIRE_ENV:-0}" -eq 1 ]; then
      printf '%s\n' "$(c_red 'no environment-ready free slot on the default branch')" >&2
    else
      printf '%s\n' "$(c_red 'no free unlocked slot on the default branch')" >&2
    fi
    printf '%s\n' "$(c_dim 'try: agentws status / agentws locks')" >&2
  else
    printf 'no free unlocked slot on the default branch\n' >&2
  fi
  return 5
}

# -------------------------------------------------------------- environment
_env_setup_slot() { # _env_setup_slot <slot>
  local s="$1" d rc=0 state marker
  d="$(provider_slot_path "$s")"
  if [ "${JSON:-0}" -eq 1 ]; then
    provider_env_setup "$s" "$d" >&2 || rc=$?
  else
    provider_env_setup "$s" "$d" || rc=$?
  fi
  [ "$rc" -eq 0 ] || { printf 'environment setup failed for %s (rc %s)\n' "$(slot_name "$s")" "$rc" >&2; return 7; }
  state="$(slot_env_state "$s")"
  [ "$state" = "ready" ] || {
    printf 'environment check for %s returned %s after setup\n' "$(slot_name "$s")" "$state" >&2
    return 7
  }
  if [ "${DRY:-0}" -ne 1 ]; then
    marker="$(slot_env_marker "$s")"
    mkdir -p "$(dirname "$marker")" 2>/dev/null || return 7
    date +%s > "$marker"
  fi
  return 0
}

# ------------------------------------------------------- post-reset hook
# Both repair paths (recycle and refresh) end by moving a slot's working tree
# and must then bring the rest of the slot to the same revision. Shared so the
# stdout discipline and the post-condition cannot drift apart.
#
# Under --json the hook's output goes to stderr: envelope_run captures a command
# function's stdout as `data`, so one chatty provider line would replace the
# whole payload with null and nobody would see an error.
#
# Sets SLOT_RESET_DETAIL and returns 7 on failure. The caller decides how to
# report it; the caller still holds the lock at this point and must keep it.
SLOT_RESET_DETAIL=""

_slot_reset_hook() { # _slot_reset_hook <slot> <abs-path> <ref>
  local s="$1" d="$2" ref="$3" rc=0
  SLOT_RESET_DETAIL=""
  if [ "${JSON:-0}" -eq 1 ]; then
    provider_slot_reset "$s" "$d" "$ref" >&2 || rc=$?
  else
    provider_slot_reset "$s" "$d" "$ref" || rc=$?
  fi
  if [ "$rc" -ne 0 ]; then
    SLOT_RESET_DETAIL="provider $AGENTWS_PROVIDER could not sync the slot to $ref (rc $rc)"
    return 7
  fi
  # Verify rather than trust: a provider that returns 0 without doing the work
  # would otherwise release a slot that status reports as dirty. Only a
  # populated submodule counts; an uninitialised one is not stale and never was.
  if [ "${DRY:-0}" -ne 1 ] && slot_submodule_stale "$s"; then
    SLOT_RESET_DETAIL="submodules still do not match $ref, so the slot would not be claimable"
    return 7
  fi
  return 0
}

# ------------------------------------------------------------------ refresh
REFRESH_STATUS=""
REFRESH_DETAIL=""
REFRESH_BASE=""

# Park an idle slot detached at origin/<default>. A slot still on the default
# branch is detached first, so the reset that follows moves only this slot's
# HEAD and never a ref another worktree has checked out.
_refresh_slot() { # _refresh_slot <slot> <manual|auto|tend>
  local s="$1" mode="${2:-manual}" d br state target
  REFRESH_STATUS="refused"; REFRESH_DETAIL=""; REFRESH_BASE=""
  d="$(provider_slot_path "$s")"
  target="origin/$AGENTWS_DEFAULT_BRANCH"
  provider_slot_exists "$s" || { REFRESH_DETAIL="not created"; return 6; }
  if slot_is_reference "$s"; then
    REFRESH_STATUS="skipped"; REFRESH_DETAIL="reference slot; sync maintains it"
    return 0
  fi
  if lock_format_unsupported "$s"; then
    REFRESH_DETAIL="$(lock_format_refusal "$s")"
    return 9
  fi
  if lock_active "$s" && ! { [ "$mode" = "tend" ] && lock_mine "$s"; }; then
    REFRESH_DETAIL="locked by $(lock_read "$s" owner)"
    return 4
  fi
  if [ "$(slot_dirty_count "$s")" = "-1" ]; then
    REFRESH_DETAIL="unreadable git state; run agentws doctor $s"
    return 8
  fi
  br="$(slot_current_branch "$s")"
  if [ -n "$br" ] && [ "$br" != "$AGENTWS_DEFAULT_BRANCH" ]; then
    REFRESH_DETAIL="on branch $br, not idle"
    return 8
  fi
  if [ "$mode" = "manual" ]; then
    if ! run git -C "$d" fetch origin --prune --quiet; then
      REFRESH_DETAIL="git fetch failed"
      return 8
    fi
  fi
  if ! git -C "$d" rev-parse --verify --quiet "$target" >/dev/null; then
    REFRESH_DETAIL="$target is unavailable"
    return 8
  fi
  if [ -z "$br" ] && ! slot_parked "$s"; then
    REFRESH_DETAIL="detached HEAD has commits not in $target"
    return 8
  fi

  state="$(slot_dirty_state "$s")"
  if [ "$state" = "clean" ]; then
    if [ -z "$br" ] && [ "$(git -C "$d" rev-parse HEAD)" = "$(git -C "$d" rev-parse "$target")" ]; then
      REFRESH_STATUS="unchanged"; REFRESH_DETAIL="already parked at $target"
      return 0
    fi
    # checkout, not reset: an ignored file in the way is refused, not overwritten.
    if ! run git -C "$d" checkout --quiet --no-overwrite-ignore --detach "$target" >&2; then
      REFRESH_DETAIL="git checkout failed"
      return 8
    fi
  elif [ "$state" = "broken" ]; then
    REFRESH_DETAIL="unreadable git state; run agentws doctor $s"
    return 8
  else
    # Phantom dirt, or a submodule checkout lagging its gitlink: both are proven
    # to hold no one's work, and a reset plus the hook repairs both.
    if [ "$state" = "phantom-dirty" ]; then
      REFRESH_BASE="$(slot_phantom_base "$s")"
    elif ! slot_submodule_only_dirt "$s"; then
      REFRESH_DETAIL="dirty content is not fully explained by a default-branch advance"
      return 8
    fi
    if ! run git -C "$d" checkout --quiet --detach >&2 || \
       ! run git -C "$d" reset --hard --quiet "$target" >&2; then
      REFRESH_DETAIL="git reset failed"
      return 8
    fi
  fi
  # The move shifted the gitlinks; it did not move the submodule working trees.
  _slot_reset_hook "$s" "$d" "$target" \
    || { REFRESH_DETAIL="$SLOT_RESET_DETAIL"; return 7; }
  if [ "${DRY:-0}" -eq 1 ]; then
    REFRESH_STATUS="would-refresh"; REFRESH_DETAIL="would park at $target"
  else
    REFRESH_STATUS="refreshed"; REFRESH_DETAIL="parked at $target"
  fi
  return 0
}

_refresh_rec() { # _refresh_rec <slot>
  printf '{"slot":%s,"name":%s,"status":%s,"detail":%s,"phantom_base":%s}' \
    "$(jstr "$1")" "$(jstr "$(slot_name "$1")")" "$(jstr "$REFRESH_STATUS")" \
    "$(jstr "$REFRESH_DETAIL")" \
    "$(if [ -n "$REFRESH_BASE" ]; then jstr "$REFRESH_BASE"; else printf 'null'; fi)"
}

cmd_refresh() {
  local targets s rc=0 recs=()
  if [ $# -gt 0 ]; then targets="$(_cmd_resolve_targets "$@")" || return 6
  else targets="$(slot_list_existing)"; fi

  for s in $targets; do
    if _refresh_slot "$s" manual; then
      sayf '%s: %s\n' "$(slot_name "$s")" "$REFRESH_DETAIL"
    else
      rc=$?
      sayf '%s: REFUSE %s\n' "$(slot_name "$s")" "$REFRESH_DETAIL"
    fi
    recs+=("$(_refresh_rec "$s")")
  done
  if [ "${JSON:-0}" -eq 1 ]; then
    printf '{"slots":[%s]}' "$(jjoin "${recs[@]+"${recs[@]}"}")"
  fi
  return "$rc"
}

# ------------------------------------------------------------------ recycle
cmd_recycle() {
  [ $# -ge 1 ] || { printf 'recycle needs a slot\n' >&2; return 2; }
  local s d current target delete_branch untracked sub_untracked tracked_dirty=0 deleted="" released=0 rc=0 takeover=0 why elsewhere
  local removed=()
  s="$(slot_resolve "$1")" || { printf 'unknown slot %s\n' "$1" >&2; return 6; }
  slot_is_reference "$s" && { printf '%s is the reference slot; refusing to recycle it\n' "$(slot_name "$s")" >&2; return 2; }
  d="$(provider_slot_path "$s")"
  provider_slot_exists "$s" || { printf '%s does not exist\n' "$(slot_name "$s")" >&2; return 6; }

  if lock_format_unsupported "$s"; then
    printf '%s\n' "$(lock_format_refusal "$s")" >&2
    return 9
  fi
  if [ -f "$(lock_file "$s")" ] && ! lock_mine "$s" && \
     ! { [ "${REAP_STALE:-0}" -eq 1 ] && lock_is_stale "$s"; }; then
    # A stale lock on a slot that provably holds nothing unpublished is taken
    # over, the same rule tend reaps by. Anything short of that stays manual.
    if lock_is_stale "$s"; then
      run git -C "$d" fetch origin --prune --quiet >&2 || true
      if why="$(slot_finished_safe "$s")"; then
        takeover=1
        printf '%s stale lock from %s (%s), branch %s: taking over\n' "$(c_yel NOTE)" \
          "$(lock_read "$s" owner)" "$(lock_stale_reason "$s")" "$why" >&2
      else
        printf '%s is held by %s, not you (%s); the lock is stale, but %s, so it is not taken over\n' \
          "$(slot_name "$s")" "$(lock_read "$s" owner)" "$OWNER" "$why" >&2
        return 4
      fi
    else
      printf '%s is held by %s, not you (%s)\n' "$(slot_name "$s")" "$(lock_read "$s" owner)" "$OWNER" >&2
      return 4
    fi
  fi
  if [ "$(slot_dirty_count "$s")" = "-1" ]; then
    printf '%s has unreadable git state; run agentws doctor %s; lock kept\n' "$(slot_name "$s")" "$s" >&2
    return 8
  fi
  current="$(slot_current_branch "$s")"
  delete_branch="${CLAIM_BRANCH:-$current}"
  target="origin/$AGENTWS_DEFAULT_BRANCH"

  run git -C "$d" fetch origin --prune --quiet || { printf 'git fetch failed in %s\n' "$d" >&2; return 8; }
  git -C "$d" rev-parse --verify --quiet "$target" >/dev/null || {
    printf '%s is unavailable in %s\n' "$target" "$d" >&2; return 8;
  }

  # Refused before anything is touched, and named, because an edit inside a
  # submodule is invisible in the parent's own diff and shows up only as one
  # ' M <path>' line that reads like a moved pointer.
  if slot_submodule_modified "$s"; then
    printf '%s has uncommitted changes inside a submodule that recycle will not discard\n' \
      "$(slot_name "$s")" >&2
    return 8
  fi

  # Untracked files inside a submodule are invisible to `ls-files --others` but
  # still make the parent dirty, so they go through the same consent gate.
  untracked="$(slot_untracked "$s")"
  sub_untracked="$(slot_submodule_untracked "$s")"
  if [ -n "$untracked" ] && [ -n "$sub_untracked" ]; then
    untracked="$untracked
$sub_untracked"
  elif [ -n "$sub_untracked" ]; then
    untracked="$sub_untracked"
  fi
  if [ -n "$untracked" ] && [ "${CLEAN_UNTRACKED:-0}" -ne 1 ]; then
    printf '%s has untracked files; rerun with --clean-untracked to remove them:\n%s\n' \
      "$(slot_name "$s")" "$untracked" >&2
    return 8
  fi
  if [ -n "$untracked" ]; then
    while IFS= read -r path; do [ -n "$path" ] && removed+=("$(jstr "$path")"); done <<EOF
$untracked
EOF
    run git -C "$d" clean -fd -- >/dev/null || { printf 'could not clean untracked files in %s\n' "$d" >&2; return 8; }
    if [ -f "$d/.gitmodules" ]; then
      # `git clean` does not descend into a submodule, so it needs its own pass.
      run git -C "$d" submodule --quiet foreach --recursive 'git clean -fd' >/dev/null \
        || { printf 'could not clean untracked files inside submodules in %s\n' "$d" >&2; return 8; }
    fi
  fi

  # Superproject changes are user work and are refused. A gitlink that merely
  # points elsewhere is NOT: the post-reset hook restores it, and refusing it
  # here is what left a slot the old recycle had already broken impossible to
  # recycle again.
  git -C "$d" diff --quiet --ignore-submodules=all -- 2>/dev/null || tracked_dirty=1
  git -C "$d" diff --cached --quiet --ignore-submodules=all -- 2>/dev/null || tracked_dirty=1
  if [ "$tracked_dirty" -eq 1 ] && ! slot_phantom_base "$s" >/dev/null; then
    printf '%s has tracked changes that recycle will not discard\n' "$(slot_name "$s")" >&2
    return 8
  fi

  # Detach first, so the reset moves only this slot's HEAD and never a branch
  # another worktree has checked out. Everything it discards was proven above
  # to be phantom dirt or a gitlink the post-reset hook restores.
  if ! run git -C "$d" checkout --quiet --detach >&2 || \
     ! run git -C "$d" reset --hard --quiet "$target" >&2; then
    printf 'could not park %s at %s\n' "$(slot_name "$s")" "$target" >&2
    return 8
  fi

  if [ -n "$delete_branch" ] && [ "$delete_branch" != "$AGENTWS_DEFAULT_BRANCH" ] && \
     git -C "$d" show-ref --verify --quiet "refs/heads/$delete_branch"; then
    elsewhere="$(git -C "$d" worktree list --porcelain 2>/dev/null | awk -v ref="branch refs/heads/$delete_branch" \
      -v me="$(git -C "$d" rev-parse --show-toplevel 2>/dev/null)" \
      '/^worktree /{wt=substr($0,10)} $0==ref && wt!=me {print wt}' | head -1)"
    if [ -n "$elsewhere" ]; then
      printf '%s is parked, but its branch %s is still checked out in %s%s, so it was not deleted; lock kept.\n' \
        "$(slot_name "$s")" "$delete_branch" "$elsewhere" "$(_recycle_slot_label "$elsewhere")" >&2
      printf 'Fix: switch that checkout off the branch (git -C %s switch --detach, after committing or moving its work), then rerun agentws recycle %s\n' \
        "$(sq "$elsewhere")" "$s" >&2
      rc=8
    elif run git -C "$d" branch -D -- "$delete_branch" >/dev/null; then
      deleted="$delete_branch"
    else
      printf 'could not delete local branch %s\n' "$delete_branch" >&2
      rc=8
    fi
  fi
  [ "$rc" -eq 0 ] || return "$rc"

  # The parent is parked at the target now, but a reset does not move a
  # submodule working tree. Let the provider bring the rest of the slot to the
  # same revision while the lock is still held: everything below this point
  # hands the slot to someone else.
  if ! _slot_reset_hook "$s" "$d" "$target"; then
    printf '%s: %s; lock kept\n' "$(slot_name "$s")" "$SLOT_RESET_DETAIL" >&2
    return 7
  fi

  if [ -f "$(lock_file "$s")" ]; then
    rc=0
    if [ "$takeover" -eq 1 ]; then
      if [ "${JSON:-0}" -eq 1 ]; then FORCE=1 cmd_unlock "$s" >&2 || rc=$?
      else FORCE=1 cmd_unlock "$s" || rc=$?; fi
    elif [ "${JSON:-0}" -eq 1 ]; then cmd_unlock "$s" >&2 || rc=$?
    else cmd_unlock "$s" || rc=$?; fi
    [ "$rc" -eq 9 ] && return 9
    [ "$rc" -eq 0 ] || return 4
    released=1
  fi

  if [ "${JSON:-0}" -eq 1 ]; then
    printf '{"slot":%s,"name":%s,"path":%s,"parked_at":%s,"deleted_branch":%s,"removed_untracked":[%s],"released":%s}' \
      "$(jstr "$s")" "$(jstr "$(slot_name "$s")")" "$(jstr "$d")" \
      "$(jstr "$target")" \
      "$(if [ -n "$deleted" ]; then jstr "$deleted"; else printf 'null'; fi)" \
      "$(jjoin "${removed[@]+"${removed[@]}"}")" "$(jbool "$released")"
  else
    printf '%s recycled %s, parked at %s\n' "$(c_grn OK)" "$(slot_name "$s")" "$target"
  fi
  return 0
}

cmd_done() { cmd_recycle "$@"; }

_recycle_slot_label() { # _recycle_slot_label <path> -> " (slot N)" when a slot lives there
  local s
  for s in $AGENTWS_SLOTS; do
    [ "$(provider_slot_path "$s")" = "$1" ] && { printf ' (slot %s)' "$s"; return 0; }
  done
}

# ------------------------------------------------------------------- reap
# Recycle every slot whose task is finished: stale or no lock, branch gone
# upstream or merged into origin/<default>, tree clean or only submodule lag.
# An active lock is never touched, a slot with real changes is listed and left
# alone, and the reference and excluded slots are not candidates.
cmd_reap() {
  [ $# -eq 0 ] || { printf 'reap takes no arguments\n' >&2; return 2; }
  local s st br why out rc failed=0
  local cands=() recs=()

  for s in $AGENTWS_SLOTS; do
    [ "$(slot_role "$s")" = "work" ] && provider_slot_exists "$s" || continue
    [ "$(slot_dirty_count "$s")" != "-1" ] || continue
    run git -C "$(provider_slot_path "$s")" fetch origin --prune --quiet >&2 || true
  done

  for s in $AGENTWS_SLOTS; do
    st="$(slot_reap_state "$s")"
    [ "$st" = "none" ] && continue
    br="$(slot_branch "$s")"
    why="$(slot_merged_gone "$s")"
    if [ "$st" = "broken" ]; then
      sayf '  %s %s: unreadable git state, not reaping; run agentws doctor %s\n' "$(c_yel REFUSE)" "$(slot_name "$s")" "$s"
      recs+=("$(_reap_rec "$s" "$br" "$why" refused "unreadable git state")")
    elif [ "$st" = "dirty" ]; then
      sayf '  %s %s (%s): %s changed files, not reaping\n' "$(c_yel REFUSE)" "$(slot_name "$s")" "$br" "$(slot_dirty_count "$s")"
      recs+=("$(_reap_rec "$s" "$br" "$why" refused "$(slot_dirty_count "$s") uncommitted files")")
    else
      cands+=("$s")
      sayf '  %s (%s, %s)\n' "$(slot_name "$s")" "$br" "$why"
    fi
  done

  if [ ${#cands[@]} -eq 0 ]; then
    sayf 'nothing to reap\n'
  elif [ "${JSON:-0}" -eq 1 ] && [ "${ASSUME_YES:-0}" -ne 1 ] && [ "${DRY:-0}" -ne 1 ]; then
    sayf '%s refusing to recycle without --yes under --json\n' "$(c_yel SKIP)"
    for s in "${cands[@]+"${cands[@]}"}"; do
      recs+=("$(_reap_rec "$s" "$(slot_branch "$s")" "$(slot_merged_gone "$s")" skipped "needs --yes")")
    done
  elif confirm "recycle ${#cands[@]} slot(s)?"; then
    for s in "${cands[@]+"${cands[@]}"}"; do
      br="$(slot_branch "$s")"; why="$(slot_merged_gone "$s")"
      if [ "${DRY:-0}" -eq 1 ]; then
        sayf '  would recycle %s\n' "$(slot_name "$s")"
        recs+=("$(_reap_rec "$s" "$br" "$why" would_recycle "")")
        continue
      fi
      rc=0
      out="$( JSON=0 CLAIM_BRANCH="" CLEAN_UNTRACKED=0 FORCE=1 REAP_STALE=1 cmd_recycle "$s" 2>&1 )" || rc=$?
      printf '%s\n' "$out" >&2
      if [ "$rc" -eq 0 ]; then
        recs+=("$(_reap_rec "$s" "$br" "$why" recycled "")")
      else
        failed=$((failed + 1))
        recs+=("$(_reap_rec "$s" "$br" "$why" failed "$(printf '%s' "$out" | tail -1)")")
      fi
    done
  else
    sayf 'skipped\n'
    for s in "${cands[@]+"${cands[@]}"}"; do
      recs+=("$(_reap_rec "$s" "$(slot_branch "$s")" "$(slot_merged_gone "$s")" skipped "declined")")
    done
  fi

  if [ "${JSON:-0}" -eq 1 ]; then
    printf '{"dry_run":%s,"slots":[%s]}' "$(jbool "${DRY:-0}")" "$(jjoin "${recs[@]+"${recs[@]}"}")"
  fi
  [ "$failed" -eq 0 ] || return 8
  return 0
}

_reap_rec() { # _reap_rec <slot> <branch> <reason> <status> <detail>
  printf '{"slot":%s,"name":%s,"branch":%s,"reason":%s,"status":%s,"detail":%s}' \
    "$(jstr "$1")" "$(jstr "$(slot_name "$1")")" "$(jstr "$2")" "$(jstr "$3")" "$(jstr "$4")" "$(jstr "$5")"
}

# --------------------------------------------------------------------- sync
# Fetch and prune remote-tracking refs in every slot, then park the reference
# slot detached at origin/<default> when it is clean or only has submodule lag.
# Detached, so it never needs the default branch another worktree has checked out. Work
# slots are never moved: they may carry a feature branch mid-task. Exits EGIT
# when any fetch failed or the reference could not be parked.
cmd_sync() {
  local targets s d dirty unsafe results=() st detail target failed=""

  if [ $# -gt 0 ]; then
    targets="$(_cmd_resolve_targets "$@")" || return 6
  else
    targets="$(slot_list_existing)"
  fi
  target="origin/$AGENTWS_DEFAULT_BRANCH"

  for s in $targets; do
    d="$(provider_slot_path "$s")"
    if ! provider_slot_exists "$s"; then
      sayf '%s: not created, skipping\n' "$(slot_name "$s")"
      results+=("$(_sync_rec "$s" skipped 'not created')")
      continue
    fi
    sayf '\n=== %s ===\n' "$(slot_name "$s")"
    if ! lock_guard "$s" "sync" >&2; then
      results+=("$(_sync_rec "$s" skipped 'locked by another owner')")
      continue
    fi

    st="ok"; detail="fetched and pruned"
    if ! run git -C "$d" fetch --all --prune --quiet >&2; then
      st="fail"; detail="git fetch failed"
      sayf '  %s git fetch failed\n' "$(c_red FAIL)"
    else
      sayf '  fetched + pruned remote-tracking refs\n'
    fi

    if [ "$st" = "ok" ] && slot_is_reference "$s"; then
      dirty="$(slot_dirty_count "$s")"
      unsafe="$(slot_submodule_unsafe "$s")"
      st="fail"; SLOT_RESET_DETAIL=""
      # Phantom dirt is the shared default-branch ref moving under the
      # reference, not anyone's work: detach, then reset only this HEAD.
      if [ -z "$unsafe" ] && [ "$dirty" != "0" ] && [ "$dirty" != "-1" ] && \
         slot_phantom_base "$s" >/dev/null && \
         run git -C "$d" checkout --quiet --detach >&2 && \
         run git -C "$d" reset --hard --quiet "$target" >&2; then
        dirty=0
        sayf '  reset phantom dirt\n'
      fi
      if [ "$dirty" = "-1" ]; then
        detail="reference has unreadable git state; not parked at $target; run agentws doctor $s"
        sayf '  %s %s\n' "$(c_red FAIL)" "$detail"
      elif [ -n "$unsafe" ]; then
        detail="reference has unsafe submodules; not parked at $target: $unsafe"
        sayf '  %s reference has submodule work. Not touching it:\n%s\n' "$(c_red FAIL)" "$unsafe"
      elif [ "$dirty" != "0" ] && ! slot_submodule_only_dirt "$s"; then
        detail="reference has $dirty uncommitted file(s); not parked at $target"
        sayf '  %s reference has %s uncommitted file(s). Not touching it:\n' "$(c_red FAIL)" "$dirty"
        git -C "$d" status --short 2>/dev/null | sed 's/^/    /' >&2
      elif [ -z "$(slot_current_branch "$s")" ] && \
           ! git -C "$d" merge-base --is-ancestor HEAD "$target" 2>/dev/null; then
        detail="reference HEAD $(slot_branch "$s") has commits not in $target; not touched"
        sayf '  %s reference HEAD has commits not in %s. Not touching it.\n' "$(c_red FAIL)" "$target"
      elif run git -C "$d" checkout --quiet --detach "$target" >&2 && \
           _slot_reset_hook "$s" "$d" "$target"; then
        st="ok"; detail="parked at $target"
        sayf '  parked at %s\n' "$target"
      else
        detail="could not park the reference at $target${SLOT_RESET_DETAIL:+: $SLOT_RESET_DETAIL}"
        sayf '  %s could not park the reference at %s\n' "$(c_red FAIL)" "$target"
      fi
    fi
    [ "$st" = "fail" ] && failed="${failed:+$failed, }$(slot_name "$s") ($detail)"
    results+=("$(_sync_rec "$s" "$st" "$detail")")
  done

  if [ "${JSON:-0}" -eq 1 ] && [ -z "$failed" ]; then
    printf '{"synced":[%s]}' "$(jjoin "${results[@]+"${results[@]}"}")"
  fi
  if [ -n "$failed" ]; then
    printf 'sync failed: %s\n' "$failed" >&2
    return 8
  fi
  return 0
}

_sync_rec() { # _sync_rec <slot> <status> <detail>
  printf '{"slot":%s,"name":%s,"status":%s,"detail":%s}' \
    "$(jstr "$1")" "$(jstr "$(slot_name "$1")")" "$(jstr "$2")" "$(jstr "$3")"
}

# -------------------------------------------------------------------- prune
# Delete local branches that are BOTH safe to lose and no longer wanted:
# upstream gone or already merged into origin/<default>, AND merged.
#
# Divergence from wsctl:604-616, which deleted upstream-gone branches with
# `branch -D` whether or not they were merged. Here an unmerged branch is
# never deleted, only reported. Also never touched: any branch checked out in
# any worktree, the default branch, and any slot locked by someone else.
# Slots of one repo share refs/heads, so each repo is scanned once.
cmd_prune() {
  local targets s d common seen="" gone merged b protected verb
  local victims=() kept=() recs=() deleted=() would=()

  if [ $# -gt 0 ]; then
    targets="$(_cmd_resolve_targets "$@")" || return 6
  else
    targets="$(slot_list_existing)"
  fi

  for s in $targets; do
    provider_slot_exists "$s" || continue
    # The reference slot carries no local work branches by policy.
    slot_is_reference "$s" && continue
    d="$(provider_slot_path "$s")"
    common="$(cd "$d" 2>/dev/null && cd "$(git rev-parse --git-common-dir 2>/dev/null)" 2>/dev/null && pwd -P)" || common="$d"
    sayf '\n=== %s ===\n' "$(slot_name "$s")"
    if ! lock_guard "$s" "prune" >&2; then
      recs+=("$(_prune_rec "$s" "" "" "")")
      continue
    fi
    case "
$seen
" in *"
$common
"*) sayf '  same repo as an earlier slot, already handled\n'; continue ;; esac
    seen="${seen:+$seen
}$common"
    run git -C "$d" fetch --prune --quiet >&2 || true

    gone="$(git -C "$d" for-each-ref --format '%(refname:short) %(upstream:track)' refs/heads 2>/dev/null \
            | awk '$2=="[gone]" {print $1}')"
    merged="$(git -C "$d" branch --merged "origin/${AGENTWS_DEFAULT_BRANCH}" --format '%(refname:short)' 2>/dev/null \
            | grep -vxF "$AGENTWS_DEFAULT_BRANCH" || true)"
    protected="$(git -C "$d" worktree list --porcelain 2>/dev/null \
            | sed -n 's|^branch refs/heads/||p')"

    victims=(); kept=()
    for b in $gone $merged; do
      [ -n "$b" ] || continue
      [ "$b" = "$AGENTWS_DEFAULT_BRANCH" ] && continue
      case "
$protected
" in *"
$b
"*) continue ;; esac
      case " ${victims[*]+${victims[*]}} " in *" $b "*) continue ;; esac
      case " ${kept[*]+${kept[*]}} " in *" $b "*) continue ;; esac
      # Unmerged branches hold work that exists nowhere else. Report, never delete.
      if git -C "$d" merge-base --is-ancestor "$b" "origin/${AGENTWS_DEFAULT_BRANCH}" 2>/dev/null; then
        victims+=("$b")
      else
        kept+=("$b")
      fi
    done

    if [ ${#kept[@]} -gt 0 ]; then
      sayf '  kept (unmerged, never auto-deleted):\n'
      for b in "${kept[@]+"${kept[@]}"}"; do sayf '    %s\n' "$b"; done
    fi

    if [ ${#victims[@]} -eq 0 ]; then
      sayf '  nothing to prune\n'
      recs+=("$(_prune_rec "$s" "" "" "$(_jstr_list "${kept[@]+"${kept[@]}"}")")")
      continue
    fi

    # The exact list is always printed before anything is deleted.
    sayf '  candidates:\n'
    for b in "${victims[@]+"${victims[@]}"}"; do sayf '    %s\n' "$b"; done

    if [ "${JSON:-0}" -eq 1 ] && [ "${ASSUME_YES:-0}" -ne 1 ] && [ "${DRY:-0}" -ne 1 ]; then
      sayf '  %s refusing to delete without --yes under --json\n' "$(c_yel SKIP)"
      recs+=("$(_prune_rec "$s" "" "" "$(_jstr_list "${victims[@]+"${victims[@]}"}" "${kept[@]+"${kept[@]}"}")")")
      continue
    fi

    if confirm "  delete ${#victims[@]} local branch(es) in $(slot_name "$s")?"; then
      deleted=(); would=()
      verb="deleted"; [ "${DRY:-0}" -eq 1 ] && verb="would delete"
      for b in "${victims[@]+"${victims[@]}"}"; do
        # -d, not -D: git refuses if the branch turns out to be unmerged.
        if run git -C "$d" branch -d "$b" >/dev/null 2>&1; then
          sayf '    %s %s\n' "$verb" "$b"
          if [ "${DRY:-0}" -eq 1 ]; then would+=("$b"); else deleted+=("$b"); fi
        else
          sayf '    %s git refused to delete %s\n' "$(c_yel WARN)" "$b"
          kept+=("$b")
        fi
      done
      recs+=("$(_prune_rec "$s" "$(_jstr_list "${deleted[@]+"${deleted[@]}"}")" "$(_jstr_list "${would[@]+"${would[@]}"}")" "$(_jstr_list "${kept[@]+"${kept[@]}"}")")")
    else
      sayf '  skipped\n'
      recs+=("$(_prune_rec "$s" "" "" "$(_jstr_list "${victims[@]+"${victims[@]}"}" "${kept[@]+"${kept[@]}"}")")")
    fi
  done

  if [ "${JSON:-0}" -eq 1 ]; then
    printf '{"pruned":[%s]}' "$(jjoin "${recs[@]+"${recs[@]}"}")"
  fi
  return 0
}

_jstr_list() { # _jstr_list [items...] -> comma-joined JSON strings
  local out="" x
  for x in "$@"; do
    [ -n "$x" ] || continue
    out="${out:+$out,}$(jstr "$x")"
  done
  printf '%s' "$out"
}

_prune_rec() { # _prune_rec <slot> <deleted-json-list> <would-delete-json-list> <kept-json-list>
  printf '{"slot":%s,"name":%s,"deleted":[%s],"would_delete":[%s],"kept":[%s]}' \
    "$(jstr "$1")" "$(jstr "$(slot_name "$1")")" "${2-}" "${3-}" "${4-}"
}

# ------------------------------------------------------------------- create
cmd_create() {
  [ $# -ge 1 ] || { printf 'create needs a slot, e.g. agentws create 4\n' >&2; return 2; }
  local slot="$1" d rc=0
  slot_known "$slot" || {
    printf 'slot %s is not in the configured slot list (%s)\n' "$slot" "$AGENTWS_SLOTS" >&2
    return 2
  }
  d="$(provider_slot_path "$slot")"
  if provider_slot_exists "$slot"; then
    printf '%s already exists\n' "$d" >&2
    return 2
  fi
  sayf 'creating %s\n' "$d"

  if [ "${JSON:-0}" -eq 1 ]; then
    provider_slot_create "$slot" "$d" >&2 || rc=$?
  else
    provider_slot_create "$slot" "$d" || rc=$?
  fi
  if [ $rc -ne 0 ]; then
    printf 'provider %s failed to create %s (rc %s)\n' "$AGENTWS_PROVIDER" "$d" "$rc" >&2
    return 7
  fi

  if [ "${WITH_ENV:-0}" -eq 1 ]; then
    sayf 'provisioning environment in %s\n' "$d"
    _env_setup_slot "$slot" || return $?
  fi

  if [ "${JSON:-0}" -eq 1 ]; then
    printf '{"slot":%s,"name":%s,"path":%s,"created":%s,"env":%s}' \
      "$(jstr "$slot")" "$(jstr "$(slot_name "$slot")")" "$(jstr "$d")" \
      "$(jbool "$(if [ "${DRY:-0}" -eq 1 ]; then echo 0; else echo 1; fi)")" \
      "$(jstr "$(slot_env_state "$slot")")"
  else
    printf '%s created. Run: agentws doctor %s\n' "$(c_grn OK)" "$slot"
  fi
  return 0
}

# ------------------------------------------------------------------ destroy
# Remove a slot's checkout. Refuses on someone else's lock without --force,
# refuses on the reference slot outright, and refuses on a dirty tree unless
# --force. Deletion itself is the provider's job.
cmd_destroy() {
  [ $# -ge 1 ] || { printf 'destroy needs a slot\n' >&2; return 2; }
  local slot d dirty rc=0
  slot="$(slot_resolve "$1")" || { printf 'unknown slot %s\n' "$1" >&2; return 6; }
  d="$(provider_slot_path "$slot")"

  if slot_is_reference "$slot" && [ "${FORCE:-0}" -ne 1 ]; then
    printf '%s is the reference slot; refusing to destroy it (use --force)\n' "$(slot_name "$slot")" >&2
    return 2
  fi
  provider_slot_exists "$slot" || { printf '%s does not exist\n' "$(slot_name "$slot")" >&2; return 6; }

  if lock_format_unsupported "$slot" && [ "${FORCE:-0}" -ne 1 ]; then
    printf '%s\n' "$(lock_format_refusal "$slot")" >&2
    return 9
  fi
  if lock_active "$slot" && ! lock_mine "$slot" && [ "${FORCE:-0}" -ne 1 ]; then
    printf '%s is locked by %s; refusing to destroy it\n' \
      "$(slot_name "$slot")" "$(lock_read "$slot" owner)" >&2
    return 4
  fi
  dirty="$(slot_dirty_count "$slot")"
  if [ "$dirty" = "-1" ] && [ "${FORCE:-0}" -ne 1 ]; then
    printf '%s has unreadable git state; refusing to destroy it; run agentws doctor %s\n' "$(slot_name "$slot")" "$slot" >&2
    return 2
  fi
  if [ "$dirty" != "0" ] && [ "${FORCE:-0}" -ne 1 ]; then
    printf '%s has uncommitted changes; refusing to destroy it (use --force)\n' \
      "$(slot_name "$slot")" >&2
    return 2
  fi

  sayf 'destroying %s\n' "$d"
  SLOT_DESTROY_BACKUP=""
  if [ "${JSON:-0}" -ne 1 ] && [ "${ASSUME_YES:-0}" -ne 1 ]; then
    confirm "  delete $d?" || { printf '  skipped\n'; return 0; }
  elif [ "${JSON:-0}" -eq 1 ] && [ "${ASSUME_YES:-0}" -ne 1 ] && [ "${DRY:-0}" -ne 1 ]; then
    printf 'refusing to destroy %s without --yes under --json\n' "$d" >&2
    return 2
  fi

  if [ "${JSON:-0}" -eq 1 ]; then
    provider_slot_destroy "$slot" "$d" >&2 || rc=$?
  else
    provider_slot_destroy "$slot" "$d" || rc=$?
  fi
  if [ $rc -ne 0 ]; then
    printf 'provider %s failed to destroy %s (rc %s)\n' "$AGENTWS_PROVIDER" "$d" "$rc" >&2
    return 7
  fi

  # The lock outlives the checkout otherwise, and would block the next create.
  if [ -f "$(lock_file "$slot")" ] && { lock_mine "$slot" || [ "${FORCE:-0}" -eq 1 ]; }; then
    checkpoint_drop "$slot"
    run rm -f "$(lock_file "$slot")"
  fi

  if [ "${JSON:-0}" -eq 1 ]; then
    printf '{"slot":%s,"name":%s,"path":%s,"destroyed":%s,"preserved_at":%s}' \
      "$(jstr "$slot")" "$(jstr "$(slot_name "$slot")")" "$(jstr "$d")" \
      "$(jbool "$(if [ "${DRY:-0}" -eq 1 ]; then echo 0; else echo 1; fi)")" \
      "$(if [ -n "$SLOT_DESTROY_BACKUP" ]; then jstr "$SLOT_DESTROY_BACKUP"; else printf 'null'; fi)"
  else
    printf '%s destroyed %s\n' "$(c_grn OK)" "$(slot_name "$slot")"
  fi
  return 0
}

# ------------------------------------------------------------------- doctor
AUTO_RELEASE_STATUS=""
AUTO_RELEASE_DETAIL=""

_auto_release_check() { # _auto_release_check <slot>
  local s="$1" d marker head seen_head seen_epoch now elapsed threshold
  AUTO_RELEASE_STATUS="skipped"; AUTO_RELEASE_DETAIL="not a finished locked slot"
  [ "${AGENTWS_AUTO_RELEASE:-0}" -eq 1 ] || return 0
  marker="$AGENTWS_ROOT/.agentws/activity/$s"
  if lock_format_unsupported "$s"; then
    AUTO_RELEASE_DETAIL="$(lock_format_refusal "$s")"
    return 0
  fi
  if ! lock_active "$s" || ! slot_parked "$s" || [ "$(slot_dirty_count "$s")" != "0" ]; then
    [ "${DRY:-0}" -eq 1 ] || rm -f "$marker" 2>/dev/null || true
    return 0
  fi

  d="$(provider_slot_path "$s")"
  head="$(git -C "$d" rev-parse HEAD 2>/dev/null || true)"
  [ -n "$head" ] || return 0
  seen_head="$(sed -n 's/^head=//p' "$marker" 2>/dev/null | head -1)"
  seen_epoch="$(sed -n 's/^epoch=//p' "$marker" 2>/dev/null | head -1)"
  now="$(date +%s)"; threshold=$((AGENTWS_AUTO_RELEASE_MINUTES * 60))

  if [ "$threshold" -eq 0 ]; then
    checkpoint_drop "$s"
    if run rm -f "$(lock_file "$s")"; then
      [ "${DRY:-0}" -eq 1 ] || rm -f "$marker" 2>/dev/null || true
      AUTO_RELEASE_STATUS="pass"
      AUTO_RELEASE_DETAIL="released finished slot after 0 quiet minute(s)"
    fi
    return 0
  fi

  if [ "$seen_head" = "$head" ] && [[ "$seen_epoch" =~ ^[0-9]+$ ]]; then
    elapsed=$((now - seen_epoch))
    if [ "$elapsed" -ge "$threshold" ]; then
      checkpoint_drop "$s"
      if run rm -f "$(lock_file "$s")"; then
        [ "${DRY:-0}" -eq 1 ] || rm -f "$marker" 2>/dev/null || true
        AUTO_RELEASE_STATUS="pass"
        AUTO_RELEASE_DETAIL="released finished slot after $AGENTWS_AUTO_RELEASE_MINUTES quiet minute(s)"
      fi
      return 0
    fi
    AUTO_RELEASE_STATUS="pass"
    AUTO_RELEASE_DETAIL="finished state observed; release eligible in $(( (threshold - elapsed + 59) / 60 )) minute(s)"
    return 0
  fi

  if [ "${DRY:-0}" -ne 1 ]; then
    mkdir -p "$(dirname "$marker")" 2>/dev/null || return 0
    printf 'head=%s\nepoch=%s\n' "$head" "$now" > "$marker"
  fi
  AUTO_RELEASE_STATUS="pass"
  AUTO_RELEASE_DETAIL="started finished-state quiet period"
  return 0
}

# Core checks first, then the provider's. The provider emits one record per
# line as "status<TAB>..." or "STATUS check detail"; both forms are normalised
# by _doctor_norm.
cmd_doctor() {
  local targets s d ok line rec recs dirty env_state elsewhere objs=() anybad=0

  if [ $# -gt 0 ]; then
    targets="$(_cmd_resolve_targets "$@")" || return 6
  else
    targets="$(slot_list_existing)"
  fi

  for s in $targets; do
    d="$(provider_slot_path "$s")"
    ok=1; recs=""

    if provider_slot_exists "$s"; then
      recs="$(jjoin "$recs" "$(_doctor_rec exists pass "$d")")"
    else
      recs="$(jjoin "$recs" "$(_doctor_rec exists fail "no checkout at $d")")"
      ok=0
    fi

    if [ -z "$(slot_branch "$s")" ]; then
      recs="$(jjoin "$recs" "$(_doctor_rec branch fail 'HEAD unresolvable')")"
      ok=0
    elif slot_is_reference "$s" && ! slot_reference_on_default "$s"; then
      recs="$(jjoin "$recs" "$(_doctor_rec branch warn "reference is on $(slot_branch "$s"), not parked at origin/$AGENTWS_DEFAULT_BRANCH; agentws sync parks it when clean")")"
    else
      recs="$(jjoin "$recs" "$(_doctor_rec branch pass "$(slot_branch "$s")")")"
    fi

    elsewhere="$(slot_branch_elsewhere "$s" | tr '\n' ' ')"
    if [ -n "$elsewhere" ]; then
      recs="$(jjoin "$recs" "$(_doctor_rec shared_branch warn "$(slot_branch "$s") is also checked out in ${elsewhere% }; a ref move in one changes HEAD in all of them. agentws refresh parks idle slots detached")")"
    fi

    if [ -n "$(slot_upstream "$s")" ]; then
      recs="$(jjoin "$recs" "$(_doctor_rec upstream pass "$(slot_upstream "$s")")")"
    else
      recs="$(jjoin "$recs" "$(_doctor_rec upstream warn 'no upstream branch configured')")"
    fi

    dirty="$(slot_dirty_count "$s")"
    if [ "$dirty" = "-1" ]; then
      recs="$(jjoin "$recs" "$(_doctor_rec worktree fail 'unreadable git state; changes are unknown')")"
      ok=0
    elif [ "$dirty" = "0" ]; then
      recs="$(jjoin "$recs" "$(_doctor_rec worktree pass clean)")"
    else
      recs="$(jjoin "$recs" "$(_doctor_rec worktree warn "$dirty uncommitted file(s)")")"
    fi

    if [ "${AGENTWS_AUTO_RELEASE:-0}" -eq 1 ]; then
      _auto_release_check "$s"
      recs="$(jjoin "$recs" "$(_doctor_rec auto_release "$AUTO_RELEASE_STATUS" "$AUTO_RELEASE_DETAIL")")"
    fi

    if [ -f "$(lock_file "$s")" ]; then
      if lock_format_unsupported "$s"; then
        recs="$(jjoin "$recs" "$(_doctor_rec lock warn "held by $(lock_read "$s" owner); $(lock_format_refusal "$s")")")"
      elif lock_is_stale "$s"; then
        recs="$(jjoin "$recs" "$(_doctor_rec lock warn "stale ($(lock_stale_reason "$s")) held by $(lock_read "$s" owner)")")"
      else
        recs="$(jjoin "$recs" "$(_doctor_rec lock pass "held by $(lock_read "$s" owner)")")"
      fi
    else
      recs="$(jjoin "$recs" "$(_doctor_rec lock pass unlocked)")"
    fi

    if ! lock_liveness_supported; then
      recs="$(jjoin "$recs" "$(_doctor_rec liveness warn "no $AGENTWS_PROC on this platform; locks expire by TTL only (ttl_hours=$AGENTWS_TTL_HOURS). To reclaim early: agentws unlock <slot> --force")")"
    fi

    env_state="$(slot_env_state "$s")"
    if [ "${FIX_ENV:-0}" -eq 1 ] && [ "$env_state" != "ready" ]; then
      if lock_guard "$s" "environment repair" >&2; then
        if _env_setup_slot "$s"; then env_state="ready"
        else ok=0; env_state="$(slot_env_state "$s")"; fi
      else
        recs="$(jjoin "$recs" "$(_doctor_rec env skipped "locked by another owner; environment is $env_state")")"
      fi
    fi
    case "$env_state" in
      ready) recs="$(jjoin "$recs" "$(_doctor_rec env pass ready)")" ;;
      *)     recs="$(jjoin "$recs" "$(_doctor_rec env warn "$env_state")")" ;;
    esac

    # Provider checks. stderr is left alone so a provider can narrate.
    while IFS= read -r line; do
      [ -n "$line" ] || continue
      rec="$(_doctor_norm "$line")"
      recs="$(jjoin "$recs" "$rec")"
      case "$rec" in *'"status":"fail"'*) ok=0 ;; esac
    done <<EOF
$(provider_slot_doctor "$s" "$d" 2>/dev/null || true)
EOF

    [ "$ok" -eq 1 ] || anybad=1
    objs+=("$(printf '{"slot":%s,"name":%s,"path":%s,"ok":%s,"checks":[%s]}' \
      "$(jstr "$s")" "$(jstr "$(slot_name "$s")")" "$(jstr "$d")" "$(jbool "$ok")" "$recs")")

    if [ "${JSON:-0}" -ne 1 ]; then
      printf '\n=== %s ===\n' "$(slot_name "$s")"
      _doctor_print "$recs"
    fi
  done

  if [ "${JSON:-0}" -eq 1 ]; then
    printf '{"ok":%s,"slots":[%s]}' \
      "$(jbool "$(if [ $anybad -eq 0 ]; then echo 1; else echo 0; fi)")" \
      "$(jjoin "${objs[@]+"${objs[@]}"}")"
  fi
  if [ "$anybad" -ne 0 ]; then
    printf 'doctor found failed checks\n' >&2
    return 8
  fi
  return 0
}

_doctor_rec() { # _doctor_rec <id> <pass|warn|fail|skipped> <detail>
  printf '{"id":%s,"status":%s,"detail":%s}' "$(jstr "$1")" "$(jstr "$2")" "$(jstr "${3-}")"
}

# Accept either "id<TAB>status<TAB>detail" (a provider that emits tabular
# doctor output) or "STATUS id detail" (_contract.sh / worktree.sh).
_doctor_norm() { # _doctor_norm <line>
  local l="$1" id st detail
  case "$l" in
    *"	"*)
      id="${l%%	*}"; l="${l#*	}"
      st="${l%%	*}"
      if [ "$st" = "$l" ]; then detail=""; else detail="${l#*	}"; fi
      ;;
    *)
      st="$(lower "${l%% *}")"; l="${l#* }"
      id="${l%% *}"
      if [ "$id" = "$l" ]; then detail=""; else detail="${l#* }"; fi
      case "$st" in ok) st="pass" ;; esac
      ;;
  esac
  _doctor_rec "$id" "$st" "$detail"
}

_doctor_print() { # _doctor_print <json check array body>
  local id st detail rest="$1"
  # Re-render without jq so the human path keeps jq optional.
  printf '%s\n' "$rest" | sed 's/},{/}\n{/g' | while IFS= read -r one; do
    [ -n "$one" ] || continue
    id="$(printf '%s' "$one"     | sed -n 's/.*"id":"\([^"]*\)".*/\1/p')"
    st="$(printf '%s' "$one"     | sed -n 's/.*"status":"\([^"]*\)".*/\1/p')"
    detail="$(printf '%s' "$one" | sed -n 's/.*"detail":"\(.*\)"}*$/\1/p')"
    case "$st" in
      pass)    printf '  %s %-12s %s\n' "$(c_grn PASS)" "$id" "$detail" ;;
      warn)    printf '  %s %-12s %s\n' "$(c_yel WARN)" "$id" "$detail" ;;
      fail)    printf '  %s %-12s %s\n' "$(c_red FAIL)" "$id" "$detail" ;;
      *)       printf '  %s %-12s %s\n' "$(c_dim SKIP)" "$id" "$detail" ;;
    esac
  done
}

# ------------------------------------------------- lock / unlock / locks JSON
# lock.sh's cmd_lock and cmd_unlock print a narrative. These wrappers add the
# --json form that wsctl:797 refused.
cmd_lock_json() {
  [ $# -ge 1 ] || { printf 'lock needs a slot and a reason\n' >&2; return 2; }
  local slot rc=0
  slot="$(slot_resolve "$1")" || { printf 'unknown slot %s\n' "$1" >&2; return 6; }
  shift
  cmd_lock "$slot" "$@" >&2 || rc=$?
  if [ $rc -ne 0 ]; then
    printf 'could not lock %s\n' "$(slot_name "$slot")" >&2
    [ $rc -eq 9 ] && return 9
    return 4
  fi
  json_slot_obj "$slot"
}

cmd_unlock_json() {
  [ $# -ge 1 ] || { printf 'unlock needs a slot\n' >&2; return 2; }
  local slot rc=0
  slot="$(slot_resolve "$1")" || { printf 'unknown slot %s\n' "$1" >&2; return 6; }
  cmd_unlock "$slot" >&2 || rc=$?
  if [ $rc -ne 0 ]; then
    printf 'could not unlock %s\n' "$(slot_name "$slot")" >&2
    [ $rc -eq 9 ] && return 9
    return 4
  fi
  json_slot_obj "$slot"
}

# ------------------------------------------------------------------ helpers
# Map command arguments to slot ids, or fail with a message on stderr.
_cmd_resolve_targets() {
  local a s out=""
  for a in "$@"; do
    if s="$(slot_resolve "$a")"; then
      out="${out:+$out }$s"
    else
      printf 'unknown slot %s (configured: %s)\n' "$a" "$AGENTWS_SLOTS" >&2
      return 1
    fi
  done
  printf '%s' "$out"
}
