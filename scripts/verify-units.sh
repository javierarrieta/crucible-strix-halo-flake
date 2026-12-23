#!/usr/bin/env bash
# Repo-localized systemd verification gate.
#
# Renders the crucible systemd units for `root` and `ollama` from this repo's
# locked nixpkgs and runs the PINNED `systemd-analyze verify` over them. Needs
# only `nix` and `jq` — no GPU, root, or network beyond what nix needs to
# fetch the pin and the pinned systemd closure. The rendered unit files are
# kept as evidence (their directory is printed); the scratch render expression
# is removed on exit.
#
# Evidence layout: one fresh subdirectory per user, holding that user's five
# units under their CANONICAL unit filenames. That is not cosmetic — systemd
# derives a unit's identity from its filename, so `root-crucible.service` is a
# different unit than `crucible.service` and the `After=`/`Wants=`/`Unit=`
# edges the module declares between them stop resolving. Two users also cannot
# share one flat directory, since their canonical names are identical.
#
# Four hard-won lessons are baked in; do not "simplify" them away:
#
# 1. The pinned systemd-analyze must execute. If it does not run at all, this
#    gate would verify nothing while still printing "clean", so the gate fails
#    before rendering anything.
#
# 2. Verdict is the verifier's own output, judged line by line — not a
#    grep for fatal markers. `systemd-analyze verify` exits non-zero on
#    environmental noise too, so the exit status alone is unusable as a
#    verdict; but a marker whitelist is unusable in the other direction, since
#    a diagnostic that names no known marker passes silently. So: every line
#    the verifier prints must be an exactly-allowlisted environmental
#    diagnostic (see `environmental_noise`), and a non-zero exit with no
#    explanation at all also fails.
#
# 3. No dynamic value is ever spliced into nix source text. The checkout path
#    and the user name reach the evaluator as `builtins.getEnv` values, so a
#    checkout directory containing spaces, `&` or `|` cannot corrupt or inject
#    into the expression. (`nix eval --argstr` looks like the obvious channel
#    but is a no-op in the nix this gate is developed against: 2.34.8 prints
#    the lambda for `nix eval --argstr a hello --expr 'a: a'`. `--apply`
#    works but puts the value back into nix source text, so it has the same
#    quoting hazard as the sed splice it replaces.)
#
# 4. The gate never deletes or verifies a file it did not generate. Evidence
#    goes into a subdirectory this run created (below $CRUCIBLE_VERIFY_OUT when
#    the caller supplies one, otherwise a fresh temp dir); the only deletion on
#    exit is the script's own scratch tree, and the verifier is handed an
#    explicit list of the ten generated paths — never a glob.
set -euo pipefail
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

# The rendered unit contract: exactly these canonical unit filenames per user
# (role service, weights path + service + timer, pull service). The list is
# the single source for the vacuous-render guard, the evidence-layout check and
# the explicit verifier file list.
UNITS=(crucible.service crucible-pull.service crucible-weights.path crucible-weights.service crucible-weights.timer)
USERS=(root ollama)

# The evaluator argument channel (lesson 3). Both nix invocations below pass the
# checkout path and the user through the environment rather than through the
# expression text; the render expression is written once, static, for both
# users.
export CRUCIBLE_VERIFY_REPO="$REPO"

# WORK holds the render expression and the per-user units JSON (scratch,
# removed on exit). OUT holds only the rendered unit files (evidence, kept).
# A caller-supplied CRUCIBLE_VERIFY_OUT is a parent directory, never a scratch
# space: the gate creates one fresh subdirectory inside it and writes only
# there, so nothing a caller put next to the evidence can be deleted or verified.
WORK="$(mktemp -d)"
if [ -n "${CRUCIBLE_VERIFY_OUT:-}" ]; then
  caller_out="${CRUCIBLE_VERIFY_OUT%/}"
  [ -d "$caller_out" ] || mkdir -p "$caller_out"
  OUT="$(mktemp -d "$caller_out/verify-units.XXXXXX")"
else
  OUT="$(mktemp -d)"
fi

cleanup() {
  local rc=$?
  # Only the script's own scratch tree goes. The evidence — exactly the ten
  # generated unit files under $OUT — is kept for inspection.
  rm -rf "$WORK"
  if [ "$rc" -ne 0 ]; then
    echo "gate FAILED (exit $rc); rendered unit files kept in: $OUT" >&2
  fi
}
trap cleanup EXIT

echo "repo: $REPO"
echo "unit files: $OUT"

