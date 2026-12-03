# session.sh - agentws sessions: where one agent session's artifacts live.
#
# A session is created the first time an agent session checks out a slot
# (claim or lock) and owns everything that work writes down: the resume point,
# decisions, reports, logs, and the checkpoint of every slot it holds. It lives
# beside the farm the agent runs in, never inside a slot checkout:
#
#   <root>/.agentws/sessions/<id>/        id = YYYYMMDD-<slug>, never renamed
#     meta                                KEY=VALUE, core-written (fields below)
#     checkpoints/<slot>.checkpoint       per-slot checkpoints (lib/checkpoint.sh)
#     SESSION.md DECISIONS.md reports/ logs/ scratch/ private/   agent-written
#   <root>/.agentws/sessions/<id>.tar.gz  a session nobody used for
#                                         session_compress_days, until
#                                         session_remove_days removes it
#
# Advisory data, like checkpoints: no lock, claim, or staleness decision reads
# a session. A session is bound to a lock by its session= line.

SESSION_META_FIELDS="id owner title harness created updated status summary slots"
SESSION_HARNESS_KEEP=20

sessions_dir() { printf '%s' "${AGENTWS_SESSIONS_DIR:-$AGENTWS_ROOT/.agentws/sessions}"; }
session_dir() { printf '%s/%s' "$(sessions_dir)" "$1"; }

session_valid_id() { # ids are directory names we create: no dots first, no slashes
  case "$1" in ''|.*|*[!A-Za-z0-9._-]*) return 1 ;; esac
  return 0
}

session_exists() { # session_exists <id>: a real directory with a meta file
  local d
  session_valid_id "$1" || return 1
  d="$(session_dir "$1")"
  [ -d "$d" ] && [ ! -L "$d" ] && _cp_regular "$d/meta"
}

session_meta() { _cp_read "$(session_dir "$1")/meta" "$2"; } # session_meta <id> <key>

# The harness session id of the calling agent: Claude Code exports
# CLAUDE_CODE_SESSION_ID to Bash commands, hooks, and MCP servers. Other
# harnesses can set AGENTWS_HARNESS_SESSION. Only id-safe characters count.
session_harness_id() {
  local h="${AGENTWS_HARNESS_SESSION:-${CLAUDE_CODE_SESSION_ID:-}}"
  case "$h" in ''|*[!A-Za-z0-9._-]*) return 1 ;; esac
  printf '%s' "$h"
}

session_slug() { # session_slug <text> -> lowercase a-z0-9 words joined by -, at most 40 chars
  printf '%s' "$1" | tr '[:upper:]' '[:lower:]' \
    | sed -e 's/[^a-z0-9]\{1,\}/-/g' -e 's/^-*//' | cut -c1-40 | sed 's/-*$//'
}

# Merged meta record on stdout: the stored fields, overridden by key=value args.
_session_record() { # _session_record <id> [key=value...]
  local id="$1" f k v kv
  shift
  f="$(session_dir "$id")/meta"
  for k in $SESSION_META_FIELDS; do
    v="$(_cp_read "$f" "$k")"
    for kv in "$@"; do
      [ "${kv%%=*}" = "$k" ] && v="${kv#*=}"
    done
    printf '%s=%s\n' "$k" "$(lock_sanitize "$v")"
  done
}

# Read-modify-write of meta under a short mkdir mutex, so two claims of one
# session do not drop each other's slot. Advisory: after ~5s it writes anyway.
session_meta_set() { # session_meta_set <id> key=value...
  local id="$1" m i=0 rc=0
  shift
  m="$(session_dir "$id")/.meta.mutex"
  while ! mkdir "$m" 2>/dev/null; do
    i=$((i + 1))
    [ "$i" -lt 50 ] || break
    sleep 0.1
  done
  _cp_install "$(session_dir "$id")/meta" _session_record "$id" "$@" || rc=1
  rmdir "$m" 2>/dev/null || true
  return "$rc"
}

_session_add_word() { # _session_add_word <list> <word> [keep]: list plus word, deduped, last <keep>
  local out="" w
  for w in $1; do [ "$w" = "$2" ] || out="${out:+$out }$w"; done
  out="${out:+$out }$2"
  if [ -n "${3:-}" ]; then
    # shellcheck disable=SC2086
    out="$(printf '%s\n' $out | tail -n "$3" | tr '\n' ' ' | sed 's/ $//')"
  fi
  printf '%s' "$out"
}

