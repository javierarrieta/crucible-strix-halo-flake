#!/usr/bin/env bash
#
# Executes the REAL weights sync script that the module renders, against stub
# hf/systemctl, and asserts on the on-disk result: the version trees, the
# completion markers, the `current` symlink, the restart calls, and the
# node-exporter textfile.
#
# This exists because tests/test-unit-invariance.sh is render-only: it can
# prove the script's text carries the right needles, but nothing there can
# reach what the script DOES. The cases below are the ones the review flagged
# as untested invariants:
#
#   - a matching marker with `current` pointing elsewhere (rollback, or a
#     crash between the marker write and the symlink flip) must re-point and
#     restart WITHOUT re-fetching — the old code called that "complete" and
#     exited, making rollback a permanent no-op;
#   - a tree without a completion marker is a partial: the fetch re-verifies
#     it, and the prune must never let a NEWER partial evict an OLDER
#     complete tree (mtime ranking got that exactly backwards);
#   - an empty or truncated marker must not abort the run (`read -r` on an
#     empty file returns non-zero, fatal under `set -e`);
#   - the hand-off restart is verified: a failed restart fails the run and
#     leaves the metric at `failed`, never `complete`;
#   - a failed restart is retried: the flip already moved `current`, so a
#     restart-completion marker (not just active + complete) gates the no-op
#     exit, or the retry would never restart the server;
#   - a stale-marked tree (wrong repo/excl) is a partial and is removed, never
#     counted as a rollback candidate that can evict a complete older tree;
#   - a restart retry skips the pre-flip prune: the server is still on an older
#     complete tree, so the pre-flip prune (which protects only the flipped
#     target) must not delete that rollback material before the restart is
#     verified;
#   - a stale restart-completion marker is invalidated before any non-no-op
#     run: a marker from an earlier successful restart of the same revision
#     must not authorize a no-op after a re-fetch with a stale tree marker and
#     a failed restart (case 17);
#   - the pre-flip prune protects the last verified-restart tree (the revision
#     in the restart marker), so a fetch on a path where that tree is older
#     than `active` cannot delete rollback material the running server may
#     still be bound to (case 18);
#   - an unsafe revision in the intent ('feature/x', '../x', '-x', 'x y') is
#     refused before any fetch or restart (case 19);
#   - an inactive/masked role unit is not try-restarted or required to become
#     active: the flip, prune, marker and complete metric still succeed, with
#     zero try-restart calls (case 20);
#   - the post-restart verification is evidence, not hope: a unit that comes
#     back failed, in auto-restart, or never at all (stuck activating with an
#     unchanged ExecMainStartTimestamp) fails the run with the metric at
#     `failed`, `current` already flipped and no restart marker (cases
#     21-23);
#   - an unknowable live tree (`current` is not a symlink) while a server
#     unit is active skips the pre-flip prune, so rollback material cannot be
#     deleted out from under the running container (case 24).
#   - with no restart marker at all, the pre-flip prune is skipped even when
#     `current` IS a symlink: the tree the running server is bound to is
#     unknown (a flip whose restart never completed), so the prune must not
#     delete rollback material (case 25).
#
# Nothing here needs root, network, or a GPU. The stubs are shell scripts
# that log their argv and obey scenario state files under $WORK; the script
# under test is the one Nix renders, with only the two absolute binary paths
# rewritten. The rendered unit bakes modelsBaseDir and metricsTextfileDir to
# temp paths, and CRUCIBLE_INTENT_FILE points at a temp intent file.

set -u
cd "$(dirname "$0")/.." || exit 1
REPO="$PWD"

status=0
ok() { echo "ok: $*"; }
fail() { echo "NOT OK: $*"; status=1; }

# Resolve <nixpkgs> from the flake's locked input, same as the other suites.
if [ -z "${NIX_PATH:-}" ] || ! nix-instantiate --eval --expr 'toString <nixpkgs>' >/dev/null 2>&1; then
  nixpkgs_pinned="$(nix eval --impure --raw --expr \
    "(builtins.getFlake (toString \"$REPO\")).inputs.nixpkgs.outPath")" || {
    echo "FAIL: could not resolve the flake's nixpkgs input"; exit 1; }
  export NIX_PATH="nixpkgs=${nixpkgs_pinned}"
fi

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

STUB="$WORK/stub"
CALLS="$WORK/hf.log"
CALLS_SYSTEMCTL="$WORK/systemctl.log"
MODELS="$WORK/models"
INTENT="$WORK/intent"
METRICS="$WORK/metrics"
PROFILE_DIR="$MODELS/glm5"
mkdir -p "$STUB"

PROFILE="glm5"
REPO_ID="turboderp/GLM-5.3-Flash-exl3"
REV_A="$(printf 'a%.0s' $(seq 40))"
REV_B="$(printf 'b%.0s' $(seq 40))"
REV_C="$(printf 'c%.0s' $(seq 40))"
REV_D="$(printf 'd%.0s' $(seq 40))"

# Must match the marker grammar in nixos/module.nix; pinned by the cases
# below, so a grammar change has to update this file too.
MARKER_NAME=".crucible-weights-complete"
RESTART_MARKER_NAME=".crucible-restart-ok"
expected_marker() { printf 'rev=%s|repo=%s|excl=\n' "$1" "$REPO_ID"; }

