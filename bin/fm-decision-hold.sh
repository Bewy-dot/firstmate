#!/usr/bin/env bash
# fm-decision-hold.sh - deterministic mechanics for durable captain decisions.
#
# The semantic policy is owned once by
# .agents/skills/decision-hold-lifecycle/SKILL.md. This script never reads report,
# visual-review, chat, or terminal prose to guess whether a decision exists.
# The invoking agent inventories unresolved decisions, assigns stable keys, and
# routes dependent work. This script supplies deterministic identities, creates
# and verifies structured tasks-axi captain holds, records completion attestation
# in the originating task's metadata, and closes a hold only after a durable
# decision record has been linked to existing dependent work.
#
# A hold identity is <origin-id>-decision-<decision-key>. Origin ids and decision
# keys must already be privacy-safe slugs. Repeating `hold` with the same identity
# is idempotent. A different decision key creates a different backlog identity.
# All backlog mutations run in the active FM_HOME, which keeps main-home and
# secondmate-home ownership aligned with the work that discovered the decision.
#
# Usage:
#   fm-decision-hold.sh id <origin-id> <decision-key>
#   fm-decision-hold.sh hold <origin-id> <decision-key> \
#     --title <title> --reason <reason> [--repo <repo>]
#   fm-decision-hold.sh ask <hold-id>... [--question <one-line-question>]
#   fm-decision-hold.sh complete <origin-id> (--none | <decision-key>...)
#   fm-decision-hold.sh verify <origin-id>
#   fm-decision-hold.sh resolve <origin-id> <decision-key> \
#     --decision-file <path> --routed-to <task-id> [--routed-to <task-id>...]
#
# `ask` verifies every named active captain hold before recording presentation
# state in data/decision-asked.json: {"<hold-id>": {"asked_at": "UTC ISO time",
# "question": "optional one-line question"}}. Retries preserve the first asked_at
# and only change the question when --question is supplied. Ask and resolve
# serialize on data/.decision-asked.lock; resolve clears the marker only after
# successful closure (including a verified exact retry). No origin meta is needed.
#
# `complete` is the shared investigation and visual-review completion gate.
# `--none` is an explicit semantic attestation that the just-reviewed surface has
# no unresolved captain decision. Later review passes may add keys; a live task's
# metadata inventory is unioned idempotently. A post-teardown visual review can
# complete against the surviving report and holds without recreating task state.
# `verify` is read-only and is called by scout teardown so teardown cannot erase a
# source before this gate has succeeded.
# Resolved holds remain valid after Done retention moves them into the configured
# markdown archive: completion, verification, exact `resolve` retries, and the
# `hold` refusal to reuse a resolved identity all read it. The archive is read
# only after the active backlog proves the identity absent; missing, unchecked,
# duplicate, or misplaced archive records refuse with a specific diagnostic.
#
# `resolve` requires every --routed-to task to exist and to be blocked by the hold.
# It writes the captain decision and routed identities into the hold body, clears
# those dependency edges, and only then marks the hold Done. A failure before the
# final step leaves the captain hold open.
set -eu

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"

# shellcheck source=bin/fm-classify-lib.sh
# shellcheck disable=SC1091
. "$SCRIPT_DIR/fm-classify-lib.sh"
# shellcheck source=bin/fm-tasks-axi-lib.sh
# shellcheck disable=SC1091
. "$SCRIPT_DIR/fm-tasks-axi-lib.sh"

usage() {
  awk '
    NR == 1 { next }
    /^#/ { sub(/^# ?/, ""); print; next }
    { exit }
  ' "$0"
}

fail() {
  printf 'fm-decision-hold: %s\n' "$*" >&2
  exit 1
}

validate_slug() {  # <label> <value>
  local label=$1 value=$2
  case "$value" in
    ''|*[!A-Za-z0-9._-]*) fail "$label must be a non-empty privacy-safe slug: $value" ;;
  esac
}