# Record a use of the session: now active, updated now, the calling harness
# session and, if given, the slot it took.
session_touch() { # session_touch <id> [slot]
  local id="$1" slot="${2:-}" h harness slots
  harness="$(session_meta "$id" harness)"
  if h="$(session_harness_id)"; then harness="$(_session_add_word "$harness" "$h" "$SESSION_HARNESS_KEEP")"; fi
  slots="$(session_meta "$id" slots)"
  [ -z "$slot" ] || slots="$(_session_add_word "$slots" "$slot")"
  session_meta_set "$id" status=active "updated=$(date +%s)" "harness=$harness" "slots=$slots"
}

_sessions_mkdir() {
  local d
  d="$(sessions_dir)"
  [ -d "$d" ] && return 0
  mkdir -p "$d" && chmod 700 "$d"
}

# Create a session and print its id. The directory is taken with mkdir, so two
# creators racing for one id get two ids.
session_create() { # session_create <title>
  local base slug id n=1 now
  slug="$(session_slug "$(_session_name_source "$1")")"
  [ -n "$slug" ] || slug=session
  base="$(date +%Y%m%d)-$slug"
  _sessions_mkdir || return 1
  id="$base"
  until mkdir "$(session_dir "$id")" 2>/dev/null; do
    n=$((n + 1))
    [ "$n" -le 99 ] || return 1
    id="$base-$n"
  done
  mkdir "$(session_dir "$id")/checkpoints" || return 1
  now="$(date +%s)"
  session_meta_set "$id" "id=$id" "owner=$OWNER" "title=$1" "created=$now" "updated=$now" status=active || return 1
  printf '%s' "$id"
}

# The task part of an explicit owner names a session best (claude:fix-parser ->
# fix-parser). A default owner (user@host:pid) says nothing; use the reason.
_session_name_source() { # _session_name_source <reason>
  if [ "${OWNER_EXPLICIT:-0}" -eq 1 ] && [ -n "${OWNER#*:}" ]; then
    printf '%s' "${OWNER##*:}"
  else
    printf '%s' "$1"
  fi
}

_session_ids_by_recency() { # every session id, most recently updated first
  local m id
  for m in "$(sessions_dir)"/*/meta; do
    [ -f "$m" ] || continue
    id="${m%/meta}"; id="${id##*/}"
    session_exists "$id" || continue
    printf '%s %s\n' "$(session_meta "$id" updated)" "$id"
  done | sort -rn | sed 's/^[^ ]* //'
}

# The most recently updated session whose harness list has <id>: one grep
# over every meta file, then the recency of the matches only.
_session_by_harness() { # _session_by_harness <harness-id>
  local re m id best="" best_up=-1 up
  re="^harness=(.* )?$(printf '%s' "$1" | sed 's/\./\\./g')( .*)?\$"
  for m in $(grep -lE "$re" "$(sessions_dir)"/*/meta 2>/dev/null); do
    id="${m%/meta}"; id="${id##*/}"
    session_exists "$id" || continue
    up="$(session_meta "$id" updated)"
    case "$up" in ''|*[!0-9]*) up=0 ;; esac
    [ "$up" -gt "$best_up" ] || continue
    best="$id"; best_up="$up"
  done
  [ -n "$best" ] || return 1
  printf '%s' "$best"
}

# The session the caller is already bound to, without creating one:
#   1. AGENTWS_SESSION, when it names a session
#   2. the session that recorded this harness session id (resume keeps the id)
#   3. the session of the locked slot holding the current directory (a worker)
session_resolve() {
  local id h s
  id="${AGENTWS_SESSION:-}"
  if [ -n "$id" ] && session_exists "$id"; then printf '%s' "$id"; return 0; fi
  if h="$(session_harness_id)" && id="$(_session_by_harness "$h")"; then
    printf '%s' "$id"; return 0
  fi
  if s="$(slot_from_dir "$(pwd -P)" 2>/dev/null)"; then
    id="$(lock_read "$s" session 2>/dev/null || true)"
    if [ -n "$id" ] && session_exists "$id"; then printf '%s' "$id"; return 0; fi
  fi
  return 1
}

# The session a new lock belongs to: the bound one, else the latest active
# session of the same explicit owner, else a new one. Prints "new <id>" or
# "old <id>".
session_for_lock() { # session_for_lock <reason>
  local id
  if id="$(session_resolve)"; then printf 'old %s' "$id"; return 0; fi
  if [ "${OWNER_EXPLICIT:-0}" -eq 1 ]; then
    for id in $(_session_ids_by_recency); do
      [ "$(session_meta "$id" status)" = active ] || continue
      [ "$(session_meta "$id" owner)" = "$OWNER" ] || continue
      printf 'old %s' "$id"; return 0
    done
  fi
  id="$(session_create "$1")" || return 1
  printf 'new %s' "$id"
}

