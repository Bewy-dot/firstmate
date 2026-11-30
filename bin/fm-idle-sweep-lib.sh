#!/usr/bin/env bash
# Watcher-owned idle worker cleanup; caller holds the watcher singleton lock.
# Uses the existing semantic idle verdict and guarded teardown, never --force.
# Observation identity includes lifecycle sequence so a busy turn between polls
# resets aging even when its final idle verdict matches the previous poll.

fm_idle_sweep_is_self() {  # <backend> <target> <worktree>
  local backend=$1 target=$2 worktree=$3 own candidate
  [ "$worktree" != "$FM_HOME" ] && [ "$worktree" != "$FM_ROOT" ] || return 0
  [ "$target" != "${FM_SUPERVISOR_TARGET:-}" ] || return 0
  case "$backend" in
    tmux)
      [ -n "${TMUX_PANE:-}" ] || return 1
      own=$(tmux display-message -p -t "$TMUX_PANE" '#{window_id}' 2>/dev/null) || return 0
      candidate=$(tmux display-message -p -t "$target" '#{window_id}' 2>/dev/null) || return 0
      [ -n "$own" ] && [ "$own" = "$candidate" ] ;;
    herdr) [ "$target" = "${HERDR_SESSION:-default}:${HERDR_PANE_ID:-}" ] ;;
    zellij) [ "${target##*:}" = "${ZELLIJ_PANE_ID:-}" ] ;;
    cmux) [ "${target##*:}" = "${CMUX_SURFACE_ID:-}" ] ;;
    orca) [ "$target" = "${ORCA_TERMINAL_ID:-}" ] ;;
    *) return 0 ;;
  esac
}

fm_idle_sweep_pr_clear() {  # <task> <meta>
  local id=$1 meta=$2 pr merged last
  pr=$(fm_meta_get "$meta" pr)
  last=$(last_status_line "$STATE/$id.status")
  if [ -e "$STATE/$id.check.sh" ] || [ -e "$STATE/$id.pr-poll" ] \
    || [ -e "$STATE/$id.pr-poll-registration" ] || [ -n "$pr" ] \
    || [[ "$last" == *'next=merge'* ]]; then
    merged=$(head -n 1 "$STATE/$id.pr-merged" 2>/dev/null || true)
    case "$merged" in https://*) ;; *) return 1 ;; esac
    [ -z "$pr" ] || [ "$pr" = "$merged" ] || return 1
    # A merge marker for a previous PR must not authorize a new report's PR.
    if [[ "$last" == *'next=merge'* ]]; then
      idle_report_merged "$id" "$last" || return 1
    fi
    # A still-armed poll may refer to another PR; let normal poll retirement
    # remove it before cleanup rather than guessing from an older merge marker.
    [ ! -e "$STATE/$id.check.sh" ] && [ ! -e "$STATE/$id.pr-poll" ] \
      && [ ! -e "$STATE/$id.pr-poll-registration" ] || return 1
  fi
}

fm_idle_sweep_tick() {
  [ "${FM_IDLE_SWEEP:-on}" != off ] || return 0
  local now due=0 minutes meta id kind target backend last identity observation
  local since seen marker cooldown out reason detail native pending=
  minutes=${FM_IDLE_SWEEP_MINUTES:-15}
  case "$minutes" in ''|*[!0-9]*) minutes=15 ;; esac
  [ "${#minutes}" -le 6 ] || minutes=15
  minutes=$((10#$minutes))
  [ "$minutes" -gt 0 ] || minutes=15
  now=$(date +%s)
  if [ "$(age_of "$STATE/.last-idle-sweep")" -ge 900 ]; then
    # Persist before attempts, so an actionable exit or restart cannot repeat it.
    touch "$STATE/.last-idle-sweep"
    due=1
  fi
  for meta in "$STATE"/*.meta; do
    [ -f "$meta" ] && [ ! -L "$meta" ] || continue
    id=${meta##*/}; id=${id%.meta}
    case "$id" in ''|*[!A-Za-z0-9._-]*) continue ;; esac
    marker="$STATE/.idle-sweep-$id"
    kind=$(fm_meta_get "$meta" kind)
    case "$kind" in ship|scout) ;; *) continue ;; esac
    last=$(last_status_line "$STATE/$id.status")
    case "$last" in
      done:*) ;;
      *)
        if [ "$kind" != scout ] || [ ! -f "${FM_DATA_OVERRIDE:-$FM_HOME/data}/$id/report.md" ]; then
          rm -f "$marker"
          continue
        fi ;;
    esac
    if ! fm_backend_validate_task_endpoint "$meta" "$id" >/dev/null 2>&1; then
      rm -f "$marker"; continue
    fi
    backend=$FM_BACKEND_VALIDATED_BACKEND
    target=$FM_BACKEND_VALIDATED_TARGET
    if fm_idle_sweep_is_self "$backend" "$target" "$(fm_meta_get "$meta" worktree)" \
      || ! fm_idle_sweep_pr_clear "$id" "$meta" \
      || ! fm_backend_target_exists "$backend" "$target" "fm-$id" 2>/dev/null; then
      rm -f "$marker"; continue
    fi
    native=$(fm_backend_busy_state "$backend" "$target" 2>/dev/null || true)
    observation=$(fm_busy_classify_meta "$meta" "$id" "$STATE")
    if [ "$native" = busy ] || [ "${observation%% *}" != idle ] || crew_is_provably_working "$id"; then
      rm -f "$marker"; continue
    fi
    identity=$( { cat "$meta"; printf '%s\n' "$last"; cat "$STATE/$id.busy-state" 2>/dev/null; } | hash_pane)
    seen=$(sed -n '2p' "$marker" 2>/dev/null || true)
    if [ "$seen" != "$identity" ]; then
      printf '%s\n%s\n' "$now" "$identity" > "$marker"
      continue
    fi
    since=$(head -n 1 "$marker" 2>/dev/null || true)
    case "$since" in ''|*[!0-9]*) rm -f "$marker"; continue ;; esac
    [ "$due" -eq 1 ] && [ "$((now - since))" -ge "$((minutes * 60))" ] || continue
    cooldown="$STATE/.idle-sweep-refused-$id"
    [ "$(age_of "$cooldown")" -ge 86400 ] || continue
    # Recheck immediately before handing authority to teardown. Unknown fails closed.
    observation=$(fm_busy_classify_meta "$meta" "$id" "$STATE")
    [ "${observation%% *}" = idle ] || { rm -f "$marker"; continue; }
    if out=$(FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" FM_TEARDOWN_IDLE_ONLY=1 \
      FM_TEARDOWN_IDLE_RECORD="$(cat "$STATE/$id.busy-state" 2>/dev/null || true)" \
      "$SCRIPT_DIR/fm-teardown.sh" "$id" 2>&1); then
      triage_log "idle worker cleaned up: $id"
      rm -f "$marker" "$cooldown"
    else
      detail=$(printf '%s\n' "$out" | grep -m 1 -E 'REFUSED:|error:' || true)
      [ -n "$detail" ] || detail=$out
      out=$(printf '%s' "$detail" | tr '\t\r\n' '   ' | cut -c1-1500)
      reason="check: idle worker teardown refused: $id - finish it or save it to a branch; $out"
      fm_wake_append check "idle-worker-$id" "$reason" || return 1
      touch "$cooldown"
      pending="${pending}${pending:+; }$reason"
    fi
  done
  [ -z "$pending" ] || wake "$pending"
  return 0
}
