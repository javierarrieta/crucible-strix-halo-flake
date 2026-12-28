#!/usr/bin/env bash
#
# Executes the REAL pull script that the module renders, against stub
# podman/systemctl/runuser, and asserts on what the stubs were called with.
#
# This exists because tests/test-unit-invariance.sh is render-only: the pull
# unit's ExecStart is a writeShellScript store path, so no assertion in that
# harness can reach the script body. Everything that decides whether an
# inference server gets restarted onto new bytes — the manifest-digest offline
# fallback, the tag publish, the marker, the conditional restart — was
# invisible to it.
#
# Nothing here needs podman, root, or network. The stubs are shell scripts
# that log their argv and obey scenario state files under $WORK; the script
# under test is the one Nix renders, with only the absolute binary paths
# rewritten. `user` is non-root on purpose: that is the shape where the script
# has to drop privileges and still be able to restart the server.
#
# THE ONE RULE HERE: a stub may replace a binary, but only after this file has
# proved the path it replaced actually exists and is executable. Rewriting a
# path to something convenient because it is missing is how a broken store path
# reaches a production unit — that is exactly how `${pkgs.util-linux}/bin/env`,
# which no derivation produces, survived a first round of the halogen harness.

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
CALLS="$WORK/calls.log"
CALLS_SYSTEMCTL="$WORK/systemctl.log"
STATE="$WORK/state"
LOCALDIR="$WORK/local"
IDSDIR="$WORK/ids"
mkdir -p "$STUB" "$STATE" "$LOCALDIR" "$IDSDIR"

# Must match `localImage` in nixos/module.nix; pinned below so a rename cannot
# drift silently past this file.
LOCAL_IMAGE="localhost/crucible:pinned"
HEALTH_URL="http://127.0.0.1:8790/health"
HEALTH_HOST="localhost"
REAL_MV="$(command -v mv)"
# The user the unit declares and the script must drop to for podman. One place,
# used both as the injected CRUCIBLE_SERVICE_USER and as the asserted runuser
# target, so the two cannot drift apart.
SERVICE_USER="ollama"
IMAGE="ghcr.io/jaedync/crucible-strix-halo:v0.51.4@sha256:$(printf 'a%.0s' $(seq 64))"
DIGEST="sha256:$(printf 'a%.0s' $(seq 64))"
PINNED_ID="sha256:$(printf 'b%.0s' $(seq 64))"   # the image's config id: a
                                              # DIFFERENT hash from $DIGEST
BARE_IMAGE="ghcr.io/jaedync/crucible-strix-halo:v0.51.4"   # no @digest

if ! grep -qF "localImage = \"$LOCAL_IMAGE\";" nixos/module.nix; then
  fail "LOCAL_IMAGE in this test no longer matches localImage in nixos/module.nix"
fi

# --- render and build the real script ---------------------------------------
# nix-build, NOT nix-instantiate --eval: a derivation read from an eval does
# not register its output, so the store path would not be realisable. Same
# build-and-read pattern tests/test-unit-invariance.sh uses for the sync
# script. `user` is non-root so the rootless drop is exercised.
cat > "$WORK/expr.nix" <<EOF
let
  ev = import <nixpkgs/nixos/lib/eval-config.nix> {
    system = "x86_64-linux";
    modules = [
      $REPO/nixos/module.nix
      {
        services.crucible = {
          enable = true;
          modelsBaseDir = "/var/lib/crucible-models";
          modelProfile = "flash-next";
          user = "ollama";
          image = "$IMAGE";
        };
        users.groups.ollama = { };
        users.users.ollama = {
          isSystemUser = true;
          uid = 27002;
          group = "ollama";
        };
      }
    ];
  };
in ev.config.systemd.services."crucible-pull".serviceConfig.ExecStart
EOF
SCRIPT="$(nix-build "$WORK/expr.nix" --no-out-link 2>"$WORK/build.err")" || {
  fail "could not render/build the pull script"
  sed 's/^/    /' "$WORK/build.err"
  exit 1
}
ok "rendered and built the real pull script ($SCRIPT)"

# --- every absolute binary path must be real, then stubbed -------------------
assert_store_path_real() { # path
  # Realising a path INSIDE an output realises the whole output and returns 0
  # even when the named file is not part of it, so the realisable check only
  # fetches the store path; the executable test is what actually catches a path
  # no derivation output contains.
  nix-store --realise "$1" >/dev/null 2>&1 \
    || fail "$1 could not be realised from nixpkgs at all"
  if [ -x "$1" ]; then
    ok "real and executable: $(basename "$1")"
  else
    fail "$1 is not an executable file in the store (no derivation output contains it)"
    return 1
  fi
}

PODMAN_BIN="$(grep -oE '/nix/store/[^ "]+/bin/podman' "$SCRIPT" | head -1)"
SYSTEMCTL_BIN="$(grep -oE '/nix/store/[^ "]+/bin/systemctl' "$SCRIPT" | head -1)"
RUNUSER_BIN="$(grep -oE '/nix/store/[^ "]+/bin/runuser' "$SCRIPT" | head -1)"
ENV_BIN="$(grep -oE '/nix/store/[^ "]+/bin/env' "$SCRIPT" | head -1)"
CURL_BIN="$(grep -oE '/nix/store/[^ "]+/bin/curl' "$SCRIPT" | head -1 || true)"
DATE_BIN="$(grep -oE '/nix/store/[^ "]+/bin/date' "$SCRIPT" | head -1 || true)"
[ -n "$PODMAN_BIN" ]    || fail "no podman path in the script"
[ -n "$SYSTEMCTL_BIN" ] || fail "no systemctl path in the script"
[ -n "$RUNUSER_BIN" ]   || fail "no runuser path in the script"
[ -n "$ENV_BIN" ]       || fail "no env path in the script"
for p in "$PODMAN_BIN" "$SYSTEMCTL_BIN" "$RUNUSER_BIN" "$ENV_BIN"; do
  [ -n "$p" ] && assert_store_path_real "$p"
done
if [ -n "$CURL_BIN" ]; then
  assert_store_path_real "$CURL_BIN"
fi
if [ -n "$DATE_BIN" ]; then
  assert_store_path_real "$DATE_BIN"
fi

# Fix guard: a bare `runuser` is not on a unit's PATH, so every invocation must
# be a store path. See the podman() comment in nixos/module.nix for why the
# unit PATH cannot be relied on; comments are excluded, at any indent.
if grep -qE '(^|[^/[:alnum:]])runuser([[:space:]]|$)' <<< "$(grep -vE '^[[:space:]]*#' "$SCRIPT")"; then
  fail "the script invokes runuser by bare name; it will not resolve in the unit"
else
  ok "runuser is invoked by store path, not by bare name"
fi

# The drop runs podman through `env` to set HOME/XDG_RUNTIME_DIR. The path was
# proved real above; it is still rewritten so the stub log sees the podman call
# itself rather than a host binary in the middle.
stubify() { # script out
  local curl_rewrite=()
  local date_rewrite=()
  if [ -n "$CURL_BIN" ]; then
    curl_rewrite=(-e "s|$CURL_BIN|$STUB/curl|g")
  fi
  if [ -n "$DATE_BIN" ]; then
    date_rewrite=(-e "s|$DATE_BIN|$STUB/date|g")
  fi
  sed -e "s|$PODMAN_BIN|$STUB/podman|g" \
      -e "s|$SYSTEMCTL_BIN|$STUB/systemctl|g" \
      -e "s|$RUNUSER_BIN|$STUB/runuser|g" \
      -e "s|$ENV_BIN|$(command -v env)|g" \
      "${curl_rewrite[@]}" "${date_rewrite[@]}" \
      "$1" > "$2"
  chmod +x "$2"
  # Nothing may still exec a real store binary: line 1 is the shebang, which
  # runs bash and is deliberately left alone.
  if grep -qE '/nix/store/[^ "]+/bin/' <<< "$(tail -n +2 "$2")"; then
    fail "an absolute store path survived the stub rewrite in $2"
    tail -n +2 "$2" | grep -oE '/nix/store/[^ "]+/bin/[a-z-]+' | sort -u | sed 's/^/    /'
  fi
}
stubify "$SCRIPT" "$WORK/pull.sh"

