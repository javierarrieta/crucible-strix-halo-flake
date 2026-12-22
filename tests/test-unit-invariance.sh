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
IMG_B="ghcr.io/jaedync/crucible-strix-halo:v0.51.4@sha256:eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee"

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
# The loopback FAMILY is more than 127.0.0.1: podman parses an unbracketed
# `-p ::1:host:guest` as something other than a publish address, and
# `localhost` is a hostname, not a publish address at all. Both must be
# normalized in the rendered argv.
V6="$(render "rev = \"$REV_A\"; bind = \"::1\"")"
# `[` and `]` are outside sysdArg's safe-argv charset, so the publish element
# is rendered double-quoted: `-p "[::1]:8790:8790"`. That is valid systemd
# ExecStart syntax — systemd strips the quotes and podman receives the
# bracketed address as one argv element. The needle allows for the quotes.
printf '%s\n' "$V6" | grep -qE -- '-p "?\[::1\]:8790:8790' \
  && ok "IPv6 loopback publishes as [::1]:8790:8790" || fail "IPv6 loopback publish wrong"
if printf '%s\n' "$V6" | grep -qE -- '-p "?::1:'; then
  fail "unbracketed -p ::1:... would not parse as a podman publish address"
else
  ok "no unbracketed ::1 publish address"
fi
LOC="$(render "rev = \"$REV_A\"; bind = \"localhost\"")"
printf '%s\n' "$LOC" | grep -q -- '-p 127.0.0.1:8790:8790' \
  && ok "localhost publishes as 127.0.0.1:8790:8790" || fail "localhost publish wrong"
if printf '%s\n' "$LOC" | grep -q -- '-p localhost:'; then
  fail "localhost must not be passed as a publish address"
else
  ok "no localhost publish address"
fi
# Bracketed input is the same loopback address as bare ::1: it must pass the
# loopback check (no key required) and still publish bracketed.
VB="$(render "rev = \"$REV_A\"; bind = \"[::1]\"")"
if [ -z "$VB" ]; then
  fail "bracketed [::1] render failed (loopback check must accept it without a key)"
else
  printf '%s\n' "$VB" | grep -qE -- '-p "?\[::1\]:8790:8790' \
    && ok "bracketed [::1] publishes as [::1]:8790:8790" || fail "bracketed [::1] publish wrong"
  if printf '%s\n' "$VB" | grep -q -- '--api-key-file'; then
    fail "bracketed [::1] must be loopback (no --api-key-file)"
  else
    ok "bracketed [::1] is loopback (no key mounted)"
  fi
fi
# Any IPv6 address, not just ::1, must be bracketed in the publish spec.
KEYFILE_HOST="/etc/crucible/host-keyfile"
KEYFILE_CONTAINER="/run/crucible-api-key"
V6R="$(render "rev = \"$REV_A\"; bind = \"fd00::1\"; apiKeyFile = \"$KEYFILE_HOST\"")"
if [ -z "$V6R" ]; then
  fail "routable IPv6 render with apiKeyFile failed"
else
  printf '%s\n' "$V6R" | grep -qE -- '-p "?\[fd00::1\]:8790:8790' \
    && ok "routable IPv6 publishes as [fd00::1]:8790:8790" || fail "routable IPv6 publish wrong"
  printf '%s\n' "$V6R" | grep -q -- "-v ${KEYFILE_HOST}:${KEYFILE_CONTAINER}:ro" \
    && ok "routable IPv6 mounts the key file" || fail "routable IPv6 key mount missing"
fi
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
# A `$` in an extraRunArg must be rendered as `$$` in ExecStart, or systemd
# expands it as an environment variable before podman ever sees the argv.
EXA="$(render "rev = \"$REV_A\"; extraRunArgs = [ \"a\$b\" ]")"
if [ -z "$EXA" ]; then
  fail "extraRunArgs render with \$ failed"
else
  printf '%s\n' "$EXA" | grep -qF -- '"a$$b"' \
    && ok "extraRunArg \$ is doubled (\$\$) in ExecStart" || fail "extraRunArg \$ was not escaped for systemd"
  if printf '%s\n' "$EXA" | grep -qF -- 'a$b'; then
    fail "unescaped \$ appears in ExecStart (systemd would expand it)"
  else
    ok "no unescaped \$ in ExecStart"
  fi
