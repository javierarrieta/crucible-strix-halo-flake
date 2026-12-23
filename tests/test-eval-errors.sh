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
    # versionsToKeep=0 is a type error (ints.positive), not an assertion, so
    # force the option itself; otherwise a passing assertion list would never
    # evaluate it and the case would pass by not looking.
    in builtins.seq checked
         (builtins.seq ev.config.services.crucible.download.versionsToKeep
           (builtins.seq ev.config.services.crucible.enable \"evaluated\"))
  "
  out="$(nix-instantiate --eval --strict --expr "$expr" 2>&1)"; rc=$?
  if [ "$expect" = ok ]; then
    if [ $rc -eq 0 ] && [ "$out" = '"evaluated"' ]; then
      ok "$name"
    else
      fail "$name: expected successful eval, got rc=$rc:"; printf '%s\n' "$out" | tail -5 | sed 's/^/    /'
    fi
  else
    if [ $rc -ne 0 ] && grep -qE "$pattern" <<< "$out"; then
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
if [ $rc -ne 0 ] && grep -qE 'mutually exclusive|GTT' <<< "$out"; then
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
eval_case "[::1] bracketed bind without key -> ok" ok "[]" \
  '{ enable = true; modelsBaseDir = "/var/lib/crucible-models"; modelProfile = "flash-next";
     bindAddress = "[::1]"; }' \
  "should-not-match"
# A malformed bindAddress must fail at eval, not render a broken -p spec. The
# empty string is the dangerous one: podman reads "-p :8790:8790" as "publish
# on every interface" rather than rejecting it, so the old module would have
# silently exposed the endpoint on all interfaces (the loopback assertion still
# demanded a key file, so it was not an unauthenticated hole -- but the render
# was wrong and the operator's intent was not what happened).
eval_case "empty bindAddress -> error" err "[]" \
  '{ enable = true; modelsBaseDir = "/var/lib/crucible-models"; modelProfile = "flash-next";
     bindAddress = ""; }' \
  "not a well-formed host"
eval_case "bindAddress with a port -> error" err "[]" \
  '{ enable = true; modelsBaseDir = "/var/lib/crucible-models"; modelProfile = "flash-next";
     bindAddress = "[::1]:8790"; }' \
  "not a well-formed host"
eval_case "bindAddress with a path separator -> error" err "[]" \
  '{ enable = true; modelsBaseDir = "/var/lib/crucible-models"; modelProfile = "flash-next";
     bindAddress = "127.0.0.1/8790"; }' \
  "not a well-formed host"
# A full IPv6 literal with several colons is well formed and must stay
# accepted; the port-suffix rejection keys on exactly one colon, so this is the
# case that proves the colon count is not simply "any colon is bad".
eval_case "full IPv6 literal bind -> ok" ok "[]" \
  '{ enable = true; modelsBaseDir = "/var/lib/crucible-models"; modelProfile = "flash-next";
     bindAddress = "2001:db8::1"; apiKeyFile = "/run/crucible-api-key"; }' \
  "should-not-match"

# --- malformed IPv6 literals (finding 18) -------------------------------------
# The old permissive check was [0-9A-Fa-f:.]*:[0-9A-Fa-f:.]*, which accepts
# ANY colon-rich hex-ish string: ":::", "fe80:::1", "1::2::3" and "::::" all
# passed and rendered as broken/ambiguous -p specs. A conservative parser
# must accept only real IPv6 literals: <= 8 groups of 1-4 hex digits, or one
# "::" compressing zero or more groups (both sides together <= 7 groups).
eval_case "bindAddress :::: -> error" err "[]" \
  '{ enable = true; modelsBaseDir = "/var/lib/crucible-models"; modelProfile = "flash-next";
     bindAddress = "::::"; apiKeyFile = "/run/crucible-api-key"; }' \
  "not a well-formed host"
eval_case "bindAddress ::: -> error" err "[]" \
  '{ enable = true; modelsBaseDir = "/var/lib/crucible-models"; modelProfile = "flash-next";
     bindAddress = ":::"; apiKeyFile = "/run/crucible-api-key"; }' \
  "not a well-formed host"
eval_case "bindAddress fe80:::1 -> error" err "[]" \
  '{ enable = true; modelsBaseDir = "/var/lib/crucible-models"; modelProfile = "flash-next";
     bindAddress = "fe80:::1"; apiKeyFile = "/run/crucible-api-key"; }' \
  "not a well-formed host"