validate_one_line() {  # <label> <value>
  local label=$1 value=$2
  [ -n "$value" ] || fail "$label must not be empty"
  case "$value" in
    *$'\n'*|*$'\r'*) fail "$label must be one line" ;;
  esac
}

sha256_text() {  # <text>
  if command -v shasum >/dev/null 2>&1; then
    printf '%s' "$1" | shasum -a 256 | awk '{print $1}'
  elif command -v sha256sum >/dev/null 2>&1; then
    printf '%s' "$1" | sha256sum | awk '{print $1}'
  else
    fail "shasum or sha256sum is required"
  fi
}

hold_id() {  # <origin-id> <decision-key>
  validate_slug origin-id "$1"
  validate_slug decision-key "$2"
  printf '%s-decision-%s\n' "$1" "$2"
}

tasks_axi() {
  (cd "$FM_HOME" && tasks-axi "$@")
}

require_tasks_axi() {
  fm_tasks_axi_compatible || fail "compatible tasks-axi is required"
  tasks-axi hold --help 2>&1 | grep -F -- '--kind captain' >/dev/null \
    || fail "tasks-axi does not expose the captain-hold contract"
}

task_show() {  # <id>
  tasks_axi show "$1" --full 2>/dev/null
}

# Hold lookup shared by hold, resolve, complete, and verify. Active identities
# always win, even when their state is not durably resolved. The configured done
# archive is consulted only after tasks-axi proves the identity NOT_FOUND in the
# active backlog, so an unreadable backlog or invalid config can never be
# bypassed by older history. Sets HOLD_SHOW and HOLD_SOURCE (active|archive) on
# success; otherwise sets HOLD_ERROR and returns 3 when absent everywhere or 1
# for any other failure.
hold_lookup() {  # <id>
  local id=$1 output rc=0 detail
  HOLD_SHOW='' HOLD_SOURCE='' HOLD_ERROR=''
  output=$(tasks_axi show "$id" --full 2>/dev/null) || rc=$?
  if [ "$rc" -eq 0 ]; then
    HOLD_SHOW=$output HOLD_SOURCE=active
    return 0
  fi
  if [ "$rc" -ne 1 ] || ! printf '%s\n' "$output" | grep -qx 'code: NOT_FOUND'; then
    detail=$(printf '%s\n' "$output" | sed -n 's/^error: //p' | head -1)
    HOLD_ERROR="active backlog lookup for $id failed (tasks-axi exit $rc)${detail:+: $detail}; archived history is not consulted until the active backlog is readable"
    return 1
  fi
  archived_hold_lookup "$id"
}

