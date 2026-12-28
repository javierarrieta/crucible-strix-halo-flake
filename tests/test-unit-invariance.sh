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
grep -q -- '^CRUCIBLE_CFG_ExecStop=-' <<< "$R" \
  && ok "ExecStop is -prefixed (cleanup error cannot fail the unit)" \
  || fail "ExecStop is not -prefixed"
grep -q -- '-t 130 --ignore crucible' <<< "$R" \
  && ok "ExecStop drains for 130 s (upstream's conversation-save budget)" \
  || fail "ExecStop lost the -t 130 drain"
grep -q 'ExecStopPost=-.*podman rm -f --ignore crucible' <<< "$R" \
  && ok "ExecStopPost backstop present and -prefixed" \
  || fail "ExecStopPost missing/malformed"
tss="$(printf '%s\n' "$R" | grep -o 'CRUCIBLE_CFG_TimeoutStopSec=[0-9]*' | cut -d= -f2)"
[ "${tss:-0}" -gt 130 ] \
  && ok "TimeoutStopSec ($tss) exceeds the 130 s drain" \
  || fail "TimeoutStopSec ($tss) does not exceed the drain"
grep -q 'CFG_ExecStart=.*--replace' <<< "$R" \
  && ok "--replace on start" || fail "--replace missing from ExecStart"
for needle in '--device /dev/kfd' '--device /dev/dri' 'keep-groups' 'seccomp=unconfined' '--ipc=host' 'memlock=-1:-1'; do
  grep -q -- "$needle" <<< "$R" && ok "container contract: $needle" || fail "container contract missing: $needle"
done
grep -q -- '-p 127.0.0.1:8790:8790' <<< "$R" \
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
grep -qE -- '-p "?\[::1\]:8790:8790' <<< "$V6" \
  && ok "IPv6 loopback publishes as [::1]:8790:8790" || fail "IPv6 loopback publish wrong"
if grep -qE -- '-p "?::1:' <<< "$V6"; then
  fail "unbracketed -p ::1:... would not parse as a podman publish address"
else
  ok "no unbracketed ::1 publish address"
fi
LOC="$(render "rev = \"$REV_A\"; bind = \"localhost\"")"
grep -q -- '-p 127.0.0.1:8790:8790' <<< "$LOC" \
  && ok "localhost publishes as 127.0.0.1:8790:8790" || fail "localhost publish wrong"
if grep -q -- '-p localhost:' <<< "$LOC"; then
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
  grep -qE -- '-p "?\[::1\]:8790:8790' <<< "$VB" \
    && ok "bracketed [::1] publishes as [::1]:8790:8790" || fail "bracketed [::1] publish wrong"
  if grep -q -- '--api-key-file' <<< "$VB"; then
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
  grep -qE -- '-p "?\[fd00::1\]:8790:8790' <<< "$V6R" \
    && ok "routable IPv6 publishes as [fd00::1]:8790:8790" || fail "routable IPv6 publish wrong"
  grep -q -- "-v ${KEYFILE_HOST}:${KEYFILE_CONTAINER}:ro" <<< "$V6R" \
    && ok "routable IPv6 mounts the key file" || fail "routable IPv6 key mount missing"
fi
if grep -q -- '--network=host\|--network host' <<< "$R"; then
  fail "--network=host must never appear"
else
  ok "no --network=host"
fi
grep -q -- '-v /var/lib/crucible-models/flash-next/current:/models:ro' <<< "$R" \
  && ok "versioned mount source is the current symlink" || fail "mount source wrong"
grep -q -- 'CRUCIBLE_ALLOWED_HOSTS=localhost,127.0.0.1,\[::1\]' <<< "$R" \
  && ok "allowed-hosts default emitted" || fail "allowed-hosts default missing"
grep -q -- '/models --host 0.0.0.0 --port 8790' <<< "$R" \
  && ok "serve argv: pack path + --host 0.0.0.0 --port" || fail "serve argv wrong"
