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
        users.users.ollama.uid = 27002;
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
[ -n "$PODMAN_BIN" ]    || fail "no podman path in the script"
[ -n "$SYSTEMCTL_BIN" ] || fail "no systemctl path in the script"
[ -n "$RUNUSER_BIN" ]   || fail "no runuser path in the script"
[ -n "$ENV_BIN" ]       || fail "no env path in the script"
for p in "$PODMAN_BIN" "$SYSTEMCTL_BIN" "$RUNUSER_BIN" "$ENV_BIN"; do
  [ -n "$p" ] && assert_store_path_real "$p"
done

# Fix guard: a bare `runuser` is not on a unit's PATH, so every invocation must
# be a store path. See the podman() comment in nixos/module.nix for why the
# unit PATH cannot be relied on; comments are excluded, at any indent.
if grep -vE '^[[:space:]]*#' "$SCRIPT" | grep -qE '(^|[^/[:alnum:]])runuser([[:space:]]|$)'; then
  fail "the script invokes runuser by bare name; it will not resolve in the unit"
else
  ok "runuser is invoked by store path, not by bare name"
fi

# The drop runs podman through `env` to set HOME/XDG_RUNTIME_DIR. The path was
# proved real above; it is still rewritten so the stub log sees the podman call
# itself rather than a host binary in the middle.
stubify() { # script out
  sed -e "s|$PODMAN_BIN|$STUB/podman|g" \
      -e "s|$SYSTEMCTL_BIN|$STUB/systemctl|g" \
      -e "s|$RUNUSER_BIN|$STUB/runuser|g" \
      -e "s|$ENV_BIN|$(command -v env)|g" \
      "$1" > "$2"
  chmod +x "$2"
  # Nothing may still exec a real store binary: line 1 is the shebang, which
  # runs bash and is deliberately left alone.
  if tail -n +2 "$2" | grep -qE '/nix/store/[^ "]+/bin/'; then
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
#   digests_out         exists => printed by `podman images --digests ...`
#   local/<enc ref>     empty file => `podman image exists <ref>` succeeds
#   ids/<enc ref>       exists => `podman image inspect --format {{.Id}}`
#                       prints its contents
# Encoded ref: slashes -> %. Every stub invocation appends one line to
# $CALLS; the systemctl stub logs to $CALLS_SYSTEMCTL with argv boundaries.
cat > "$STUB/podman" <<'STUB'
#!/usr/bin/env bash
# Encoded ref: slashes -> %
enc() { printf '%s\n' "${1//\//%}"; }
log() { printf 'podman %s\n' "$*" >> "$CALLS"; }
case "$1" in
  pull)
    log pull "$2"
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
    # Only the --digests --format '{{.Digest}}' form is used by the script.
    # Pin the exact flag form, so reverting to a `{{.Id}}` comparison fails
    # here instead of passing on a stub that answers any question with the
    # answer the test wanted.
    if [ "$2 $3 $4" != "--digests --format {{.Digest}}" ]; then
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
      *) log image "$2" "$3"; exit 1 ;;
    esac ;;
  tag)
    log tag "$2" "$3"
    exit 0 ;;
  *)
    log "$@"
    exit 0 ;;
esac
STUB

cat > "$STUB/systemctl" <<'STUB'
#!/usr/bin/env bash
# Record argv BOUNDARIES, not a joined string: `try-restart --no-block
# crucible.service` (three argv) and a bogus single-argument form must not
# look identical in the log.
printf 'systemctl' >> "$CALLS_SYSTEMCTL"
for _a in "$@"; do printf ' [%s]' "$_a" >> "$CALLS_SYSTEMCTL"; done
printf '\n' >> "$CALLS_SYSTEMCTL"
exit 0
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
exit 0
STUB

chmod +x "$STUB"/podman "$STUB"/systemctl "$STUB"/runuser "$STUB"/sleep