eval_case "bindAddress 1::2::3 -> error" err "[]" \
  '{ enable = true; modelsBaseDir = "/var/lib/crucible-models"; modelProfile = "flash-next";
     bindAddress = "1::2::3"; apiKeyFile = "/run/crucible-api-key"; }' \
  "not a well-formed host"
eval_case "bindAddress 5-hex-digit group -> error" err "[]" \
  '{ enable = true; modelsBaseDir = "/var/lib/crucible-models"; modelProfile = "flash-next";
     bindAddress = "12345::1"; apiKeyFile = "/run/crucible-api-key"; }' \
  "not a well-formed host"
eval_case "bindAddress 9 full groups -> error" err "[]" \
  '{ enable = true; modelsBaseDir = "/var/lib/crucible-models"; modelProfile = "flash-next";
     bindAddress = "1:2:3:4:5:6:7:8:9"; apiKeyFile = "/run/crucible-api-key"; }' \
  "not a well-formed host"
eval_case "bindAddress 8 groups plus :: (over-compressed) -> error" err "[]" \
  '{ enable = true; modelsBaseDir = "/var/lib/crucible-models"; modelProfile = "flash-next";
     bindAddress = "1:2:3:4:5:6:7::8"; apiKeyFile = "/run/crucible-api-key"; }' \
  "not a well-formed host"
# Positive controls for the strict parser: real IPv6 literals must survive.
eval_case "bindAddress all-zeros :: -> ok" ok "[]" \
  '{ enable = true; modelsBaseDir = "/var/lib/crucible-models"; modelProfile = "flash-next";
     bindAddress = "::"; apiKeyFile = "/run/crucible-api-key"; }' \
  "should-not-match"
eval_case "bindAddress 8 full groups -> ok" ok "[]" \
  '{ enable = true; modelsBaseDir = "/var/lib/crucible-models"; modelProfile = "flash-next";
     bindAddress = "1:2:3:4:5:6:7:8"; apiKeyFile = "/run/crucible-api-key"; }' \
  "should-not-match"
eval_case "bindAddress full expanded ::-form -> ok" ok "[]" \
  '{ enable = true; modelsBaseDir = "/var/lib/crucible-models"; modelProfile = "flash-next";
     bindAddress = "fe80:0:0:0:0:0:0:1"; apiKeyFile = "/run/crucible-api-key"; }' \
  "should-not-match"

# --- apiKeyFile is a RUNTIME path string, never a Nix path (finding 1) ------
# A Nix path literal (/run/crucible-api-key) is copied into the Nix store when
# it reaches unit text: the SOPS-provisioned key would land world-readable in
# /nix/store, and the mount would point at the store copy, not the runtime
# file. The option type must be a string so the path syntax is a type error
# and hosts are forced to the quoted runtime path.
eval_case "apiKeyFile as Nix path syntax -> type error" err "[]" \
  '{ enable = true; modelsBaseDir = "/var/lib/crucible-models"; modelProfile = "flash-next";
     bindAddress = "fd00::1"; apiKeyFile = /run/crucible-api-key; }' \
  "null or string"
eval_case "apiKeyFile relative -> error" err "[]" \
  '{ enable = true; modelsBaseDir = "/var/lib/crucible-models"; modelProfile = "flash-next";
     bindAddress = "fd00::1"; apiKeyFile = "run/crucible-api-key"; }' \
  "apiKeyFile must be an absolute runtime path"
eval_case "apiKeyFile / -> error" err "[]" \
  '{ enable = true; modelsBaseDir = "/var/lib/crucible-models"; modelProfile = "flash-next";
     bindAddress = "fd00::1"; apiKeyFile = "/"; }' \
  "apiKeyFile must be an absolute runtime path"
# Positive control: the quoted absolute string must keep working (the
# loopback/API-key assertions above must not regress with the new type).
eval_case "apiKeyFile quoted absolute string -> ok" ok "[]" \
  '{ enable = true; modelsBaseDir = "/var/lib/crucible-models"; modelProfile = "flash-next";
     bindAddress = "fd00::1"; apiKeyFile = "/run/crucible-api-key"; }' \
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
  '[ { users.groups.ollama = { }; users.users.ollama = { isSystemUser = true; uid = 27002; group = "ollama"; }; } ]' \
  '{ enable = true; modelsBaseDir = "/var/lib/crucible-models"; modelProfile = "flash-next";
     user = "ollama"; }' \
  "should-not-match"

