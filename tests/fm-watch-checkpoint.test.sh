#!/usr/bin/env bash
# Tests for bounded foreground watcher checkpoints used by Codex supervision.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

CHECKPOINT="$ROOT/bin/fm-watch-checkpoint.sh"
TMP_ROOT=$(fm_test_tmproot fm-watch-checkpoint)

make_home() {
  local name=$1 home
  home="$TMP_ROOT/$name"
  mkdir -p "$home/state" "$home/data" "$home/config"
  printf '%s\n' "$home"
}

test_quiet_checkpoint_exits_124_cleanly() {
  local home out err status
  home=$(make_home quiet)
  out="$home/out.txt"
  err="$home/err.txt"
  status=0
  FM_HOME="$home" FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 "$CHECKPOINT" --seconds 1 >"$out" 2>"$err" || status=$?
  expect_code 124 "$status" "quiet checkpoint exit"
  assert_contains "$(cat "$out")" "checkpoint: no actionable wake within 1s" "quiet checkpoint line missing"
  assert_absent "$home/state/.watch.lock/pid" "watch lock pid survived quiet checkpoint timeout"
  pass "quiet checkpoint exits 124 with a clean checkpoint line and no live lock"
}

test_signal_passes_through_and_exits_zero() {
  local home out err status drained
  home=$(make_home signal)
  out="$home/out.txt"
  err="$home/err.txt"
  (
    sleep 1
    printf 'done: synthetic wake\n' > "$home/state/demo.status"
  ) &
  status=0
  FM_HOME="$home" FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 "$CHECKPOINT" --seconds 8 >"$out" 2>"$err" || status=$?
  expect_code 0 "$status" "signal checkpoint exit"
  assert_contains "$(cat "$out")" "signal:" "signal wake was not passed through"
  drained=$(FM_HOME="$home" "$ROOT/bin/fm-wake-drain.sh")
  assert_contains "$drained" $'\tsignal\tdemo.status\t' "signal wake was not queued durably"
  pass "checkpoint passes through a real watcher wake and leaves the queue for drain"
}

test_registered_check_uses_preserved_watcher_environment() {
  local home out err status
  home=$(make_home check-env)
  out="$home/out.txt"
  err="$home/err.txt"
  printf '%s\n' fm-pr-check-migration-scan-v1 > "$home/state/.pr-check-migration-scan-v1"
  printf '%s\n' fm-pr-check-migration-v1 > "$home/state/.pr-check-migration-v1"
  chmod 0600 "$home/state/.pr-check-migration-scan-v1" "$home/state/.pr-check-migration-v1"
  cat > "$home/state/env-check.check.sh" <<'SH'
#!/usr/bin/env bash
printf 'env check fired with FM_CHECK_INTERVAL=%s\n' "${FM_CHECK_INTERVAL:-missing}"
SH
  chmod 0700 "$home/state/env-check.check.sh"
  FM_HOME="$home" "$ROOT/bin/fm-check-register.sh" env-check >/dev/null \
    || fail "could not register checkpoint custom check"
  status=0
  FM_HOME="$home" FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=1 "$CHECKPOINT" --seconds 5 >"$out" 2>"$err" || status=$?
  expect_code 0 "$status" "check checkpoint exit"
  assert_contains "$(cat "$out")" "check:" "check wake was not passed through"
  assert_contains "$(cat "$out")" "FM_CHECK_INTERVAL=1" "watcher environment was not preserved"
  pass "checkpoint preserves watcher environment for registered custom checks"
}