# --- stubs -------------------------------------------------------------------
# Scenario state files under $WORK:
#   pull_fail           exists => `podman pull` exits 1
#   pull_attempts       exists => pull counter: fails while count < 3, then
#                       succeeds (exercises the in-script retry loop)
#   digests_out         exists => printed by `podman images --digests ...` as
#                       `<image id> <manifest digest>` lines
#   local/<enc ref>     empty file => `podman image exists <ref>` succeeds
#   ids/<enc ref>       exists => `podman image inspect --format {{.Id}}`
#                       prints its contents
#   role_down           exists => role unit is inactive (boot, queued behind
#                       this unit)
#   role_failed         exists => role unit ActiveState=failed
#   role_auto_restart   exists => role unit ActiveState=activating,
#                       SubState=auto-restart (Restart=on-failure armed)
#   role_stuck          exists => after a restart the role unit reports
#                       activating/start with a FIXED ExecMainStartTimestamp:
#                       it never comes back, so the verification must time
#                       out (before the first restart it reports active, so it
#                       is enumerated like a healthy unit)
#   role_activating     exists => the role unit reports activating/start at
#                       all times, including before the restart. A stop drain,
#                       a daemon-reload or a slow ExecStartPre all look like
#                       this. The unit is NOT stopped, so it must be verified.
#   role_probe_fail     exists => every `systemctl show` exits non-zero: the
#                       unit's state cannot be read at all. That is unknown,
#                       which is not the same as stopped.
#   role_loading        exists => after restart the unit has a new timestamp
#                       but is activating until health_ready exists.
#   role_old_active     exists => after restart the unit is active with an
#                       unchanged timestamp (no evidence of a new process).
#   health_fail         exists => the curl stub returns a failed health probe.
#   health_host_required exists => curl must send exactly this Host header.
#   curl_delay          contains seconds to add to the fake wall clock per probe.
#   crash_after_handoff_state exists => kill the pull script after the baseline rename.
#   restart_fail        exists => `systemctl try-restart` exits 1
#   tag_fail            exists => `podman tag` exits 1 without persisting state
# Encoded ref: slashes -> %. Every stub invocation appends one line to
# $CALLS; the systemctl stub logs to $CALLS_SYSTEMCTL with argv boundaries.
cat > "$STUB/podman" <<'STUB'
#!/usr/bin/env bash
# Encoded ref: slashes -> %
enc() { printf '%s\n' "${1//\//%}"; }
log() { printf 'podman %s\n' "$*" >> "$CALLS"; }
case "$1" in
  pull)
    # Log the FULL argv (subcommand, --quiet, and the image reference), not
    # just the first flag: the happy-path assertion pins the exact pull
    # command line.
    log "$@"
    if [ -f "$WORK/pull_attempts" ]; then
      n=$(cat "$WORK/pull_attempts"); n=$((n + 1))
      echo "$n" > "$WORK/pull_attempts"
      [ "$n" -lt 3 ] && exit 1
      exit 0
    fi
    [ -f "$WORK/pull_fail" ] && exit 1
    exit 0 ;;
  images)
    log images "$*"
    # Only the --digests --format '{{.ID}} {{.Digest}}' form is used by the
    # script: the listing must carry the image id so the offline digest
    # fallback can publish under the local tag. Pin the exact flag form, so
    # reverting to a `{{.Id}}` comparison or dropping the id column fails here
    # instead of passing on a stub that answers any question with the answer
    # the test wanted.
    if [ "$2 $3 $4" != "--digests --format {{.ID}} {{.Digest}}" ]; then
      printf 'unexpected images args: %s\n' "$*" >> "$WORK/error.log"
      exit 1
    fi
    cat "$WORK/digests_out" 2>/dev/null || true
    exit 0 ;;
  image)
    case "$2" in
      exists)
        log image exists "$3"
        [ -f "$WORK/local/$(enc "$3")" ] && exit 0 || exit 1 ;;
      inspect)
        # podman image inspect --format '{{.Id}}' <ref>  (ref is last arg)
        ref="${@: -1}"
        log inspect "$ref"
        f="$WORK/ids/$(enc "$ref")"
        [ -f "$f" ] && cat "$f" || { echo "no such image" >&2; exit 1; } ;;
      *)
        log image "$2" "$3"
        printf 'unexpected podman image subcommand: %s\n' "$*" >> "$WORK/error.log"
        exit 1 ;;
    esac ;;
  tag)
    log tag "$2" "$3"
    [ -f "$WORK/tag_fail" ] && exit 1
    # Real podman persists the tag: the local tag now exists and resolves to
    # the tagged id, so a later run in the same test sees previousId ==
    # pinnedId exactly as a second unit run would.
    : > "$WORK/local/$(enc "$3")"
    printf '%s\n' "$2" > "$WORK/ids/$(enc "$3")"
    exit 0 ;;
  *)
    # A subcommand the script has no business calling. Record it and fail
    # LOUDLY: an `exit 0` catch-all would let the unknown call pass as
    # success, and every later assertion in the case would then be reasoning
    # about a run that never happened. error.log is wiped by reset(), so a
    # trip here is reported against the case that caused it.
    log "$@"
    printf 'unexpected podman call: %s\n' "$*" >> "$WORK/error.log"
    exit 1 ;;
esac
STUB

cat > "$STUB/systemctl" <<'STUB'
#!/usr/bin/env bash
# Mutating verbs are logged with argv BOUNDARIES (not a joined string: `try-
# restart --no-block crucible.service` and a bogus single-argument form must
# not look identical). Read-only probes (is-active/show) are answered from
# scenario state and NOT logged as calls — they are part of the hand-off
# verification, not the restart request itself.
case "$1" in
  is-active)
    # Realistic: failed and auto-restart units are not active, and a boot-time
    # queued unit is inactive too.
    if [ -f "$WORK/role_down" ] || [ -f "$WORK/role_failed" ] || [ -f "$WORK/role_auto_restart" ]; then
      exit 1
    fi
    exit 0 ;;
  show)
    # A unit whose state cannot be read at all. The script must NOT read a
    # failing probe as "stopped": that is the difference between verifying a
    # running server and recording a completed hand-off for one it never
    # looked at. Exit non-zero on every property, as a real failing probe does.
    if [ -f "$WORK/role_probe_fail" ]; then exit 1; fi
    prop=""
    for _a in "$@"; do case "$_a" in --property=*) prop="${_a#--property=}";; esac; done
    case "$prop" in
      ActiveState)
        if [ -f "$WORK/role_old_active" ] && [ "$(cat "$WORK/restart_count" 2>/dev/null || echo 0)" -ge 1 ]; then echo active
        elif [ -f "$WORK/role_loading" ] && [ "$(cat "$WORK/restart_count" 2>/dev/null || echo 0)" -ge 1 ]; then
          if [ -f "$WORK/health_ready" ]; then echo active; else echo activating; fi
        elif [ -f "$WORK/role_activating" ]; then echo activating
        elif [ -f "$WORK/role_failed" ]; then echo failed
        elif [ -f "$WORK/role_auto_restart" ]; then echo activating
        elif [ -f "$WORK/role_stuck" ] && [ "$(cat "$WORK/restart_count" 2>/dev/null || echo 0)" -ge 1 ]; then echo activating
        elif [ -f "$WORK/role_down" ]; then echo inactive
        else echo active; fi ;;
      SubState)
        if [ -f "$WORK/role_loading" ] && [ "$(cat "$WORK/restart_count" 2>/dev/null || echo 0)" -ge 1 ]; then
          if [ -f "$WORK/health_ready" ]; then echo running; else echo start; fi
        elif [ -f "$WORK/role_activating" ]; then echo start
        elif [ -f "$WORK/role_auto_restart" ]; then echo auto-restart
        elif [ -f "$WORK/role_stuck" ] && [ "$(cat "$WORK/restart_count" 2>/dev/null || echo 0)" -ge 1 ]; then echo start
        elif [ -f "$WORK/role_failed" ]; then echo failed
        elif [ -f "$WORK/role_down" ]; then echo dead
        else echo running; fi ;;
      ExecMainStartTimestamp)
        # The timestamp must CHANGE when a restart is issued, or the script's
        # verification cannot tell the new instance from the old one still
        # draining. The stub bumps a counter on every try-restart — except
        # for role_stuck, which models a unit that never comes back.
        if [ -f "$WORK/role_old_active" ]; then echo "ts-old"
        elif [ -f "$WORK/role_loading" ]; then
          if [ "$(cat "$WORK/restart_count" 2>/dev/null || echo 0)" -ge 1 ]; then echo "ts-loading"; else echo "ts-0"; fi
        elif [ -f "$WORK/role_stuck" ]; then echo "ts-stuck"
        else echo "ts-$(cat "$WORK/restart_count" 2>/dev/null || echo 0)"; fi ;;
      *) echo "" ;;
    esac
    exit 0 ;;