# --- render and build the real script ---------------------------------------
# nix-build, NOT nix-instantiate --eval: a derivation read from an eval does
# not register its output. modelsBaseDir and metricsTextfileDir are baked to
# temp paths so the rendered script operates entirely inside $WORK.
cat > "$WORK/expr.nix" <<EOF
let
  ev = import <nixpkgs/nixos/lib/eval-config.nix> {
    system = "x86_64-linux";
    modules = [
      $REPO/nixos/module.nix
      { system.stateVersion = "26.05"; }
      {
        services.crucible = {
          enable = true;
          modelsBaseDir = "$MODELS";
          modelProfile = "$PROFILE";
          metricsTextfileDir = "$METRICS";
          download.versionsToKeep = 2;   # keep = 1 older tree after a flip
        };
      }
    ];
  };
in ev.config.systemd.services."crucible-weights".serviceConfig.ExecStart
EOF
SCRIPT="$(nix-build "$WORK/expr.nix" --no-out-link 2>"$WORK/build.err")" || {
  fail "could not render/build the weights sync script"
  sed 's/^/    /' "$WORK/build.err"
  exit 1
}
ok "rendered and built the real weights sync script ($SCRIPT)"

# --- the baked binary paths must be the packages the module names ----------
# The pull suite realises its store paths before stubbing them; the hf
# package is a large Python closure and realising it in a test would cost
# more than it proves. Instead the paths are compared against the pinned
# nixpkgs' own outPaths: that catches exactly the failure class the realise
# rule exists for (a store path no derivation produces, e.g. the
# ${pkgs.util-linux}/bin/env mistake), without the download.
HF_BIN="$(grep -oE '/nix/store/[^ "]+/bin/hf' "$SCRIPT" | head -1)"
SYSTEMCTL_BIN="$(grep -oE '/nix/store/[^ "]+/bin/systemctl' "$SCRIPT" | head -1)"
[ -n "$HF_BIN" ] || fail "no hf path in the script"
[ -n "$SYSTEMCTL_BIN" ] || fail "no systemctl path in the script"
HF_EXPECT="$(nix-instantiate --eval --expr \
  "(import <nixpkgs> { system = \"x86_64-linux\"; }).python3Packages.huggingface-hub.outPath + \"/bin/hf\"" 2>/dev/null)"
SYSTEMCTL_EXPECT="$(nix-instantiate --eval --expr \
  "(import <nixpkgs> { system = \"x86_64-linux\"; }).systemd.outPath + \"/bin/systemctl\"" 2>/dev/null)"
HF_EXPECT="$(printf '%s' "$HF_EXPECT" | tr -d '"')"
SYSTEMCTL_EXPECT="$(printf '%s' "$SYSTEMCTL_EXPECT" | tr -d '"')"
if [ "$HF_BIN" = "$HF_EXPECT" ]; then
  ok "hf is the pinned huggingface-hub binary ($HF_BIN)"
else
  fail "hf path [$HF_BIN] is not the pinned huggingface-hub binary [$HF_EXPECT]"
fi
if [ "$SYSTEMCTL_BIN" = "$SYSTEMCTL_EXPECT" ]; then
  ok "systemctl is the pinned systemd binary ($SYSTEMCTL_BIN)"
else
  fail "systemctl path [$SYSTEMCTL_BIN] is not the pinned systemd binary [$SYSTEMCTL_EXPECT]"
fi

# Rewrite the two binaries to stubs. Nothing else may name a store binary:
# line 1 is the shebang, which runs bash and is deliberately left alone.
sed -e "s|$HF_BIN|$STUB/hf|g" \
    -e "s|$SYSTEMCTL_BIN|$STUB/systemctl|g" \
    "$SCRIPT" > "$WORK/sync.sh"
chmod +x "$WORK/sync.sh"
if grep -qE '/nix/store/[^ "]+/bin/' <<< "$(tail -n +2 "$WORK/sync.sh")"; then
  fail "a store binary path survived the stub rewrite"
  tail -n +2 "$WORK/sync.sh" | grep -oE '/nix/store/[^ "]+/bin/[a-z-]+' | sort -u | sed 's/^/    /'
else
  ok "only the shebang references the store after the rewrite"
fi

# --- stubs -------------------------------------------------------------------
# Scenario state files under $WORK:
#   hf_fail      exists => `hf download` exits 1
#   intent_move  exists => copied over the intent file when hf runs, modelling
#               a bump that lands mid-fetch
#   restart_fail exists => try-restart exits 1
#   role_inactive   exists => is-active fails (inactive/masked role unit)
#   role_failed     exists => show reports ActiveState=failed
#   role_auto_restart exists => after a restart, show reports activating /
#               auto-restart
#   role_stuck      exists => after a restart, show reports activating / start
#               with a FIXED ExecMainStartTimestamp (never comes back)
cat > "$STUB/hf" <<'STUB'
#!/usr/bin/env bash
# Log the argv, then model a download: create the --local-dir and put a
# payload file in it, so the marker write after the fetch has something to
# sit beside. A failed download must leave the tree WITHOUT a marker; the
# script's marker write is what proves the difference.
printf 'hf %s\n' "$*" >> "$CALLS"
if [ -f "$WORK/intent_move" ]; then
  cp "$WORK/intent_move" "$CRUCIBLE_INTENT_FILE"
fi
if [ -f "$WORK/hf_fail" ]; then
  echo "stub hf: download failed" >&2
  exit 1
fi
_dir=""
_prev=""
for _a in "$@"; do
  if [ "$_prev" = "--local-dir" ]; then _dir="$_a"; fi
  _prev="$_a"
done
[ -n "$_dir" ] || { echo "stub hf: no --local-dir" >&2; exit 1; }
mkdir -p "$_dir"
printf 'payload\n' > "$_dir/model-00001-of-00001.exl3"
exit 0
STUB

cat > "$STUB/systemctl" <<'STUB'
#!/usr/bin/env bash
# Record argv BOUNDARIES, not a joined string. try-restart obeys restart_fail
# and bumps a counter the ExecMainStartTimestamp reads, so the sync's
# verification loop can tell a new instance from the old one; is-active
# succeeds unless role_inactive models an inactive/masked role unit; show
# answers the verification probes from the scenario files.
printf 'systemctl' >> "$CALLS_SYSTEMCTL"
for _a in "$@"; do printf ' [%s]' "$_a" >> "$CALLS_SYSTEMCTL"; done
printf '\n' >> "$CALLS_SYSTEMCTL"
case "$1" in
  try-restart)
    echo $(( $(cat "$WORK/restart_count" 2>/dev/null || echo 0) + 1 )) > "$WORK/restart_count"
    [ -f "$WORK/restart_fail" ] && exit 1
    exit 0 ;;
  is-active) [ -f "$WORK/role_inactive" ] && exit 1; exit 0 ;;
  show)
    prop=""
    for _a in "$@"; do case "$_a" in --property=*) prop="${_a#--property=}";; esac; done
    _count="$(cat "$WORK/restart_count" 2>/dev/null || echo 0)"
    case "$prop" in
      ActiveState)
        if [ -f "$WORK/role_failed" ]; then echo failed
        elif [ -f "$WORK/role_auto_restart" ] && [ "$_count" -ge 1 ]; then echo activating
        elif [ -f "$WORK/role_stuck" ] && [ "$_count" -ge 1 ]; then echo activating
        else echo active; fi ;;
      SubState)
        if [ -f "$WORK/role_failed" ]; then echo failed
        elif [ -f "$WORK/role_auto_restart" ] && [ "$_count" -ge 1 ]; then echo auto-restart
        elif [ -f "$WORK/role_stuck" ] && [ "$_count" -ge 1 ]; then echo start
        else echo running; fi ;;
      ExecMainStartTimestamp)
        # The timestamp must CHANGE when a restart is issued, or the
        # verification cannot tell the new instance from the old one still
        # draining. role_stuck models a unit that never comes back: fixed
        # timestamp, never active.
        if [ -f "$WORK/role_stuck" ]; then echo "ts-stuck"
        else echo "ts-$_count"; fi ;;
      *) echo "" ;;
    esac
    exit 0 ;;
  *) printf 'unexpected systemctl call: %s\n' "$*" >> "$WORK/error.log"; exit 1 ;;