# A complete README-style rootless declaration must not trip pinned nixpkgs'
# own user assertions (exactly one of isSystemUser/isNormalUser, non-empty
# group) when config.assertions is forced. The rendered tmpfiles rules are
# checked for BOTH layout modes: versioned keeps the profile dir root-owned
# (finding 2), unversioned keeps the service user owning the dir its own
# fetch writes (old contract, preserved).
user_expr_file="$(mktemp)"
cat > "$user_expr_file" <<'NIXEOF'
let
  mod = import @REPO@/nixos/module.nix;
  ev = import <nixpkgs/nixos/lib/eval-config.nix> {
    system = "x86_64-linux";
    modules = [
      mod
      { system.stateVersion = "26.05"; }
      {
        users.groups.ollama = { };
        users.users.ollama = {
          isSystemUser = true;
          uid = 27002;
          group = "ollama";
          extraGroups = [ "video" "render" ];
        };
      }
      {
        services.crucible = {
          enable = true;
          modelsBaseDir = "/var/lib/crucible-models";
          modelProfile = "flash-next";
          user = "ollama";
        };
      }
    ];
  };
  failedMessages = map (a:
    if a.assertion then ""
    else
      let r = builtins.tryEval (builtins.toString (a.message or ""));
      in if r.success then r.value else ""
  ) ev.config.assertions;
  userFailures = builtins.filter
    (m: builtins.match ".*users\\.users\\.ollama.*" m != null)
    failedMessages;
  rules = ev.config.systemd.tmpfiles.rules;
  # Only the rules that name the profile dir, in both modes; the exact
  # serialized arrays are what the shell side pins.
  pdRule = r: builtins.match ".*/crucible-models/flash-next.*" r != null;
  pdRulesV = builtins.filter pdRule rules;
  # The UNVERSIONED render: the role unit's own ExecStartPre fetches as the
  # service user, so the service user must own the profile dir there.
  evU = import <nixpkgs/nixos/lib/eval-config.nix> {
    system = "x86_64-linux";
    modules = [
      mod
      { system.stateVersion = "26.05"; }
      {
        users.groups.ollama = { };
        users.users.ollama = {
          isSystemUser = true;
          uid = 27002;
          group = "ollama";
        };
      }
      {
        services.crucible = {
          enable = true;
          modelsBaseDir = "/var/lib/crucible-models";
          modelProfile = "flash-next";
          user = "ollama";
          download.toVersionedDir = false;
        };
      }
    ];
  };
  rulesU = evU.config.systemd.tmpfiles.rules;
  pdRulesU = builtins.filter pdRule rulesU;
  # extraGroups is part of the README rootless example (finding 9): the
  # GPU device groups. The declaration must stay valid with them declared.
  userGroups = ev.config.users.users.ollama.extraGroups or [ ];
in
  {
    userAssertions = if userFailures == [] then "clean" else builtins.toJSON userFailures;
    inherit pdRulesV pdRulesU userGroups;
  }
NIXEOF
sed -i "s|@REPO@|$REPO|g" "$user_expr_file"
out="$(nix eval --impure --json --file "$user_expr_file" 2>&1)"; rc=$?
rm -f "$user_expr_file"
if [ $rc -eq 0 ] && grep -q '"userAssertions":"clean"' <<< "$out"; then
  ok "valid rootless declaration emits no failed users.users.ollama assertions"
else
  fail "valid rootless declaration tripped a user assertion (rc=$rc):"
  printf '%s\n' "$out" | tail -5 | sed 's/^/    /'
fi
# Finding 2: in VERSIONED mode the sync state (versions/, current, markers)
# is root-owned runtime state the root weights unit writes. tmpfiles must
# NOT hand it to the service user -- a recursive chown would let the service
# account replace the very trees and markers that gate what the server is
# served. The d rule keeps the dir root-owned 0755 (readable by the service
# account and the rootless container) and no Z rule may exist.
if [ $rc -eq 0 ] \
  && grep -qF '"pdRulesV":["d /var/lib/crucible-models/flash-next 0755 root root - -"]' <<< "$out"; then
  ok "versioned rootless: profile dir stays root-owned, no recursive chown to the service user"
else
  fail "versioned rootless tmpfiles hand sync state to the service user (rc=$rc):"
  printf '%s\n' "$out" | tail -5 | sed 's/^/    /'