# The profile's serveArgs must reach the rendered ExecStart: the catalog's
# serveArgs for the role unit's profile (the harness default, flash-next)
# follow `--port 8790` verbatim and end the line (this render mounts no key
# file). Dropping the serveArgs term from the role unit's argv must fail
# here. Read the expectation from the same catalog file the module reads —
# never a second hardcoded copy.
SERVE_ARGS="$(nix-instantiate --eval --raw --expr "
  let catalog = builtins.fromJSON (builtins.readFile \"$REPO/nixos/profiles.json\");
  in builtins.concatStringsSep \" \" catalog.\"flash-next\".serveArgs
" 2>/dev/null)"
if [ -z "$SERVE_ARGS" ]; then
  fail "could not read flash-next serveArgs from the catalog"
else
  SFR="$(render "rev = \"$REV_A\"; profile = \"flash-next\"")"
  ES="$(printf '%s\n' "$SFR" | sed -n 's/^CRUCIBLE_CFG_ExecStart=//p')"
  case "$ES" in
    *"/models --host 0.0.0.0 --port 8790 $SERVE_ARGS")
      ok "profile serveArgs reach the rendered ExecStart verbatim" ;;
    *) fail "serveArgs missing or misplaced in ExecStart (want them after --port 8790): $ES" ;;
  esac
fi
# A `$` in an extraRunArg must be rendered as `$$` in ExecStart, or systemd
# expands it as an environment variable before podman ever sees the argv.
EXA="$(render "rev = \"$REV_A\"; extraRunArgs = [ \"a\$b\" ]")"
if [ -z "$EXA" ]; then
  fail "extraRunArgs render with \$ failed"
else
  grep -qF -- '"a$$b"' <<< "$EXA" \
    && ok "extraRunArg \$ is doubled (\$\$) in ExecStart" || fail "extraRunArg \$ was not escaped for systemd"
  if grep -qF -- 'a$b' <<< "$EXA"; then
    fail "unescaped \$ appears in ExecStart (systemd would expand it)"
  else
    ok "no unescaped \$ in ExecStart"
  fi
fi

# --- rootless rendering --------------------------------------------------------
RL="$(render "rev = \"$REV_A\"; user = \"ollama\"")"
grep -q 'HOME=/var/lib/crucible' <<< "$RL" \
  && ok "rootless: HOME=podmanHome" || fail "rootless HOME missing"
grep -q 'XDG_RUNTIME_DIR=/run/user/27002' <<< "$RL" \
  && ok "rootless: XDG_RUNTIME_DIR from the declared uid" || fail "rootless XDG_RUNTIME_DIR wrong"
grep -q 'CFG_User=ollama' <<< "$RL" \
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

# 3. Path unit wiring. The watch lives on the /etc/crucible DIRECTORY, not
#    on the intent file: setup-etc re-points the file's symlink on every
#    activation (unlink + rename), and an inotify watch added on the symlink
#    follows it to an inode the next activation abandons — a file watch would
#    fire at most once in the system's life.
grep -qx 'PATH_CFG_PathChanged=/etc/crucible' <<< "$A" \
  && ok "path unit watches the intent directory" || fail "path unit not wired to /etc/crucible"
grep -qx 'PATH_CFG_Unit=crucible-weights.service' <<< "$A" \
  && ok "path unit activates the sync unit" || fail "path unit target wrong"
# The timer backstop: enabled, hourly, targeting the same unit. It is what
# makes a missed or stale watch a delay rather than a permanent stall.
grep -q '^TIMER_wantedBy=.*multi-user.target$' <<< "$A" \
  && ok "timer backstop is enabled" || fail "timer not wired to multi-user.target"
grep -qx 'TIMER_CFG_OnCalendar=hourly' <<< "$A" \
  && ok "timer backstop fires hourly" || fail "timer OnCalendar wrong"
grep -qx 'TIMER_CFG_Unit=crucible-weights.service' <<< "$A" \
  && ok "timer targets the sync unit" || fail "timer target wrong"

# 4. Sync unit: root (it restarts the role units), bounded retries declared
#    in [Unit] (systemd ignores StartLimit* in [Service]), 2d timeout, and no
#    RemainAfterExit (a PathUnit StartUnit on an active RemainAfterExit
#    oneshot is a no-op — the second bump would silently do nothing).
grep -qx 'CRUCIBLE_WEIGHTS_CFG_User=root' <<< "$A" \
  && ok "sync unit runs as root" || fail "sync unit is not root"