esac
printf 'systemctl' >> "$CALLS_SYSTEMCTL"
for _a in "$@"; do printf ' [%s]' "$_a" >> "$CALLS_SYSTEMCTL"; done
printf '\n' >> "$CALLS_SYSTEMCTL"
case "$1" in
  try-restart)
    echo $(( $(cat "$WORK/restart_count" 2>/dev/null || echo 0) + 1 )) > "$WORK/restart_count"
    [ -f "$WORK/restart_fail" ] && exit 1
    exit 0 ;;
  *)
    printf 'unexpected systemctl call: %s\n' "$*" >> "$WORK/error.log"
    exit 1 ;;
esac
STUB

# Pass-through: drop the "-u USER --" prefix and run the rest, so the rootless
# drop is exercised rather than skipped.
cat > "$STUB/runuser" <<'STUB'
#!/usr/bin/env bash
printf 'runuser %s\n' "$*" >> "$CALLS"
while [ "$#" -gt 0 ]; do
  if [ "$1" = "--" ]; then shift; break; fi
  shift
done
exec "$@"
STUB

# The script's retry backoff is a bare `sleep 15` (the module relies on the
# NixOS default PATH for the incidental coreutils it uses). Stub it through
# PATH so the retry case does not take 30 s; the log still records it.
cat > "$STUB/sleep" <<'STUB'
#!/usr/bin/env bash
printf 'sleep %s\n' "$*" >> "$CALLS"
# Advance the fake wall clock instead of making the suite sleep in real time.
delay="${1:-0}"
clock="$(cat "$WORK/clock" 2>/dev/null || echo 0)"
printf '%s\n' "$((clock + delay))" > "$WORK/clock"
exit 0
STUB

cat > "$STUB/date" <<'STUB'
#!/usr/bin/env bash
if [ "$#" -ne 1 ] || [ "$1" != "+%s" ]; then
  printf 'unexpected date args: %s\n' "$*" >&2
  exit 2
fi
cat "$WORK/clock"
STUB

cat > "$STUB/curl" <<'STUB'
#!/usr/bin/env bash
printf 'curl %s\n' "$*" >> "$CALLS"
case "$*" in
  *"/health"*) ;;
  *) printf 'unexpected curl URL: %s\n' "$*" >&2; exit 2 ;;
esac
host_header=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    -H)
      shift
      host_header="${1:-}"
      ;;
  esac
  shift
done
if [ -f "$WORK/health_host_required" ]; then
  expected="$(cat "$WORK/health_host_required")"
  if [ "$host_header" != "Host: $expected" ]; then
    printf 'wrong Host header: [%s], expected [Host: %s]\n' "$host_header" "$expected" >&2
    exit 1
  fi
fi
if [ -f "$WORK/curl_delay" ]; then
  delay="$(cat "$WORK/curl_delay")"
  clock="$(cat "$WORK/clock" 2>/dev/null || echo 0)"
  printf '%s\n' "$((clock + delay))" > "$WORK/clock"
fi
[ -f "$WORK/health_fail" ] && exit 1
exit 0
STUB

cat > "$STUB/mv" <<'STUB'
#!/usr/bin/env bash
# Fail only the completed-marker rename when the scenario asks for it. Pending
# markers and handoff-state writes still use the real mv.
source="${@: -2:1}"
if [ -f "$WORK/marker_fail_completed" ] && [ "${@: -1}" = "$WORK/state/published-image-id" ] && [ -f "$source" ]; then
  first_line="$(head -n 1 -- "$source")"
  case "$first_line" in
    pending:*|restart-requested:*) ;;
    *) exit 1 ;;
  esac
fi
"$REAL_MV" "$@" || exit $?
# Simulate a pull-unit crash in the window after the handoff baseline is
# renamed into place but before systemctl try-restart is called.
if [ -f "$WORK/crash_after_handoff_state" ] && [ "${@: -1}" = "$WORK/state/handoff-state" ]; then
  kill -TERM "$PPID"
  exit 0
fi
exit 0
STUB

chmod +x "$STUB"/podman "$STUB"/systemctl "$STUB"/runuser "$STUB"/sleep "$STUB"/date "$STUB"/curl "$STUB"/mv

# --- harness -----------------------------------------------------------------
# reset: wipe all scenario state. Each case then lays down only the files it
# cares about.
reset() {
  : > "$CALLS"; : > "$CALLS_SYSTEMCTL"; rm -f "$WORK/error.log"
  # Every scenario state file must be wiped, or one case leaks into the next.
  rm -f "$WORK/pull_fail" "$WORK/pull_attempts" "$WORK/digests_out"
  rm -f "$WORK/role_down" "$WORK/role_failed" "$WORK/role_auto_restart" "$WORK/role_stuck"
  rm -f "$WORK/role_activating" "$WORK/role_probe_fail" "$WORK/role_loading" "$WORK/role_old_active"
  rm -f "$WORK/health_fail" "$WORK/health_ready" "$WORK/marker_fail_completed"
  rm -f "$WORK/health_host_required" "$WORK/curl_delay" "$WORK/crash_after_handoff_state"
  rm -f "$WORK/restart_fail" "$WORK/restart_count" "$WORK/tag_fail"
  printf '0\n' > "$WORK/clock"
  rm -rf "$LOCALDIR" "$IDSDIR" "$STATE"
  mkdir -p "$LOCALDIR" "$IDSDIR" "$STATE"
}

expect_eq() { # label expected actual
  if [ "$2" = "$3" ]; then ok "$1 = $3"; else fail "$1: expected [$2], got [$3]"; fi
}

marker_content() {
  if [ -r "$STATE/published-image-id" ]; then cat "$STATE/published-image-id"; else echo "<absent>"; fi
}

systemctl_argv() {
  if [ -s "$CALLS_SYSTEMCTL" ]; then cat "$CALLS_SYSTEMCTL"; else echo "<none>"; fi
}

enc_ref() { printf '%s' "${1//\//%}"; }

# The unit supplies these through Environment=; test-unit-invariance.sh pins
# each of the seven names AND its value on the CRUCIBLE_PULL_CFG_Environment
# line, plus StateDirectory=crucible-pull, so a name renamed or dropped there
# cannot pass unnoticed. This harness injects the same contract to run the
# script.
run_script() { # image digest
  : > "$CALLS"; : > "$CALLS_SYSTEMCTL"
  HOME="$WORK/home" XDG_RUNTIME_DIR="$WORK/xdg" \
  WORK="$WORK" CALLS="$CALLS" CALLS_SYSTEMCTL="$CALLS_SYSTEMCTL" REAL_MV="$REAL_MV" \
  CRUCIBLE_STATE_DIR="$STATE" CRUCIBLE_HEALTH_URL="$HEALTH_URL" \
  CRUCIBLE_HEALTH_HOST="$HEALTH_HOST" \
  CRUCIBLE_IMAGE="$1" CRUCIBLE_DIGEST="$2" \
  CRUCIBLE_LOCAL_IMAGE="$LOCAL_IMAGE" CRUCIBLE_SERVICE_USER="$SERVICE_USER" \
  PATH="$STUB:$PATH" \
  bash "$WORK/pull.sh" >"$WORK/out" 2>"$WORK/err"
  RC=$?
  # VERBOSE=1 ./tests/test-pull-script.sh to see what the script actually said.
  if [ -n "${VERBOSE:-}" ]; then
    sed 's/^/  | /' "$WORK/out" ; sed 's/^/  ! /' "$WORK/err"
  fi
}