esac
STUB

cat > "$STUB/sleep" <<'STUB'
#!/usr/bin/env bash
# The restart-verification backoff, made instant for the harness. Deliberately
# silent: the call log belongs to hf/systemctl assertions, and the timeout
# cases assert on the exit code and the stderr message, not on the sleep count.
exit 0
STUB

chmod +x "$STUB/hf" "$STUB/systemctl" "$STUB/sleep"

# --- harness -----------------------------------------------------------------
reset() {
  : > "$CALLS"; : > "$CALLS_SYSTEMCTL"; rm -f "$WORK/error.log"
  rm -f "$WORK/hf_fail" "$WORK/restart_fail" "$WORK/intent_move" "$WORK/role_inactive"
  rm -f "$WORK/role_failed" "$WORK/role_auto_restart" "$WORK/role_stuck" "$WORK/restart_count"
  rm -rf "$MODELS" "$METRICS"
  mkdir -p "$MODELS"
  write_intent "$PROFILE" "$REV_A"
}

write_intent() { printf '%s\n%s\n' "$1" "$2" > "$INTENT"; }

seed_tree() { # rev, marker-content-or-EMPTY, mtime-override-or-empty
  local dir="$PROFILE_DIR/versions/$1"
  local mtime="${3:-}"
  mkdir -p "$dir"
  printf 'payload\n' > "$dir/model-00001-of-00001.exl3"
  if [ "$2" != EMPTY ]; then
    printf '%s\n' "$2" > "$dir/$MARKER_NAME"
  fi
  if [ -n "$mtime" ]; then
    # Touch only paths that exist: `touch` CREATES missing files, which would
    # hand an EMPTY-marker tree a marker file and misclassify it as complete.
    local f
    for f in "$dir" "$dir/model-00001-of-00001.exl3" "$dir/$MARKER_NAME"; do
      [ -e "$f" ] && touch -d "$mtime" "$f"
    done
  fi
}

run_script() {
  CRUCIBLE_PROFILE_DIR="$PROFILE_DIR" CRUCIBLE_INTENT_FILE="$INTENT" \
  WORK="$WORK" CALLS="$CALLS" CALLS_SYSTEMCTL="$CALLS_SYSTEMCTL" \
  PATH="$STUB:$PATH" \
  bash "$WORK/sync.sh" >"$WORK/out" 2>"$WORK/err"
  RC=$?
  if [ -n "${VERBOSE:-}" ]; then
    sed 's/^/  | /' "$WORK/out"; sed 's/^/  ! /' "$WORK/err"
  fi
}

expect_eq() { # label expected actual
  if [ "$2" = "$3" ]; then ok "$1 = $3"; else fail "$1: expected [$2], got [$3]"; fi
}

current_target() {
  if [ -L "$PROFILE_DIR/current" ]; then
    basename "$(readlink "$PROFILE_DIR/current")"
  else
    echo "<none>"
  fi
}