fi

# --- rootless rendering --------------------------------------------------------
RL="$(render "rev = \"$REV_A\"; user = \"ollama\"")"
printf '%s\n' "$RL" | grep -q 'HOME=/var/lib/crucible' \
  && ok "rootless: HOME=podmanHome" || fail "rootless HOME missing"
printf '%s\n' "$RL" | grep -q 'XDG_RUNTIME_DIR=/run/user/27002' \
  && ok "rootless: XDG_RUNTIME_DIR from the declared uid" || fail "rootless XDG_RUNTIME_DIR wrong"
printf '%s\n' "$RL" | grep -q 'CFG_User=ollama' \
  && ok "rootless: User= is the declared user" || fail "User= wrong"

# --- weights lifecycle: versioned layout (default) --------------------------
# The harness dumps the intent file after the `### ETC` marker, and the intent
# is TWO lines (profile, revision): the revision lands on its own unprefixed
# line, so filtering `^ETC_TARGET=` would leave it standing and every
# "the revision must not appear in unit text" check would fail on the intent
# file itself. Split the render at the marker instead: everything above it is
# unit text, everything below it is the intent.
units_of()  { printf '%s\n' "$1" | sed -n '1,/^### ETC$/p' | sed '$d'; }
intent_of() { printf '%s\n' "$1" | sed -n '/^### ETC$/,$p' | sed '1d'; }
weights_section() { printf '%s\n' "$1" | sed -n '/### UNIT crucible-weights/,/### UNIT crucible-pull/p'; }

# 1. Unit text identical across revisions; the revision lives ONLY in the
#    intent file. This is what makes a bump a non-event for the server.
A="$(render "rev = \"$REV_A\"")"
B="$(render "rev = \"$REV_B\"")"
AU="$(units_of "$A")"; BU="$(units_of "$B")"
AI="$(intent_of "$A")"; BI="$(intent_of "$B")"
if [ "$AU" = "$BU" ]; then
  ok "all unit text identical across revisions"
else
  fail "some unit text changes with the revision"
  diff <(printf '%s\n' "$AU") <(printf '%s\n' "$BU")
fi
hits="$(printf '%s\n' "$AU" | grep -F "$REV_A" || true)"
hits2="$(printf '%s\n' "$BU" | grep -F "$REV_B" || true)"
if [ -z "$hits" ] && [ -z "$hits2" ]; then
  ok "revision string appears nowhere but the intent file"
else
  fail "revision string leaked into unit text"; printf '%s\n' "$hits$hits2"
fi

# 2. The intent file is the trigger: two lines, profile first, and it changes
#    on a bump.
if [ -n "$AI" ] && [ "$AI" != "$BI" ]; then
  ok "intent content changes with the revision"
else
  fail "intent content does not change with the revision"
fi
intent_line1="$(printf '%s\n' "$AI" | sed -n 's/^ETC_TARGET=//p')"
[ "$intent_line1" = "flash-next" ] \
  && ok "intent line 1 is the profile name" || fail "intent line 1 is not the profile: $intent_line1"
intent_line2="$(printf '%s\n' "$AI" | sed -n '2p')"
[ "$intent_line2" = "$REV_A" ] \
  && ok "intent line 2 is the pinned revision" || fail "intent line 2 is not the revision: $intent_line2"

# 3. Path unit wiring.
printf '%s\n' "$A" | grep -qx 'PATH_CFG_PathChanged=/etc/crucible/target-revision' \
  && ok "path unit watches the intent file" || fail "path unit not wired"
printf '%s\n' "$A" | grep -qx 'PATH_CFG_Unit=crucible-weights.service' \
  && ok "path unit activates the sync unit" || fail "path unit target wrong"

# 4. Sync unit: root (it restarts the role units), bounded retries declared
#    in [Unit] (systemd ignores StartLimit* in [Service]), 2d timeout, and no
#    RemainAfterExit (a PathUnit StartUnit on an active RemainAfterExit
#    oneshot is a no-op — the second bump would silently do nothing).
printf '%s\n' "$A" | grep -qx 'CRUCIBLE_WEIGHTS_CFG_User=root' \
  && ok "sync unit runs as root" || fail "sync unit is not root"