# --- harness -----------------------------------------------------------------
# reset: wipe all scenario state. Each case then lays down only the files it
# cares about.
reset() {
  : > "$CALLS"; : > "$CALLS_SYSTEMCTL"; rm -f "$WORK/error.log"
  # Every scenario state file must be wiped, or one case leaks into the next.
  rm -f "$WORK/pull_fail" "$WORK/pull_attempts" "$WORK/digests_out"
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

# The unit supplies these through Environment= (test-unit-invariance.sh pins
# the presence of CRUCIBLE_IMAGE/DIGEST/LOCAL_IMAGE/SERVICE_USER/STATE_DIR on
# the unit); this harness injects the same contract to run the script.
run_script() { # image digest
  : > "$CALLS"; : > "$CALLS_SYSTEMCTL"
  HOME="$WORK/home" XDG_RUNTIME_DIR="$WORK/xdg" \
  WORK="$WORK" CALLS="$CALLS" CALLS_SYSTEMCTL="$CALLS_SYSTEMCTL" \
  CRUCIBLE_STATE_DIR="$STATE" \
  CRUCIBLE_IMAGE="$1" CRUCIBLE_DIGEST="$2" \
  CRUCIBLE_LOCAL_IMAGE="$LOCAL_IMAGE" CRUCIBLE_SERVICE_USER="ollama" \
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

echo "--- 1) happy path: pull, tag by id, restart, marker completed ---"
reset
# The image that was just pulled is in local storage under its full reference;
# the LOCAL tag is not there yet.
touch "$LOCALDIR/$(enc_ref "$IMAGE")"
printf '%s\n' "$PINNED_ID" > "$IDSDIR/$(enc_ref "$IMAGE")"
run_script "$IMAGE" "$DIGEST"
expect_eq "exit code" 0 "$RC"
expect_eq "pull calls" 1 "$(stub_calls "podman pull")"
expect_eq "tag by image id" "podman tag $PINNED_ID $LOCAL_IMAGE" "$(grep '^podman tag ' "$CALLS")"
expect_eq "marker completed" "$PINNED_ID" "$(marker_content)"
expect_eq "restart command" "systemctl [try-restart] [--no-block] [crucible.service]" "$(systemctl_argv)"
if [ ! -f "$WORK/error.log" ]; then ok "no unexpected stub calls"; else fail "unexpected stub calls"; cat "$WORK/error.log"; fi

echo "--- 2) registry down, manifest digest already local: succeed ---"
reset
touch "$WORK/pull_fail"
printf '%s\n' "$DIGEST" > "$WORK/digests_out"
# The digest fallback proved the BYTES are local; the publish step still needs
# `podman image exists` to answer yes for the reference, so the stub must
# carry the ref in its local set too.
touch "$LOCALDIR/$(enc_ref "$IMAGE")"
printf '%s\n' "$PINNED_ID" > "$IDSDIR/$(enc_ref "$IMAGE")"
run_script "$IMAGE" "$DIGEST"
expect_eq "exit code" 0 "$RC"
if grep -qF 'pinned digest already in local storage' "$WORK/out"; then
  ok "stdout reports the digest fallback"
else
  fail "stdout does not report the digest fallback"; sed 's/^/  | /' "$WORK/out"
fi
expect_eq "tag published" "podman tag $PINNED_ID $LOCAL_IMAGE" "$(grep '^podman tag ' "$CALLS")"
expect_eq "restart issued" "systemctl [try-restart] [--no-block] [crucible.service]" "$(systemctl_argv)"

echo "--- 3) regression pin: a config id must NOT satisfy the digest fallback ---"
# This is halogen's 2026-12-03 {{.Id}} confusion: the local images list holds
# the config digest, not the pinned manifest digest. If the script ever
# compares {{.Id}}, the fallback fires here and this case fails.
reset
touch "$WORK/pull_fail"
printf '%s\n' "$PINNED_ID" > "$WORK/digests_out"   # config-id shape, not $DIGEST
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
  ok "tag re-published (idempotent)"
else
  fail "expected the idempotent re-tag"
fi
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

echo "--- the rootless drop is exercised, not skipped ---"
if [ "$(stub_calls "runuser")" -ge 1 ]; then
  ok "the script dropped privileges $(stub_calls "runuser") time(s)"
else
  fail "no runuser call reached the stub"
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