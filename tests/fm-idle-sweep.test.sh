#!/usr/bin/env bash
# Public watcher tick exercised in fresh shells, with isolated backend boundaries.
set -eu
# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
TMP_ROOT=$(fm_test_tmproot fm-idle-sweep)
trap 'rm -rf "$TMP_ROOT"' EXIT
HOME_CASE="$TMP_ROOT/home"
mkdir -p "$HOME_CASE/state" "$HOME_CASE/data" "$TMP_ROOT/bin"
cat > "$TMP_ROOT/bin/fm-teardown.sh" <<'SH'
#!/usr/bin/env bash
set -eu
if [ "${FM_TEST_RESUME_BUSY:-0}" = 1 ]; then
  gen=$(cat "$FM_HOME/state/$1.busy-gen")
  "$TEST_ROOT/bin/fm-busy-event.sh" apply "$FM_HOME/state" "$1" busy --gen "$gen" --source pi-ext --event agent-start
  exec "$TEST_ROOT/bin/fm-teardown.sh" "$@"
fi
printf '%s\n' "$*" >> "$FM_HOME/attempts"
if [ -f "$FM_HOME/unlanded" ]; then
  echo 'REFUSED: uncommitted changes or commits not on a remote' >&2
  exit 1
fi
rm -f "$FM_STATE_OVERRIDE/$1.meta"
printf '%s\n' "$1" >> "$FM_HOME/removed"
SH
chmod +x "$TMP_ROOT/bin/fm-teardown.sh"
cat > "$TMP_ROOT/tick" <<'SH'
#!/usr/bin/env bash
set -eu
# shellcheck disable=SC1090
. "$TEST_ROOT/bin/fm-watch.sh"
SCRIPT_DIR="$TEST_BIN"
fm_backend_target_exists() { return 0; }
fm_busy_classify_meta() { cat "$FM_HOME/verdict"; }
fm_backend_busy_state() { echo "${FM_TEST_NATIVE_BUSY:-unknown}"; }
crew_is_provably_working() { [ -f "$FM_HOME/pipeline" ]; }
wake() { printf '%s\n' "$1" >> "$FM_HOME/wakes"; }
fm_idle_sweep_tick
SH
export TEST_ROOT="$ROOT" TEST_BIN="$TMP_ROOT/bin"
export FM_HOME="$HOME_CASE" FM_STATE_OVERRIDE="$HOME_CASE/state"
# Strip desktop ambient state: these fixture endpoints never refer to live panes.
unset TMUX_PANE HERDR_PANE_ID ZELLIJ_PANE_ID CMUX_SURFACE_ID FM_SUPERVISOR_TARGET
worker() {
  printf 'kind=%s\nwindow=test:fm-worker\nworktree=%s/wt\nproject=%s/project\nharness=pi\n' \
    "${1:-ship}" "$HOME_CASE" "$HOME_CASE" > "$HOME_CASE/state/worker.meta"
  echo 'done: finished' > "$HOME_CASE/state/worker.status"
  echo 'idle pi-ext' > "$HOME_CASE/verdict"
}
tick() { bash "$TMP_ROOT/tick"; }
age() {
  python3 - "$1" "$2" <<'PY'
import os, sys, time
os.utime(sys.argv[1], (time.time()-int(sys.argv[2]),)*2)
PY
}
ready() {
  tick
  python3 - "$HOME_CASE/state/.idle-sweep-worker" <<'PY'
import sys, time
p=sys.argv[1]
s=open(p).read().splitlines()
s[0]=str(int(time.time())-901)
open(p,'w').write('\n'.join(s)+'\n')
PY
  age "$HOME_CASE/state/.last-idle-sweep" 901
}
reset_case() {
  rm -rf "$HOME_CASE"
  mkdir -p "$HOME_CASE/state" "$HOME_CASE/data"
  worker "${1:-ship}"
}
reset_case
ready
tick
[ ! -f "$HOME_CASE/state/worker.meta" ] || fail 'landed idle worker retained'
[ "$(cat "$HOME_CASE/attempts")" = worker ] || fail 'teardown must receive only task id'
[ ! -f "$HOME_CASE/wakes" ] || fail 'successful cleanup woke supervisor'
assert_contains "$(cat "$HOME_CASE/state/.watch-triage.log")" 'idle worker cleaned up: worker' 'cleanup logged'
pass 'done idle worker delegates cleanup to guarded teardown silently'