printf '%s\n' "$A" | grep -qx 'CRUCIBLE_WEIGHTS_UNIT_StartLimitBurst=5' \
  && ok "StartLimitBurst in [Unit]" || fail "StartLimitBurst missing/wrong section"
printf '%s\n' "$A" | grep -qx 'CRUCIBLE_WEIGHTS_UNIT_StartLimitIntervalSec=3600' \
  && ok "StartLimitIntervalSec in [Unit]" || fail "StartLimitIntervalSec missing/wrong section"
printf '%s\n' "$A" | grep -qx 'CRUCIBLE_WEIGHTS_CFG_TimeoutStartSec=2d' \
  && ok "sync TimeoutStartSec=2d" || fail "sync timeout wrong"
if printf '%s\n' "$A" | grep -q '^CRUCIBLE_WEIGHTS_CFG_RemainAfterExit='; then
  fail "sync unit must NOT set RemainAfterExit (repeat bumps would no-op)"
else
  ok "no RemainAfterExit on the sync unit"
fi
printf '%s\n' "$A" | grep -q 'CRUCIBLE_WEIGHTS_CFG_ExecStart=.*crucible-weights' \
  && ok "sync ExecStart is the rendered script" || fail "sync ExecStart missing"

# 5. The script text carries the profile guard and the retention policy.
# The ExecStart is a writeShellScript store path, so nothing in a render-only
# dump can reach the body: build it and read the real script (the same
# build-and-read pattern tests/test-pull-script.sh uses). `nix-instantiate
# --eval` cannot do it — it does not register the derivation, so the output
# path is not realisable — and handing the rendered path to a runCommand does
# not work either, because a store path pasted into a Nix string is plain
# text with no input context. So evaluate the module here and build the very
# attribute the unit runs; the pin below ties that attribute back to the path
# the render dumped, so the two cannot drift apart.
weights_script_path() { # profile, then extra services.crucible attrs -> built script path
  nix-build --no-out-link --expr "
    let
      ev = import <nixpkgs/nixos/lib/eval-config.nix> {
        system = \"x86_64-linux\";
        modules = [ $REPO/nixos/module.nix {
          services.crucible = {
            enable = true;
            modelsBaseDir = \"/var/lib/crucible-models\";
            modelProfile = \"$1\";
            $2
          };
        } ];
      };
    in ev.config.systemd.services.\"crucible-weights\".serviceConfig.ExecStart
  " 2>/dev/null
}
WEIGHTS_BIN="$(printf '%s\n' "$A" | sed -n 's/^CRUCIBLE_WEIGHTS_CFG_ExecStart=//p')"
BIN="$(weights_script_path flash-next "")"
if [ -n "$BIN" ] && [ "$BIN" = "$WEIGHTS_BIN" ]; then
  ok "the script read below is the one the unit runs"
else
  fail "could not build the sync script the render named ($WEIGHTS_BIN)"
fi
SCRIPT="$(cat "$BIN" 2>/dev/null)"
for needle in 'expectedProfile' 'refusing' 'versionsToKeep' 'crucible_weights_state' 'try-restart'; do
  printf '%s\n' "$SCRIPT" | grep -q -- "$needle" \
    && ok "sync script mentions $needle" || fail "sync script missing $needle"
done

# 6. versionsToKeep is baked into the script text and changes with the option
#    (a retention change legitimately rewrites the unit).
K1="$(render "rev = \"$REV_A\"; versionsToKeep = 1")"
kb="$(printf '%s\n' "$K1" | sed -n 's/^CRUCIBLE_WEIGHTS_CFG_ExecStart=//p')"
if [ -n "$WEIGHTS_BIN" ] && [ -n "$kb" ] && [ "$WEIGHTS_BIN" != "$kb" ]; then
  ok "versionsToKeep change rewrites the sync unit (expected)"
else
  fail "versionsToKeep=1 did not change the sync unit text"
fi
# Build the versionsToKeep=1 script independently, but TIE it back to the path
# the K1 render named before reading it: the pin must prove what the unit
# actually runs, not merely that some build with that option produces a text.
KB="$(weights_script_path flash-next "download.versionsToKeep = 1;")"
if [ -n "$KB" ] && [ -n "$kb" ] && [ "$KB" = "$kb" ]; then
  ok "the versionsToKeep=1 script read below is the one that render named"