grep -qx 'CRUCIBLE_WEIGHTS_UNIT_StartLimitBurst=5' <<< "$A" \
  && ok "StartLimitBurst in [Unit]" || fail "StartLimitBurst missing/wrong section"
grep -qx 'CRUCIBLE_WEIGHTS_UNIT_StartLimitIntervalSec=3600' <<< "$A" \
  && ok "StartLimitIntervalSec in [Unit]" || fail "StartLimitIntervalSec missing/wrong section"
grep -qx 'CRUCIBLE_WEIGHTS_CFG_TimeoutStartSec=2d' <<< "$A" \
  && ok "sync TimeoutStartSec=2d" || fail "sync timeout wrong"
if grep -q '^CRUCIBLE_WEIGHTS_CFG_RemainAfterExit=' <<< "$A"; then
  fail "sync unit must NOT set RemainAfterExit (repeat bumps would no-op)"
else
  ok "no RemainAfterExit on the sync unit"
fi
grep -q 'CRUCIBLE_WEIGHTS_CFG_ExecStart=.*crucible-weights' <<< "$A" \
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
for needle in 'expectedProfile' 'refusing' 'versionsToKeep' 'crucible_weights_state' 'try-restart' 'ExecMainStartTimestamp' 'CRUCIBLE_RESTART_WAIT' 'metricDone'; do
  grep -q -- "$needle" <<< "$SCRIPT" \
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
grep -qx 'versionsToKeep=2' <<< "$SCRIPT" && ok "default script bakes versionsToKeep=2" || fail "default script does not bake versionsToKeep=2"
grep -qx 'versionsToKeep=1' <<< "$S1" && ok "versionsToKeep=1 baked into the script" || fail "versionsToKeep=1 missing"

# 7. Unversioned mode: no intent file, no path unit, no sync unit; the role
#    unit's ExecStartPre does the blocking fetch instead.
U="$(render "rev = \"$REV_A\"; toVersioned = false")"
if grep -q 'PATH_CFG_PathChanged' <<< "$U"; then
  fail "unversioned mode must not emit the path unit"
else
  ok "unversioned: no path unit"
fi
if grep -q 'TIMER_CFG_OnCalendar' <<< "$U"; then
  fail "unversioned mode must not emit the timer"
else
  ok "unversioned: no timer"
fi
if grep -q 'CRUCIBLE_WEIGHTS_CFG_ExecStart=' <<< "$U"; then
  fail "unversioned mode must not emit the sync unit"
else
  ok "unversioned: no sync unit"
fi
grep -qx 'ETC_TARGET=<none>' <<< "$U" \
  && ok "unversioned: no intent file" || fail "unversioned still writes the intent file"
grep -q 'CRUCIBLE_CFG_ExecStartPre=.*hf download .*--revision' <<< "$U" \
  && ok "unversioned: ExecStartPre fetches the pinned revision" || fail "unversioned ExecStartPre wrong"
grep -q -- "-v /var/lib/crucible-models/flash-next:/models:ro" <<< "$U" \
  && ok "unversioned: mounts the profile dir directly" || fail "unversioned mount source wrong"
# Special characters must go through sysdArg rather than a manually
# single-quoted string: exclude globs and paths containing '%' render
# systemd-safe and never leak raw values into the command line.
UEX="$(render "rev = \"$REV_A\"; toVersioned = false; exclude = [ \"*.safetensors\" ]")"
grep -qF -- '--exclude "*.safetensors"' <<< "$UEX" \
  && ok "unversioned: exclude glob is sysdArg quoted" || fail "unversioned exclude glob not sysdArg quoted"
UPCT="$(render "rev = \"$REV_A\"; toVersioned = false; modelsBaseDir = \"/var/lib/crucible%models\"")"
grep -qF -- '--local-dir "/var/lib/crucible%%models/flash-next"' <<< "$UPCT" \
  && ok "unversioned: % in path is doubled for systemd" || fail "unversioned % in path not escaped"
UPV="$(render "rev = \"$REV_A\"; modelsBaseDir = \"/var/lib/crucible%models\"")"
grep -qF -- 'CRUCIBLE_CFG_ExecStartPre=' <<< "$UPV" \
  && grep -qF -- 'test -d "/var/lib/crucible%%models/flash-next/current"' <<< "$UPV" \
  && ok "versioned: test -d path is sysdArg escaped" || fail "versioned test -d path not sysdArg escaped"