fi
# The UNVERSIONED render keeps the old contract: the service user's own
# ExecStartPre fetch writes the profile dir, so it owns it (d 0755 user)
# and Z fixes ownership recursively WITHOUT changing modes.
if [ $rc -eq 0 ] \
  && grep -qF '"pdRulesU":["d /var/lib/crucible-models/flash-next 0755 ollama ollama - -","Z /var/lib/crucible-models/flash-next - ollama ollama - -"]' <<< "$out"; then
  ok "unversioned rootless: service user owns the profile dir it fetches into (Z keeps modes)"
else
  fail "unversioned rootless tmpfiles lost the service-user ownership (rc=$rc):"
  printf '%s\n' "$out" | tail -5 | sed 's/^/    /'
fi
# Finding 9: the README rootless example declares the GPU device groups;
# the declaration above carries them and must render them through.
if [ $rc -eq 0 ] && grep -qF '"userGroups":["video","render"]' <<< "$out"; then
  ok "rootless declaration carries the video/render device groups"
else
  fail "rootless declaration does not carry video/render extraGroups (rc=$rc)"
fi
# ...and the README's complete rootless example must actually say so, or the
# docs keep telling operators to declare a user that cannot see /dev/kfd or
# /dev/dri. Fixture check on the doc itself.
if sed -n '/^users.users.ollama = {/,/^};/p' README.md | grep -qF 'extraGroups = [ "video" "render" ];'; then
  ok "README rootless example declares the video/render device groups"
else
  fail "README rootless example is missing the video/render extraGroups"
fi

# --- revision, profile, retention --------------------------------------------
eval_case "empty download.revision -> error" err "[]" \
  '{ enable = true; modelsBaseDir = "/var/lib/crucible-models"; modelProfile = "flash-next";
     download.revision = ""; }' \
  "revision"
eval_case "download.revision with slash -> error" err "[]" \
  '{ enable = true; modelsBaseDir = "/var/lib/crucible-models"; modelProfile = "flash-next";
     download.revision = "feature/x"; }' \
  "safe single path component"
eval_case "download.revision '..' -> error" err "[]" \
  '{ enable = true; modelsBaseDir = "/var/lib/crucible-models"; modelProfile = "flash-next";
     download.revision = ".."; }' \
  "safe single path component"
eval_case "download.revision leading dot -> error" err "[]" \
  '{ enable = true; modelsBaseDir = "/var/lib/crucible-models"; modelProfile = "flash-next";
     download.revision = ".hidden"; }' \
  "safe single path component"
eval_case "simple tag download.revision -> ok" ok "[]" \
  '{ enable = true; modelsBaseDir = "/var/lib/crucible-models"; modelProfile = "flash-next";
     download.revision = "v0.51.4_rc-1"; }' \
  "should-not-match"
# A host-added profile KEY is interpolated into the weights paths just like a
# revision, so the same single-component rule applies to it — the known-profile
# assertion alone would let "a/b" through when the catalog carries it.
eval_case "host profile name with slash -> error" err \
  '[ { services.crucible.profiles."a/b" = { label = "x"; repo = "o/p"; revision = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"; }; } ]' \
  '{ enable = true; modelsBaseDir = "/var/lib/crucible-models"; modelProfile = "a/b"; }' \
  "safe single path component"
eval_case "modelsBaseDir empty -> error" err "[]" \
  '{ enable = true; modelsBaseDir = ""; modelProfile = "flash-next"; }' \
  "modelsBaseDir must be an absolute path"
eval_case "modelsBaseDir relative -> error" err "[]" \
  '{ enable = true; modelsBaseDir = "var/lib/models"; modelProfile = "flash-next"; }' \
  "modelsBaseDir must be an absolute path"
eval_case "modelsBaseDir / -> error" err "[]" \
  '{ enable = true; modelsBaseDir = "/"; modelProfile = "flash-next"; }' \
  "modelsBaseDir must be an absolute path"
eval_case "rootless podmanHome empty -> error" err \
  '[ { users.groups.ollama = { }; users.users.ollama = { isSystemUser = true; uid = 27002; group = "ollama"; }; } ]' \
  '{ enable = true; user = "ollama"; modelsBaseDir = "/var/lib/crucible-models"; modelProfile = "flash-next";
     podmanHome = ""; }' \
  "podmanHome must be an absolute path"