else
  fail "could not tie the versionsToKeep=1 build to the render ($KB vs $kb)"
fi
S1="$(cat "$kb" 2>/dev/null)"
# Anchored on the whole line: the script's own prose mentions versionsToKeep=1,
# so an unanchored needle would match the comment instead of the assignment.
printf '%s\n' "$SCRIPT" | grep -qx 'versionsToKeep=2' && ok "default script bakes versionsToKeep=2" || fail "default script does not bake versionsToKeep=2"
printf '%s\n' "$S1" | grep -qx 'versionsToKeep=1' && ok "versionsToKeep=1 baked into the script" || fail "versionsToKeep=1 missing"

# 7. Unversioned mode: no intent file, no path unit, no sync unit; the role
#    unit's ExecStartPre does the blocking fetch instead.
U="$(render "rev = \"$REV_A\"; toVersioned = false")"
if printf '%s\n' "$U" | grep -q 'PATH_CFG_PathChanged'; then
  fail "unversioned mode must not emit the path unit"
else
  ok "unversioned: no path unit"
fi
if printf '%s\n' "$U" | grep -q 'CRUCIBLE_WEIGHTS_CFG_ExecStart='; then
  fail "unversioned mode must not emit the sync unit"
else
  ok "unversioned: no sync unit"
fi
printf '%s\n' "$U" | grep -qx 'ETC_TARGET=<none>' \
  && ok "unversioned: no intent file" || fail "unversioned still writes the intent file"
printf '%s\n' "$U" | grep -q 'CRUCIBLE_CFG_ExecStartPre=.*hf download .*--revision' \
  && ok "unversioned: ExecStartPre fetches the pinned revision" || fail "unversioned ExecStartPre wrong"
printf '%s\n' "$U" | grep -q -- "-v /var/lib/crucible-models/flash-next:/models:ro" \
  && ok "unversioned: mounts the profile dir directly" || fail "unversioned mount source wrong"
# Special characters must go through sysdArg rather than a manually
# single-quoted string: exclude globs and paths containing '%' render
# systemd-safe and never leak raw values into the command line.
UEX="$(render "rev = \"$REV_A\"; toVersioned = false; exclude = [ \"*.safetensors\" ]")"
printf '%s\n' "$UEX" | grep -qF -- '--exclude "*.safetensors"' \
  && ok "unversioned: exclude glob is sysdArg quoted" || fail "unversioned exclude glob not sysdArg quoted"
UPCT="$(render "rev = \"$REV_A\"; toVersioned = false; modelsBaseDir = \"/var/lib/crucible%models\"")"
printf '%s\n' "$UPCT" | grep -qF -- '--local-dir "/var/lib/crucible%%models/flash-next"' \
  && ok "unversioned: % in path is doubled for systemd" || fail "unversioned % in path not escaped"
UPV="$(render "rev = \"$REV_A\"; modelsBaseDir = \"/var/lib/crucible%models\"")"
printf '%s\n' "$UPV" | grep -qF -- 'CRUCIBLE_CFG_ExecStartPre=' \
  && printf '%s\n' "$UPV" | grep -qF -- 'test -d "/var/lib/crucible%%models/flash-next/current"' \
  && ok "versioned: test -d path is sysdArg escaped" || fail "versioned test -d path not sysdArg escaped"

# 8. Profile switch legitimately rewrites the sync unit (different repo/dir).
P="$(render "rev = \"$REV_A\"; profile = \"glm5\"")"
pa="$(weights_section "$A")"
pb="$(weights_section "$P")"
if [ "$pa" != "$pb" ]; then
  ok "profile switch rewrites the weights unit (expected)"
else
  fail "profile switch did not change the weights unit — the profile is not reaching the script"
fi
# The section diff alone would also pass if any unrelated bit changed; prove
# the profile itself lands in the generated script text. Build the glm5
# script and tie it back to the path the P render names, then read it.
GLM_RENDERED="$(printf '%s\n' "$pb" | sed -n 's/^CRUCIBLE_WEIGHTS_CFG_ExecStart=//p')"
GLM="$(weights_script_path glm5 "")"
if [ -n "$GLM" ] && [ -n "$GLM_RENDERED" ] && [ "$GLM" = "$GLM_RENDERED" ]; then
  ok "the glm5 script read below is the one that render named"
