#!/usr/bin/env bash
# Real Herdr lifecycle coverage; every CLI call uses the isolated lab helper.
set -eu
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=tests/lib.sh
. "$ROOT/tests/lib.sh"
command -v herdr >/dev/null 2>&1 || { echo 'skip: herdr not found'; exit 0; }
HERDR_LAB_HELPER=${FM_HERDR_LAB_HELPER:-$ROOT/bin/fm-herdr-lab.sh}
HERDR_LAB_SESSION=$("$HERDR_LAB_HELPER" name fm-idle-worker-sweep)
LAB_ORIGINAL_PATH=$PATH
LAB_HOME=$(fm_test_tmproot fm-idle-sweep-herdr)
cleanup_lab() {
  local rc=0
  PATH="$LAB_ORIGINAL_PATH" "$HERDR_LAB_HELPER" teardown "$HERDR_LAB_SESSION" || rc=$?
  rm -rf "$LAB_HOME"
  return "$rc"
}
trap cleanup_lab EXIT
"$HERDR_LAB_HELPER" provision "$HERDR_LAB_SESSION"
"$HERDR_LAB_HELPER" run "$HERDR_LAB_SESSION" status --json | jq -c '{client:.client,server:.server}'
mkdir -p "$LAB_HOME/state" "$LAB_HOME/data" "$LAB_HOME/config" "$LAB_HOME/fakebin"
export LAB_HOME ROOT HERDR_LAB_HELPER HERDR_LAB_SESSION
export LAB_ORIGINAL_PATH=$PATH
created=$("$HERDR_LAB_HELPER" run "$HERDR_LAB_SESSION" workspace create --cwd "$LAB_HOME" --label idle-sweep-worker --no-focus)
pane=$(printf '%s' "$created" | jq -r '.result.root_pane.pane_id')
tab=$(printf '%s' "$created" | jq -r '.result.tab.tab_id')
workspace=$(printf '%s' "$created" | jq -r '.result.workspace.workspace_id')
cat > "$LAB_HOME/fakebin/herdr" <<'WRAP'
#!/usr/bin/env bash
set -eu
args=("$@")
n=${#args[@]}
[ "${args[n-2]}" = --session ] && [ "${args[n-1]}" = "$HERDR_LAB_SESSION" ] || exit 99
unset 'args[n-1]' 'args[n-2]'
PATH="$LAB_ORIGINAL_PATH" exec "$HERDR_LAB_HELPER" run "$HERDR_LAB_SESSION" "${args[@]}"
WRAP
cat > "$LAB_HOME/fakebin/treehouse" <<'WRAP'
#!/usr/bin/env bash
set -eu
[ "$1" = return ] && [ "$2" = --force ] || exit 1
git worktree remove --force "$3"
WRAP
cat > "$LAB_HOME/fakebin/gh-axi" <<'WRAP'
#!/usr/bin/env bash
exit 1
WRAP
chmod +x "$LAB_HOME/fakebin/"*
fm_git_identity fmtest fmtest@example.invalid
git init -q --bare "$LAB_HOME/origin.git"
git -C "$LAB_HOME/origin.git" symbolic-ref HEAD refs/heads/main
git clone -q "$LAB_HOME/origin.git" "$LAB_HOME/project" 2>/dev/null
git -C "$LAB_HOME/project" -c user.name=test -c user.email=test@example.invalid commit -q --allow-empty -m baseline
git -C "$LAB_HOME/project" push -q origin main
git -C "$LAB_HOME/project" remote set-head origin main
git -C "$LAB_HOME/project" worktree add -q -b fm/lab-worker "$LAB_HOME/wt" main
printf 'window=%s:%s\nbackend=herdr\nendpoint_task_id=lab-worker\nherdr_session=%s\nherdr_workspace_id=%s\nherdr_tab_id=%s\nherdr_pane_id=%s\nworktree=%s/wt\nproject=%s/project\nkind=ship\nharness=pi\nmode=direct-PR\n' "$HERDR_LAB_SESSION" "$pane" "$HERDR_LAB_SESSION" "$workspace" "$tab" "$pane" "$LAB_HOME" "$LAB_HOME" > "$LAB_HOME/state/lab-worker.meta"
echo 'done: lab complete' > "$LAB_HOME/state/lab-worker.status"
gen=$("$ROOT/bin/fm-busy-event.sh" arm "$LAB_HOME/state" lab-worker)
"$ROOT/bin/fm-busy-event.sh" apply "$LAB_HOME/state" lab-worker idle --gen "$gen" --source pi-ext --event agent-settled
export PATH="$LAB_HOME/fakebin:$PATH" FM_HOME="$LAB_HOME" FM_STATE_OVERRIDE="$LAB_HOME/state" FM_GATE_REFUSE_BYPASS=1 FM_BOARD_DISABLED=1 FM_NOTIFY_EXEC=discard
unset TMUX TMUX_PANE HERDR_PANE_ID HERDR_TAB_ID HERDR_WORKSPACE_ID HERDR_ENV HERDR_SOCKET_PATH
# shellcheck source=bin/fm-watch.sh
. "$ROOT/bin/fm-watch.sh"
"$HERDR_LAB_HELPER" run "$HERDR_LAB_SESSION" pane report-agent "$pane" --source idle-sweep-test --agent pi --state working --seq 1 >/dev/null
fm_idle_sweep_tick
[ ! -e "$STATE/.idle-sweep-lab-worker" ] || { echo 'native busy veto failed'; exit 1; }
pass "real Herdr working vetoes stale semantic idle"
"$HERDR_LAB_HELPER" run "$HERDR_LAB_SESSION" pane report-agent "$pane" --source idle-sweep-test --agent pi --state idle --seq 2 >/dev/null
fm_idle_sweep_tick
python3 - "$STATE" <<'PY'
import os,sys,time
s=sys.argv[1]
p=s+'/.idle-sweep-lab-worker'
v=open(p).read().splitlines();v[0]=str(int(time.time())-901);open(p,'w').write('\n'.join(v)+'\n')
os.utime(s+'/.last-idle-sweep',(time.time()-901,)*2)
PY
fm_idle_sweep_tick
[ ! -f "$STATE/lab-worker.meta" ] && [ ! -d "$LAB_HOME/wt" ] || { echo 'cleanup failed'; exit 1; }
grep -F 'idle worker cleaned up: lab-worker' "$STATE/.watch-triage.log"
pass "real Herdr idle worker closed through guarded teardown"
# Restore real CLI lookup before the helper-owned lifecycle cleanup.
PATH=$LAB_ORIGINAL_PATH
