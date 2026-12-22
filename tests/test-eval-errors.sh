#!/usr/bin/env bash
# Positive and negative eval-time tests for services.crucible assertions.
# Every case is a full module evaluation; nothing here needs a GPU, root, or
# network (except the NIX_PATH resolution, which is local).
set -uo pipefail
cd "$(dirname "$0")/.."
REPO="$PWD"

status=0
fail() { echo "FAIL: $*"; status=1; }
ok()   { echo "ok: $*"; }

# Resolve <nixpkgs> from the flake's locked input (same discipline as
# test-unit-invariance.sh): green means green on the nixpkgs hosts use.
if [ -z "${NIX_PATH:-}" ] || ! nix-instantiate --eval --expr 'toString <nixpkgs>' >/dev/null 2>&1; then
  nixpkgs_pinned="$(nix eval --impure --raw --expr \
    "(builtins.getFlake (toString \"$REPO\")).inputs.nixpkgs.outPath")" || {
    echo "FAIL: could not resolve the flake's nixpkgs input"; exit 1; }
  export NIX_PATH="nixpkgs=${nixpkgs_pinned}"
fi

# eval_case <name> <expect: ok|err> <extra-modules-nix> <crucible-attrset-nix> <grep-pattern>
eval_case() {
  local name="$1" expect="$2" extra="$3" crucible="$4" pattern="$5"
  local expr out rc
  expr="
    let
      mod = import $REPO/nixos/module.nix;
      halogen = if builtins.pathExists $REPO/../halogen-flash-flake/nixos/module.nix
                then import $REPO/../halogen-flash-flake/nixos/module.nix else null;
      ev = import <nixpkgs/nixos/lib/eval-config.nix> {
        system = \"x86_64-linux\";
        modules = [
          mod
          { system.stateVersion = \"26.05\"; }
        ] ++ $extra ++ [
          { services.crucible = ${crucible}; }
        ];
      };
      # Force the assertion boolean first; only when it is false do we look
      # at the message, and only rethrow this module's own. Unrelated nixpkgs
      # assertions (filesystems, grub) fail on a minimal eval and their
      # messages can themselves error, so they must not be forced.
      checkCrucibleAssertion = a:
        builtins.seq a.assertion
          (if a.assertion then true
           else
             let r = builtins.tryEval (a ? message && (builtins.substring 0 16 a.message == \"services.crucibl\"));
             in if r.success && r.value then throw a.message else true);
      checked = builtins.all checkCrucibleAssertion ev.config.assertions;
    in builtins.seq checked (builtins.seq ev.config.services.crucible.enable \"evaluated\")
  "
  out="$(nix-instantiate --eval --strict --expr "$expr" 2>&1)"; rc=$?
  if [ "$expect" = ok ]; then
    if [ $rc -eq 0 ] && [ "$out" = '"evaluated"' ]; then
      ok "$name"
    else
      fail "$name: expected successful eval, got rc=$rc:"; printf '%s\n' "$out" | tail -5 | sed 's/^/    /'
    fi
  else
    if [ $rc -ne 0 ] && printf '%s\n' "$out" | grep -qE "$pattern"; then
      ok "$name"
    else
      fail "$name: expected eval error matching /$pattern/, got rc=$rc:"
      printf '%s\n' "$out" | tail -5 | sed 's/^/    /'
    fi
  fi
}

HALOGEN_MODULE="$REPO/../halogen-flash-flake/nixos/module.nix"
# CI has no sibling halogen-flash-flake checkout. Fall back to a fixture stub
# that declares the same option surface the mutual-exclusion assert reads, so
# the case runs everywhere instead of skipping (finding 7): a skipped assert
# is an unverified success criterion, and the stub keeps the eval honest by
# declaring nothing the module does not actually read.
if [ ! -f "$HALOGEN_MODULE" ]; then
  HALOGEN_MODULE="$REPO/tests/fixtures/halogen-stub.nix"
fi
[ -f "$HALOGEN_MODULE" ] || { echo "FAIL: no halogen module or stub found"; exit 1; }

# --- positive controls -------------------------------------------------------
# The design table pins pull.enable, download.enable and
# download.toVersionedDir to default true; assert them explicitly.
out="$(nix-instantiate --eval --strict --expr "
  let
    mod = import $REPO/nixos/module.nix;
    ev = import <nixpkgs/nixos/lib/eval-config.nix> {
      system = \"x86_64-linux\";
      modules = [ mod { system.stateVersion = \"26.05\"; } ];
    };
    c = ev.config.services.crucible;
  in builtins.seq c.pull.enable
     (builtins.seq c.download.enable
     (builtins.seq c.download.toVersionedDir
       (if c.pull.enable && c.download.enable && c.download.toVersionedDir
        then \"defaults-ok\" else \"defaults-wrong\")))
" 2>&1)"; rc=$?
if [ $rc -eq 0 ] && [ "$out" = '"defaults-ok"' ]; then
  ok "pull/download defaults are enabled"
else
  fail "expected pull.enable, download.enable, toVersionedDir defaults true, got rc=$rc:"
  printf '%s\n' "$out" | tail -5 | sed 's/^/    /'
fi

eval_case "crucible standalone evaluates" ok "[]" \
  '{ enable = true; modelsBaseDir = "/var/lib/crucible-models"; modelProfile = "flash-next"; }' \
  "should-not-match"

# --- the halogen mutual exclusion -------------------------------------------
# Both modules visible and both enabled -> error naming the constraint.
out="$(nix-instantiate --eval --strict --expr "
  let
    mod = import $REPO/nixos/module.nix;
    halogen = import $HALOGEN_MODULE;
    ev = import <nixpkgs/nixos/lib/eval-config.nix> {
      system = \"x86_64-linux\";
      modules = [
        mod
        { system.stateVersion = \"26.05\"; }
        halogen
        { services.crucible.enable = true;
          services.crucible.modelsBaseDir = \"/var/lib/crucible-models\";
          services.crucible.modelProfile = \"flash-next\";
          services.halogenFlash.enable = true;
          services.halogenFlash.modelsDir = \"/var/lib/halogen-models\"; }
      ];
    };
    # Force the assertion boolean first; only when it is false do we look
    # at the message, and only rethrow this module's own. Unrelated nixpkgs
    # assertions (filesystems, grub) fail on a minimal eval and their
    # messages can themselves error, so they must not be forced.
    checkCrucibleAssertion = a:
      builtins.seq a.assertion
        (if a.assertion then true
         else
           let r = builtins.tryEval (a ? message && (builtins.substring 0 16 a.message == \"services.crucibl\"));
           in if r.success && r.value then throw a.message else true);
    checked = builtins.all checkCrucibleAssertion ev.config.assertions;
  in builtins.seq checked \"evaluated\"
" 2>&1)"; rc=$?
if [ $rc -ne 0 ] && printf '%s\n' "$out" | grep -qE 'mutually exclusive|GTT'; then
  ok "both enabled -> eval error"
else
  fail "both enabled: expected eval error, got rc=$rc"; printf '%s\n' "$out" | tail -5 | sed 's/^/    /'
fi
eval_case "both modules visible, halogen disabled -> ok" ok \
  "[ (import $HALOGEN_MODULE) ]" \
  '{ enable = true; modelsBaseDir = "/var/lib/crucible-models"; modelProfile = "flash-next"; }' \
  "should-not-match"

# --- bind address / key file -------------------------------------------------
eval_case "non-loopback bind without apiKeyFile -> error" err "[]" \
  '{ enable = true; modelsBaseDir = "/var/lib/crucible-models"; modelProfile = "flash-next";
     bindAddress = "0.0.0.0"; }' \
  "apiKeyFile|key file"
eval_case "loopback bind without key -> ok" ok "[]" \
  '{ enable = true; modelsBaseDir = "/var/lib/crucible-models"; modelProfile = "flash-next"; }' \
  "should-not-match"
eval_case "::1 bind without key -> ok" ok "[]" \
  '{ enable = true; modelsBaseDir = "/var/lib/crucible-models"; modelProfile = "flash-next";
     bindAddress = "::1"; }' \
  "should-not-match"

# --- rootless user without a uid ---------------------------------------------
# The missing-user case must reach the module's documented diagnostic, not a
# generic "attribute missing" crash on the unguarded users.users lookup.
# Anchor on the thrown error line: a bare phrase like "no declared uid" also
# matches the source-context echo of the (unguarded) assertion's message.
eval_case "non-root user without uid -> error" err "[]" \
  '{ enable = true; modelsBaseDir = "/var/lib/crucible-models"; modelProfile = "flash-next";
     user = "ollama"; }' \
  "error: services\.crucible: user.*no declared uid"
eval_case "non-root user with uid -> ok" ok \
  '[ { users.users.ollama.uid = 27002; } ]' \
  '{ enable = true; modelsBaseDir = "/var/lib/crucible-models"; modelProfile = "flash-next";
     user = "ollama"; }' \
  "should-not-match"

# --- revision, profile, retention --------------------------------------------
eval_case "empty download.revision -> error" err "[]" \
  '{ enable = true; modelsBaseDir = "/var/lib/crucible-models"; modelProfile = "flash-next";
     download.revision = ""; }' \
  "revision"
eval_case "unknown modelProfile -> error listing profiles" err "[]" \
  '{ enable = true; modelsBaseDir = "/var/lib/crucible-models"; modelProfile = "nope"; }' \
  "flash-next|qwen4|available"
eval_case "unset modelProfile -> error" err "[]" \
  '{ enable = true; modelsBaseDir = "/var/lib/crucible-models"; }' \
  "modelProfile"
eval_case "versionsToKeep = 0 -> error" err "[]" \
  '{ enable = true; modelsBaseDir = "/var/lib/crucible-models"; modelProfile = "flash-next";
     download.versionsToKeep = 0; }' \
  "versionsToKeep"
eval_case "versionsToKeep = 1 -> ok" ok "[]" \
  '{ enable = true; modelsBaseDir = "/var/lib/crucible-models"; modelProfile = "flash-next";
     download.versionsToKeep = 1; }' \
  "should-not-match"

echo
if [ $status -eq 0 ]; then echo "ALL PASS"; else echo "FAILURES PRESENT"; fi
exit $status
