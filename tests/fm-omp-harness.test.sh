#!/usr/bin/env bash
# tests/fm-omp-harness.test.sh - omp (Oh My Pi) harness detection and primary
# lock identity (bin/fm-harness.sh, bin/fm-session-lock-lib.sh, bin/fm-lock.sh).
#
# omp sets BOTH OMPCODE=1 and the Claude-compatible CLAUDECODE=1 for its
# children (verified live, omp 18.0.11), so the marker layer must test omp's
# own marker first or every omp primary misdetects as claude. The ancestry
# layer must match the exact `omp` command name, and the session lock must
# become acquirable from inside a real omp-shaped process tree - the failure
# that motivated this adapter was exactly that lock refusal.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

HARNESS="$ROOT/bin/fm-harness.sh"
LOCK="$ROOT/bin/fm-lock.sh"
TMP_ROOT=$(fm_test_tmproot fm-omp-harness)
trap 'rm -rf "$TMP_ROOT"' EXIT

FAKEBIN=$(fm_fakebin "$TMP_ROOT/omp-bin")
ln -s /bin/bash "$FAKEBIN/omp"
OMP_BIN="$FAKEBIN/omp"

# Drop every harness env marker from the surrounding interactive shell so the
# asserted verdict depends only on what each case sets. Markers today:
base_env() {
  env -u CURSOR_AGENT -u CURSOR_INVOKED_AS -u OMPCODE -u CLAUDECODE \
    -u PI_CODING_AGENT -u FM_PI_HARNESS -u GROK_AGENT \
    PATH="$FAKEBIN:$PATH" "$@"
}

# Run <outfile> <cmd...> as an orphaned child: the double-fork subshell exits
# immediately, the child is reparented away from this suite's own harness
# session, and the ancestry walk inside it terminates at pid 1 instead of
# climbing into the live omp session running this suite.
orphan_run() {  # <outfile> <cmd...>
  local outfile=$1 i=0
  shift
  : > "$outfile"
  ( "$@" > "$outfile" 2>&1 & )
  while [ "$i" -lt 200 ] && [ ! -s "$outfile" ]; do
    sleep 0.05
    i=$((i + 1))
  done
}

test_omp_marker_outranks_inherited_claude_marker() {
  local out
  out=$(base_env OMPCODE=1 CLAUDECODE=1 "$HARNESS")
  [ "$out" = omp ] || fail "omp with both markers resolved '$out', expected omp"
  out=$(base_env OMPCODE=1 "$HARNESS")
  [ "$out" = omp ] || fail "omp's own marker alone resolved '$out', expected omp"
  out=$(base_env CLAUDECODE=1 "$HARNESS")
  [ "$out" = claude ] || fail "claude's marker without OMPCODE resolved '$out', expected claude"
  out=$(base_env CURSOR_AGENT=1 OMPCODE=1 "$HARNESS")
  [ "$out" = cursor ] || fail "cursor's unambiguous marker must still outrank omp's, got '$out'"
  pass "fm-harness: omp's OMPCODE marker outranks the CLAUDECODE omp also sets"
}

test_omp_ancestry_detection() {
  local out
  orphan_run "$TMP_ROOT/ancestry.out" \
    base_env "$OMP_BIN" -c "r=\$(\"$HARNESS\"); printf '%s' \"\$r\""
  out=$(tr -d '\n' < "$TMP_ROOT/ancestry.out")
  [ "$out" = omp ] || fail "fm-harness.sh under an orphaned omp-named ancestor reported '$out', expected omp"
  pass "fm-harness: omp is detected through an omp-named ancestor process"
}

test_omp_primary_acquires_the_session_lock() {
  local home out lock_pid fixture_pid
  home="$TMP_ROOT/omp-lock-home"
  mkdir -p "$home/state" "$home/config"
  orphan_run "$TMP_ROOT/lock.out" \
    base_env "$OMP_BIN" -c "printf '%s\n' \$\$ > '$TMP_ROOT/fixture.pid'; cd '$ROOT' && FM_HOME='$home' '$LOCK'"
  out=$(tr -d '\n' < "$TMP_ROOT/lock.out")
  case "$out" in
    "lock acquired"*) : ;;
    *) fail "an omp-shaped primary failed to acquire the session lock: $out" ;;
  esac
  lock_pid=$(tr -d '[:space:]' < "$home/state/.lock")
  fixture_pid=$(tr -d '[:space:]' < "$TMP_ROOT/fixture.pid")
  [ -n "$lock_pid" ] || fail "the omp lock acquisition wrote no lock owner pid"
  [ "$lock_pid" = "$fixture_pid" ] \
    || fail "the lock names pid $lock_pid, not the orphaned omp fixture pid $fixture_pid"
  pass "fm-lock: an omp primary acquires the session lock instead of the ancestry refusal"
}

test_omp_ancestry_rejects_omp_prefixed_names() {
  local out
  ln -s /bin/bash "$FAKEBIN/omptools"
  orphan_run "$TMP_ROOT/omptools.out" \
    base_env "$FAKEBIN/omptools" -c "r=\$(\"$HARNESS\"); printf '%s' \"\$r\""
  out=$(tr -d '\n' < "$TMP_ROOT/omptools.out")
  [ "$out" != omp ] || fail "an omp-PREFIXED command name was misread as the omp harness"
  pass "fm-harness: omp-prefixed command names do not establish omp identity"
}

test_omp_marker_outranks_inherited_claude_marker
test_omp_ancestry_detection
test_omp_primary_acquires_the_session_lock
test_omp_ancestry_rejects_omp_prefixed_names