marker_of() { # rev -> marker content or <absent>
  if [ -r "$PROFILE_DIR/versions/$1/$MARKER_NAME" ]; then
    head -n 1 "$PROFILE_DIR/versions/$1/$MARKER_NAME"
  else
    echo "<absent>"
  fi
}

restart_marker_of() { # -> revision recorded as restarted, or <absent>
  if [ -r "$PROFILE_DIR/$RESTART_MARKER_NAME" ]; then
    head -n 1 "$PROFILE_DIR/$RESTART_MARKER_NAME"
  else
    echo "<absent>"
  fi
}

metric_state() {
  if [ -r "$METRICS/crucible-weights.prom" ]; then
    sed -nE 's/.*state="([a-z]+)".*/\1/p' "$METRICS/crucible-weights.prom" | head -1
  else
    echo "<none>"
  fi
}

metric_desired_revision() {
  if [ -r "$METRICS/crucible-weights.prom" ]; then
    sed -n 's/^crucible_weights_desired_revision_info{revision="\([^"]*\)"} 1$/\1/p' \
      "$METRICS/crucible-weights.prom" | head -1
  else
    echo "<none>"
  fi
}

metric_current_revision() {
  if [ -r "$METRICS/crucible-weights.prom" ]; then
    sed -n 's/^crucible_weights_current_revision_info{revision="\([^"]*\)"} 1$/\1/p' \
      "$METRICS/crucible-weights.prom" | head -1
  else
    echo "<none>"
  fi
}

hf_calls() { grep -c '^hf ' "$CALLS" 2>/dev/null || true; }
restart_calls() { grep -c 'try-restart' "$CALLS_SYSTEMCTL" 2>/dev/null || true; }

echo "--- 1) first sync: fetch, marker, flip, restart, complete ---"
reset
run_script
expect_eq "exit code" 0 "$RC"
expect_eq "hf called once" 1 "$(hf_calls)"
expect_eq "hf argv" "hf download $REPO_ID --revision $REV_A --local-dir $PROFILE_DIR/versions/$REV_A" "$(cat "$CALLS")"
expect_eq "marker content" "$(expected_marker "$REV_A")" "$(marker_of "$REV_A")"
expect_eq "current -> fetched tree" "$REV_A" "$(current_target)"
expect_eq "restart command" "systemctl [try-restart] [crucible.service]" "$(grep 'try-restart' "$CALLS_SYSTEMCTL" | head -1)"
expect_eq "metric state" "complete" "$(metric_state)"
if [ ! -f "$WORK/error.log" ]; then ok "no unexpected stub calls"; else fail "unexpected stub calls"; cat "$WORK/error.log"; fi

echo "--- 2) re-run with the same intent: complete tree already live, no fetch ---"
run_script
expect_eq "exit code" 0 "$RC"
expect_eq "no second fetch" 1 "$(hf_calls)"
expect_eq "no second restart" 1 "$(restart_calls)"
if grep -qF 'already active and complete' "$WORK/out"; then
  ok "stdout reports the no-op"
else
  fail "stdout lacks the no-op report"; sed 's/^/  | /' "$WORK/out"
fi

echo "--- 3) rollback: intent returns to an older COMPLETE tree: re-point, no fetch ---"
# The regression case: the old script saw the matching marker and exited
# "complete", leaving `current` on the newer tree forever — rollback was a
# permanent no-op.
seed_tree "$REV_B" "$(expected_marker "$REV_B")"
ln -sfn "$PROFILE_DIR/versions/$REV_B" "$PROFILE_DIR/current"
run_script   # intent is still REV_A from reset
expect_eq "exit code" 0 "$RC"
expect_eq "no fetch for the complete tree" 1 "$(hf_calls)"
expect_eq "current re-pointed to the rollback target" "$REV_A" "$(current_target)"
if [ "$(restart_calls)" -ge 2 ]; then
  ok "restart issued for the rollback ($(restart_calls) total)"
else
  fail "rollback did not restart the server"
fi
expect_eq "metric state" "complete" "$(metric_state)"

echo "--- 4) crash between marker write and flip: complete tree, no current ---"
# The tree was fetched and marked, but the run died before `mv -T`. The next
# run must finish the flip WITHOUT re-fetching.
rm -f "$PROFILE_DIR/current"
run_script
expect_eq "exit code" 0 "$RC"
expect_eq "no re-fetch" 1 "$(hf_calls)"
expect_eq "flip completed" "$REV_A" "$(current_target)"

echo "--- 5) stale marker (different exclusion set): re-fetch, marker rewritten ---"
reset
seed_tree "$REV_A" "rev=$REV_A|repo=$REPO_ID|excl=old-pattern"
run_script
expect_eq "exit code" 0 "$RC"
expect_eq "stale marker forced a fetch" 1 "$(hf_calls)"
expect_eq "marker rewritten" "$(expected_marker "$REV_A")" "$(marker_of "$REV_A")"
expect_eq "current -> tree" "$REV_A" "$(current_target)"

echo "--- 6) empty marker file: treated as incomplete, NOT a script abort ---"
# `read -r firstLine < empty` returns non-zero, which is fatal under `set -e`;
# the marker read must survive a truncated marker.
reset
seed_tree "$REV_A" EMPTY
: > "$PROFILE_DIR/versions/$REV_A/$MARKER_NAME"
run_script
expect_eq "exit code" 0 "$RC"
expect_eq "empty marker forced a fetch" 1 "$(hf_calls)"
expect_eq "marker written after re-fetch" "$(expected_marker "$REV_A")" "$(marker_of "$REV_A")"