# Observe the public watcher subprocess and its filesystem writes, rather than
# sourcing or matching the implementation of the sweep.
test_due_sweep_runs_all_registered_checks() {
  local home fakebin id out err status drained mode=${1:-normal} ids expected count
  home=$(make_home "check-sweep-$mode")
  fakebin="$home/fakebin"
  mkdir -p "$fakebin"
  out="$home/out.txt"
  err="$home/err.txt"
  cat > "$fakebin/touch" <<'SH'
#!/usr/bin/env bash
for arg in "$@"; do
  if [ "$arg" = "$FM_HOME/state/.last-check" ]; then
    printf 'touch\n' >> "$FM_HOME/touches"
  fi
done
exec "$FM_TEST_REAL_TOUCH" "$@"
SH
  chmod 0700 "$fakebin/touch"
  ids='a-chatty b-later c-silent'
  expected=$(printf '%s\n' a-chatty b-later c-silent)
  count=2
  if [ "$mode" = mixed ]; then
    ids="$ids d-timeout e-last"
    expected=$(printf '%s\n' a-chatty c-silent d-timeout e-last)
    count=4
  fi
  for id in $ids; do
    cat > "$home/state/$id.check.sh" <<SH
#!/usr/bin/env bash
printf '%s\n' '$id' >> "\$FM_HOME/ran"
if [ -e "\$FM_HOME/state/.last-check" ]; then
  printf 'premature cadence update\n' >> "\$FM_HOME/ran"
fi
if [ '$mode:$id' = mixed:a-chatty ]; then
  printf '# changed after registration\n' >> "\$FM_HOME/state/b-later.check.sh"
fi
[ '$id' = c-silent ] || printf '%s\n' '$id-ready'
[ '$id' != d-timeout ] || sleep 30
SH
    chmod 0700 "$home/state/$id.check.sh"
    FM_HOME="$home" "$ROOT/bin/fm-check-register.sh" "$id" >/dev/null \
      || fail "could not register sweep check $id"
  done
  status=0
  FM_TEST_REAL_TOUCH=$(command -v touch) PATH="$fakebin:$PATH" \
    FM_HOME="$home" FM_POLL=1 FM_CHECK_INTERVAL=1 FM_CHECK_TIMEOUT=1 \
    "$CHECKPOINT" --seconds 10 >"$out" 2>"$err" || status=$?
  expect_code 0 "$status" "sweep checkpoint exit"
  [ "$(cat "$home/ran")" = "$expected" ] \
    || fail "due sweep skipped checks or updated cadence before finishing: $(cat "$home/ran")"
  [ "$(wc -l < "$home/touches" | tr -d ' ')" = 1 ] \
    || fail "due sweep did not touch .last-check exactly once"
  [ -f "$home/state/.last-check" ] || fail "due sweep did not update cadence"
  [ "$(wc -l < "$out" | tr -d ' ')" = 1 ] || fail "due sweep did not wake exactly once"
  [ "$(wc -l < "$home/state/.wake-queue" | tr -d ' ')" = "$count" ] \
    || fail "due sweep did not queue exactly one record per non-empty result"
  drained=$(FM_HOME="$home" "$ROOT/bin/fm-wake-drain.sh")
  ids='a-chatty b-later'
  if [ "$mode" = mixed ]; then
    ids='a-chatty d-timeout e-last'
    assert_contains "$drained" "$(printf '\tcheck\tunauthenticated-state-checks\t')" \
      "sweep did not queue rejected check"
    assert_contains "$drained" "rejected unauthenticated state checks: $home/state/b-later.check.sh" \
      "sweep lost the rejected check path"
  fi
  for id in $ids; do
    assert_contains "$drained" "$(printf '\tcheck\t%s\tcheck: %s: %s-ready' \
      "$home/state/$id.check.sh" "$home/state/$id.check.sh" "$id")" \
      "drain lost sweep result for $id"
  done
  [ -z "$(find "$home/state" -name '.fm-custom-check.*' -o -name '.fm-check-output.*')" ] \
    || fail "due sweep left private snapshots or output behind"
  pass "$mode sweep runs all checks, queues results and rejections, touches cadence once, and wakes once"
}

test_existing_singleton_watcher_is_not_success() {
  local home out err status
  home=$(make_home singleton)
  out="$home/out.txt"
  err="$home/err.txt"
  printf '%s\n' fm-pr-check-migration-scan-v1 > "$home/state/.pr-check-migration-scan-v1"
  printf '%s\n' fm-pr-check-migration-v1 > "$home/state/.pr-check-migration-v1"
  chmod 0600 "$home/state/.pr-check-migration-scan-v1" "$home/state/.pr-check-migration-v1"
  mkdir "$home/state/.watch.lock"
  printf '%s\n' "$$" > "$home/state/.watch.lock/pid"
  status=0
  FM_HOME="$home" FM_GUARD_GRACE=300 "$CHECKPOINT" --seconds 5 >"$out" 2>"$err" || status=$?
  expect_code 1 "$status" "singleton checkpoint exit"
  assert_contains "$(cat "$out")" "watcher: already running" "singleton watcher output was not passed through"
  assert_contains "$(cat "$err")" "outside this foreground checkpoint" "singleton watcher failure was not explained"
  pass "checkpoint rejects an existing watcher singleton as unowned"
}

test_quiet_checkpoint_exits_124_cleanly
test_signal_passes_through_and_exits_zero
test_registered_check_uses_preserved_watcher_environment
test_existing_singleton_watcher_is_not_success

test_due_sweep_runs_all_registered_checks
test_due_sweep_runs_all_registered_checks mixed