for tool in nix jq; do
  command -v "$tool" >/dev/null 2>&1 || {
    echo "missing required tool: $tool" >&2
    exit 1
  }
done

[ -n "$REPO" ] || { echo "gate FAILED: could not resolve the repo path" >&2; exit 1; }

# The pinned nixpkgs from this flake's lock — the same pin the suites use. The
# expression is static: the path arrives by environment, not by interpolation.
nixpkgs_pinned="$(nix eval --impure --raw --expr \
  '(builtins.getFlake (builtins.getEnv "CRUCIBLE_VERIFY_REPO")).inputs.nixpkgs.outPath')"
echo "pinned nixpkgs: $nixpkgs_pinned"
export NIX_PATH="nixpkgs=${nixpkgs_pinned}"

# systemd-analyze comes from the PINNED nixpkgs, not the floating registry.
# If it does not execute at all, this gate would verify nothing — fail loudly.
if ! nix shell "${nixpkgs_pinned}#systemd" --command systemd-analyze --version >/dev/null 2>&1; then
  echo "gate FAILED: pinned systemd-analyze does not execute; the gate would verify nothing" >&2
  exit 1
fi

# One static expression for every user. Nothing here may reference the caller's
# paths: `repo` and `user` are read from the environment at evaluation time, so
# the same file renders any checkout, whatever its path contains.
cat > "$WORK/render.nix" <<'NIXEOF'
let
  repo = builtins.getEnv "CRUCIBLE_VERIFY_REPO";
  user = builtins.getEnv "CRUCIBLE_VERIFY_USER";
  self = builtins.getFlake repo;
  pkgs = import self.inputs.nixpkgs { localSystem = "x86_64-linux"; };
  lib = pkgs.lib;
  eval = import (pkgs.path + "/nixos/lib/eval-config.nix") {
    system = "x86_64-linux";
    modules = [
      # Path concatenation, not a path literal: the repo path is a string.
      (/. + repo + "/nixos/module.nix")
      {
        services.crucible.enable = true;
        services.crucible.user = user;
        services.crucible.modelsBaseDir = "/var/lib/crucible-models";
        services.crucible.modelProfile = "flash-next";
      }
    ] ++ lib.optionals (user != "root") [{
      users.groups.${user} = { };
      users.users.${user} = {
        isSystemUser = true;
        uid = 27002;
        group = user;
      };
    }];
  };
  units = lib.filterAttrs (n: _: lib.hasPrefix "crucible" n) eval.config.systemd.units;
in
  builtins.toJSON (lib.mapAttrs (_: u: u.text) units)
NIXEOF

# The environmental diagnostics this gate tolerates: three narrow shape
# rules, each restricted to a demonstrated class. Everything else fails
# loudly -- that is the point of judging the verifier's output line by line.
#
# 1. `<unit>: Failed to create <unit>/start: Unit sysinit.target not
#    found.` (exact match, canonical five only). Observed in the development
#    sandbox: the pinned closure carries no NixOS unit graph, so a rendered
#    unit's start job cannot reach sysinit.target and the verifier says so
#    for every unit it was handed.
#
# 2. `/usr/lib/systemd/system/<host unit>:<line>: Support for option
#    <Name>= has been removed and it is ignored`. Observed on GitHub
#    runners: the pinned verifier parses the HOST's installed unit files
#    during the dependency walk (xfs_scrub_all.service,
#    system-xfs_scrub.slice, walinuxagent.service there). Those units are
#    not this gate's render and the complaint is the runner image's own. The
#    option name varies with the host unit file, so the sentence is matched
#    as a class; the /usr/lib/systemd/system/ prefix is what keeps the rule
#    from swallowing a removed-option complaint about a unit this gate
#    rendered (those name the evidence path or a canonical unit).
#
# 3. `<unit>: Command /nix/store/<32 chars>-<path> is not executable: No
#    such file or directory` (canonical five only, exact sentence). This
#    gate renders unit TEXT and never builds the ExecStart derivations, so
#    on a machine without the closure the verifier cannot stat the store
#    paths (observed on GitHub runners for crucible.service's podman and
#    crucible-pull.service's script). A non-store ExecStart, a
#    non-canonical unit, or a different failure reason still fails.
environmental_noise() {
  local line="$1" unit re
  # Class 1: exact match on the demonstrated sentence, canonical units only.
  for unit in "${UNITS[@]}"; do
    if [ "$line" = "${unit}: Failed to create ${unit}/start: Unit sysinit.target not found." ]; then
      return 0
    fi
  done
  # Class 2: the fixed parser sentence about a host-installed unit file.
  re='^/usr/lib/systemd/system/[^/]+:[0-9]+: Support for option [A-Za-z]+=[[:space:]]+has been removed and it is ignored$'
  if [[ $line =~ $re ]]; then
    return 0
  fi
  # Class 3: an unrealized ExecStart store path, canonical units only.
  for unit in "${UNITS[@]}"; do
    re="^${unit//./\\.}: Command /nix/store/[a-z0-9]{32}-[^[:space:]]+ is not executable: No such file or directory$"
    if [[ $line =~ $re ]]; then
      return 0
    fi
  done
  return 1
}