# 7b. Download-off mode: no weights/path/timer units and no intent file; the
#     role unit's guard is a script that refuses a STALE VERSIONED layout —
#     a profile dir left over from toVersionedDir holds its pack under
#     versions/<revision>/, and mounting it directly would hand the server an
#     empty /models instead of an error.
D="$(render "rev = \"$REV_A\"; download = false")"
if grep -qE 'CRUCIBLE_WEIGHTS_CFG_ExecStart=|PATH_CFG_PathChanged|TIMER_CFG_OnCalendar' <<< "$D"; then
  fail "download-off mode must not emit the weights/path/timer units"
else
  ok "download-off: no weights/path/timer units"
fi
grep -qx 'ETC_TARGET=<none>' <<< "$D" \
  && ok "download-off: no intent file" || fail "download-off still writes the intent file"
DLPRE="$(printf '%s\n' "$D" | sed -n 's/^CRUCIBLE_CFG_ExecStartPre=//p')"
PRECHECK="$(nix-build --no-out-link --expr "
  let
    ev = import <nixpkgs/nixos/lib/eval-config.nix> {
      system = \"x86_64-linux\";
      modules = [ $REPO/nixos/module.nix {
        services.crucible = {
          enable = true;
          modelsBaseDir = \"/var/lib/crucible-models\";
          modelProfile = \"flash-next\";
          download.enable = false;
        };
      } ];
    };
  in builtins.head ev.config.systemd.services.\"crucible\".serviceConfig.ExecStartPre
" 2>/dev/null)"
if [ -n "$DLPRE" ] && [ "$DLPRE" = "$PRECHECK" ]; then
  ok "the download-off guard read below is the one the unit runs"
else
  fail "could not tie the download-off guard build to the render ($DLPRE vs $PRECHECK)"
fi
PC="$(cat "$PRECHECK" 2>/dev/null)"
for needle in 'does not exist' 'VERSIONED weights layout' 'versions' 'current' 'download.enable = false'; do
  grep -qF -- "$needle" <<< "$PC" \
    && ok "download-off guard mentions: $needle" || fail "download-off guard missing: $needle"
done

# 7c. The download.repo override reaches BOTH fetch paths: the unversioned
#     ExecStartPre and the versioned weights script (built and tied back to
#     the render, the same discipline as the versionsToKeep pin above).
UR="$(render "rev = \"$REV_A\"; toVersioned = false; repo = \"other/repo\"")"
grep -qF -- 'download other/repo ' <<< "$UR" \
  && ok "repo override reaches the unversioned ExecStartPre" || fail "repo override missing from unversioned ExecStartPre"
URV="$(render "rev = \"$REV_A\"; repo = \"other/repo\"")"
RB_RENDERED="$(printf '%s\n' "$URV" | sed -n 's/^CRUCIBLE_WEIGHTS_CFG_ExecStart=//p')"
RB="$(weights_script_path flash-next "download.repo = \"other/repo\";")"
if [ -n "$RB" ] && [ -n "$RB_RENDERED" ] && [ "$RB" = "$RB_RENDERED" ]; then
  ok "the repo-override script read below is the one the render named"
else
  fail "could not tie the repo-override build to the render ($RB vs $RB_RENDERED)"
fi
grep -qx 'repo=other/repo' <<< "$(cat "$RB" 2>/dev/null)" \
  && ok "repo override reaches the versioned weights script" || fail "repo override missing from weights script"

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
grep -qx 'expectedProfile=glm5' <<< "$GS" \
  && ok "glm5 script guards on profile glm5" || fail "glm5 script does not carry expectedProfile=glm5"
grep -qx 'profileDir=${CRUCIBLE_PROFILE_DIR:-/var/lib/crucible-models/glm5}' <<< "$GS" \
  && ok "glm5 script uses the glm5 directory" || fail "glm5 script profileDir wrong"
grep -qx 'repo=turboderp/GLM-5.3-Flash-exl3' <<< "$GS" \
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
grep -q -- 'localhost/crucible:pinned' <<< "$ra" \
  && ok "role unit runs the constant local tag" || fail "role unit does not run localhost/crucible:pinned"