# A session created for a lock that was then lost holds nothing but its meta.
session_discard_new() { # session_discard_new <id>
  local d
  session_exists "$1" || return 0
  d="$(session_dir "$1")"
  rm -f "$d/meta"
  rmdir "$d/checkpoints" "$d" 2>/dev/null || true
}

session_slots_held() { # session_slots_held <id> -> slots whose lock names this session
  local s out=""
  for s in $AGENTWS_SLOTS; do
    [ "$(lock_read "$s" session 2>/dev/null || true)" = "$1" ] && out="${out:+$out }$s"
  done
  printf '%s' "$out"
}

session_rules() { # session_rules <dir>: the artifact rules, as the agent sees them
  printf 'Session artifacts go in %s:\n' "$1"
  printf '  SESSION.md (resume point: current state only), DECISIONS.md, reports/,\n'
  printf '  logs/ and scratch/ (bulk, pruned), private/ (PII and data exports).\n'
  printf '  Never write artifacts in a slot checkout or the farm root. Unused sessions\n'
  printf '  are compressed after %s days and removed after %s (0 = never).\n' \
    "$AGENTWS_SESSION_COMPRESS_DAYS" "$AGENTWS_SESSION_REMOVE_DAYS"
}

session_env_lines() { # session_env_lines <id>
  printf 'export AGENTWS_SESSION=%s\n' "$(sq "$1")"
  printf 'export AGENTWS_SESSION_DIR=%s\n' "$(sq "$(session_dir "$1")")"
}

json_session_obj() { # json_session_obj <id> -> object or null
  local id="$1" up
  session_exists "$id" || { printf 'null'; return 0; }
  up="$(session_meta "$id" updated)"
  case "$up" in ''|*[!0-9]*) up="" ;; esac
  printf '{"id":%s,"dir":%s,"status":%s,"owner":%s,"title":%s,"summary":%s,"created":%s,"updated":%s,"slots":[%s],"held":[%s]}' \
    "$(jstr "$id")" "$(jstr "$(session_dir "$id")")" "$(jstr "$(session_meta "$id" status)")" \
    "$(jstr "$(session_meta "$id" owner)")" "$(jstr "$(session_meta "$id" title)")" \
    "$(jstr "$(session_meta "$id" summary)")" \
    "$(jnum "$(session_meta "$id" created)")" "$(if [ -n "$up" ]; then jnum "$up"; else printf 'null'; fi)" \
    "$(_jstr_words "$(session_meta "$id" slots)")" "$(_jstr_words "$(session_slots_held "$id")")"
}

_jstr_words() { # _jstr_words <space-separated words> -> "a","b"
  local w out=""
  for w in $1; do out="${out:+$out,}$(jstr "$w")"; done
  printf '%s' "$out"
}

# ------------------------------------------------------------- retention
# Compress every session not used for session_compress_days (no file changed),
# remove an archive session_remove_days after that last use. A session named by
# any lock, live or stale, is never touched. Prints one line per action.
session_prune() {
  local dir c="$AGENTWS_SESSION_COMPRESS_DAYS" r="$AGENTWS_SESSION_REMOVE_DAYS"
  local m id d held="" s a tmp n=0
  dir="$(sessions_dir)"
  [ -d "$dir" ] || return 0
  for s in $AGENTWS_SLOTS; do
    held="$held $(lock_read "$s" session 2>/dev/null || true)"
  done
  held="$held "

  if [ "$c" -gt 0 ]; then
    for m in "$dir"/*/meta; do
      [ -f "$m" ] || continue
      d="${m%/meta}"; id="${d##*/}"
      session_exists "$id" || continue
      case "$held" in *" $id "*) continue ;; esac
      [ -z "$(find "$d" -mtime -"$c" -print 2>/dev/null | head -1)" ] || continue
      if [ "${DRY:-0}" -eq 1 ]; then
        printf '  [dry-run] would compress session %s (unused %s+ days)\n' "$id" "$c"; continue
      fi
      tmp="$dir/.$id.tar.gz.tmp"
      if tar -czf "$tmp" -C "$dir" "$id" 2>/dev/null && tar -tzf "$tmp" >/dev/null 2>&1 \
         && mv -f "$tmp" "$dir/$id.tar.gz"; then
        rm -rf "${dir:?}/$id"
        printf 'compressed session %s (unused %s+ days)\n' "$id" "$c"
        n=$((n + 1))
      else
        rm -f "$tmp"
        printf 'could not compress session %s; left as is\n' "$id" >&2
      fi
    done
  fi

  # The archive's mtime is when it was compressed, at least c days after the
  # last use, so r - c more days puts removal at or after r days unused.
  if [ "$r" -gt 0 ]; then
    for a in "$dir"/*.tar.gz; do
      if [ ! -f "$a" ] || [ -L "$a" ]; then continue; fi
      id="${a##*/}"; id="${id%.tar.gz}"
      session_valid_id "$id" || continue
      case "$held" in *" $id "*) continue ;; esac
      [ -n "$(find "$a" -mtime +"$((r - c))" -print 2>/dev/null)" ] || continue
      if [ "${DRY:-0}" -eq 1 ]; then
        printf '  [dry-run] would remove archived session %s (unused %s+ days)\n' "$id" "$r"; continue
      fi
      rm -f "$a" && printf 'removed archived session %s (unused %s+ days)\n' "$id" "$r"
      n=$((n + 1))
    done
  fi
  return 0
}