# tasks-axi show only reads the active file, and prune writes dated Archived
# blocks rather than Done sections. Normalize one checked archive record into a
# temporary Done section for the same tasks-axi parser; never mutate history.
# The archive path follows tasks-axi's own resolution of TASKS_AXI_FILE and the
# project and user [markdown] path/archive keys, using its minimal config grammar.
archived_hold_lookup() {  # <id>
  local id=$1 scratch output rc=0 archive
  scratch=$(mktemp -d "${TMPDIR:-/tmp}/fm-decision-archive.XXXXXX") \
    || { HOLD_ERROR="could not create a temporary archive snapshot for $id"; return 1; }
  python3 - "$FM_HOME" "$id" "$scratch/snapshot.md" > "$scratch/lookup.out" 2>&1 <<'PYARCHIVE' || rc=$?
import os, re, sys

home, identity, snapshot = sys.argv[1:4]


class ConfigError(Exception):
    pass


def strip_comment(raw):
    quote = None
    for index, char in enumerate(raw):
        if quote:
            if char == quote:
                quote = None
            continue
        if char in '"\'':
            quote = char
            continue
        if char == '#':
            return raw[:index]
    return raw


def parse_config(path):
    try:
        with open(path, encoding='utf-8') as handle:
            source = handle.read()
    except FileNotFoundError:
        return {}
    config = {}
    table = 'root'
    for raw in source.split('\n'):
        line = strip_comment(raw).strip()
        if not line:
            continue
        section = re.fullmatch(r'\[([^\]]+)\]', line)
        if section:
            table = 'markdown' if section.group(1).strip() == 'markdown' else 'unsupported'
            continue
        if table == 'unsupported':
            continue
        pair = re.fullmatch(r'([A-Za-z0-9_]+)\s*=\s*(.*)', line)
        if not pair:
            raise ConfigError('%s has an invalid config line: %s' % (path, raw.strip()))
        key, value = pair.group(1), pair.group(2).strip()
        if table != 'markdown' or key not in ('path', 'archive'):
            continue
        if len(value) < 2 or value[0] not in '"\'' or value[-1] != value[0]:
            raise ConfigError('%s: markdown.%s must be a quoted string' % (path, key))
        config[key] = value[1:-1]
    return config


def configured(value, source):
    if value is not None and value.strip() == '':
        raise ConfigError('%s must not be empty' % source)
    return value


def absolute(path):
    return os.path.normpath(os.path.join(home, path))


def resolve_archive():
    user = parse_config(os.path.join(os.path.expanduser('~'), '.tasks-axi', 'config.toml'))
    project = parse_config(os.path.join(home, '.tasks.toml'))
    backlog = configured(os.environ.get('TASKS_AXI_FILE'), 'TASKS_AXI_FILE')
    if backlog is None:
        backlog = configured(project['path'] if 'path' in project else user.get('path'), 'markdown.path')
    if not backlog:
        backlog = 'backlog.md'
        for candidate in ('backlog.md', 'data/backlog.md'):
            if os.path.exists(absolute(candidate)):
                backlog = candidate
                break
    archive = configured(project['archive'] if 'archive' in project else user.get('archive'), 'markdown.archive')
    if archive:
        return absolute(archive)
    return os.path.join(os.path.dirname(absolute(backlog)), 'done-archive.md')


try:
    archive = resolve_archive()
except (ConfigError, OSError, UnicodeError) as error:
    print('cannot resolve the done archive for captain decision %s: %s' % (identity, error))
    sys.exit(2)

try:
    with open(archive, encoding='utf-8') as handle:
        lines = handle.read().split('\n')
except FileNotFoundError:
    print('captain decision %s is absent from the active backlog and the resolved archive %s' % (identity, archive))
    sys.exit(3)
except (OSError, UnicodeError) as error:
    print('cannot read the resolved archive %s for captain decision %s: %s' % (archive, identity, error))
    sys.exit(4)

records, problems = [], []
resolved_section = False
current = None
for number, raw in enumerate(lines, 1):
    line = raw[:-1] if raw.endswith('\r') else raw
    if re.match(r'##\s', line):
        resolved_section = bool(re.match(r'##\s+(?:Done\b|Archived\s+\d{4}-\d{2}-\d{2}\b)', line, re.I))
        current = None
        continue
    if re.match(r'- (?:\[[^\]]*\]|\*\*)', line):
        current = None
        bullet = re.match(r'- (\[[^\]]*\] |\*\*)' + re.escape(identity) + r'(?:\*\*)?(?: |$)', line)
        if not bullet:
            continue
        if bullet.group(1) != '[x] ':
            problems.append('line %d is not a checked Done record' % number)
        elif not resolved_section:
            problems.append('line %d is outside a Done or Archived section' % number)
        else:
            current = [line]
            records.append((number, current))
        continue
    if current is not None:
        current.append(line)

if len(records) > 1:
    problems.append('ambiguous: %d checked records at lines %s' % (
        len(records), ', '.join(str(number) for number, _ in records)))
if problems:
    print('captain decision %s has invalid archived history in %s: %s; repair the archive by hand rather than reusing this identity' % (
        identity, archive, '; '.join(problems)))
    sys.exit(4)
if not records:
    print('captain decision %s is absent from the active backlog and the resolved archive %s' % (identity, archive))
    sys.exit(3)
with open(snapshot, 'w', encoding='utf-8') as handle:
    handle.write('## Done\n' + '\n'.join(records[0][1]) + '\n')
print(archive)
PYARCHIVE
  output=$(cat "$scratch/lookup.out")
  if [ "$rc" -ne 0 ]; then
    rm -rf "$scratch"
    case "$rc" in
      2|3|4) HOLD_ERROR=$output ;;
      *) HOLD_ERROR="archive lookup for captain decision $id failed (exit $rc): $(printf '%s\n' "$output" | tail -1)" ;;
    esac
    [ "$rc" -eq 3 ] && return 3
    return 1
  fi
  archive=$output
  rc=0
  output=$(tasks_axi show "$id" --full --backend markdown --file "$scratch/snapshot.md" 2>/dev/null) || rc=$?
  rm -rf "$scratch"
  if [ "$rc" -ne 0 ]; then
    HOLD_ERROR="captain decision $id has an archived record in $archive that tasks-axi cannot parse: $(printf '%s\n' "$output" | sed -n 's/^error: //p' | head -1)"
    return 1
  fi
  HOLD_SHOW=$output HOLD_SOURCE=archive
}