else
  fail "could not tie the glm5 build to the render ($GLM vs $GLM_RENDERED)"
fi
GS="$(cat "$GLM_RENDERED" 2>/dev/null)"
printf '%s\n' "$GS" | grep -qx 'expectedProfile=glm5' \
  && ok "glm5 script guards on profile glm5" || fail "glm5 script does not carry expectedProfile=glm5"
printf '%s\n' "$GS" | grep -qx 'profileDir=${CRUCIBLE_PROFILE_DIR:-/var/lib/crucible-models/glm5}' \
  && ok "glm5 script uses the glm5 directory" || fail "glm5 script profileDir wrong"
printf '%s\n' "$GS" | grep -qx 'repo=turboderp/GLM-5.3-Flash-exl3' \
  && ok "glm5 script fetches the glm5 repo" || fail "glm5 script repo wrong"

# --- image indirection (pull.enable=true): the digest lives ONLY in the
#     pull unit; role units are byte-identical across image values.
role_section() { printf '%s\n' "$1" | sed -n '/### UNIT crucible$/,/### UNIT crucible-weights/p'; }
PA="$(render "rev = \"$REV_A\"; pull = true; image = \"$IMG_A\"")"
PB="$(render "rev = \"$REV_A\"; pull = true; image = \"$IMG_B\"")"
ra="$(role_section "$PA")"
rb="$(role_section "$PB")"
if [ "$ra" = "$rb" ]; then
  ok "role unit byte-identical across two image digests"
else
  fail "role unit text changes with the image digest"
  diff <(printf '%s\n' "$ra") <(printf '%s\n' "$rb")
fi
role_hits="$(printf '%s\n' "$ra" | grep -F 'sha256:' || true)"
[ -z "$role_hits" ] && ok "no digest in the role unit" || { fail "digest leaked into the role unit"; printf '%s\n' "$role_hits"; }
printf '%s\n' "$ra" | grep -q -- 'localhost/crucible:pinned' \
  && ok "role unit runs the constant local tag" || fail "role unit does not run localhost/crucible:pinned"
printf '%s\n' "$ra" | grep -q -- '-p 127.0.0.1:8790:8790' \
  && ok "publish preserved with pull on" || fail "publish lost with pull on"
# Unit-level attributes (after/requires/wants/...) are dumped WITHOUT the CFG
# prefix — the harness contract, not the plan sample: `CRUCIBLE_after=`, not
# `CRUCIBLE_CFG_after=`.
printf '%s\n' "$ra" | grep -q '^CRUCIBLE_after=.*crucible-pull.service' \
  && ok "role unit ordered after the pull unit" || fail "role unit missing After=crucible-pull"
if printf '%s\n' "$ra" | grep -q '^CRUCIBLE_requires=.*crucible-pull'; then
  fail "role unit must NOT Requires= the pull unit (dead registry must not take the server down)"
else
  ok "no hard dependency on the pull unit"
fi
# Pull unit shape. serviceConfig dumps under CRUCIBLE_PULL_CFG_*, unitConfig
# under CRUCIBLE_PULL_UNIT_*.
printf '%s\n' "$PA" | grep -q '^CRUCIBLE_PULL_UNIT_StartLimitBurst=10$' \
  && ok "pull StartLimitBurst=10 in [Unit]" || fail "pull StartLimitBurst wrong"
printf '%s\n' "$PA" | grep -q '^CRUCIBLE_PULL_UNIT_StartLimitIntervalSec=3600$' \
  && ok "pull StartLimitIntervalSec=3600 in [Unit]" || fail "pull StartLimitIntervalSec wrong"
printf '%s\n' "$PA" | grep -q '^CRUCIBLE_PULL_CFG_TimeoutStartSec=30min$' \
  && ok "pull TimeoutStartSec=30min" || fail "pull timeout wrong"
printf '%s\n' "$PA" | grep -q '^CRUCIBLE_PULL_CFG_Restart=on-failure$' \
  && ok "pull Restart=on-failure (a pull killed by the timeout still retries)" || fail "pull Restart wrong"