grep -q -- '-p 127.0.0.1:8790:8790' <<< "$ra" \
  && ok "publish preserved with pull on" || fail "publish lost with pull on"
# Unit-level attributes (after/requires/wants/...) are dumped WITHOUT the CFG
# prefix — the harness contract, not the plan sample: `CRUCIBLE_after=`, not
# `CRUCIBLE_CFG_after=`.
grep -q '^CRUCIBLE_after=.*crucible-pull.service' <<< "$ra" \
  && ok "role unit ordered after the pull unit" || fail "role unit missing After=crucible-pull"
if grep -q '^CRUCIBLE_requires=.*crucible-pull' <<< "$ra"; then
  fail "role unit must NOT Requires= the pull unit (dead registry must not take the server down)"
else
  ok "no hard dependency on the pull unit"
fi
# Pull unit shape. serviceConfig dumps under CRUCIBLE_PULL_CFG_*, unitConfig
# under CRUCIBLE_PULL_UNIT_*.
grep -q '^CRUCIBLE_PULL_UNIT_StartLimitBurst=10$' <<< "$PA" \
  && ok "pull StartLimitBurst=10 in [Unit]" || fail "pull StartLimitBurst wrong"
grep -q '^CRUCIBLE_PULL_UNIT_StartLimitIntervalSec=21h$' <<< "$PA" \
  && ok "pull StartLimitIntervalSec=21h covers the slow-attempt burst" || fail "pull StartLimitIntervalSec wrong"
grep -q '^CRUCIBLE_PULL_CFG_TimeoutStartSec=2h$' <<< "$PA" \
  && ok "pull TimeoutStartSec=2h leaves room for the health wait" || fail "pull timeout wrong"
grep -q '^CRUCIBLE_PULL_CFG_Restart=on-failure$' <<< "$PA" \
  && ok "pull Restart=on-failure (a pull killed by the timeout still retries)" || fail "pull Restart wrong"
grep -q '^CRUCIBLE_PULL_CFG_RestartSec=60$' <<< "$PA" \
  && ok "pull RestartSec=60" || fail "pull RestartSec wrong"
grep -qx 'CRUCIBLE_PULL_CFG_User=root' <<< "$PA" \
  && ok "pull unit runs as root (drops for podman, restarts as root)" || fail "pull unit not root"
grep -qx 'CRUCIBLE_PULL_CFG_StateDirectory=crucible-pull' <<< "$PA" \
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
  # Here-string, not `printf | grep -q`: grep -q exits at the first match and
  # under `set -o pipefail` the writer can die of SIGPIPE (141), flipping the
  # caller's if/else on a pattern that matched.
  grep -qF -- " $2" <<< "$(printf ' %s' "$1")"
}
for kv in \
  "CRUCIBLE_IMAGE=$IMG_A" \
  "CRUCIBLE_DIGEST=${IMG_A#*@}" \
  "CRUCIBLE_LOCAL_IMAGE=localhost/crucible:pinned" \
  "CRUCIBLE_SERVICE_USER=root" \
  "CRUCIBLE_STATE_DIR=/var/lib/crucible-pull" \
  "CRUCIBLE_HEALTH_URL=http://127.0.0.1:8790/health" \
  "CRUCIBLE_HEALTH_HOST=localhost"; do
  if env_has "$pull_env" "$kv"; then ok "pull Environment: $kv"; else fail "pull Environment missing $kv"; fi
done

# The connection address and the Host allowlist are independent. A routable
# bind must still probe its published address while sending an allowed Host.
HO="$(render "rev = \"$REV_A\"; pull = true; image = \"$IMG_A\"; bind = \"192.0.2.10\"; apiKeyFile = \"$KEYFILE_HOST\"; allowedHosts = [ \"proxy.example\" ]")"
ho_env="$(printf '%s\n' "$HO" | sed -n 's/^CRUCIBLE_PULL_CFG_Environment=//p')"
if env_has "$ho_env" "CRUCIBLE_HEALTH_URL=http://192.0.2.10:8790/health" \
  && env_has "$ho_env" "CRUCIBLE_HEALTH_HOST=proxy.example"; then
  ok "routable bind keeps its connection URL and uses an allowed Host header"