show_field() {  # <show-output> <field>
  local output=$1 field=$2
  printf '%s\n' "$output" | sed -n "s/^  $field: //p" | head -1
}

origin_exists_here() {  # <origin-id>
  [ -f "$STATE/$1.meta" ] && return 0
  [ -f "$DATA/$1/report.md" ] && return 0
  task_show "$1" >/dev/null 2>&1
}

list_has_key() {  # <comma-list> <key>
  case ",$1," in
    *",$2,"*) return 0 ;;
    *) return 1 ;;
  esac
}

sorted_key_union() {  # <comma-list> <newline-or-space-separated-new-keys>
  local existing=$1 new=$2
  {
    printf '%s\n' "$existing" | tr ',' '\n'
    printf '%s\n' "$new" | tr ' ' '\n'
  } | sed '/^$/d' | LC_ALL=C sort -u | paste -sd, -
}

meta_value() {  # <meta> <key>
  grep "^$2=" "$1" 2>/dev/null | tail -1 | cut -d= -f2- || true
}

origin_open_decisions() {  # <origin-id>
  local origin=$1 meta="$STATE/$1.meta" status_file="$STATE/$1.status" open kind last verb
  open=$(status_open_decisions "$status_file")
  [ -n "$open" ] || return 0
  [ -f "$meta" ] || { printf '%s' "$open"; return 0; }
  kind=$(meta_value "$meta" kind)
  [ -n "$kind" ] || kind=ship
  if [ "$kind" != secondmate ]; then
    last=$(last_status_line "$status_file")
    verb=$(status_line_verb "$last")
    case "$verb" in
      done|failed) return 0 ;;
    esac
  fi
  printf '%s' "$open"
}

verify_hold_active() {  # <hold-id>
  local id=$1 show state held kind hold_kind
  show=$(task_show "$id") || fail "captain hold $id is absent from $FM_HOME/data/backlog.md"
  state=$(show_field "$show" state)
  held=$(show_field "$show" held)
  kind=$(show_field "$show" kind)
  hold_kind=$(show_field "$show" hold_kind)
  [ "$state" = queued ] || fail "captain hold $id is not queued (state=$state)"
  [ "$held" = yes ] || fail "captain hold $id is not active"
  [ "$kind" = captain ] || fail "backlog item $id is not kind captain"
  [ "$hold_kind" = captain ] || fail "backlog item $id is not held for the captain"
}