# The podman stub logs `podman <sub> ...`; runuser/sleep log their bare name.
# Pass the exact log prefix (e.g. "podman pull", "runuser").
stub_calls() { grep -c "^$1 " "$CALLS" 2>/dev/null || true; }

echo "--- 0) the stub itself fails loudly on an unexpected podman call ---"
# The test of the test that gives every error.log assertion below meaning: a
# catch-all returning 0 would let a subcommand the script should never call
# pass as success. runuser/sleep are out of scope here — they are stubbed by
# name, not by store path, and their argv is asserted per case.
WORK="$WORK" CALLS="$WORK/meta.log" "$STUB/podman" nonsense >/dev/null 2>&1
rc=$?
if [ "$rc" -ne 0 ] && grep -q 'nonsense' "$WORK/error.log" 2>/dev/null; then
  ok "unexpected podman call exits non-zero and is recorded in error.log"
else
  fail "the podman stub did not fail loudly on an unexpected call (rc=$rc)"
fi
rm -f "$WORK/error.log" "$WORK/meta.log"

echo "--- 1) happy path: pull, tag by id, restart, marker completed ---"
reset
# The image that was just pulled is in local storage under its full reference;
# the LOCAL tag is not there yet.
touch "$LOCALDIR/$(enc_ref "$IMAGE")"
printf '%s\n' "$PINNED_ID" > "$IDSDIR/$(enc_ref "$IMAGE")"
run_script "$IMAGE" "$DIGEST"
expect_eq "exit code" 0 "$RC"
expect_eq "pull calls" 1 "$(stub_calls "podman pull")"
expect_eq "pull command" "podman pull --quiet $IMAGE" "$(grep '^podman pull ' "$CALLS")"
expect_eq "tag by image id" "podman tag $PINNED_ID $LOCAL_IMAGE" "$(grep '^podman tag ' "$CALLS")"
expect_eq "marker completed" "$PINNED_ID" "$(marker_content)"
expect_eq "restart command" "systemctl [try-restart] [--no-block] [crucible.service]" "$(systemctl_argv)"
if [ ! -f "$WORK/error.log" ]; then ok "no unexpected stub calls"; else fail "unexpected stub calls"; cat "$WORK/error.log"; fi

echo "--- 2) registry down, manifest digest already local: succeed via digest listing ---"
# The digest listing is the ONLY evidence the bytes are local: the exact image
# reference is not in the stub's local set and has no inspect id. The fallback
# must resolve the image id from `<id> <digest>` and publish THAT id under the
# constant local tag.
reset
touch "$WORK/pull_fail"
printf '%s %s\n' "$PINNED_ID" "$DIGEST" > "$WORK/digests_out"
run_script "$IMAGE" "$DIGEST"
expect_eq "exit code" 0 "$RC"
if grep -qF 'pinned digest already in local storage' "$WORK/out"; then
  ok "stdout reports the digest fallback"
else
  fail "stdout does not report the digest fallback"; sed 's/^/  | /' "$WORK/out"
fi
expect_eq "tag published from digest listing id" "podman tag $PINNED_ID $LOCAL_IMAGE" "$(grep '^podman tag ' "$CALLS")"
expect_eq "restart issued" "systemctl [try-restart] [--no-block] [crucible.service]" "$(systemctl_argv)"

echo "--- 3) a config id must NOT satisfy the digest fallback ---"
# halogen's 2026-12-03 {{.Id}} confusion, in its NEGATIVE half: the digest
# listing carries config-id shapes — a config id in the digest column AND the
# pinned manifest digest in the id column — so a config id never matches the
# manifest column and a manifest digest is only matched in the digest field.
#
# This case alone cannot detect a switch to {{.Id}}: the stub pins the exact
# argv, so a {{.Id}} query is rejected, the fallback does not fire, and the
# case would still see exit 1. What catches that regression is the pair around
# it — case 2's positive path (the real manifest digest succeeds and resolves
# the id) and the stub's exact-argv pin on
# `--digests --format {{.ID}} {{.Digest}}`, which trips error.log the moment
# another format is asked for.
reset
touch "$WORK/pull_fail"
printf '%s %s\n' "$PINNED_ID" "$PINNED_ID" > "$WORK/digests_out"
printf '%s %s\n' "$DIGEST" "$PINNED_ID" >> "$WORK/digests_out"
run_script "$IMAGE" "$DIGEST"
expect_eq "exit code" 1 "$RC"
if grep -qF 'not available locally' "$WORK/err"; then
  ok "stderr reports the image is not available locally"
else
  fail "stderr does not report unavailability"; sed 's/^/  ! /' "$WORK/err"
fi
expect_eq "nothing tagged" 0 "$(stub_calls "podman tag")"
expect_eq "nothing restarted" "<none>" "$(systemctl_argv)"

echo "--- 4) bare tag, pull fails, tag exists locally: succeed with warning ---"
reset
touch "$WORK/pull_fail"
touch "$LOCALDIR/$(enc_ref "$BARE_IMAGE")"
printf '%s\n' "$PINNED_ID" > "$IDSDIR/$(enc_ref "$BARE_IMAGE")"
run_script "$BARE_IMAGE" ""
expect_eq "exit code" 0 "$RC"
if grep -qF 'mutable tag: not necessarily current' "$WORK/err"; then
  ok "stderr carries the mutable-tag warning"
else
  fail "stderr lacks the mutable-tag warning"; sed 's/^/  ! /' "$WORK/err"
fi
expect_eq "tag published" "podman tag $PINNED_ID $LOCAL_IMAGE" "$(grep '^podman tag ' "$CALLS")"

echo "--- 5) bare tag, pull fails, nothing local: exit 1 ---"
reset
touch "$WORK/pull_fail"
run_script "$BARE_IMAGE" ""
expect_eq "exit code" 1 "$RC"
expect_eq "nothing tagged" 0 "$(stub_calls "podman tag")"

echo "--- 6) already handed off: tag and marker current, no restart ---"
reset
printf '%s\n' "$PINNED_ID" > "$IDSDIR/$(enc_ref "$IMAGE")"
touch "$LOCALDIR/$(enc_ref "$IMAGE")"
touch "$LOCALDIR/$(enc_ref "$LOCAL_IMAGE")"
printf '%s\n' "$PINNED_ID" > "$IDSDIR/$(enc_ref "$LOCAL_IMAGE")"
printf '%s\n' "$PINNED_ID" > "$STATE/published-image-id"
run_script "$IMAGE" "$DIGEST"
expect_eq "exit code" 0 "$RC"
if [ "$(stub_calls "podman image exists")" -ge 2 ]; then
  ok "exists checks ran (sanity: the stub was consulted)"
else
  fail "expected the exists checks to run"
fi
if grep -q '^podman tag ' "$CALLS"; then
  fail "the skip path must not move the tag"
else
  ok "no tag moved on the skip path"
fi
expect_eq "marker unchanged" "$PINNED_ID" "$(marker_content)"
expect_eq "no restart" "<none>" "$(systemctl_argv)"