# Unpack an archived session so it can be used again.
session_restore() { # session_restore <id>
  local dir a
  dir="$(sessions_dir)"; a="$dir/$1.tar.gz"
  session_exists "$1" && return 0
  [ -f "$a" ] && [ ! -L "$a" ] || return 1
  [ ! -e "$dir/$1" ] || return 1
  tar -xzf "$a" -C "$dir" "$1" && session_exists "$1" && rm -f "$a"
}

# --------------------------------------------------------------- command
cmd_session() {
  local action="${1:-show}" id
  [ $# -eq 0 ] || shift
  case "$action" in
    show|path|env|close|resume) ;;
    list)  _session_list "$@"; return ;;
    prune) [ $# -eq 0 ] || { printf 'session prune takes no arguments\n' >&2; return 2; }
           _session_prune_cmd; return ;;
    *) printf 'session needs show, list, path, env, resume, close, or prune\n' >&2; return 2 ;;
  esac
  [ $# -le 1 ] || { printf 'session %s takes at most one session id\n' "$action" >&2; return 2; }
  if [ "${SESSION_SUMMARY_SET:-0}" -eq 1 ] && [ "$action" != close ]; then
    printf -- '--summary applies only to session close\n' >&2; return 2
  fi

  if [ -n "${1-}" ]; then
    id="$1"
    session_valid_id "$id" || { printf 'not a session id: %s\n' "$id" >&2; return 6; }
    if [ "$action" = resume ] && ! session_exists "$id"; then
      session_restore "$id" || { printf 'no session %s in %s\n' "$id" "$(sessions_dir)" >&2; return 6; }
    fi
    session_exists "$id" || { printf 'no session %s in %s\n' "$id" "$(sessions_dir)" >&2; return 6; }
  else
    [ "$action" != resume ] || { printf 'session resume needs a session id (agentws session list)\n' >&2; return 2; }
    id="$(session_resolve)" || {
      printf 'no agentws session is bound here. One is created when you claim a slot;\n' >&2
      printf 'to continue an earlier one: agentws session list, then agentws session resume <id>\n' >&2
      return 6
    }
  fi

  case "$action" in
    close)
      if [ "${DRY:-0}" -eq 1 ]; then :
      elif [ "${SESSION_SUMMARY_SET:-0}" -eq 1 ]; then
        session_meta_set "$id" status=closed "updated=$(date +%s)" "summary=$SESSION_SUMMARY" || return 1
      else
        session_meta_set "$id" status=closed "updated=$(date +%s)" || return 1
      fi ;;
    resume) [ "${DRY:-0}" -eq 1 ] || session_touch "$id" || return 1 ;;
  esac

  if [ "${JSON:-0}" -eq 1 ]; then
    printf '%s' "$(json_session_obj "$id")"
    return 0
  fi
  case "$action" in
    path)  printf '%s\n' "$(session_dir "$id")" ;;
    env)   session_env_lines "$id" ;;
    close) printf '%s closed session %s\n' "$(c_grn OK)" "$id" ;;
    resume)
      printf '%s resumed session %s\n' "$(c_grn OK)" "$id"
      _session_print "$id"
      printf 'Read first: SESSION.md, then DECISIONS.md and checkpoints/, then verify real state.\n' ;;
    show)  _session_print "$id" ;;
  esac
  return 0
}