verify_hold_resolved() {  # <hold-id>
  local id=$1 show state kind body rc=0
  hold_lookup "$id" || rc=$?
  [ "$rc" -ne 3 ] || return 1
  [ "$rc" -eq 0 ] || fail "$HOLD_ERROR"
  show=$HOLD_SHOW
  state=$(show_field "$show" state)
  kind=$(show_field "$show" kind)
  body=$(show_field "$show" body)
  [ "$state" = "done" ] || return 1
  [ "$kind" = captain ] || return 1
  case "$body" in
    *"Resolution recorded by fm-decision-hold."*"Routed work:"*) return 0 ;;
  esac
  return 1
}

verify_hold_durable() {  # <hold-id>
  local id=$1 show state held kind hold_kind body
  hold_lookup "$id" || fail "$HOLD_ERROR"
  show=$HOLD_SHOW
  state=$(show_field "$show" state)
  held=$(show_field "$show" held)
  kind=$(show_field "$show" kind)
  hold_kind=$(show_field "$show" hold_kind)
  body=$(show_field "$show" body)
  if [ "$state" = queued ] && [ "$held" = yes ] && [ "$kind" = captain ] && [ "$hold_kind" = captain ]; then
    return 0
  fi
  if [ "$state" = "done" ] && [ "$kind" = captain ]; then
    case "$body" in
      *"Resolution recorded by fm-decision-hold."*"Routed work:"*) return 0 ;;
    esac
  fi
  fail "captain decision $id is neither actively held nor durably resolved"
}

verify_resolution_identity() {
  local id=$1 hold_body=$2 decision_digest=$3 routed_csv=$4 resolution_prefix resolution_fields recorded_digest recorded_routes
  resolution_prefix='"Resolution recorded by fm-decision-hold.\nDecision digest: '
  case "$hold_body" in
    "$resolution_prefix"*) resolution_fields=${hold_body#"$resolution_prefix"} ;;
    *) fail "captain hold $id has no retry identity record" ;;
  esac
  case "$resolution_fields" in
    *'\nRouted identities: '*'\n\nCaptain decision:'*) : ;;
    *) fail "captain hold $id has an invalid retry identity record" ;;
  esac
  recorded_digest=${resolution_fields%%\\n*}
  resolution_fields=${resolution_fields#*\\nRouted identities: }
  recorded_routes=${resolution_fields%%\\n*}
  [ "$recorded_digest" = "$decision_digest" ] \
    || fail "captain hold $id records a different captain decision"
  [ "$recorded_routes" = "$routed_csv" ] \
    || fail "captain hold $id records different routed work"
}

command_id() {
  [ "$#" -eq 2 ] || { usage >&2; exit 2; }
  hold_id "$1" "$2"
}

command_hold() {
  local origin=${1:-} key=${2:-} title='' reason='' repo='' id show state kind existing_title body lookup=0
  [ "$#" -ge 2 ] || { usage >&2; exit 2; }
  shift 2
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --title) shift; title=${1:-} ;;
      --reason) shift; reason=${1:-} ;;
      --repo) shift; repo=${1:-} ;;
      *) usage >&2; exit 2 ;;
    esac
    shift
  done
  validate_slug origin-id "$origin"
  validate_slug decision-key "$key"
  validate_one_line title "$title"
  validate_one_line reason "$reason"
  case "$reason" in *'('*|*')'*) fail "reason must not contain parentheses (tasks-axi hold contract)" ;; esac
  require_tasks_axi
  origin_exists_here "$origin" || fail "origin $origin is not owned by the active home $FM_HOME"
  id=$(hold_id "$origin" "$key")
  hold_lookup "$id" || lookup=$?
  [ "$lookup" -eq 0 ] || [ "$lookup" -eq 3 ] || fail "$HOLD_ERROR"
  if [ "$lookup" -eq 0 ]; then
    show=$HOLD_SHOW
    state=$(show_field "$show" state)
    kind=$(show_field "$show" kind)
    existing_title=$(show_field "$show" title)
    [ "$state" != "done" ] || fail "captain decision $id is already durably resolved; use a new decision key for a new decision"
    [ "$kind" = captain ] || fail "existing backlog identity $id is not kind captain"
    [ "$existing_title" = "$title" ] || fail "existing captain hold $id has a different title"
  else
    if [ -z "$repo" ] && [ -f "$STATE/$origin.meta" ]; then
      repo=$(meta_value "$STATE/$origin.meta" project)
      repo=${repo%/}
      repo=${repo##*/}
    fi
    [ -n "$repo" ] || repo=firstmate
    validate_one_line repo "$repo"
    body=$(printf 'Origin: %s\nDecision key: %s\nState: awaiting captain decision.' "$origin" "$key")
    tasks_axi add "$id" "$title" --kind captain --repo "$repo" --body "$body" >/dev/null \
      || fail "could not create captain decision item $id"
  fi
  tasks_axi hold "$id" --reason "$reason" --kind captain >/dev/null \
    || fail "could not activate captain hold $id"
  verify_hold_active "$id"
  printf '%s\n' "$id"
}