echo "--- 7) marker says pending: failed hand-off recovery restarts anyway ---"
# The tag alone says "nothing to do"; only the pending marker knows the
# hand-off never completed. Skipping here would leave the server on the old
# image forever with the unit green.
reset
printf '%s\n' "$PINNED_ID" > "$IDSDIR/$(enc_ref "$IMAGE")"
touch "$LOCALDIR/$(enc_ref "$IMAGE")"
touch "$LOCALDIR/$(enc_ref "$LOCAL_IMAGE")"
printf '%s\n' "$PINNED_ID" > "$IDSDIR/$(enc_ref "$LOCAL_IMAGE")"
printf 'pending:%s\n' "$PINNED_ID" > "$STATE/published-image-id"
run_script "$IMAGE" "$DIGEST"
expect_eq "exit code" 0 "$RC"
expect_eq "restart issued" "systemctl [try-restart] [--no-block] [crucible.service]" "$(systemctl_argv)"
expect_eq "marker completed" "$PINNED_ID" "$(marker_content)"

echo "--- 8) in-script retries: two failures then success ---"
reset
echo 0 > "$WORK/pull_attempts"
touch "$LOCALDIR/$(enc_ref "$IMAGE")"
printf '%s\n' "$PINNED_ID" > "$IDSDIR/$(enc_ref "$IMAGE")"
run_script "$IMAGE" "$DIGEST"
expect_eq "exit code" 0 "$RC"
expect_eq "pull attempts" 3 "$(grep -c '^podman pull ' "$CALLS")"
expect_eq "sleeps between attempts" 2 "$(grep -c '^sleep 15$' "$CALLS")"
expect_eq "restart issued" "systemctl [try-restart] [--no-block] [crucible.service]" "$(systemctl_argv)"

echo "--- 9) restart job fails after enqueue: marker stays pending, exit 1 ---"
# The hand-off marker may not say `completed` until the units are confirmed
# running the new instance and /health returning 200. A failed unit must leave
# `pending:` so a later run can make a controlled restart instead of skipping
# on an id match.
reset
printf '%s\n' "$PINNED_ID" > "$IDSDIR/$(enc_ref "$IMAGE")"
touch "$LOCALDIR/$(enc_ref "$IMAGE")"
touch "$LOCALDIR/$(enc_ref "$LOCAL_IMAGE")"
printf '%s\n' "$PINNED_ID" > "$IDSDIR/$(enc_ref "$LOCAL_IMAGE")"
# A pending marker is what forces the restart path when the tag is already
# current — and it is what must SURVIVE a failed restart.
printf 'pending:%s\n' "$PINNED_ID" > "$STATE/published-image-id"
touch "$WORK/role_failed"
run_script "$IMAGE" "$DIGEST"
expect_eq "exit code" 1 "$RC"
expect_eq "marker still pending" "pending:$PINNED_ID" "$(marker_content)"
expect_eq "restart was issued" "systemctl [try-restart] [--no-block] [crucible.service]" "$(systemctl_argv)"
if grep -qF 'hand-off left pending' "$WORK/err" \
  && ! grep -qF 'not confirmed active within' "$WORK/err"; then
  ok "stderr reports the failed unit, not a timeout"
else
  fail "stderr does not report the failed-unit hand-off"; sed 's/^/  ! /' "$WORK/err"
fi

echo "--- 10) boot: role unit not running yet: no wait, marker completed ---"
# On a boot the role unit is queued behind this one; try-restart is a no-op
# for it and waiting would deadlock the switch transaction. The hand-off is
# complete as soon as the tag is published.
reset
printf '%s\n' "$PINNED_ID" > "$IDSDIR/$(enc_ref "$IMAGE")"
touch "$LOCALDIR/$(enc_ref "$IMAGE")"
touch "$LOCALDIR/$(enc_ref "$LOCAL_IMAGE")"
printf '%s\n' "$PINNED_ID" > "$IDSDIR/$(enc_ref "$LOCAL_IMAGE")"
# A completed marker with a current tag would skip the whole publish/restart
# block (case 6). To reach the restart path on a boot, the marker must say
# pending: — the previous hand-off never confirmed.
printf 'pending:%s\n' "$PINNED_ID" > "$STATE/published-image-id"
touch "$WORK/role_down"
run_script "$IMAGE" "$DIGEST"
expect_eq "exit code" 0 "$RC"
expect_eq "marker completed" "$PINNED_ID" "$(marker_content)"
expect_eq "restart issued once" "systemctl [try-restart] [--no-block] [crucible.service]" "$(systemctl_argv)"

echo "--- 11) restart lands in auto-restart: failed hand-off, marker pending, no timeout wait ---"
# Restart=on-failure keeps a failed role unit in `activating` with
# SubState=auto-restart while it waits out RestartSec. That is a failed
# hand-off, not a slow one: the script must fail immediately and leave
# `pending:` instead of sleeping until the health-wait timeout.
reset
printf '%s\n' "$PINNED_ID" > "$IDSDIR/$(enc_ref "$IMAGE")"
touch "$LOCALDIR/$(enc_ref "$IMAGE")"
touch "$LOCALDIR/$(enc_ref "$LOCAL_IMAGE")"
printf '%s\n' "$PINNED_ID" > "$IDSDIR/$(enc_ref "$LOCAL_IMAGE")"
printf 'pending:%s\n' "$PINNED_ID" > "$STATE/published-image-id"
touch "$WORK/role_auto_restart"
run_script "$IMAGE" "$DIGEST"
expect_eq "exit code" 1 "$RC"
expect_eq "marker still pending" "pending:$PINNED_ID" "$(marker_content)"
expect_eq "restart was issued" "systemctl [try-restart] [--no-block] [crucible.service]" "$(systemctl_argv)"
if grep -qF 'hand-off left pending' "$WORK/err" && ! grep -qF 'not confirmed active within' "$WORK/err"; then
  ok "stderr reports a failed hand-off (auto-restart), not a timeout"
else
  fail "stderr does not report the auto-restart hand-off failure"; sed 's/^/  ! /' "$WORK/err"
fi

echo "--- 12) try-restart fails: marker stays pending, exit 1 ---"
# A restart that cannot even be enqueued is a failed hand-off: the pending
# marker must survive so the next run re-issues the restart, and the failure
# must surface as its own message, not only later as a verification timeout.
reset
printf '%s\n' "$PINNED_ID" > "$IDSDIR/$(enc_ref "$IMAGE")"
touch "$LOCALDIR/$(enc_ref "$IMAGE")"
touch "$LOCALDIR/$(enc_ref "$LOCAL_IMAGE")"
printf '%s\n' "$PINNED_ID" > "$IDSDIR/$(enc_ref "$LOCAL_IMAGE")"
printf 'pending:%s\n' "$PINNED_ID" > "$STATE/published-image-id"
touch "$WORK/restart_fail"
run_script "$IMAGE" "$DIGEST"
expect_eq "exit code" 1 "$RC"
expect_eq "marker still pending" "pending:$PINNED_ID" "$(marker_content)"
expect_eq "restart was issued" "systemctl [try-restart] [--no-block] [crucible.service]" "$(systemctl_argv)"
if grep -qF 'restart of crucible.service failed' "$WORK/err"; then
  ok "stderr reports the failed restart command"
else
  fail "stderr lacks the restart-command failure"; sed 's/^/  ! /' "$WORK/err"
fi

echo "--- 13) pending marker write failure: refuse hand-off before tag, both runs ---"
# The pending marker is the only evidence that a hand-off is owed, and it is
# written BEFORE the tag moves. If it cannot be written, the tag must not
# move and the run must fail: with the tag published first, a failed marker
# write left the next run seeing previousId == pinnedId and no readable
# marker, so it skipped as already handed off. Run twice and require both
# runs to refuse.
reset
printf '%s\n' "$PINNED_ID" > "$IDSDIR/$(enc_ref "$IMAGE")"
touch "$LOCALDIR/$(enc_ref "$IMAGE")"
# A directory where the marker file belongs: `cat` cannot read it and writes
# into it fail, so the pending write cannot succeed on either run.
mkdir -p "$STATE/published-image-id"