printf '%s\n' "$PA" | grep -q '^CRUCIBLE_PULL_CFG_RestartSec=60$' \
  && ok "pull RestartSec=60" || fail "pull RestartSec wrong"
printf '%s\n' "$PA" | grep -qx 'CRUCIBLE_PULL_CFG_User=root' \
  && ok "pull unit runs as root (drops for podman, restarts as root)" || fail "pull unit not root"
printf '%s\n' "$PA" | grep -qx 'CRUCIBLE_PULL_CFG_StateDirectory=crucible-pull' \
  && ok "pull StateDirectory=crucible-pull (root-owned marker dir)" || fail "pull StateDirectory wrong"

# The pull unit's Environment is the contract tests/test-pull-script.sh runs
# against: that harness injects these names by hand, so nothing else in the
# suite would notice a renamed or dropped one. serviceConfig attributes dump
# space-joined on one line under the uppercase prefix (the committed harness
# contract), so each name is matched as a whole space-delimited token: an
# unanchored substring check would let CRUCIBLE_LOCAL_IMAGE stand in for
# CRUCIBLE_IMAGE.
pull_env="$(printf '%s\n' "$PA" | sed -n 's/^CRUCIBLE_PULL_CFG_Environment=//p')"
if [ -n "$pull_env" ]; then
  ok "pull unit carries an Environment list"
else
  fail "pull unit has no CRUCIBLE_PULL_CFG_Environment line"
fi
env_has() { # environment-line name=value
  printf ' %s' "$1" | grep -qF -- " $2"
}
for kv in \
  "CRUCIBLE_IMAGE=$IMG_A" \
  "CRUCIBLE_DIGEST=${IMG_A#*@}" \
  "CRUCIBLE_LOCAL_IMAGE=localhost/crucible:pinned" \
  "CRUCIBLE_SERVICE_USER=root" \
  "CRUCIBLE_STATE_DIR=/var/lib/crucible-pull"; do
  if env_has "$pull_env" "$kv"; then ok "pull Environment: $kv"; else fail "pull Environment missing $kv"; fi
done

# The drop target must be the DECLARED service user, not a hardcoded one: the
# root-only render above cannot tell the two apart, so render rootless too and
# require the name the script drops to. User= stays root — the unit needs root
# for the try-restart and drops only for podman.
PR="$(render "rev = \"$REV_A\"; pull = true; image = \"$IMG_A\"; user = \"ollama\"")"
pr_env="$(printf '%s\n' "$PR" | sed -n 's/^CRUCIBLE_PULL_CFG_Environment=//p')"
if env_has "$pr_env" "CRUCIBLE_SERVICE_USER=ollama"; then
  ok "rootless: pull drops to the declared service user"
else
  fail "rootless: CRUCIBLE_SERVICE_USER is not the declared user ($pr_env)"
fi
printf '%s\n' "$PR" | grep -qx 'CRUCIBLE_PULL_CFG_User=root' \
  && ok "rootless: pull unit is still root" || fail "rootless: pull unit stopped being root"

# --- pull.enable=false: the role units run the image directly ---------------
# Digest-independent on purpose: the old needle hardcoded the current image's
# digest, which kept passing (and proved nothing about the indirection) after
# the default image moved. Render an image instead, and require the role unit
# to run whatever the harness reports as services.crucible.image.
NP="$(render "rev = \"$REV_A\"; pull = false; image = \"$IMG_B\"")"
rn="$(role_section "$NP")"
npin="$(printf '%s\n' "$NP" | sed -n 's/^PINNED_IMAGE=//p')"
if [ -z "$npin" ]; then
  fail "pull off: harness reported no PINNED_IMAGE"
elif printf '%s\n' "$rn" | grep '^CRUCIBLE_CFG_ExecStart=' | grep -qF -- "$npin"; then
  ok "pull off: role unit runs cfg.image directly ($npin)"
else
  fail "pull off: role unit does not run cfg.image ($npin)"
fi
if printf '%s\n' "$NP" | grep -q 'CRUCIBLE_PULL_CFG_ExecStart'; then
  fail "pull off: pull unit must not be emitted"
else
  ok "pull off: no pull unit"
fi

echo
if [ $status -eq 0 ]; then echo "ALL PASS"; else echo "FAILURES PRESENT"; fi
exit $status