reset_case
touch "$HOME_CASE/unlanded"
ready
tick
[ "$(wc -l < "$HOME_CASE/attempts" | tr -d ' ')" = 1 ] || fail 'missing attempt'
tick
age "$HOME_CASE/state/.last-idle-sweep" 901
tick
[ "$(wc -l < "$HOME_CASE/attempts" | tr -d ' ')" = 1 ] || fail 'refusal retried within day'
[ "$(wc -l < "$HOME_CASE/wakes" | tr -d ' ')" = 1 ] || fail 'duplicate refusal wake'
[ "$(wc -l < "$HOME_CASE/state/.wake-queue" | tr -d ' ')" = 1 ] || fail 'duplicate durable wake'
assert_contains "$(cat "$HOME_CASE/wakes")" 'REFUSED: uncommitted' 'refusal reason retained'
age "$HOME_CASE/state/.idle-sweep-refused-worker" 86401
age "$HOME_CASE/state/.last-idle-sweep" 901
tick
[ "$(wc -l < "$HOME_CASE/attempts" | tr -d ' ')" = 2 ] || fail 'daily recheck missing'
pass 'unlanded refusal queues once and retries only after a day'

for verdict in 'busy pi-ext' 'unknown missing'; do
  reset_case
  ready
  echo "$verdict" > "$HOME_CASE/verdict"
  tick
  [ ! -f "$HOME_CASE/attempts" ] || fail "$verdict was cleaned up"
done
reset_case
ready
echo 'working: still running' > "$HOME_CASE/state/worker.status"
tick
[ ! -f "$HOME_CASE/attempts" ] || fail 'nonterminal worker cleaned up'
reset_case
ready
touch "$HOME_CASE/pipeline"
tick
[ ! -f "$HOME_CASE/attempts" ] || fail 'running pipeline cleaned up'
pass 'busy unknown nonterminal and active validation workers untouched'

reset_case secondmate
tick
age "$HOME_CASE/state/.last-idle-sweep" 901
tick
[ ! -f "$HOME_CASE/attempts" ] || fail 'secondmate cleaned up'
pass 'secondmates never candidates'

reset_case
ready
# A new bash process sources the watcher on every tick; persisted cadence wins.
touch "$HOME_CASE/state/.last-idle-sweep"
tick
[ ! -f "$HOME_CASE/attempts" ] || fail 'restart ignored 15 minute cadence'
age "$HOME_CASE/state/.last-idle-sweep" 901
tick
[ -f "$HOME_CASE/attempts" ] || fail 'due sweep skipped'
pass '15 minute cadence survives fresh watcher processes'

reset_case
ready
FM_IDLE_SWEEP=off tick
[ ! -f "$HOME_CASE/attempts" ] || fail 'disabled sweep ran'
pass 'off switch disables sweep'

reset_case
ready
FM_SUPERVISOR_TARGET=test:fm-worker tick
[ ! -f "$HOME_CASE/attempts" ] || fail 'home supervisor cleaned up'
pass 'home supervisor endpoint is excluded'

reset_case
ready
FM_TEST_NATIVE_BUSY=busy tick
[ ! -f "$HOME_CASE/attempts" ] || fail 'native busy endpoint cleaned up'
pass 'native busy vetoes semantic idle'

reset_case
ready
FM_IDLE_SWEEP_MINUTES=018 tick
[ ! -f "$HOME_CASE/attempts" ] || fail 'custom idle threshold ignored'
pass 'idle threshold is configurable'


reset_case
ready
echo 'pr=https://example.invalid/pr/1' >> "$HOME_CASE/state/worker.meta"
touch "$HOME_CASE/state/worker.pr-poll"
tick
[ ! -f "$HOME_CASE/attempts" ] || fail 'open merge poll cleaned up'
echo 'https://example.invalid/pr/0' > "$HOME_CASE/state/worker.pr-merged"
tick
[ ! -f "$HOME_CASE/attempts" ] || fail 'old merge marker bypassed poll'
pass 'pending merge poll and stale merge marker preserve worker'

reset_case scout
mkdir -p "$HOME_CASE/data/worker"
echo report > "$HOME_CASE/data/worker/report.md"
echo 'working: report written' > "$HOME_CASE/state/worker.status"
ready
tick
[ -f "$HOME_CASE/attempts" ] || fail 'completed scout report ignored'
pass 'scout report qualifies for guarded teardown'