run_script "$IMAGE" "$DIGEST"
expect_eq "run 1 exit code" 1 "$RC"
expect_eq "run 1 no tag moved" 0 "$(stub_calls "podman tag")"
expect_eq "run 1 no restart" "<none>" "$(systemctl_argv)"
if grep -qF 'refusing hand-off' "$WORK/err" && grep -qF 'no tag moved' "$WORK/err"; then
  ok "run 1 stderr explains the refused hand-off"
else
  fail "run 1 stderr lacks the hand-off refusal"; sed 's/^/  ! /' "$WORK/err"
fi
if [ -d "$STATE/published-image-id" ] && [ ! -e "$LOCALDIR/$(enc_ref "$LOCAL_IMAGE")" ]; then
  ok "run 1 left the marker path unwritten and the local tag absent"
else
  fail "run 1 changed marker/tag state despite refusing the hand-off"
fi

run_script "$IMAGE" "$DIGEST"
expect_eq "run 2 exit code" 1 "$RC"
expect_eq "run 2 no tag moved" 0 "$(stub_calls "podman tag")"
expect_eq "run 2 no restart" "<none>" "$(systemctl_argv)"
if grep -qF 'refusing hand-off' "$WORK/err"; then
  ok "run 2 stderr explains the refused hand-off"
else
  fail "run 2 stderr lacks the hand-off refusal"; sed 's/^/  ! /' "$WORK/err"
fi
if [ -d "$STATE/published-image-id" ]; then
  ok "run 2 did not skip as already handed off (still refusing)"
else
  fail "run 2 replaced the unreadable marker path"
fi

echo "--- 14) tag failure after pending marker: stays pending, retry re-tags ---"
# The pending marker is written before the tag moves. If `podman tag` fails,
# the marker stays pending and the next run must re-enter the hand-off and
# re-attempt the tag rather than skip as completed.
reset
printf '%s\n' "$PINNED_ID" > "$IDSDIR/$(enc_ref "$IMAGE")"
touch "$LOCALDIR/$(enc_ref "$IMAGE")"
touch "$WORK/tag_fail"
run_script "$IMAGE" "$DIGEST"
expect_eq "run 1 exit code" 1 "$RC"
expect_eq "run 1 marker pending" "pending:$PINNED_ID" "$(marker_content)"
expect_eq "run 1 tag attempted" 1 "$(stub_calls "podman tag")"
expect_eq "run 1 no restart" "<none>" "$(systemctl_argv)"
if grep -qF 'could not tag' "$WORK/err"; then
  ok "run 1 stderr reports the tag failure"
else
  fail "run 1 stderr lacks the tag failure"; sed 's/^/  ! /' "$WORK/err"
fi
run_script "$IMAGE" "$DIGEST"
expect_eq "run 2 exit code" 1 "$RC"
expect_eq "run 2 marker still pending" "pending:$PINNED_ID" "$(marker_content)"
expect_eq "run 2 re-attempted the tag" 1 "$(stub_calls "podman tag")"
expect_eq "run 2 no restart" "<none>" "$(systemctl_argv)"
rm -f "$WORK/tag_fail"
run_script "$IMAGE" "$DIGEST"
expect_eq "run 3 exit code" 0 "$RC"
expect_eq "run 3 tag persisted" "podman tag $PINNED_ID $LOCAL_IMAGE" "$(grep '^podman tag ' "$CALLS")"
expect_eq "run 3 marker completed" "$PINNED_ID" "$(marker_content)"
expect_eq "run 3 restart issued" "systemctl [try-restart] [--no-block] [crucible.service]" "$(systemctl_argv)"

echo "--- 15) absent marker with current local tag: skip as already handed off ---"
# Pre-marker/upgraded hosts have the local tag already current but no marker;
# that state must keep the existing skip semantics and leave everything alone.
reset
printf '%s\n' "$PINNED_ID" > "$IDSDIR/$(enc_ref "$IMAGE")"
touch "$LOCALDIR/$(enc_ref "$IMAGE")"
touch "$LOCALDIR/$(enc_ref "$LOCAL_IMAGE")"
printf '%s\n' "$PINNED_ID" > "$IDSDIR/$(enc_ref "$LOCAL_IMAGE")"
run_script "$IMAGE" "$DIGEST"
expect_eq "exit code" 0 "$RC"
expect_eq "marker remains absent" "<absent>" "$(marker_content)"
if grep -q '^podman tag ' "$CALLS"; then
  fail "absent-marker skip must not move the tag"
else
  ok "no tag moved on the absent-marker skip path"
fi
expect_eq "no restart" "<none>" "$(systemctl_argv)"
if grep -qF 'already names' "$WORK/out" && grep -qF 'server left alone' "$WORK/out"; then
  ok "stdout reports the already-handed-off skip"
else
  fail "stdout lacks the already-handed-off skip report"; sed 's/^/  | /' "$WORK/out"
fi

echo "--- 16) hand-off verification timeout: a stuck unit leaves the marker pending ---"
# The role unit never comes back after the restart (activating with an
# unchanged ExecMainStartTimestamp). The bounded wait must expire and fail the
# run with the marker still `pending:<id>`. The handoff-state is retained so
# the next run resumes without another restart; only a confirmed failed or
# auto-restarting unit gets a controlled restart. The wait bounds are
# overridden to keep the case fast; the sleep stub makes the backoff instant.
reset
printf '%s\n' "$PINNED_ID" > "$IDSDIR/$(enc_ref "$IMAGE")"
touch "$LOCALDIR/$(enc_ref "$IMAGE")"
touch "$WORK/role_stuck"
export CRUCIBLE_HANDOFF_WAIT=2 CRUCIBLE_HANDOFF_INTERVAL=1
run_script "$IMAGE" "$DIGEST"
unset CRUCIBLE_HANDOFF_WAIT CRUCIBLE_HANDOFF_INTERVAL
expect_eq "exit code" 1 "$RC"
expect_eq "marker still pending" "pending:$PINNED_ID" "$(marker_content)"
expect_eq "restart was issued" "systemctl [try-restart] [--no-block] [crucible.service]" "$(systemctl_argv)"
if grep -qF 'not confirmed active within' "$WORK/err"; then
  ok "stderr reports the verification timeout"
else
  fail "stderr lacks the timeout report"; sed 's/^/  ! /' "$WORK/err"
fi
# The tag DID move before the restart (the timeout comes after the tag step);
# assert it so the case cannot pass by failing before the hand-off.
expect_eq "tag moved before the restart" 1 "$(stub_calls "podman tag")"

echo "--- 17) a unit stuck in activating is verified, never skipped into a completed marker ---"
# A stop drain, a daemon-reload or a slow ExecStartPre all report
# activating/start. That is neither `active` nor `failed` nor auto-restart, so
# an allowlist enumeration drops the unit, runningUnits comes back empty, the
# verification loop never runs, and the script records `completed` for a
# hand-off it never checked. The marker must stay `pending:` instead.
reset
printf '%s\n' "$PINNED_ID" > "$IDSDIR/$(enc_ref "$IMAGE")"
touch "$LOCALDIR/$(enc_ref "$IMAGE")"
touch "$LOCALDIR/$(enc_ref "$LOCAL_IMAGE")"
printf '%s\n' "$PINNED_ID" > "$IDSDIR/$(enc_ref "$LOCAL_IMAGE")"
printf 'pending:%s\n' "$PINNED_ID" > "$STATE/published-image-id"
touch "$WORK/role_activating"
export CRUCIBLE_HANDOFF_WAIT=2 CRUCIBLE_HANDOFF_INTERVAL=1
run_script "$IMAGE" "$DIGEST"
unset CRUCIBLE_HANDOFF_WAIT CRUCIBLE_HANDOFF_INTERVAL
expect_eq "exit code" 1 "$RC"
expect_eq "marker still pending" "pending:$PINNED_ID" "$(marker_content)"
expect_eq "restart was issued" "systemctl [try-restart] [--no-block] [crucible.service]" "$(systemctl_argv)"
if grep -qF 'not confirmed active within' "$WORK/err"; then
  ok "stderr reports the verification timeout"