lock_asked() {
  # shellcheck source=bin/fm-wake-lib.sh
  # shellcheck disable=SC1091
  . "$SCRIPT_DIR/fm-wake-lib.sh"
  mkdir -p "$DATA"
  FM_DECISION_ASK_LOCK="$DATA/.decision-asked.lock"
  fm_lock_acquire_wait "$FM_DECISION_ASK_LOCK"
  trap 'fm_lock_release "$FM_DECISION_ASK_LOCK"' EXIT
}

write_asked() {  # <ask|clear> <question-or-empty> <hold-id>...
  python3 - "$DATA/decision-asked.json" "$@" <<'PYASK'
import datetime, json, os, pathlib, sys, tempfile
path = pathlib.Path(sys.argv[1])
mode, question, *ids = sys.argv[2:]
records = json.loads(path.read_text()) if path.exists() else {}
if not isinstance(records, dict):
    raise ValueError('decision-asked.json must contain an object')
before = dict(records)
for identity in ids:
    if mode == 'clear':
        records.pop(identity, None)
    else:
        record = dict(records.get(identity) or {})
        record.setdefault('asked_at', datetime.datetime.now(datetime.timezone.utc).isoformat())
        if question:
            record['question'] = question
        records[identity] = record
if records != before:
    with tempfile.NamedTemporaryFile(mode='w', dir=path.parent, delete=False) as out:
        temporary = pathlib.Path(out.name)
        json.dump(records, out, indent=2)
        out.write('\n')
    try:
        os.replace(temporary, path)
    finally:
        temporary.unlink(missing_ok=True)
PYASK
}

command_ask() {
  local question='' ids='' id
  [ "$#" -gt 0 ] || { usage >&2; exit 2; }
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --question)
        shift
        question=${1:-}
        validate_one_line question "$question"
        ;;
      --*) usage >&2; exit 2 ;;
      *) validate_slug hold-id "$1"; ids="${ids}${ids:+ }$1" ;;
    esac
    shift
  done
  [ -n "$ids" ] || fail 'ask requires at least one hold id'
  require_tasks_axi
  lock_asked
  for id in $ids; do verify_hold_active "$id"; done
  # shellcheck disable=SC2086 # Validated slug list, never shell input.
  write_asked ask "$question" $ids
  printf 'asked: %s\n' "$ids"
}