_session_print() { # _session_print <id>
  local id="$1" d f held
  d="$(session_dir "$id")"
  held="$(session_slots_held "$id")"
  printf 'session %s (%s), owner %s\n' "$id" "$(session_meta "$id" status)" "$(session_meta "$id" owner)"
  printf '  title:   %s\n' "$(session_meta "$id" title)"
  [ -z "$(session_meta "$id" summary)" ] || printf '  summary: %s\n' "$(session_meta "$id" summary)"
  printf '  dir:     %s\n' "$d"
  printf '  slots:   %s%s\n' "${held:-none held}" \
    "$(if [ -n "$(session_meta "$id" slots)" ]; then printf ' (used: %s)' "$(session_meta "$id" slots)"; fi)"
  for f in "$d"/*; do
    [ -e "$f" ] || continue
    printf '  %s%s\n' "${f##*/}" "$(if [ -d "$f" ]; then printf '/'; fi)"
  done
}

_session_list() {
  local all=0 id rows=() up age a
  case "${1:-}" in --all) all=1; shift ;; esac
  [ $# -eq 0 ] || { printf 'session list takes only --all\n' >&2; return 2; }
  for id in $(_session_ids_by_recency); do
    if [ "$all" -eq 0 ] && [ "$(session_meta "$id" status)" = closed ]; then continue; fi
    rows+=("$id")
  done
  if [ "${JSON:-0}" -eq 1 ]; then
    local objs=() arch=()
    for id in "${rows[@]+"${rows[@]}"}"; do objs+=("$(json_session_obj "$id")"); done
    if [ "$all" -eq 1 ]; then
      for a in "$(sessions_dir)"/*.tar.gz; do [ -f "$a" ] && arch+=("$(jstr "$(basename "$a" .tar.gz)")"); done
    fi
    printf '{"sessions_dir":%s,"sessions":[%s],"archived":[%s]}' "$(jstr "$(sessions_dir)")" \
      "$(jjoin "${objs[@]+"${objs[@]}"}")" "$(jjoin "${arch[@]+"${arch[@]}"}")"
    return 0
  fi
  if [ "${#rows[@]}" -eq 0 ]; then
    printf 'no %ssessions in %s\n' "$(if [ "$all" -eq 0 ]; then printf 'open '; fi)" "$(sessions_dir)"
  fi
  for id in "${rows[@]+"${rows[@]}"}"; do
    up="$(session_meta "$id" updated)"
    age=""; case "$up" in ''|*[!0-9]*) ;; *) age="$(_cp_age "$(( $(date +%s) - up ))")" ;; esac
    printf '%-40s %-7s %5s  %s\n' "$id" "$(session_meta "$id" status)" "$age" "$(session_meta "$id" title)"
  done
  if [ "$all" -eq 1 ]; then
    for a in "$(sessions_dir)"/*.tar.gz; do
      [ -f "$a" ] && printf '%-40s archived (agentws session resume %s)\n' "$(basename "$a" .tar.gz)" "$(basename "$a" .tar.gz)"
    done
  fi
  return 0
}

_session_prune_cmd() {
  local out
  out="$(session_prune)"
  if [ "${JSON:-0}" -eq 1 ]; then
    local lines=() l
    while IFS= read -r l; do [ -z "$l" ] || lines+=("$(jstr "$l")"); done <<EOF2
$out
EOF2
    printf '{"actions":[%s]}' "$(jjoin "${lines[@]+"${lines[@]}"}")"
    return 0
  fi
  if [ -n "$out" ]; then printf '%s\n' "$out"; else printf 'nothing to prune in %s\n' "$(sessions_dir)"; fi
}

# Session-start context for a session that is not inside a locked slot: the
# bound session, or the open sessions an agent could resume.
session_context() {
  local id n=0
  if id="$(session_resolve)"; then
    printf 'agentws session %s (%s): %s\n' "$id" "$(session_meta "$id" status)" "$(session_meta "$id" title)"
    session_rules "$(session_dir "$id")"
    printf 'On resume read SESSION.md, then DECISIONS.md and checkpoints/, then verify real state.\n'
    return 0
  fi
  printf 'agentws sessions: one is created when you claim a slot; it holds every artifact of the work\n'
  printf '(SESSION.md, DECISIONS.md, reports/, logs/, checkpoints/) in %s/<id>/.\n' "$(sessions_dir)"
  printf 'Never write artifacts in a slot checkout or the farm root.\n'
  for id in $(_session_ids_by_recency); do
    [ "$(session_meta "$id" status)" = active ] || continue
    [ "$n" -eq 0 ] && printf 'Open sessions (continue one with: agentws session resume <id>):\n'
    printf '  %s  %s\n' "$id" "$(session_meta "$id" title)"
    n=$((n + 1))
    [ "$n" -lt 5 ] || break
  done
  return 0
}