render_user() {
  local user="$1" dir expected actual on_disk unit
  # A fresh directory per user: the canonical unit filenames are identical
  # across users, so a shared flat directory would let one user's render
  # overwrite the other's.
  dir="$OUT/$user"
  mkdir -p "$dir"
  CRUCIBLE_VERIFY_USER="$user" \
    nix eval --impure --raw --file "$WORK/render.nix" > "$WORK/units-$user.json"
  # Teeth guard: the contract is exactly five rendered units per user. A
  # vacuous render, a missing unit, or an unexpected extra unit is a failure,
  # not a skip — verify must judge the full intended unit set.
  expected="$(printf '%s\n' "${UNITS[@]}" | sort)"
  actual="$(jq -r 'keys[]' "$WORK/units-$user.json" | sort)"
  if [ "$actual" != "$expected" ]; then
    echo "gate FAILED: render for $user unit set mismatch" >&2
    echo "  expected: $(printf '%s' "$expected" | tr '\n' ' ')" >&2
    echo "  actual:   $(printf '%s' "$actual" | tr '\n' ' ')" >&2
    return 1
  fi
  echo "render $user: 5 units"
  for unit in "${UNITS[@]}"; do
    jq -r --arg u "$unit" '.[$u]' "$WORK/units-$user.json" > "$dir/$unit"
    # A render that is empty — or nothing but whitespace, which is what an
    # empty JSON string writes — is not a unit. Handing the verifier an empty
    # file buys a silence that looks exactly like a pass, so it fails here.
    if [ -z "$(tr -d '[:space:]' < "$dir/$unit")" ]; then
      echo "gate FAILED: unit $user/$unit rendered empty" >&2
      return 1
    fi
  done
  # The evidence for this user is exactly the ten-path contract: nothing else
  # may sit in the directory the verifier is pointed at.
  on_disk="$(ls -A "$dir" | sort)"
  if [ "$on_disk" != "$expected" ]; then
    echo "gate FAILED: $user evidence directory is not exactly the rendered units" >&2
    echo "  expected: $(printf '%s' "$expected" | tr '\n' ' ')" >&2
    echo "  actual:   $(printf '%s' "$on_disk" | tr '\n' ' ')" >&2
    return 1
  fi
}

render_user root
render_user ollama

verdict_fail=0
for user in "${USERS[@]}"; do
  # An explicit file list, never a glob: verify must judge exactly the files
  # this run rendered, and a glob would also hand the verifier units that a
  # previous or foreign run left behind.
  files=()
  for unit in "${UNITS[@]}"; do
    files+=("$OUT/$user/$unit")
  done
  rc=0
  out="$(nix shell "${nixpkgs_pinned}#systemd" --command systemd-analyze verify "${files[@]}" 2>&1)" || rc=$?
  printf '%s\n' "$out"
  unexpected=""
  lines=0
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    lines=$((lines + 1))
    if ! environmental_noise "$line"; then
      unexpected="${unexpected}${line}
"
    fi
  done <<< "$out"
  # The verifier's own exit status is kept, but it is not the verdict: the real
  # pinned verifier exits 1 on the sysinit.target noise above, so a non-zero
  # status is tolerated only while every line it printed is allowlisted noise.
  # A non-zero status with nothing at all to explain it is a failure — that is
  # the shape a verifier that never really ran leaves behind.
  if [ -n "$unexpected" ]; then
    echo "gate FAILED: systemd-analyze reported something this gate cannot attribute to the environment (lines above)" >&2
    verdict_fail=1
  elif [ "$rc" -ne 0 ] && [ "$lines" -eq 0 ]; then
    echo "gate FAILED: systemd-analyze exited $rc and reported nothing" >&2
    verdict_fail=1
  fi
done
[ "$verdict_fail" -eq 0 ] || exit 1
echo "systemd-analyze verify: clean"