command_complete() {
  local origin=${1:-} meta previous='' supplied='' keys='' key status_file open raw_open key_seen=0 has_meta=0
  [ "$#" -ge 2 ] || { usage >&2; exit 2; }
  validate_slug origin-id "$origin"
  shift
  meta="$STATE/$origin.meta"
  [ -f "$meta" ] && has_meta=1
  require_tasks_axi
  origin_exists_here "$origin" || fail "origin $origin is not owned by the active home $FM_HOME"
  if [ "$#" -eq 1 ] && [ "$1" = --none ]; then
    supplied=''
  else
    while [ "$#" -gt 0 ]; do
      [ "$1" != --none ] || fail "--none cannot be combined with decision keys"
      validate_slug decision-key "$1"
      supplied="${supplied}${supplied:+ }$1"
      shift
    done
  fi
  if [ "$has_meta" = 1 ]; then
    previous=$(meta_value "$meta" decision_keys)
  fi
  keys=$(sorted_key_union "$previous" "$supplied")
  if [ -n "$keys" ]; then
    while IFS= read -r key; do
      [ -n "$key" ] || continue
      verify_hold_durable "$(hold_id "$origin" "$key")"
    done <<EOF
$(printf '%s\n' "$keys" | tr ',' '\n')
EOF
  fi

  status_file="$STATE/$origin.status"
  raw_open=$(status_open_decisions "$status_file")
  open=$(origin_open_decisions "$origin")
  while IFS=$'\t' read -r key _verb _summary; do
    [ -n "$key" ] || continue
    list_has_key "$keys" "$key" \
      || fail "open structured decision $origin/$key has no captain-held inventory entry"
  done <<EOF
$open
EOF

  if [ "$has_meta" = 1 ]; then
    if [ "$(meta_value "$meta" decisions_reviewed)" != 1 ] || [ "$previous" != "$keys" ]; then
      printf 'decisions_reviewed=1\ndecision_keys=%s\n' "$keys" >> "$meta"
    fi

    # Transfer any still-open status decision to its durable backlog owner so the
    # live status fold does not duplicate the same Captain's Call item.
    while IFS=$'\t' read -r key _verb _summary; do
      [ -n "$key" ] || continue
      list_has_key "$keys" "$key" || continue
      printf 'captain-held [key=%s]: tracked by %s\n' "$key" "$(hold_id "$origin" "$key")" >> "$status_file"
      key_seen=1
    done <<EOF
$raw_open
EOF
  fi
  : "$key_seen"
  printf 'complete: %s decision inventory reviewed%s\n' "$origin" "${keys:+ ($keys)}"
}

command_verify() {
  local origin=${1:-} meta reviewed keys key open
  [ "$#" -eq 1 ] || { usage >&2; exit 2; }
  validate_slug origin-id "$origin"
  meta="$STATE/$origin.meta"
  [ -f "$meta" ] || fail "origin metadata is absent: $meta"
  require_tasks_axi
  reviewed=$(meta_value "$meta" decisions_reviewed)
  [ "$reviewed" = 1 ] || fail "origin $origin has no completed unresolved-decision inventory"
  keys=$(meta_value "$meta" decision_keys)
  if [ -n "$keys" ]; then
    while IFS= read -r key; do
      [ -n "$key" ] || continue
      verify_hold_durable "$(hold_id "$origin" "$key")"
    done <<EOF
$(printf '%s\n' "$keys" | tr ',' '\n')
EOF
  fi
  open=$(origin_open_decisions "$origin")
  while IFS=$'\t' read -r key _verb _summary; do
    [ -n "$key" ] || continue
    list_has_key "$keys" "$key" \
      || fail "open structured decision $origin/$key is outside the reviewed inventory"
    verify_hold_durable "$(hold_id "$origin" "$key")"
  done <<EOF
$open
EOF
  printf 'verified: %s unresolved-decision inventory\n' "$origin"
}