else
  fail "stderr lacks the timeout report"; sed 's/^/  ! /' "$WORK/err"
fi

echo "--- 18) an unreadable unit state is treated as running, not as stopped ---"
# `systemctl show` failing is unknown, which is not the same as stopped.
# Reading a failed probe as stopped leaves runningUnits empty and the script
# records `completed` for a hand-off it never verified.
reset
printf '%s\n' "$PINNED_ID" > "$IDSDIR/$(enc_ref "$IMAGE")"
touch "$LOCALDIR/$(enc_ref "$IMAGE")"
touch "$LOCALDIR/$(enc_ref "$LOCAL_IMAGE")"
printf '%s\n' "$PINNED_ID" > "$IDSDIR/$(enc_ref "$LOCAL_IMAGE")"
printf 'pending:%s\n' "$PINNED_ID" > "$STATE/published-image-id"
touch "$WORK/role_probe_fail"
export CRUCIBLE_HANDOFF_WAIT=2 CRUCIBLE_HANDOFF_INTERVAL=1
run_script "$IMAGE" "$DIGEST"
unset CRUCIBLE_HANDOFF_WAIT CRUCIBLE_HANDOFF_INTERVAL
expect_eq "exit code" 1 "$RC"
expect_eq "marker still pending" "pending:$PINNED_ID" "$(marker_content)"
expect_eq "restart was issued" "systemctl [try-restart] [--no-block] [crucible.service]" "$(systemctl_argv)"

echo "--- 19) an EMPTY marker with a current local tag forces the hand-off ---"
# A crash between the truncate and the write leaves an EMPTY marker. That is
# NOT the absent case: reading it as "nothing owed" turns a truncated write
# into a silently undeployed bump.
reset
printf '%s\n' "$PINNED_ID" > "$IDSDIR/$(enc_ref "$IMAGE")"
touch "$LOCALDIR/$(enc_ref "$IMAGE")"
touch "$LOCALDIR/$(enc_ref "$LOCAL_IMAGE")"
printf '%s\n' "$PINNED_ID" > "$IDSDIR/$(enc_ref "$LOCAL_IMAGE")"
: > "$STATE/published-image-id"
run_script "$IMAGE" "$DIGEST"
expect_eq "exit code" 0 "$RC"
expect_eq "the tag was re-published" 1 "$(stub_calls "podman tag")"
expect_eq "restart issued" "systemctl [try-restart] [--no-block] [crucible.service]" "$(systemctl_argv)"
expect_eq "marker completed" "$PINNED_ID" "$(marker_content)"

echo "--- 20) a present-but-UNREADABLE marker path is not the absent case ---"
# A dangling symlink: `-e` is false but `-L` is true, so the path EXISTS, and
# it cannot be read. Both facts must push the script into the hand-off rather
# than into the absent-marker upgrade skip.
reset
printf '%s\n' "$PINNED_ID" > "$IDSDIR/$(enc_ref "$IMAGE")"
touch "$LOCALDIR/$(enc_ref "$IMAGE")"
touch "$LOCALDIR/$(enc_ref "$LOCAL_IMAGE")"
printf '%s\n' "$PINNED_ID" > "$IDSDIR/$(enc_ref "$LOCAL_IMAGE")"
ln -s "$WORK/no-such-target" "$STATE/published-image-id"
run_script "$IMAGE" "$DIGEST"
expect_eq "exit code" 0 "$RC"
expect_eq "the tag was re-published" 1 "$(stub_calls "podman tag")"
expect_eq "restart issued" "systemctl [try-restart] [--no-block] [crucible.service]" "$(systemctl_argv)"
expect_eq "marker completed" "$PINNED_ID" "$(marker_content)"
if [ -L "$STATE/published-image-id" ]; then
  fail "the dangling symlink survived the hand-off"
else
  ok "the rename replaced the dangling symlink with a real marker"
fi

echo "--- 21) a crashed marker write leaves no temp litter behind ---"
# The atomic publish writes a sibling temp and renames it over the marker. A
# run killed between the two leaves that temp behind; the next run must sweep
# it, and a finished run must leave none.
reset
printf '%s\n' "$PINNED_ID" > "$IDSDIR/$(enc_ref "$IMAGE")"
touch "$LOCALDIR/$(enc_ref "$IMAGE")"
# A temp left by a run that died before its rename.
printf 'pending:%s\n' "$PINNED_ID" > "$STATE/published-image-id.tmp.424242"
run_script "$IMAGE" "$DIGEST"
expect_eq "exit code" 0 "$RC"
expect_eq "marker completed" "$PINNED_ID" "$(marker_content)"
if [ -e "$STATE/published-image-id.tmp.424242" ]; then
  fail "the crashed run's temp marker survived the sweep"
else
  ok "the crashed run's temp marker was swept"
fi
if ls "$STATE"/published-image-id.tmp.* >/dev/null 2>&1; then
  fail "temp marker litter survived the run"
  ls "$STATE" | sed 's/^/    /'
else
  ok "no temp marker litter survived the run"
fi

echo "--- 22) slow activation waits for health and retry resumes without another restart ---"
reset
printf '%s\n' "$PINNED_ID" > "$IDSDIR/$(enc_ref "$IMAGE")"
touch "$LOCALDIR/$(enc_ref "$IMAGE")"
touch "$WORK/role_loading" "$WORK/health_fail"
export CRUCIBLE_HANDOFF_WAIT=1 CRUCIBLE_HANDOFF_INTERVAL=1
run_script "$IMAGE" "$DIGEST"
first_rc=$RC
first_health_calls="$(stub_calls curl)"
first_restart_count="$(cat "$WORK/restart_count" 2>/dev/null || echo 0)"
expect_eq "first run fails while health is unavailable" 1 "$first_rc"
expect_eq "first run leaves marker pending" "pending:$PINNED_ID" "$(marker_content)"
expect_eq "first run issues one restart" 1 "$first_restart_count"
if [ "$first_health_calls" -gt 0 ]; then
  ok "first run queries /health"
else
  fail "first run did not query /health"
fi
rm -f "$WORK/health_fail"
touch "$WORK/health_ready"
run_script "$IMAGE" "$DIGEST"
expect_eq "retry completes when health is ready" 0 "$RC"
expect_eq "retry does not issue another restart" 1 "$(cat "$WORK/restart_count" 2>/dev/null || echo 0)"
expect_eq "retry completes marker" "$PINNED_ID" "$(marker_content)"
if [ "$(stub_calls curl)" -gt 0 ]; then
  ok "retry queries /health"
else
  fail "retry did not query /health"
fi
unset CRUCIBLE_HANDOFF_WAIT CRUCIBLE_HANDOFF_INTERVAL

echo "--- 23) completed-marker failure preserves a resumable hand-off ---"
reset
printf '%s\n' "$PINNED_ID" > "$IDSDIR/$(enc_ref "$IMAGE")"
touch "$LOCALDIR/$(enc_ref "$IMAGE")"
touch "$WORK/marker_fail_completed"
export CRUCIBLE_HANDOFF_WAIT=1 CRUCIBLE_HANDOFF_INTERVAL=1
run_script "$IMAGE" "$DIGEST"
expect_eq "completed-marker failure is retried" 1 "$RC"
expect_eq "completed-marker failure leaves marker pending" "pending:$PINNED_ID" "$(marker_content)"
if [ -f "$STATE/handoff-state" ]; then
  ok "completed-marker failure preserves handoff state"
else
  fail "completed-marker failure discarded handoff state"