reset_case
ready
echo 'v1 gen=new seq=2 state=idle source=pi-ext event=settled ts=123' > "$HOME_CASE/state/worker.busy-state"
tick
[ ! -f "$HOME_CASE/attempts" ] || fail 'intervening lifecycle did not reset idle age'
pass 'lifecycle sequence change resets idle aging'

# Drive the real guarded teardown with local Git and fake runtime endpoints.
# Dirty/unpushed work must survive even when the outer watcher says idle.
fm_git_identity fmtest fmtest@example.invalid
mkdir -p "$TMP_ROOT/runtime"
cat > "$TMP_ROOT/runtime/tmux" <<'SH'
#!/usr/bin/env bash
exit 0
SH
cat > "$TMP_ROOT/runtime/treehouse" <<'SH'
#!/usr/bin/env bash
set -eu
[ "$1" = return ] && [ "$2" = --force ] || exit 1
git worktree remove --force "$3"
SH
cat > "$TMP_ROOT/runtime/gh-axi" <<'SH'
#!/usr/bin/env bash
exit 1
SH
chmod +x "$TMP_ROOT/runtime/"*
export FM_TEST_REAL_GIT
FM_TEST_REAL_GIT=$(command -v git)
cat > "$TMP_ROOT/runtime/git" <<'SH'
#!/usr/bin/env bash
set -eu
if [ "${FM_TEST_RESUME_DURING_CHECK:-0}" = 1 ] && [[ "$*" == *'status --porcelain'* ]]; then
  gen=$(cat "$FM_HOME/state/worker.busy-gen")
  "$TEST_ROOT/bin/fm-busy-event.sh" apply "$FM_HOME/state" worker busy --gen "$gen" --source pi-ext --event agent-start
fi
exec "$FM_TEST_REAL_GIT" "$@"
SH
chmod +x "$TMP_ROOT/runtime/git"
export PATH="$TMP_ROOT/runtime:$PATH"
for outcome in landed dirty unpushed busy resumed; do
  reset_case
  git init -q --bare "$HOME_CASE/origin.git"
  git -C "$HOME_CASE/origin.git" symbolic-ref HEAD refs/heads/main
  git clone -q "$HOME_CASE/origin.git" "$HOME_CASE/project" 2>/dev/null
  git -C "$HOME_CASE/project" commit -q --allow-empty -m baseline
  git -C "$HOME_CASE/project" push -q origin main
  git -C "$HOME_CASE/project" remote set-head origin main
  git -C "$HOME_CASE/project" worktree add -q -b fm/worker "$HOME_CASE/wt" main
  gen=$("$ROOT/bin/fm-busy-event.sh" arm "$HOME_CASE/state" worker)
  "$ROOT/bin/fm-busy-event.sh" apply "$HOME_CASE/state" worker idle --gen "$gen" --source pi-ext --event agent-settled
  case "$outcome" in
    dirty) echo dirty > "$HOME_CASE/wt/uncommitted" ;;
    unpushed)
      echo change > "$HOME_CASE/wt/change"
      git -C "$HOME_CASE/wt" add change
      git -C "$HOME_CASE/wt" commit -q -m unpushed ;;
  esac
  ready
  if [ "$outcome" = busy ]; then
    # Resume between watcher handoff and the real teardown's first guard.
    FM_TEST_RESUME_BUSY=1 tick
  elif [ "$outcome" = resumed ]; then
    FM_TEST_RESUME_DURING_CHECK=1 TEST_BIN="$ROOT/bin" tick
  else
    TEST_BIN="$ROOT/bin" tick
  fi
  if [ "$outcome" = landed ]; then
    [ ! -e "$HOME_CASE/state/worker.meta" ] && [ ! -d "$HOME_CASE/wt" ] || fail 'real landed cleanup failed'
    [ ! -f "$HOME_CASE/wakes" ] || fail 'real landed cleanup woke supervisor'
  else
    [ -e "$HOME_CASE/state/worker.meta" ] && [ -d "$HOME_CASE/wt" ] || fail "real $outcome work lost"
    [ -s "$HOME_CASE/state/.wake-queue" ] || fail "real $outcome refusal not queued"
  fi
  pass "real guarded teardown: $outcome work handled safely"
done