else
  fail "routable bind health probe does not separate connection URL from allowed Host ($ho_env)"
fi

# An environment override replaces allowedHosts for the container too; the
# probe must use the same effective list rather than the module default.
HE="$(render "rev = \"$REV_A\"; pull = true; image = \"$IMG_A\"; envOverride = { CRUCIBLE_ALLOWED_HOSTS = \"env-proxy.example,other.example\"; }")"
he_env="$(printf '%s\n' "$HE" | sed -n 's/^CRUCIBLE_PULL_CFG_Environment=//p')"
if env_has "$he_env" "CRUCIBLE_HEALTH_HOST=env-proxy.example"; then
  ok "health Host follows the effective environment allowlist override"
else
  fail "health Host ignores CRUCIBLE_ALLOWED_HOSTS environment override ($he_env)"
fi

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
grep -qx 'CRUCIBLE_PULL_CFG_User=root' <<< "$PR" \
  && ok "rootless: pull unit is still root" || fail "rootless: pull unit stopped being root"

# Uppercase hex in a pinned reference is accepted and normalised: the digest
# the pull unit compares against podman's lowercase listing must be lowercase
# too, or an uppercase pin would never match local storage.
PU="$(render "rev = \"$REV_A\"; pull = true; image = \"ghcr.io/jaedync/crucible-strix-halo:v0.51.4@sha256:C746345B848183F8A91B930DF84FC1C005318B6856DB5E8C2CB6B14D619D5BAA\"")"
pu_env="$(printf '%s\n' "$PU" | sed -n 's/^CRUCIBLE_PULL_CFG_Environment=//p')"
if env_has "$pu_env" "CRUCIBLE_DIGEST=sha256:c746345b848183f8a91b930df84fc1c005318b6856db5e8c2cb6b14d619d5baa"; then
  ok "uppercase digest is normalised to lowercase for CRUCIBLE_DIGEST"
else
  fail "uppercase digest not normalised ($pu_env)"
fi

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
elif grep -qF -- "$npin" <<< "$(printf '%s\n' "$rn" | grep '^CRUCIBLE_CFG_ExecStart=')"; then
  ok "pull off: role unit runs cfg.image directly ($npin)"
else
  fail "pull off: role unit does not run cfg.image ($npin)"
fi
if grep -q 'CRUCIBLE_PULL_CFG_ExecStart' <<< "$NP"; then
  fail "pull off: pull unit must not be emitted"
else
  ok "pull off: no pull unit"
fi
# --- the three sites that had no assertion able to fail ---------------------
# Each of the three below was mutation-tested before being pinned: the source
# was changed, the matching assertion was observed to fail, and the source was
# restored. `render` supplies its own trailing `;`, so callers pass none.

# (a) The role unit's own restart policy. Nothing pinned it — only the PULL
# unit's Restart was asserted. Flipping `Restart = "on-failure"`
# (nixos/module.nix, role serviceConfig) to "no" passed every suite, and a
# non-restarting server never recovers from a transient weights-load failure.
grep -q -- '^CRUCIBLE_CFG_Restart=on-failure$' <<< "$(render "rev = \"$REV_A\"")" \
  && ok "role unit Restart=on-failure" \
  || fail "role unit Restart is not on-failure"

# (b) environment merge precedence. `env = profileEntry.environment //
# cfg.environment` makes the HOST operand win, which is what the comment at
# that line claims. Swapping the operands so the profile wins over the host
# escaped the catalog suite, because no case set a host key that collides with
# a profile key. flash-next sets CRUCIBLE_DRAFT_HEAD=q2.
RE="$(render "rev = \"$REV_A\"; envOverride = { CRUCIBLE_DRAFT_HEAD = \"host-wins\"; }")"
if grep -q -- '-e CRUCIBLE_DRAFT_HEAD=host-wins' <<< "$RE"; then
  ok "a host environment key overrides the profile's value for the same key"
else
  fail "host environment does NOT override the profile — merge precedence is inverted"