command_resolve() {
  lock_asked
  local origin=${1:-} key=${2:-} decision_file='' id='' decision='' decision_digest='' body='' routed='' routed_csv='' dep show blocked state hold_show hold_body resolution_recorded=0
  [ "$#" -ge 2 ] || { usage >&2; exit 2; }
  shift 2
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --decision-file) shift; decision_file=${1:-} ;;
      --routed-to) shift; validate_slug routed-task "${1:-}"; routed="${routed}${routed:+ }${1:-}" ;;
      *) usage >&2; exit 2 ;;
    esac
    shift
  done
  validate_slug origin-id "$origin"
  validate_slug decision-key "$key"
  [ -n "$decision_file" ] || fail "--decision-file is required"
  [ -f "$decision_file" ] || fail "decision file does not exist: $decision_file"
  decision=$(cat "$decision_file")
  [ -n "$decision" ] || fail "decision file must not be empty"
  [ "$(printf '%s' "$decision" | LC_ALL=C wc -c | tr -d ' ')" -le 8192 ] \
    || fail "decision file exceeds 8192 bytes"
  [ -n "$routed" ] || fail "at least one --routed-to task is required"
  routed=$(printf '%s\n' "$routed" | tr ' ' '\n' | sed '/^$/d' | LC_ALL=C sort -u | paste -sd' ' -)
  routed_csv=$(printf '%s\n' "$routed" | tr ' ' ',')
  decision_digest=$(sha256_text "$decision")
  require_tasks_axi
  id=$(hold_id "$origin" "$key")
  if verify_hold_resolved "$id"; then
    hold_body=$(show_field "$HOLD_SHOW" body)
    verify_resolution_identity "$id" "$hold_body" "$decision_digest" "$routed_csv"
    write_asked clear '' "$id"
    printf 'resolved: %s\n' "$id"
    return 0
  fi
  [ "$HOLD_SOURCE" != archive ] \
    || fail "captain decision $id is archived without a durable resolution record"
  verify_hold_active "$id"
  hold_show=$(task_show "$id")
  hold_body=$(show_field "$hold_show" body)
  case "$hold_body" in
    *"Resolution recorded by fm-decision-hold."*)
      verify_resolution_identity "$id" "$hold_body" "$decision_digest" "$routed_csv"
      resolution_recorded=1
      ;;
  esac

  for dep in $routed; do
    show=$(task_show "$dep") || fail "routed task $dep does not exist in the active home"
    state=$(show_field "$show" state)
    [ "$state" != "done" ] || [ "$resolution_recorded" = 1 ] \
      || fail "routed task $dep is already done"
    # tasks-axi quotes multi-entry blocked_by as "a,b,c"; strip so edge ids match.
    blocked=$(show_field "$show" blocked_by | tr -d '[:space:]')
    blocked=${blocked#\"}
    blocked=${blocked%\"}
    case ",$blocked," in
      *",$id,"*) : ;;
      *)
        case "$hold_body" in
          *"Resolution recorded by fm-decision-hold."*"- $dep"*) : ;;
          *) fail "routed task $dep is not durably blocked by $id" ;;
        esac
        ;;
    esac
  done

  body=$(printf 'Resolution recorded by fm-decision-hold.\nDecision digest: %s\nRouted identities: %s\n\nCaptain decision:\n%s\n\nRouted work:\n' "$decision_digest" "$routed_csv" "$decision")
  for dep in $routed; do
    body="${body}- ${dep}"$'\n'
  done
  tasks_axi update "$id" --body "$body" >/dev/null \
    || fail "could not record the captain decision on $id"
  for dep in $routed; do
    show=$(task_show "$dep") || fail "routed task $dep disappeared before routing"
    blocked=$(show_field "$show" blocked_by | tr -d '[:space:]')
    blocked=${blocked#\"}
    blocked=${blocked%\"}
    case ",$blocked," in
      *",$id,"*)
        tasks_axi unblock "$dep" --by "$id" >/dev/null \
          || fail "could not route the recorded decision to $dep"
        ;;
    esac
  done
  tasks_axi "done" "$id" >/dev/null || fail "could not close resolved captain hold $id"
  verify_hold_resolved "$id" || fail "captain hold $id did not retain its durable resolution record"
  write_asked clear '' "$id"
  printf 'resolved: %s -> %s\n' "$id" "$routed"
}

case "${1:-}" in
  id) shift; command_id "$@" ;;
  hold) shift; command_hold "$@" ;;
  ask) shift; command_ask "$@" ;;
  complete) shift; command_complete "$@" ;;
  verify) shift; command_verify "$@" ;;
  resolve) shift; command_resolve "$@" ;;
  -h|--help) usage ;;
  *) usage >&2; exit 2 ;;
esac
