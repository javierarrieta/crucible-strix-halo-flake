#!/usr/bin/env bash
# Regression tests for the additive profile catalog: built-ins from
# nixos/profiles.json must survive host assignments, field-by-field, with
# `environment` merging per key. Eval-based; no GPU, root, or network.
set -uo pipefail
cd "$(dirname "$0")/.."
REPO="$PWD"

status=0
fail() { echo "FAIL: $*"; status=1; }
ok()   { echo "ok: $*"; }

# Resolve <nixpkgs> from the flake's locked input (same discipline as
# test-eval-errors.sh): green means green on the nixpkgs hosts use.
if [ -z "${NIX_PATH:-}" ] || ! nix-instantiate --eval --expr 'toString <nixpkgs>' >/dev/null 2>&1; then
  nixpkgs_pinned="$(nix eval --impure --raw --expr \
    "(builtins.getFlake (toString \"$REPO\")).inputs.nixpkgs.outPath")" || {
    echo "FAIL: could not resolve the flake's nixpkgs input"; exit 1; }
  export NIX_PATH="nixpkgs=${nixpkgs_pinned}"
fi

# catalog_case <name> <host-profiles-assignment-nix> <body-expr-nix>
# Evaluates the module with the host assignment on `services.crucible` and
# runs <body-expr-nix> with `c` bound to the merged services.crucible config
# and `json` bound to the shipped catalog. The body must yield "ok"; anything
# else (or an eval error) is a failure, and the error output is shown.
catalog_case() {
  local name="$1" host="$2" body="$3"
  local expr out rc
  expr="
    let
      mod = import $REPO/nixos/module.nix;
      ev = import <nixpkgs/nixos/lib/eval-config.nix> {
        system = \"x86_64-linux\";
        modules = [
          mod
          { system.stateVersion = \"26.05\"; }
          { services.crucible = $host; }
        ];
      };
      c = ev.config.services.crucible;
      json = builtins.fromJSON (builtins.readFile $REPO/nixos/profiles.json);
      keys = builtins.attrNames json;
      sortedKeys = builtins.sort (a: b: a < b) (keys ++ [ \"hostpack\" ]);
      builtinNames = builtins.attrNames c.profiles;
      # Every built-in entry present and deep-equal to the shipped one. For
      # cases that override a built-in field, the body checks that profile
      # explicitly instead.
      fields = [ \"label\" \"repo\" \"revision\" \"exclude\" \"environment\" \"serveArgs\" ];
      entryOf = name: builtins.all (f: c.profiles.\${name}.\${f} == json.\${name}.\${f}) fields;
      allBuiltinsIntact = builtins.all (n:
        builtins.elem n builtinNames && entryOf n) keys;
    in ${body}
  "
  out="$(nix-instantiate --eval --strict --expr "$expr" 2>&1)"; rc=$?
  if [ $rc -eq 0 ] && [ "$out" = '"ok"' ]; then
    ok "$name"
  else
    fail "$name: expected \"ok\", got rc=$rc:"
    printf '%s\n' "$out" | tail -8 | sed 's/^/    /'
  fi
}

# --- default catalog ---------------------------------------------------------
# No host assignment: cfg.profiles must be exactly the shipped 13 entries.
catalog_case "default catalog contains all 13 built-ins" "{ }" '
  if builtinNames == keys then
    if allBuiltinsIntact then "ok" else throw "a built-in entry diverges from profiles.json"
  else throw "default catalog names ${toString builtinNames} != shipped ${toString keys}"'

# --- additive: host adds a new family ---------------------------------------
catalog_case "host adds a new family, all built-ins intact (14 entries)" \
  "{ profiles.hostpack = { label = \"Host pack\"; repo = \"owner/repo\"; revision = \"abc123\"; }; }" '
  if builtinNames != sortedKeys then
    throw "expected ${toString sortedKeys}, got ${toString builtinNames}"
  else if allBuiltinsIntact then
    if c.profiles.hostpack.revision == "abc123" then "ok"
    else throw "hostpack entry lost its host fields"
  else throw "a built-in entry was lost or altered by the host addition"'

# --- per-field merge: overriding one field of a built-in --------------------
# qwen4 has environment { CRUCIBLE_PLE_HOST = "1"; } and empty exclude/
# serveArgs; overriding revision must preserve every other field.
catalog_case "host overriding qwen4.revision preserves the other fields" \
  "{ profiles.qwen4.revision = \"deadbeefdeadbeefdeadbeefdeadbeefdeadbeef\"; }" '
  if builtinNames != keys then
    throw "the catalog lost entries"
  else if c.profiles.qwen4.revision != "deadbeefdeadbeefdeadbeefdeadbeefdeadbeef" then
    throw "the host revision override did not land"
  else if c.profiles.qwen4.repo != json.qwen4.repo then
    throw "the built-in repo was lost"
  else if c.profiles.qwen4.label != json.qwen4.label then
    throw "the built-in label was lost"
  else if c.profiles.qwen4.exclude != json.qwen4.exclude then
    throw "the built-in exclude was lost"
  else if c.profiles.qwen4.environment != json.qwen4.environment then
    throw "the built-in environment was lost"
  else if c.profiles.qwen4.serveArgs != json.qwen4.serveArgs then
    throw "the built-in serveArgs was lost"
  else "ok"'

# --- per-key merge: environment merges per key ------------------------------
# flash-next carries eight env keys; overriding one must keep the siblings.
catalog_case "host overriding one flash-next env key keeps the siblings" \
  "{ profiles.flash-next.environment.CRUCIBLE_TWIN = \"0\"; }" '
  if c.profiles.flash-next.environment.CRUCIBLE_TWIN != "0" then
    throw "the host env override did not land"
  else if c.profiles.flash-next.environment != (json.flash-next.environment // { CRUCIBLE_TWIN = "0"; }) then
    throw "sibling env keys or the other profile fields were lost"
  else if c.profiles.flash-next.revision != json.flash-next.revision then
    throw "the built-in revision was lost"
  else "ok"'

# --- modelProfile against host-added and unknown names ----------------------
# An unknown modelProfile with a host-added family present must list the
# built-ins AND the host addition as available. Reuse the existing harness
# discipline: force the assertion booleans, rethrowing only this module's.
out="$(nix-instantiate --eval --strict --expr "
  let
    mod = import $REPO/nixos/module.nix;
    ev = import <nixpkgs/nixos/lib/eval-config.nix> {
      system = \"x86_64-linux\";
      modules = [
        mod
        { system.stateVersion = \"26.05\"; }
        { services.crucible = {
            enable = true;
            modelsBaseDir = \"/var/lib/crucible-models\";
            modelProfile = \"nope\";
            profiles.hostpack = { label = \"Host pack\"; repo = \"owner/repo\"; revision = \"abc123\"; };
          }; }
      ];
    };
    crucibleMsgs = builtins.filter (a: a.assertion == false
      && builtins.substring 0 16 a.message == \"services.crucibl\") ev.config.assertions;
  in if builtins.length crucibleMsgs != 1 then
       throw \"expected exactly one failing crucible assertion\"
     else if builtins.match \".*Available: .*hostpack.*\" (builtins.head crucibleMsgs).message == null then
       throw \"the error listing does not include the host-added profile: \" + (builtins.head crucibleMsgs).message
     else if builtins.match \".*flash-next.*\" (builtins.head crucibleMsgs).message == null then
       throw \"the error listing does not include the built-ins: \" + (builtins.head crucibleMsgs).message
     else \"ok\"
" 2>&1)"; rc=$?
if [ $rc -eq 0 ] && [ "$out" = '"ok"' ]; then
  ok "unknown modelProfile error lists built-ins plus the host addition"
else
  fail "unknown modelProfile listing: expected \"ok\", got rc=$rc:"
  printf '%s\n' "$out" | tail -8 | sed 's/^/    /'
fi

out="$(nix-instantiate --eval --strict --expr "
  let
    mod = import $REPO/nixos/module.nix;
    ev = import <nixpkgs/nixos/lib/eval-config.nix> {
      system = \"x86_64-linux\";
      modules = [
        mod
        { system.stateVersion = \"26.05\"; }
        { services.crucible = {
            enable = true;
            modelsBaseDir = \"/var/lib/crucible-models\";
            modelProfile = \"hostpack\";
            profiles.hostpack = { label = \"Host pack\"; repo = \"owner/repo\"; revision = \"abc123\"; };
          }; }
      ];
    };
    checkCrucibleAssertion = a:
      builtins.seq a.assertion
        (if a.assertion then true
         else
           let r = builtins.tryEval (a ? message && (builtins.substring 0 16 a.message == \"services.crucibl\"));
           in if r.success && r.value then throw a.message else true);
    checked = builtins.all checkCrucibleAssertion ev.config.assertions;
  in builtins.seq checked
     (builtins.seq ev.config.services.crucible.modelProfile \"ok\")
" 2>&1)"; rc=$?
if [ $rc -eq 0 ] && [ "$out" = '"ok"' ]; then
  ok "modelProfile on a host-added family evaluates"
else
  fail "modelProfile host-added family: expected \"ok\", got rc=$rc:"
  printf '%s\n' "$out" | tail -8 | sed 's/^/    /'
fi

echo
if [ $status -eq 0 ]; then echo "ALL PASS"; else echo "FAILURES PRESENT"; fi
exit $status