fi
expect_eq "completed-marker failure issued one restart" 1 "$(cat "$WORK/restart_count" 2>/dev/null || echo 0)"
rm -f "$WORK/marker_fail_completed"
run_script "$IMAGE" "$DIGEST"
expect_eq "retry after marker failure completes" 0 "$RC"
expect_eq "retry after marker failure does not restart again" 1 "$(cat "$WORK/restart_count" 2>/dev/null || echo 0)"
expect_eq "retry after marker failure completes marker" "$PINNED_ID" "$(marker_content)"
unset CRUCIBLE_HANDOFF_WAIT CRUCIBLE_HANDOFF_INTERVAL

echo "--- 24) no-progress activating hand-off is not restarted on retry ---"
reset
printf '%s\n' "$PINNED_ID" > "$IDSDIR/$(enc_ref "$IMAGE")"
touch "$LOCALDIR/$(enc_ref "$IMAGE")"
touch "$WORK/role_stuck" "$WORK/health_fail"
export CRUCIBLE_HANDOFF_WAIT=1 CRUCIBLE_HANDOFF_INTERVAL=1
run_script "$IMAGE" "$DIGEST"
expect_eq "no-progress first run times out" 1 "$RC"
expect_eq "no-progress first run issues one restart" 1 "$(cat "$WORK/restart_count" 2>/dev/null || echo 0)"
if [ -f "$STATE/handoff-state" ]; then
  ok "no-progress activating hand-off retains state"
else
  fail "no-progress activating hand-off discarded state"
fi
run_script "$IMAGE" "$DIGEST"
expect_eq "no-progress retry remains pending" 1 "$RC"
expect_eq "no-progress retry does not restart again" 1 "$(cat "$WORK/restart_count" 2>/dev/null || echo 0)"
expect_eq "no-progress retry leaves marker pending" "pending:$PINNED_ID" "$(marker_content)"
unset CRUCIBLE_HANDOFF_WAIT CRUCIBLE_HANDOFF_INTERVAL

echo "--- 25) active old-timestamp hand-off is not restarted on retry ---"
reset
printf '%s\n' "$PINNED_ID" > "$IDSDIR/$(enc_ref "$IMAGE")"
touch "$LOCALDIR/$(enc_ref "$IMAGE")"
touch "$WORK/role_old_active" "$WORK/health_fail"
export CRUCIBLE_HANDOFF_WAIT=1 CRUCIBLE_HANDOFF_INTERVAL=1
run_script "$IMAGE" "$DIGEST"
expect_eq "old-timestamp first run times out" 1 "$RC"
expect_eq "old-timestamp first run issues one restart" 1 "$(cat "$WORK/restart_count" 2>/dev/null || echo 0)"
if [ -f "$STATE/handoff-state" ]; then
  ok "old-timestamp hand-off retains state"
else
  fail "old-timestamp hand-off discarded state"
fi
run_script "$IMAGE" "$DIGEST"
expect_eq "old-timestamp retry remains pending" 1 "$RC"
expect_eq "old-timestamp retry does not restart again" 1 "$(cat "$WORK/restart_count" 2>/dev/null || echo 0)"
expect_eq "old-timestamp retry leaves marker pending" "pending:$PINNED_ID" "$(marker_content)"
unset CRUCIBLE_HANDOFF_WAIT CRUCIBLE_HANDOFF_INTERVAL

echo "--- 26) health probe sends an allowed Host header ---"
reset
printf '%s\n' "$PINNED_ID" > "$IDSDIR/$(enc_ref "$IMAGE")"
touch "$LOCALDIR/$(enc_ref "$IMAGE")"
printf 'proxy.example\n' > "$WORK/health_host_required"
HEALTH_HOST="proxy.example"
export CRUCIBLE_HANDOFF_WAIT=1 CRUCIBLE_HANDOFF_INTERVAL=1
run_script "$IMAGE" "$DIGEST"
HEALTH_HOST="localhost"
unset CRUCIBLE_HANDOFF_WAIT CRUCIBLE_HANDOFF_INTERVAL
expect_eq "allowed-Host run completes" 0 "$RC"
expect_eq "allowed-Host run completes marker" "$PINNED_ID" "$(marker_content)"
expect_eq "allowed-Host run issues one restart" 1 "$(cat "$WORK/restart_count" 2>/dev/null || echo 0)"

echo "--- 27) crash after baseline write retries the restart ---"
reset
printf '%s\n' "$PINNED_ID" > "$IDSDIR/$(enc_ref "$IMAGE")"
touch "$LOCALDIR/$(enc_ref "$IMAGE")"
touch "$WORK/crash_after_handoff_state"
export CRUCIBLE_HANDOFF_WAIT=1 CRUCIBLE_HANDOFF_INTERVAL=1
run_script "$IMAGE" "$DIGEST"
first_rc=$RC
if [ "$first_rc" -ne 0 ]; then
  ok "simulated crash stops the first run"
else
  fail "simulated crash did not stop the first run"
fi
expect_eq "crash happens before restart" 0 "$(cat "$WORK/restart_count" 2>/dev/null || echo 0)"
if [ -f "$STATE/handoff-state" ]; then
  ok "crash leaves handoff state"
else
  fail "crash discarded handoff state"
fi
rm -f "$WORK/crash_after_handoff_state"
run_script "$IMAGE" "$DIGEST"
unset CRUCIBLE_HANDOFF_WAIT CRUCIBLE_HANDOFF_INTERVAL
expect_eq "retry after pre-restart crash completes" 0 "$RC"
expect_eq "retry after pre-restart crash issues restart" 1 "$(cat "$WORK/restart_count" 2>/dev/null || echo 0)"
expect_eq "retry after pre-restart crash completes marker" "$PINNED_ID" "$(marker_content)"

echo "--- 28) curl latency counts toward the wall-clock handoff deadline ---"
reset
printf '%s\n' "$PINNED_ID" > "$IDSDIR/$(enc_ref "$IMAGE")"
touch "$LOCALDIR/$(enc_ref "$IMAGE")"
touch "$WORK/role_stuck" "$WORK/health_fail"
printf '1\n' > "$WORK/curl_delay"
export CRUCIBLE_HANDOFF_WAIT=2 CRUCIBLE_HANDOFF_INTERVAL=1
run_script "$IMAGE" "$DIGEST"
unset CRUCIBLE_HANDOFF_WAIT CRUCIBLE_HANDOFF_INTERVAL
expect_eq "wall-clock timeout exits nonzero" 1 "$RC"
expect_eq "wall-clock timeout does not exceed budget with extra probes" 1 "$(stub_calls curl)"
expect_eq "wall-clock timeout advances fake clock only to deadline" 2 "$(cat "$WORK/clock")"
if grep -q -- '--max-time 2' "$CALLS"; then
  ok "curl receives the remaining wall-clock budget"
else
  fail "curl did not receive the remaining wall-clock budget"
  grep '^curl ' "$CALLS" | sed 's/^/  | /'
fi

echo "--- the rootless drop targets the declared service user ---"
if [ "$(stub_calls "runuser")" -ge 1 ]; then
  ok "the script dropped privileges $(stub_calls "runuser") time(s)"
else
  fail "no runuser call reached the stub"
fi
# Not just "a drop happened": the drop must go to the user the unit declares,
# or rootless podman writes into the wrong storage and the pull succeeds into a
# store the role units never see.
if grep -q "^runuser -u $SERVICE_USER -- " "$CALLS"; then
  ok "every runuser call drops to $SERVICE_USER (the declared service user)"
else
  fail "runuser did not drop to $SERVICE_USER"
  grep '^runuser ' "$CALLS" | sed 's/^/    /'
fi

echo "--- no metric machinery in the pull script (design note) ---"
if grep -qE 'write_metric|\.prom' "$WORK/pull.sh"; then
  fail "the pull script carries metric machinery; the design specifies only the weights textfile"
else
  ok "no metrics in the pull script"
fi

if [ -f "$WORK/error.log" ]; then
  fail "unexpected stub calls somewhere in the run"
  sed 's/^/    /' "$WORK/error.log"
fi

echo
if [ $status -eq 0 ]; then echo "ALL PASS"; else echo "FAILURES PRESENT"; fi
exit $status