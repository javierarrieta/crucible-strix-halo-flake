#!/usr/bin/env bash
# Pins on the generated unit text: the crash-safe stop path, the container
# contract, the digest/revision indirections, and (Task 4) the weights
# invariance. Run from the repo root: ./tests/test-unit-invariance.sh
set -uo pipefail
cd "$(dirname "$0")/.."
REPO="$PWD"

REV_A="aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
REV_B="bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
IMG_A="ghcr.io/jaedync/crucible-strix-halo:v0.51.4@sha256:c746345b848183f8a91b930df84fc1c005318b6856db5e8c2cb6b14d619d5baa"
IMG_B="ghcr.io/jaedync/crucible-strix-halo:v0.51.4@sha256:eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee"

status=0
fail() { echo "FAIL: $*"; status=1; }
ok()   { echo "ok: $*"; }

# Resolve <nixpkgs> from the flake's locked input, same as test-eval-errors.sh.
if [ -z "${NIX_PATH:-}" ] || ! nix-instantiate --eval --expr 'toString <nixpkgs>' >/dev/null 2>&1; then
  nixpkgs_pinned="$(nix eval --impure --raw --expr \
    "(builtins.getFlake (toString \"$REPO\")).inputs.nixpkgs.outPath")" || {
    echo "FAIL: could not resolve the flake's nixpkgs input"; exit 1; }
  export NIX_PATH="nixpkgs=${nixpkgs_pinned}"
fi

# The trailing `;` belongs HERE, not in the caller's argument: the caller
# passes `rev = "..."` through a "$(...)" capture, where the escaped quotes
# collapse and a missing separator becomes `rev = ""` — a parse error that
# surfaces only as an empty render.
render() { # extra args to the harness attrset
  nix-instantiate --eval --raw \
    --expr "import ./tests/unit-invariance.nix { $1; }" 2>/dev/null
}

# --- role unit: stop path and container contract (root, versioned) ---------
R="$(render "rev = \"$REV_A\"")"
[ -n "$R" ] || { fail "harness failed to evaluate"; nix-instantiate --eval --raw --expr "import ./tests/unit-invariance.nix { rev = \"$REV_A\"; }"; exit 1; }

# The dump prefixes are the unit name uppercased with `-` -> `_`, so
# `crucible` units emit `CRUCIBLE_CFG_*` — the casing the Task 4-5 pins
# build on.
execstop="$(printf '%s\n' "$R" | grep '^CRUCIBLE_CFG_ExecStop=' || true)"
case "$execstop" in
  *'-/bin/podman stop -t 130 --ignore crucible'*|*'/bin/podman stop -t 130 --ignore crucible'*)
    # The leading `-` may or may not survive the dump verbatim; check both the
    # drain timeout and the --ignore name explicitly below.
    ok "ExecStop present" ;;
  *) fail "ExecStop missing or malformed: $execstop";;
esac
# Anchored at the attribute name and start of line: an unanchored 'ExecStop=-'
# could in principle be satisfied by the ExecStopPost line.
printf '%s\n' "$R" | grep -q -- '^CRUCIBLE_CFG_ExecStop=-' \
  && ok "ExecStop is -prefixed (cleanup error cannot fail the unit)" \
  || fail "ExecStop is not -prefixed"
printf '%s\n' "$R" | grep -q -- '-t 130 --ignore crucible' \
  && ok "ExecStop drains for 130 s (upstream's conversation-save budget)" \
  || fail "ExecStop lost the -t 130 drain"
printf '%s\n' "$R" | grep -q 'ExecStopPost=-.*podman rm -f --ignore crucible' \
  && ok "ExecStopPost backstop present and -prefixed" \
  || fail "ExecStopPost missing/malformed"
tss="$(printf '%s\n' "$R" | grep -o 'CRUCIBLE_CFG_TimeoutStopSec=[0-9]*' | cut -d= -f2)"
[ "${tss:-0}" -gt 130 ] \
  && ok "TimeoutStopSec ($tss) exceeds the 130 s drain" \
  || fail "TimeoutStopSec ($tss) does not exceed the drain"
printf '%s\n' "$R" | grep -q 'CFG_ExecStart=.*--replace' \
  && ok "--replace on start" || fail "--replace missing from ExecStart"
for needle in '--device /dev/kfd' '--device /dev/dri' 'keep-groups' 'seccomp=unconfined' '--ipc=host' 'memlock=-1:-1'; do
  printf '%s\n' "$R" | grep -q -- "$needle" && ok "container contract: $needle" || fail "container contract missing: $needle"
done
printf '%s\n' "$R" | grep -q -- '-p 127.0.0.1:8790:8790' \
  && ok "loopback port publish on the default network" || fail "missing -p 127.0.0.1:8790:8790"
if printf '%s\n' "$R" | grep -q -- '--network=host\|--network host'; then
  fail "--network=host must never appear"
else
  ok "no --network=host"
fi
printf '%s\n' "$R" | grep -q -- '-v /var/lib/crucible-models/flash-next/current:/models:ro' \
  && ok "versioned mount source is the current symlink" || fail "mount source wrong"
printf '%s\n' "$R" | grep -q -- 'CRUCIBLE_ALLOWED_HOSTS=localhost,127.0.0.1,\[::1\]' \
  && ok "allowed-hosts default emitted" || fail "allowed-hosts default missing"
printf '%s\n' "$R" | grep -q -- '/models --host 0.0.0.0 --port 8790' \
  && ok "serve argv: pack path + --host 0.0.0.0 --port" || fail "serve argv wrong"

# --- rootless rendering --------------------------------------------------------
RL="$(render "rev = \"$REV_A\"; user = \"ollama\"")"
printf '%s\n' "$RL" | grep -q 'HOME=/var/lib/crucible' \
  && ok "rootless: HOME=podmanHome" || fail "rootless HOME missing"
printf '%s\n' "$RL" | grep -q 'XDG_RUNTIME_DIR=/run/user/27002' \
  && ok "rootless: XDG_RUNTIME_DIR from the declared uid" || fail "rootless XDG_RUNTIME_DIR wrong"
printf '%s\n' "$RL" | grep -q 'CFG_User=ollama' \
  && ok "rootless: User= is the declared user" || fail "User= wrong"

echo
if [ $status -eq 0 ]; then echo "ALL PASS"; else echo "FAILURES PRESENT"; fi
exit $status