echo "--- 7) prune: a NEWER partial must never evict an OLDER complete tree ---"
# versionsToKeep=2 => one older tree survives a flip. Seed a complete REV_A
# (older mtime, live) and a markerless REV_B (newer mtime). The partial must
# be removed outright; REV_A must survive as rollback material.
reset
write_intent "$PROFILE" "$REV_C"
seed_tree "$REV_A" "$(expected_marker "$REV_A")" "2020-01-01 00:00:00"
seed_tree "$REV_B" EMPTY "2030-01-01 00:00:00"
ln -sfn "$PROFILE_DIR/versions/$REV_A" "$PROFILE_DIR/current"
run_script
expect_eq "exit code" 0 "$RC"
if [ ! -d "$PROFILE_DIR/versions/$REV_B" ]; then
  ok "newer partial tree removed"
else
  fail "the newer partial tree survived the prune"
fi
if [ -d "$PROFILE_DIR/versions/$REV_A" ]; then
  ok "older COMPLETE tree kept as rollback material"
else
  fail "the older complete tree was evicted by the newer partial"
fi
expect_eq "current -> newest intent" "$REV_C" "$(current_target)"
expect_eq "metric state" "complete" "$(metric_state)"

echo "--- 8) intent names a different profile: refuse, fetch nothing ---"
reset
write_intent "flash-next" "$REV_A"
run_script
expect_eq "exit code" 1 "$RC"
expect_eq "no fetch" 0 "$(hf_calls)"
if grep -qF 'refusing' "$WORK/err"; then
  ok "stderr explains the refusal"
else
  fail "stderr lacks the refusal"; sed 's/^/  ! /' "$WORK/err"
fi

echo "--- 9) empty revision in the intent: refuse, fetch nothing ---"
reset
write_intent "$PROFILE" ""
run_script
expect_eq "exit code" 1 "$RC"
expect_eq "no fetch" 0 "$(hf_calls)"

echo "--- 10) fetch failure: non-zero exit, no marker, no flip, metric failed ---"
reset
touch "$WORK/hf_fail"
run_script
if [ "$RC" -eq 0 ]; then fail "a failed fetch exited 0"; else ok "failed fetch exits non-zero (rc=$RC)"; fi
expect_eq "no marker on a failed fetch" "<absent>" "$(marker_of "$REV_A")"
expect_eq "no flip on a failed fetch" "<none>" "$(current_target)"
expect_eq "metric state" "failed" "$(metric_state)"

echo "--- 11) restart failure: non-zero exit, metric failed, flip already safe ---"
reset
touch "$WORK/restart_fail"
run_script
if [ "$RC" -eq 0 ]; then fail "a failed restart exited 0"; else ok "failed restart exits non-zero (rc=$RC)"; fi
expect_eq "flip happened (the tree is on disk)" "$REV_A" "$(current_target)"
expect_eq "metric reports failed, not complete" "failed" "$(metric_state)"
expect_eq "marker written (fetch itself succeeded)" "$(expected_marker "$REV_A")" "$(marker_of "$REV_A")"

echo "--- 12) intent moves mid-run: requeue, exit non-zero, metric pending ---"
reset
printf '%s\n%s\n' "$PROFILE" "$REV_B" > "$WORK/intent_move"
run_script
if [ "$RC" -eq 0 ]; then fail "a mid-run intent change exited 0"; else ok "mid-run intent change exits non-zero (rc=$RC)"; fi
expect_eq "current -> the revision that was fetched" "$REV_A" "$(current_target)"
expect_eq "metric state" "pending" "$(metric_state)"
expect_eq "metric desired revision is the new intent" "$REV_B" "$(metric_desired_revision)"
expect_eq "metric current revision is the fetched one" "$REV_A" "$(metric_current_revision)"
if grep -qF 'requeueing' "$WORK/err"; then
  ok "stderr explains the requeue"
else
  fail "stderr lacks the requeue explanation"; sed 's/^/  ! /' "$WORK/err"
fi

echo "--- 13) unreadable intent: exit 1, nothing touched ---"
reset
rm -f "$INTENT"
run_script
expect_eq "exit code" 1 "$RC"
expect_eq "no fetch" 0 "$(hf_calls)"
expect_eq "no restart" 0 "$(restart_calls)"

echo "--- 14) restart retry: a failed restart is retried, not skipped as complete ---"
# The flip happens before the restart, so after a failed restart the live tree
# is already active and complete. Without the restart-completion marker the
# next run took the no-op path and never re-issued the restart at all.
reset
touch "$WORK/restart_fail"
run_script
if [ "$RC" -eq 0 ]; then fail "a failed restart exited 0"; else ok "first run fails on the restart (rc=$RC)"; fi
expect_eq "first run fetched once" 1 "$(hf_calls)"
rm -f "$WORK/restart_fail"
run_script
expect_eq "exit code" 0 "$RC"
expect_eq "no additional fetch on retry" 1 "$(hf_calls)"
if [ "$(restart_calls)" -ge 2 ]; then
  ok "restart issued again on retry ($(restart_calls) total)"
else
  fail "retry skipped the restart (only $(restart_calls) call)"
fi
expect_eq "metric state" "complete" "$(metric_state)"
expect_eq "restart marker records the revision" "$REV_A" "$(restart_marker_of)"

