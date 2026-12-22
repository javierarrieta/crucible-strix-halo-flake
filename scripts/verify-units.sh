#!/usr/bin/env bash
# Repo-localized systemd verification gate.
#
# Renders the crucible systemd units for `root` and `ollama` from this
# repo's locked nixpkgs and runs the PINNED `systemd-analyze verify` over
# them. Needs only `nix` and `jq` — no GPU, root, or network beyond what
# nix needs to evaluate. The rendered unit files are kept (their directory
# is printed) as evidence; the scratch render expressions are cleaned up.
#
# Two hard-won lessons are baked in; do not "simplify" them away:
#
# 1. Marker gate, not exit status. `systemd-analyze verify` exits non-zero
#    on environmental noise too (unrealized store paths, `Unit sysinit.target
#    not found`), so its exit status is unusable as a verdict. We first
#    assert the pinned systemd-analyze actually executes (otherwise this gate
#    would verify nothing), run verify with `|| true`, capture the output,
#    and fail ONLY on fatal markers: `Unbalanced quoting`,
#    `bad unit file setting`, `fatal error`.
#
# 2. Single-quoted heredoc for the render expression. The expression is nix,
#    and bash eats `${...}` inside a double-quoted string as a parameter
#    expansion ("bad substitution") — the expression must live in a
#    `<<'NIXEOF'` heredoc with @REPO@/@USER@ placeholders that sed
#    substitutes. The render this produces is byte-identical to the units
#    the module itself generates.
set -euo pipefail
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

# WORK holds the render expressions and units JSON (scratch, removed on
# exit); OUT holds only the rendered unit files (evidence, kept — the path
# is printed at start and on any failure). verify runs over "$OUT"/* only,
# so it never sees the non-unit scratch files.
WORK="$(mktemp -d)"
OUT="${CRUCIBLE_VERIFY_OUT:-$(mktemp -d)}"
[ -d "$OUT" ] || mkdir -p "$OUT"

cleanup() {
  local rc=$?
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

# The pinned nixpkgs from this flake's lock — the same pin the suites use.
nixpkgs_pinned="$(nix eval --impure --raw --expr \
  "(builtins.getFlake (toString \"$REPO\")).inputs.nixpkgs.outPath")"
echo "pinned nixpkgs: $nixpkgs_pinned"
export NIX_PATH="nixpkgs=${nixpkgs_pinned}"

# systemd-analyze comes from the PINNED nixpkgs, not the floating registry.
# If it does not execute at all, this gate would verify nothing — fail loudly.
if ! nix shell "${nixpkgs_pinned}#systemd" --command systemd-analyze --version >/dev/null 2>&1; then
  echo "gate FAILED: pinned systemd-analyze does not execute; the gate would verify nothing" >&2
  exit 1
fi

render_user() {
  local user="$1"
  local expr_file="$WORK/render-$user.nix"
  cat > "$expr_file" <<'NIXEOF'
let
  self = builtins.getFlake (toString @REPO@);
  pkgs = import self.inputs.nixpkgs { localSystem = "x86_64-linux"; };
  lib = pkgs.lib;
  user = "@USER@";
  eval = import (pkgs.path + "/nixos/lib/eval-config.nix") {
    system = "x86_64-linux";
    modules = [
      @REPO@/nixos/module.nix
      {
        services.crucible.enable = true;
        services.crucible.user = user;
        services.crucible.modelsBaseDir = "/var/lib/crucible-models";
        services.crucible.modelProfile = "flash-next";
      }
    ] ++ lib.optionals (user != "root") [{ users.users.ollama.uid = 27002; }];
  };
  units = lib.filterAttrs (n: _: lib.hasPrefix "crucible" n) eval.config.systemd.units;
in
  builtins.toJSON (lib.mapAttrs (_: u: u.text) units)
NIXEOF
  sed -e "s|@REPO@|$REPO|g" -e "s|@USER@|$user|g" "$expr_file" > "$expr_file.tmp"
  mv "$expr_file.tmp" "$expr_file"
  nix eval --impure --raw --file "$expr_file" > "$WORK/units-$user.json"
  # Teeth guard: 0 rendered units means verify would run on an empty glob
  # and the gate would pass vacuously. A unit that renders empty is just
  # as bad — both are failures, not skips.
  local n unit
  n="$(jq -r 'keys[]' "$WORK/units-$user.json" | wc -l)"
  if [ "$n" -lt 1 ]; then
    echo "gate FAILED: render for $user produced 0 units; the gate would verify nothing" >&2
    return 1
  fi
  echo "render $user: $n units"
  for unit in $(jq -r 'keys[]' "$WORK/units-$user.json"); do
    jq -r --arg u "$unit" '.[$u]' "$WORK/units-$user.json" > "$OUT/$user-$unit"
    if [ ! -s "$OUT/$user-$unit" ]; then
      echo "gate FAILED: unit $user/$unit rendered empty" >&2
      return 1
    fi
  done
}

render_user root
render_user ollama

out="$(nix shell "${nixpkgs_pinned}#systemd" --command systemd-analyze verify "$OUT"/* 2>&1 || true)"
printf '%s\n' "$out"
fatal="$(printf '%s\n' "$out" | grep -E 'Unbalanced quoting|bad unit file setting|fatal error' || true)"
if [ -n "$fatal" ]; then
  echo "gate FAILED: systemd refused a generated unit (fatal markers above)" >&2
  exit 1
fi
echo "systemd-analyze verify: clean"