eval_case "root default podmanHome unchecked -> ok" ok "[]" \
  '{ enable = true; modelProfile = "flash-next"; modelsBaseDir = "/var/lib/crucible-models";
     podmanHome = ""; }' \
  "should-not-match"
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

# --- served model ID (modelName) ---------------------------------------------
# The ID clients send in the model field: one safe token, and never both
# modelName and a serveArgs --model-id (the rendered argv would carry two).
eval_case "modelName empty -> error" err "[]" \
  '{ enable = true; modelsBaseDir = "/var/lib/crucible-models"; modelProfile = "flash-next";
     modelName = ""; }' \
  "safe served model ID"
eval_case "modelName with space -> error" err "[]" \
  '{ enable = true; modelsBaseDir = "/var/lib/crucible-models"; modelProfile = "flash-next";
     modelName = "my model"; }' \
  "safe served model ID"
eval_case "modelName leading dash -> error" err "[]" \
  '{ enable = true; modelsBaseDir = "/var/lib/crucible-models"; modelProfile = "flash-next";
     modelName = "-flag"; }' \
  "safe served model ID"
eval_case "modelName with slash -> error" err "[]" \
  '{ enable = true; modelsBaseDir = "/var/lib/crucible-models"; modelProfile = "flash-next";
     modelName = "a/b"; }' \
  "safe served model ID"
eval_case "modelName + serveArgs --model-id -> error" err "[]" \
  '{ enable = true; modelsBaseDir = "/var/lib/crucible-models"; modelProfile = "flash-next";
     modelName = "hy4-flash";
     profiles.flash-next.serveArgs = [ "--model-id" "other" ]; }' \
  "both name a --model-id"
# serveArgs carrying --model-id alone is the raw-argv escape hatch and must
# keep working when modelName is null.
eval_case "serveArgs --model-id without modelName -> ok" ok "[]" \
  '{ enable = true; modelsBaseDir = "/var/lib/crucible-models"; modelProfile = "flash-next";
     profiles.flash-next.serveArgs = [ "--model-id" "other" ]; }' \
  "should-not-match"
eval_case "valid modelName -> ok" ok "[]" \
  '{ enable = true; modelsBaseDir = "/var/lib/crucible-models"; modelProfile = "flash-next";
     modelName = "qwen3.8-flash-next"; }' \
  "should-not-match"

# --- the unpinned-image warning fires in BOTH pull modes ---------------------
# With pull off the role units run cfg.image directly, so an unpinned image is
# equally dangerous there; a gate on pull.enable stayed silent exactly when
# the image ran with no digest to fall back on. Uppercase hex is accepted and
# normalised, so it must NOT warn.
BARE_TAG="ghcr.io/jaedync/crucible-strix-halo:v0.51.4"
UPPER_PINNED="ghcr.io/jaedync/crucible-strix-halo:v0.51.4@sha256:C746345B848183F8A91B930DF84FC1C005318B6856DB5E8C2CB6B14D619D5BAA"
warn_count() { # pull-enable, image-or-empty -> number of digest warnings
  nix-instantiate --eval --strict --expr "
    let
      mod = import $REPO/nixos/module.nix;
      ev = import <nixpkgs/nixos/lib/eval-config.nix> {
        system = \"x86_64-linux\";
        modules = [ mod { system.stateVersion = \"26.05\"; } {
          services.crucible = {
            enable = true;
            modelsBaseDir = \"/var/lib/crucible-models\";
            modelProfile = \"flash-next\";
            pull.enable = $1;
          } // (if \"$2\" == \"\" then { } else { image = \"$2\"; });
        } ];
      };
      hits = builtins.filter (w: builtins.match \".*not digest-pinned.*\" w != null) ev.config.warnings;
    in builtins.length hits
  " 2>/dev/null
}
warn_case() { # name expect-pull image expect-count
  local got
  got="$(warn_count "$2" "$3")"
  if [ "$got" = "$4" ]; then ok "$1"; else fail "$1: expected $4 digest warning(s), got $got"; fi
}
warn_case "pinned default image, pull on: no warning" true "" 0
warn_case "bare tag, pull on: warned" true "$BARE_TAG" 1
warn_case "bare tag, pull off: warned" false "$BARE_TAG" 1
warn_case "pinned default image, pull off: no warning" false "" 0
warn_case "uppercase digest accepted, pull off: no warning" false "$UPPER_PINNED" 0

echo
if [ $status -eq 0 ]; then echo "ALL PASS"; else echo "FAILURES PRESENT"; fi
exit $status