echo "--- 15) prune: a stale-marked tree is a partial, never a rollback candidate ---"
# versionsToKeep=2 => one older tree survives a flip. Seed an older COMPLETE
# REV_A (matching marker) and a NEWER REV_B whose marker names another repo
# and exclusion set. A non-empty marker alone is not rollback material: the
# stale-marked tree must be removed outright and must not evict REV_A.
reset
write_intent "$PROFILE" "$REV_C"
seed_tree "$REV_A" "$(expected_marker "$REV_A")" "2020-01-01 00:00:00"
seed_tree "$REV_B" "rev=$REV_B|repo=other/Repo|excl=stale" "2030-01-01 00:00:00"
ln -sfn "$PROFILE_DIR/versions/$REV_A" "$PROFILE_DIR/current"
run_script
expect_eq "exit code" 0 "$RC"
if [ ! -d "$PROFILE_DIR/versions/$REV_B" ]; then
  ok "stale-marked tree removed"
else
  fail "the stale-marked tree was treated as rollback material"
fi
if [ -d "$PROFILE_DIR/versions/$REV_A" ]; then
  ok "older COMPLETE tree retained as rollback material"
else
  fail "the older complete tree was evicted by the newer stale-marked tree"
fi
expect_eq "current -> newest intent" "$REV_C" "$(current_target)"
expect_eq "metric state" "complete" "$(metric_state)"

echo "--- 16) restart retry must not pre-prune the tree the old server is bound to ---"
# versionsToKeep=2 => one older tree survives. After a flip to REV_C, a failed
# restart leaves `current` on REV_C while the still-running server is bound to
# an older complete tree. The retry skips the fetch (active IS the complete
# target), so a pre-flip prune would protect only `$active` = REV_C and, with
# keep=1, delete the older rollback tree the server may still be running on
# (REV_B here; newer REV_A survives either way). The pre-flip prune must be
# skipped on the restart-retry path; the post-flip prune may then enforce
# retention after the restart is verified.
reset
write_intent "$PROFILE" "$REV_C"
seed_tree "$REV_C" "$(expected_marker "$REV_C")"
seed_tree "$REV_A" "$(expected_marker "$REV_A")" "2030-01-01 00:00:00"
seed_tree "$REV_B" "$(expected_marker "$REV_B")" "2020-01-01 00:00:00"
ln -sfn "$PROFILE_DIR/versions/$REV_C" "$PROFILE_DIR/current"
touch "$WORK/restart_fail"
run_script
if [ "$RC" -eq 0 ]; then fail "a failed restart exited 0"; else ok "failed restart exits non-zero (rc=$RC)"; fi
expect_eq "no fetch on the restart retry" 0 "$(hf_calls)"
expect_eq "current remains the flipped target" "$REV_C" "$(current_target)"
expect_eq "metric reports failed" "failed" "$(metric_state)"
expect_eq "restart marker not recorded while the restart fails" "<absent>" "$(restart_marker_of)"
if [ -d "$PROFILE_DIR/versions/$REV_B" ]; then
  ok "older tree the running server may be bound to survived the retry"
else
  fail "the retry's pre-flip prune deleted the older rollback tree"
fi
if [ -d "$PROFILE_DIR/versions/$REV_A" ]; then
  ok "newer rollback candidate survived the retry"
else
  fail "the newer rollback candidate was pruned on the retry"
fi
rm -f "$WORK/restart_fail"
run_script
expect_eq "exit code" 0 "$RC"
expect_eq "still no fetch" 0 "$(hf_calls)"
expect_eq "metric state" "complete" "$(metric_state)"
expect_eq "current -> the verified target" "$REV_C" "$(current_target)"
expect_eq "restart marker records the revision" "$REV_C" "$(restart_marker_of)"
if [ -d "$PROFILE_DIR/versions/$REV_A" ] && [ ! -d "$PROFILE_DIR/versions/$REV_B" ]; then
  ok "post-flip prune enforced retention after the verified restart"
else
  fail "post-flip prune did not enforce retention after the restart"
fi

echo "--- 17) stale restart marker is invalidated: no wrong no-op after refetch + failed restart ---"
# A marker from an earlier successful restart of REV_A must not authorize a
# skip when the live tree's marker is stale (re-fetch needed) and the restart
# then fails. The marker is removed before the fetch, so run 2 retries the
# restart instead of treating the revision as already-restarted.
reset
seed_tree "$REV_A" "rev=$REV_A|repo=$REPO_ID|excl=old"
ln -sfn "$PROFILE_DIR/versions/$REV_A" "$PROFILE_DIR/current"
printf '%s\n' "$REV_A" > "$PROFILE_DIR/$RESTART_MARKER_NAME"
write_intent "$PROFILE" "$REV_A"
touch "$WORK/restart_fail"
run_script
if [ "$RC" -eq 0 ]; then fail "a stale restart marker allowed a wrong no-op"; else ok "run 1 fails on the restart (rc=$RC)"; fi
expect_eq "one fetch (stale tree marker rewritten)" 1 "$(hf_calls)"
expect_eq "marker rewritten" "$(expected_marker "$REV_A")" "$(marker_of "$REV_A")"
expect_eq "metric reports failed" "failed" "$(metric_state)"
expect_eq "stale restart marker invalidated" "<absent>" "$(restart_marker_of)"
rm -f "$WORK/restart_fail"
run_script
expect_eq "exit code" 0 "$RC"
expect_eq "no extra fetch on retry" 1 "$(hf_calls)"
if [ "$(restart_calls)" -ge 2 ]; then
  ok "restart retried after invalidation ($(restart_calls) total)"