fi
# A host key that does not collide must still be appended, and must not disturb
# the profile's own keys.
RE2="$(render "rev = \"$REV_A\"; envOverride = { CRUCIBLE_HOST_ONLY_KEY = \"1\"; }")"
if grep -q -- '-e CRUCIBLE_HOST_ONLY_KEY=1' <<< "$RE2" \
   && grep -q -- '-e CRUCIBLE_DRAFT_HEAD=q2' <<< "$RE2"; then
  ok "a non-colliding host key is appended and the profile's keys survive"
else
  fail "a non-colliding host key is missing, or the override dropped profile keys"
fi

# (c) The openFirewall gate. Nothing asserted the firewall was CLOSED by
# default, so deleting the `cfg.enable && cfg.openFirewall` guard around
# networking.firewall.allowedTCPPorts passed every suite. That is the
# security-relevant direction: an unconditionally-open port on a host that did
# not ask for one. Pin both sides of the gate, not only the open one.
RF="$(render "rev = \"$REV_A\"")"
if grep -q '^FIREWALL_ALLOWED_TCP=$' <<< "$RF" \
   && grep -q '^OPEN_FIREWALL=false$' <<< "$RF"; then
  ok "firewall closed by default (openFirewall defaults to false)"
else
  fail "firewall is not closed by default: $(grep '^FIREWALL_ALLOWED_TCP=' <<< "$RF")"
fi
RF_ON="$(render "rev = \"$REV_A\"; openFirewall = true")"
if grep -q '^FIREWALL_ALLOWED_TCP=8790$' <<< "$RF_ON"; then
  ok "openFirewall=true opens cfg.port"
else
  fail "openFirewall=true did not open cfg.port: $(grep '^FIREWALL_ALLOWED_TCP=' <<< "$RF_ON")"
fi

# --- served model ID (modelName) ---------------------------------------------
# services.crucible.modelName must render `--model-id NAME` into the role
# unit's serve argv -- after the profile serveArgs and before --api-key-file
# -- and null (the default) must render no --model-id at all. Dropping the
# term, or moving it before serveArgs, must fail here. The name is static
# text: with modelName set, the unit text must stay byte-identical across
# revision bumps like every other unit.
MNR="$(render "rev = \"$REV_A\"; modelName = \"hy4-flash\"")"
if [ -z "$MNR" ]; then
  fail "modelName render failed to evaluate"
else
  MES="$(printf '%s\n' "$MNR" | sed -n 's/^CRUCIBLE_CFG_ExecStart=//p')"
  case "$MES" in
    *"/models --host 0.0.0.0 --port 8790 $SERVE_ARGS --model-id hy4-flash"*)
      ok "modelName renders --model-id after the profile serveArgs" ;;
    *) fail "modelName not rendered after serveArgs (want '$SERVE_ARGS --model-id hy4-flash'): $MES" ;;
  esac
  MNA="$(render "rev = \"$REV_A\"; modelName = \"hy4-flash\"; apiKeyFile = \"$KEYFILE_HOST\"")"
  ESA="$(printf '%s\n' "$MNA" | sed -n 's/^CRUCIBLE_CFG_ExecStart=//p')"
  case "$ESA" in
    *"--model-id hy4-flash --api-key-file /run/crucible-api-key"*)
      ok "modelName sits before --api-key-file" ;;
    *) fail "modelName/api-key-file order wrong: $ESA" ;;
  esac
  MNN="$(render "rev = \"$REV_A\"")"
  ESN="$(printf '%s\n' "$MNN" | sed -n 's/^CRUCIBLE_CFG_ExecStart=//p')"
  case "$ESN" in
    *--model-id*) fail "modelName=null must not render --model-id: $ESN" ;;
    *) ok "no --model-id when modelName is null" ;;
  esac
  MNU="$(units_of "$MNR")"
  MNB="$(units_of "$(render "rev = \"$REV_B\"; modelName = \"hy4-flash\"")")"
  if [ "$MNU" = "$MNB" ]; then
    ok "unit text stays byte-identical across revisions with modelName set"
  else
    fail "unit text changed across a revision bump with modelName set"
    diff <(printf '%s\n' "$MNU") <(printf '%s\n' "$MNB")
  fi
fi

echo
if [ $status -eq 0 ]; then echo "ALL PASS"; else echo "FAILURES PRESENT"; fi
exit $status