else
  fail "retry skipped the restart (only $(restart_calls) call)"
fi
expect_eq "metric state" "complete" "$(metric_state)"
expect_eq "restart marker records the revision" "$REV_A" "$(restart_marker_of)"

echo "--- 18) pre-flip prune protects the last verified-restart tree ---"
# versionsToKeep=2 (keep=1). The server's last verified-restart tree is REV_B
# (older mtime), `current` points at REV_C after a later failed restart (so the
# marker for B was kept, not invalidated: the target revision differs), and
# REV_C's tree marker is stale, so needFetch=1 and the pre-flip prune runs.
# Without protecting the restart marker's revision, the newer complete REV_A
# would be kept and REV_B deleted even though it is the last tree the running
# server was verified on.
reset
write_intent "$PROFILE" "$REV_C"
seed_tree "$REV_A" "$(expected_marker "$REV_A")" "2030-01-01 00:00:00"
seed_tree "$REV_B" "$(expected_marker "$REV_B")" "2020-01-01 00:00:00"
seed_tree "$REV_C" "rev=$REV_C|repo=$REPO_ID|excl=stale"
ln -sfn "$PROFILE_DIR/versions/$REV_C" "$PROFILE_DIR/current"
printf '%s\n' "$REV_B" > "$PROFILE_DIR/$RESTART_MARKER_NAME"
touch "$WORK/restart_fail"
run_script
if [ "$RC" -eq 0 ]; then fail "a failed restart exited 0"; else ok "failed restart exits non-zero (rc=$RC)"; fi
expect_eq "one fetch (stale tree marker)" 1 "$(hf_calls)"
expect_eq "metric reports failed" "failed" "$(metric_state)"
expect_eq "restart marker preserved for the last verified tree" "$REV_B" "$(restart_marker_of)"
if [ -d "$PROFILE_DIR/versions/$REV_B" ]; then
  ok "last verified-restart tree survived the pre-flip prune"
else
  fail "the pre-flip prune deleted the last verified-restart tree"
fi

echo "--- 19) unsafe revision in the intent: refuse before fetch or restart ---"
# The runtime guard must mirror the eval regex [A-Za-z0-9][A-Za-z0-9._-]*
# exactly: a leading non-alphanumeric ('-x', '../x') or ANY character outside
# the allowed set ('/' in feature/x, a space in 'x y') is refused.
for badrev in "feature/x" "../x" "-x" "x y"; do
  reset
  write_intent "$PROFILE" "$badrev"
  run_script
  expect_eq "unsafe '$badrev': exit code" 1 "$RC"
  expect_eq "unsafe '$badrev': no fetch" 0 "$(hf_calls)"
  expect_eq "unsafe '$badrev': no restart" 0 "$(restart_calls)"
  if [ "$(current_target)" = "<none>" ]; then
    ok "unsafe '$badrev': current untouched"
  else
    fail "unsafe '$badrev': current changed to $(current_target)"
  fi
done

echo "--- 20) inactive/masked role unit: skip restart, still flip/prune/mark/complete ---"
# is-active fails (unit inactive or masked). The sync must not call
# try-restart or require the unit to become active; the flip is safe and the
# next unit start will run current. Completion metric and restart marker still
# record the revision.
reset
touch "$WORK/role_inactive"
run_script
expect_eq "exit code" 0 "$RC"
expect_eq "fetch happened once" 1 "$(hf_calls)"
expect_eq "current -> fetched tree" "$REV_A" "$(current_target)"
expect_eq "zero try-restart calls" 0 "$(restart_calls)"
expect_eq "metric state" "complete" "$(metric_state)"
expect_eq "restart marker records the revision" "$REV_A" "$(restart_marker_of)"
if grep -qF 'no active server unit' "$WORK/out"; then
  ok "stdout reports the skipped restart"
else
  fail "stdout lacks the skipped-restart report"; sed 's/^/  | /' "$WORK/out"
fi

echo "--- 21) restart verification: a unit that comes back failed fails the run ---"
# try-restart exits 0 even when the new instance dies. The sync must not take
# that as success: ActiveState=failed after the restart fails the run, with
# `current` already flipped (the tree is on disk) and no restart marker.
reset
touch "$WORK/role_failed"
run_script
if [ "$RC" -eq 0 ]; then fail "a restart that left the unit failed exited 0"; else ok "failed-after-restart exits non-zero (rc=$RC)"; fi
expect_eq "flip happened before the verification" "$REV_A" "$(current_target)"
expect_eq "metric reports failed" "failed" "$(metric_state)"
expect_eq "no restart marker for an unverified restart" "<absent>" "$(restart_marker_of)"
if grep -qF 'failed or in auto-restart' "$WORK/err"; then
  ok "stderr explains the verification failure"
else
  fail "stderr lacks the verification explanation"; sed 's/^/  ! /' "$WORK/err"
fi

echo "--- 22) restart verification: auto-restart is a failed hand-off, not a slow one ---"
# A Restart=on-failure role unit shows SubState=auto-restart while it waits to
# be restarted; that must fail the run at once rather than burn the wait.
reset
touch "$WORK/role_auto_restart"
run_script
if [ "$RC" -eq 0 ]; then fail "an auto-restart unit exited 0"; else ok "auto-restart exits non-zero (rc=$RC)"; fi
expect_eq "metric reports failed" "failed" "$(metric_state)"
expect_eq "no restart marker" "<absent>" "$(restart_marker_of)"
expect_eq "current flipped (the tree is on disk)" "$REV_A" "$(current_target)"

echo "--- 23) restart verification: a unit that never comes back times out ---"
# Stuck activating with an UNCHANGED ExecMainStartTimestamp: the verification
# can never see a new instance, so the bounded wait must expire and fail the
# run instead of hanging or publishing `complete`.
reset
touch "$WORK/role_stuck"
export CRUCIBLE_RESTART_WAIT=1 CRUCIBLE_RESTART_INTERVAL=1
run_script
unset CRUCIBLE_RESTART_WAIT CRUCIBLE_RESTART_INTERVAL
if [ "$RC" -eq 0 ]; then fail "a stuck restart exited 0"; else ok "stuck restart exits non-zero (rc=$RC)"; fi
if grep -qF 'not confirmed active within' "$WORK/err"; then
  ok "stderr reports the verification timeout"
else
  fail "stderr lacks the timeout report"; sed 's/^/  ! /' "$WORK/err"
fi
expect_eq "metric reports failed" "failed" "$(metric_state)"
expect_eq "no restart marker" "<absent>" "$(restart_marker_of)"
expect_eq "current flipped (the tree is on disk)" "$REV_A" "$(current_target)"

echo "--- 24) unknowable live tree: the pre-flip prune is skipped while a unit is active ---"
# `current` is a real directory, not a symlink: the tree a running server is
# bound to cannot be determined, so the pre-flip prune (which protects only
# `$active` = "") could delete rollback material out from under the container.
# It must skip instead. The fetch then fails, so the post-flip prune never
# runs and both seeded trees must survive untouched.
reset
write_intent "$PROFILE" "$REV_C"
seed_tree "$REV_A" "$(expected_marker "$REV_A")" "2020-01-01 00:00:00"
seed_tree "$REV_B" "$(expected_marker "$REV_B")" "2030-01-01 00:00:00"
mkdir -p "$PROFILE_DIR/current"
touch "$WORK/hf_fail"
run_script
if [ "$RC" -eq 0 ]; then fail "a failed fetch with an unknowable live tree exited 0"; else ok "run fails on the fetch (rc=$RC)"; fi
if [ -d "$PROFILE_DIR/versions/$REV_A" ]; then
  ok "older complete tree survived the skipped pre-flip prune"
else
  fail "the pre-flip prune deleted rollback material while the live tree was unknowable"
fi
if [ -d "$PROFILE_DIR/versions/$REV_B" ]; then
  ok "newer complete tree survived"
else
  fail "the pre-flip prune deleted the newer tree too"
fi
expect_eq "metric reports failed" "failed" "$(metric_state)"
if grep -qF 'skipping the pre-flip prune' "$WORK/err"; then
  ok "stderr explains the skipped prune"
else
  fail "stderr lacks the skipped-prune explanation"; sed 's/^/  ! /' "$WORK/err"
fi

echo "--- 25) no verified restart: the pre-flip prune is skipped even when current IS a symlink ---"
# The reviewer's hole: the server runs on REV_A; a bump to REV_B was fetched
# and flipped, but power was lost before the restart completed (or the restart
# marker's write failed), so NO restart marker exists; the intent then moves
# to REV_C. `current` IS a symlink (liveKnown=1), so the unknowable-live
# guard does not fire, and a pre-flip prune protecting only {B, C, ""} has
# two unprotected marked candidates (A, D) and keep=1: it would delete the
# oldest — REV_A, the very tree the running server is still bound to. With no
# verified restart recorded, the tree the server runs on is unknown, so the
# pre-flip prune must skip. The fetch then fails, so the post-flip prune
# never runs and every seeded tree must survive.
reset
write_intent "$PROFILE" "$REV_C"
seed_tree "$REV_A" "$(expected_marker "$REV_A")" "2020-01-01 00:00:00"
seed_tree "$REV_B" "$(expected_marker "$REV_B")" "2021-01-01 00:00:00"
seed_tree "$REV_D" "$(expected_marker "$REV_D")" "2022-01-01 00:00:00"
ln -sfn "$PROFILE_DIR/versions/$REV_B" "$PROFILE_DIR/current"
touch "$WORK/hf_fail"
run_script
if [ "$RC" -eq 0 ]; then fail "a failed fetch with no restart marker exited 0"; else ok "run fails on the fetch (rc=$RC)"; fi
if [ -d "$PROFILE_DIR/versions/$REV_A" ]; then
  ok "the tree the running server is bound to survived (pre-flip prune skipped)"
else
  fail "the pre-flip prune deleted the tree the running server is bound to"
fi
if [ -d "$PROFILE_DIR/versions/$REV_D" ]; then
  ok "the second unprotected tree survived too"
else
  fail "the pre-flip prune deleted an unprotected tree with no restart marker"
fi
expect_eq "current untouched (fetch failed before the flip)" "$REV_B" "$(current_target)"
expect_eq "metric reports failed" "failed" "$(metric_state)"
if grep -qF 'skipping the pre-flip prune' "$WORK/err"; then
  ok "stderr explains the skipped prune"
else
  fail "stderr lacks the skipped-prune explanation"; sed 's/^/  ! /' "$WORK/err"
fi

echo
if [ -f "$WORK/error.log" ]; then
  fail "unexpected stub calls somewhere in the run"
  sed 's/^/    /' "$WORK/error.log"
fi

if [ $status -eq 0 ]; then echo "ALL PASS"; else echo "FAILURES PRESENT"; fi
exit $status