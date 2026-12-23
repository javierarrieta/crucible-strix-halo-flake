#!/usr/bin/env bash
#
# Offline regression tests for scripts/verify-units.sh. The real verifier is
# run; only the slow/external boundary it reaches for is stubbed — `nix`, which
# supplies the pinned nixpkgs, the render, and the pinned systemd closure — and
# the stub answers from fixtures under $TEST_WORK. The real jq, mktemp, ls and
# sort are used, and the rendered unit files are real files on disk that the
# assertions read back.
#
# Each case pins one property of the gate, and the case name says which
# production mutation it fails on:
#
#   canonical-layout     units are written as <evidence>/<user>/<canonical
#                        unit>, and the rendered text at that path is that
#                        user's render
#                        (mutation: writing `root-crucible.service` into one
#                        flat directory, which renames every unit so the
#                        After=/Wants=/Unit= edges between them stop
#                        resolving, and lets the two users overwrite each other)
#   explicit-file-list   the union of verified paths is exactly the ten
#                        generated paths
#                        (mutation: verifying a wildcard, which also sweeps
#                        whatever else sits next to the evidence)
#   evidence-isolation   a caller-supplied CRUCIBLE_VERIFY_OUT keeps every file
#                        it already held
#                        (mutation: `rm -f "$OUT"/root-*` and friends deleting
#                        caller files by glob)
#   default-evidence-dir with no CRUCIBLE_VERIFY_OUT the gate still renders and
#                        reaches a verdict (mutation: a required caller dir)
#   unlisted-diagnostic  a verifier line outside the allowlist fails the gate
#                        (mutation: grepping only for `Unbalanced quoting` /
#                        `bad unit file setting` / `fatal error`)
#   broken-dependency    a "Unit crucible-pull.service not found." complaint is
#                        not mistaken for environmental noise
#                        (mutation: a substring allowlist on "not found")
#   runner-noise-tolerated  the GitHub runner's own environmental diagnostics
#                        (host-unit parser notices; unrealized ExecStart store
#                        paths, observed in CI run 51355775253) are attributed
#                        to the environment and the gate still reaches a clean
#                        verdict (mutation: an allowlist covering only the
#                        sandbox's sysinit.target shape fails the gate on
#                        every real runner)
#   runner-noise-boundaries each near-miss of the noise classes keeps failing
#                        the gate: a removed-option complaint about a rendered
#                        unit, a different message about a host unit, a
#                        non-canonical unit, a non-store ExecStart, or a
#                        different failure reason (mutation: widening a noise
#                        rule past its demonstrated class into a blanket
#                        exemption)
#   verifier-error       a nix-level `error:` line fails the gate even though
#                        it carries no fatal marker (mutation: dropping the
#                        error gate)
#   verifier-absent      a pinned systemd-analyze that does not execute fails
#                        before anything is verified (mutation: dropping the
#                        pre-flight, which would print "clean" for nothing)
#   vacuous-render       a render with the wrong unit set fails and never
#                        reaches the verifier (mutation: turning the teeth
#                        guard into a skip)
#   empty-render         a unit that renders empty fails (mutation: dropping
#                        the per-unit non-empty check)
#   spaced-checkout      a checkout path containing spaces, `&` and `|` still
#                        renders, and the path reaches the render verbatim
#                        (mutation: sed-splicing the raw path into nix source)
#
# The suite is offline: no nix evaluation, no network, no root, no GPU.

set -uo pipefail
cd "$(dirname "$0")/.." || exit 1
REPO="$PWD"

status=0
ok() { echo "ok: $*"; }
fail() { echo "NOT OK: $*"; status=1; }

for tool in jq sed mktemp ls sort find wc grep; do
  command -v "$tool" >/dev/null 2>&1 || {
    echo "FAIL: missing required tool: $tool"
    exit 1
  }
done

WORK="$(mktemp -d)" || { echo "FAIL: could not create scratch dir"; exit 1; }
trap 'rm -rf "$WORK"' EXIT

# The canonical unit set, restated here rather than read from the gate: the
# point of the suite is to check what the gate WRITES, so the expectation has
# to come from the module contract, not from the gate's own list.
CANONICAL=(crucible-pull.service crucible-weights.path crucible-weights.service crucible-weights.timer crucible.service)

# --- the stub boundary ------------------------------------------------------
# One stub for `nix`. It answers four invocation shapes and refuses anything
# else loudly, so a gate that grows a new nix call fails here instead of
# passing silently. Everything it does not control is real.
write_nix_stub() { # $1 = stub dir
  cat > "$1/nix" <<'STUB'
#!/usr/bin/env bash
# Test stand-in for `nix`. Fixtures come from $TEST_WORK/config.
set -u
W="${TEST_WORK:?stub nix: TEST_WORK not set}"
[ -f "$W/config" ] && . "$W/config"
fix_units="${FIX_UNITS:-full}"
fix_version_rc="${FIX_VERSION_RC:-0}"
fix_verify_rc="${FIX_VERIFY_RC:-1}"
fix_diag_file="${FIX_DIAG_FILE:-}"

printf '%s\n' "nix $*" >> "$W/calls.log"

case "${1:-}" in
  eval)
    if [ "${2:-}" = "--impure" ] && [ "${3:-}" = "--raw" ] && [ "${4:-}" = "--expr" ]; then
      # The pin lookup. The gate must hand the checkout path to the evaluator
      # out of band; with the path spliced into the expression text this stub
      # has no way to see it, which is the point.
      printf '%s\n' "$*" >> "$W/eval-expressions.log"
      printf '%s\n' "/nix/store/stub-pinned-nixpkgs-source"
      exit 0
    fi
    case "$*" in
      *"--file "*)
        repo="${CRUCIBLE_VERIFY_REPO:-}"
        user="${CRUCIBLE_VERIFY_USER:-}"
        printf 'render repo=%s user=%s\n' "$repo" "$user" >> "$W/render-args.log"
        if [ -z "$repo" ]; then
          echo "error: stub nix render: the checkout path was not passed to the evaluator" >&2
          exit 1
        fi
        if [ ! -f "$repo/nixos/module.nix" ]; then
          echo "error: stub nix render: no module at $repo/nixos/module.nix" >&2
          exit 1
        fi
        if [ -z "$user" ]; then
          echo "error: stub nix render: the user was not passed to the evaluator" >&2
          exit 1
        fi
        units="crucible-pull.service crucible-weights.path crucible-weights.service crucible-weights.timer crucible.service"
        [ "$fix_units" = missing ] && \
          units="crucible-pull.service crucible-weights.path crucible-weights.service crucible-weights.timer"
        [ "$fix_units" = extra ] && \
          units="$units crucible-odd.service"
        json='{}'
        for unit in $units; do
          if [ "$fix_units" = empty ] && [ "$unit" = crucible.service ]; then
            text=""
          else
            text="$(printf '[Unit]\nDescription=crucible %s render from %s\nAfter=crucible-pull.service\nWants=crucible-pull.service\n' \
              "$user" "$repo")"
          fi
          json="$(jq -c --arg k "$unit" --arg v "$text" '. + {($k): $v}' <<< "$json")"
        done
        printf '%s\n' "$json"
        exit 0
        ;;
    esac
    echo "stub nix: unhandled eval invocation: $*" >&2
    exit 3
    ;;
  shell)
    if [ "${3:-}" = "--command" ] && [ "${4:-}" = "systemd-analyze" ]; then
      case "${5:-}" in
        --version)
          [ "$fix_version_rc" = 0 ] || exit "$fix_version_rc"
          echo "systemd 260 (260.5)"
          exit 0
          ;;
        verify)
          shift 5
          printf 'verify-invocation\n' >> "$W/verify-args.log"
          for f in "$@"; do printf '%s\n' "$f" >> "$W/verify-args.log"; done
          if [ -n "$fix_diag_file" ]; then
            cat "$fix_diag_file"
          else
            for unit in crucible-pull.service crucible-weights.path \
                        crucible-weights.service crucible-weights.timer crucible.service; do
              printf '%s: Failed to create %s/start: Unit sysinit.target not found.\n' "$unit" "$unit"
            done
          fi
          exit "$fix_verify_rc"
          ;;
      esac
    fi
    echo "stub nix: unhandled shell invocation: $*" >&2
    exit 3
    ;;
esac
echo "stub nix: unhandled invocation: $*" >&2
exit 3
STUB
  chmod +x "$1/nix"
}

# --- case harness ----------------------------------------------------------
# A case is a directory holding a copy of the real gate script, a fake repo
# tree the render points at, the nix stub, and a caller-owned evidence root.
CASE_N=0
new_case() { # $1 = case name -> prints the case dir
  CASE_N=$((CASE_N + 1))
  local dir="$WORK/case-$CASE_N-$1"
  mkdir -p "$dir/stub" "$dir/repo/scripts" "$dir/repo/nixos" "$dir/out"
  cp "$REPO/scripts/verify-units.sh" "$dir/repo/scripts/verify-units.sh"
  printf '# stub module for %s\n' "$1" > "$dir/repo/nixos/module.nix"
  write_nix_stub "$dir/stub"
  : > "$dir/config"
  : > "$dir/calls.log"
  : > "$dir/render-args.log"
  : > "$dir/eval-expressions.log"
  : > "$dir/verify-args.log"
  printf '%s\n' "$dir"
}

GATE_OUT=""
GATE_RC=0
run_gate() { # $1 = case dir; sets GATE_OUT / GATE_RC
  local dir="$1"
  GATE_OUT="$(PATH="$dir/stub:$PATH" TEST_WORK="$dir" CRUCIBLE_VERIFY_OUT="$dir/out" \
    bash "$dir/repo/scripts/verify-units.sh" 2>&1)"
  GATE_RC=$?
}

evidence_dir() { # $1 = evidence root -> the single directory the gate created
  local d
  for d in "$1"/verify-units.*/; do
    [ -d "$d" ] || continue
    printf '%s\n' "${d%/}"
    return 0
  done
  return 1
}

verified_paths() { # $1 = case dir -> every path the verifier was handed
  grep -v '^verify-invocation$' "$1/verify-args.log" || true
}

verify_runs() { # $1 = case dir -> number of verify invocations
  grep -c '^verify-invocation$' "$1/verify-args.log" || true
}

# --- canonical layout ------------------------------------------------------
C="$(new_case canonical-layout)"
run_gate "$C"
[ "$GATE_RC" -eq 0 ] || fail "canonical-layout: gate should pass (rc=$GATE_RC): $GATE_OUT"
EV="$(evidence_dir "$C/out")" || EV=""
if [ -n "$EV" ] && [ -d "$EV" ]; then
  ok "canonical-layout: evidence lives in a gate-owned subdirectory ($EV)"
  for user in root ollama; do
    for unit in "${CANONICAL[@]}"; do
      if [ -s "$EV/$user/$unit" ]; then
        ok "canonical-layout: $EV/$user/$unit rendered"
      else
        fail "canonical-layout: missing evidence file $EV/$user/$unit"
      fi
    done
    # The rendered text must name this user and the checkout it rendered from,
    # proving the file at that path is this user's render and not a leftover
    # from the other user or a previous run.
    if grep -qF "crucible $user render from $C/repo" "$EV/$user/crucible.service" 2>/dev/null; then
      ok "canonical-layout: $user evidence is the $user render"
    else
      fail "canonical-layout: $user evidence is not the $user render"
    fi
  done
else
  fail "canonical-layout: the gate created no evidence subdirectory under its output root"
  EV=""
fi

# --- explicit file list ----------------------------------------------------
if [ -n "$EV" ]; then
  expected_files=""
  for user in root ollama; do
    for unit in "${CANONICAL[@]}"; do
      expected_files="${expected_files}${EV}/${user}/${unit}
"
    done
  done
  actual_files="$(verified_paths "$C" | sort)"
  if [ "$(printf '%s' "$expected_files" | sort)" = "$actual_files" ]; then
    ok "explicit-file-list: the verifier was handed exactly the ten generated paths"
  else
    fail "explicit-file-list: the verifier file set was
  expected: $(printf '%s' "$expected_files" | tr '\n' ' ')
  actual:   $(printf '%s' "$actual_files" | tr '\n' ' ')"
  fi
fi
[ "$(verify_runs "$C")" = 2 ] \
  && ok "explicit-file-list: one verify invocation per user" \
  || fail "explicit-file-list: expected 2 verify invocations, saw $(verify_runs "$C")"
if verified_paths "$C" | grep -q '[*?]'; then
  fail "explicit-file-list: a wildcard reached the verifier"
else
  ok "explicit-file-list: no wildcard reached the verifier"
fi

# --- evidence isolation ----------------------------------------------------
C="$(new_case evidence-isolation)"
printf 'caller file, must survive\n' > "$C/out/keep.txt"
printf 'stale unit under the old flat naming, must survive\n' > "$C/out/root-crucible.service"
printf 'stale unit under the old flat naming, must survive\n' > "$C/out/ollama-crucible.service"
mkdir -p "$C/out/root"
printf 'foreign file in a same-named directory, must survive\n' > "$C/out/root/foreign.txt"
caller_before="$(cd "$C/out" && find . -mindepth 1 -not -path './verify-units.*' | sort)"
run_gate "$C"
caller_after="$(cd "$C/out" && find . -mindepth 1 -not -path './verify-units.*' | sort)"
[ "$GATE_RC" -eq 0 ] || fail "evidence-isolation: gate should pass (rc=$GATE_RC): $GATE_OUT"
if [ "$caller_before" = "$caller_after" ]; then
  ok "evidence-isolation: every caller file survived untouched"
else
  fail "evidence-isolation: the caller's directory changed
  before: $(printf '%s' "$caller_before" | tr '\n' ' ')
  after:  $(printf '%s' "$caller_after" | tr '\n' ' ')"
fi
[ "$(find "$C/out" -mindepth 1 -maxdepth 1 -name 'verify-units.*' -type d | wc -l)" -eq 1 ] \
  && ok "evidence-isolation: exactly one gate-owned subdirectory was created" \
  || fail "evidence-isolation: the gate created an unexpected set of directories"
grep -q "systemd-analyze verify: clean" <<< "$GATE_OUT" \
  && ok "evidence-isolation: the gate still reached a verdict" \
  || fail "evidence-isolation: the gate did not reach a verdict"

# --- default evidence dir -------------------------------------------------
C="$(new_case default-evidence-dir)"
GATE_OUT="$(PATH="$C/stub:$PATH" TEST_WORK="$C" \
  bash "$C/repo/scripts/verify-units.sh" 2>&1)"
GATE_RC=$?
DEFV="$(sed -n 's|^unit files: ||p' <<< "$GATE_OUT" | head -n 1)"
if [ "$GATE_RC" -eq 0 ] && [ -n "$DEFV" ] && [ -s "$DEFV/root/crucible.service" ]; then
  ok "default-evidence-dir: renders and reaches a verdict without a caller dir"
else
  fail "default-evidence-dir: gate failed or rendered nothing (rc=$GATE_RC, dir=${DEFV:-none})"
fi

# --- unlisted diagnostic --------------------------------------------------
C="$(new_case unlisted-diagnostic)"
{
  for unit in "${CANONICAL[@]}"; do
    printf '%s: Failed to create %s/start: Unit sysinit.target not found.\n' "$unit" "$unit"
  done
  printf "crucible-weights.timer:12: Unknown section 'Service'. Ignoring.\n"
} > "$C/diag.txt"
printf 'FIX_DIAG_FILE=%s\n' "$C/diag.txt" > "$C/config"
run_gate "$C"
if [ "$GATE_RC" -ne 0 ]; then
  ok "unlisted-diagnostic: an unlisted diagnostic failed the gate"
else
  fail "unlisted-diagnostic: gate passed despite an unlisted diagnostic"
fi
grep -q "systemd-analyze verify: clean" <<< "$GATE_OUT" \
  && fail "unlisted-diagnostic: gate claimed clean" \
  || ok "unlisted-diagnostic: gate did not claim clean"
grep -q "Unknown section" <<< "$GATE_OUT" \
  && ok "unlisted-diagnostic: the diagnostic was shown" \
  || fail "unlisted-diagnostic: the diagnostic was swallowed"

# --- broken canonical dependency -----------------------------------------
C="$(new_case broken-dependency)"
{
  for unit in "${CANONICAL[@]}"; do
    printf '%s: Failed to create %s/start: Unit sysinit.target not found.\n' "$unit" "$unit"
  done
  printf 'crucible.service: Failed to add dependencies for crucible.service: Unit crucible-pull.service not found.\n'
} > "$C/diag.txt"
printf 'FIX_DIAG_FILE=%s\n' "$C/diag.txt" > "$C/config"
run_gate "$C"
if [ "$GATE_RC" -ne 0 ] && ! grep -q "systemd-analyze verify: clean" <<< "$GATE_OUT"; then
  ok "broken-dependency: a broken canonical dependency is not environmental noise"
else
  fail "broken-dependency: gate accepted a broken dependency edge (rc=$GATE_RC)"
fi

# --- runner diagnostics tolerated ----------------------------------------
# The GitHub runner's environment emits diagnostic shapes the development
# sandbox never does: parser notices about the runner's own installed system
# units (pulled in by the dependency walk), and "not executable" complaints
# about ExecStart store paths the gate never built (it renders unit TEXT
# only). These exact lines, observed in CI run 51355775253, must be
# attributed to the environment and the gate must still reach a clean
# verdict. (mutation: an allowlist covering only the sandbox's
# sysinit.target shape fails the gate on every real runner.)
C="$(new_case runner-noise-tolerated)"
{
  printf '/usr/lib/systemd/system/xfs_scrub_all.service:26: Support for option CPUAccounting= has been removed and it is ignored\n'
  printf '/usr/lib/systemd/system/system-xfs_scrub.slice:15: Support for option CPUAccounting= has been removed and it is ignored\n'
  printf '/usr/lib/systemd/system/walinuxagent.service:21: Support for option CPUAccounting= has been removed and it is ignored\n'
  printf 'crucible.service: Command /nix/store/mw1457l8ykxn122wxvbcbw89d3rhv6gv-podman-5.8.11/bin/podman is not executable: No such file or directory\n'
  printf 'crucible-pull.service: Command /nix/store/vlff97ssf5rbnsl9awhkg56inhac66ji-crucible-pull is not executable: No such file or directory\n'
} > "$C/diag.txt"
printf 'FIX_DIAG_FILE=%s\n' "$C/diag.txt" > "$C/config"
run_gate "$C"
if [ "$GATE_RC" -eq 0 ] && grep -q "systemd-analyze verify: clean" <<< "$GATE_OUT"; then
  ok "runner-noise-tolerated: the runner's environmental diagnostics reach a clean verdict"
else
  fail "runner-noise-tolerated: gate rejected runner environmental noise (rc=$GATE_RC): $GATE_OUT"
fi
grep -q "CPUAccounting" <<< "$GATE_OUT" \
  && ok "runner-noise-tolerated: the tolerated lines were still shown as evidence" \
  || fail "runner-noise-tolerated: the tolerated lines were swallowed"
# The removed-option notice is a CLASS: the option name comes from the host
# unit file, which is the runner's, not this gate's. A different option name
# in the same fixed sentence about a host unit is the same class.
printf '/usr/lib/systemd/system/walinuxagent.service:21: Support for option MemoryAccounting= has been removed and it is ignored\n' > "$C/diag2.txt"
printf 'FIX_DIAG_FILE=%s\n' "$C/diag2.txt" > "$C/config"
run_gate "$C"
[ "$GATE_RC" -eq 0 ] \
  && ok "runner-noise-tolerated: another removed-option notice about a host unit is the same class" \
  || fail "runner-noise-tolerated: a same-class notice with a different option name was rejected (rc=$GATE_RC)"

# --- runner noise boundaries ----------------------------------------------
# Each near-miss keeps failing the gate: the noise rules are narrow shapes,
# not blanket exemptions. (mutation: widening a rule past its demonstrated
# class -- any host-path line, any unit name, any failure reason, any
# message -- would pass these and hide a real complaint.)
boundary_case() { # $1 = case name, $2 = diagnostic line
  local bdir
  bdir="$(new_case "boundary-$1")"
  printf '%s\n' "$2" > "$bdir/diag.txt"
  printf 'FIX_DIAG_FILE=%s\n' "$bdir/diag.txt" > "$bdir/config"
  run_gate "$bdir"
}
boundary_case "removed-option-about-our-own-unit" \
  "/tmp/x/verify-units.AAAAAA/root/crucible.service:5: Support for option CPUAccounting= has been removed and it is ignored"
if [ "$GATE_RC" -ne 0 ] && ! grep -q "systemd-analyze verify: clean" <<< "$GATE_OUT"; then
  ok "runner-noise-boundaries: a removed-option complaint about a unit this gate rendered still fails"
else
  fail "runner-noise-boundaries: the host-path rule leaked onto a rendered unit"
fi
boundary_case "removed-option-different-message" \
  "/usr/lib/systemd/system/xfs_scrub_all.service:26: Some other complaint about a host unit"
if [ "$GATE_RC" -ne 0 ]; then
  ok "runner-noise-boundaries: a host-unit line that is not the demonstrated sentence still fails"
else
  fail "runner-noise-boundaries: the host-path rule is a blanket exemption"
fi
boundary_case "not-executable-foreign-unit" \
  "crucible-odd.service: Command /nix/store/mw1457l8ykxn122wxvbcbw89d3rhv6gv-podman-5.8.11/bin/podman is not executable: No such file or directory"
if [ "$GATE_RC" -ne 0 ]; then
  ok "runner-noise-boundaries: a not-executable line about a unit outside the canonical five still fails"
else
  fail "runner-noise-boundaries: the not-executable rule is not restricted to canonical units"
fi
boundary_case "not-executable-non-store" \
  "crucible.service: Command /opt/podman/bin/podman is not executable: No such file or directory"
if [ "$GATE_RC" -ne 0 ]; then
  ok "runner-noise-boundaries: a non-store ExecStart complaint still fails"
else
  fail "runner-noise-boundaries: the not-executable rule tolerates non-store paths"
fi
boundary_case "not-executable-other-reason" \
  "crucible.service: Command /nix/store/mw1457l8ykxn122wxvbcbw89d3rhv6gv-podman-5.8.11/bin/podman is not executable: Permission denied"
if [ "$GATE_RC" -ne 0 ]; then
  ok "runner-noise-boundaries: a different failure reason still fails"
else
  fail "runner-noise-boundaries: the not-executable rule tolerates other reasons"
fi

# --- verifier error -------------------------------------------------------
C="$(new_case verifier-error)"
printf 'error: cannot build the systemd closure: no substitution paths\n' > "$C/diag.txt"
printf 'FIX_DIAG_FILE=%s\n' "$C/diag.txt" > "$C/config"
run_gate "$C"
if [ "$GATE_RC" -ne 0 ] && ! grep -q "systemd-analyze verify: clean" <<< "$GATE_OUT"; then
  ok "verifier-error: a nix-level error failed the gate"
else
  fail "verifier-error: gate accepted a verify invocation that never ran"
fi

# --- verifier absent -----------------------------------------------------
C="$(new_case verifier-absent)"
printf 'FIX_VERSION_RC=1\n' > "$C/config"
run_gate "$C"
if [ "$GATE_RC" -ne 0 ] && grep -q "would verify nothing" <<< "$GATE_OUT"; then
  ok "verifier-absent: a non-executing systemd-analyze fails the gate"
else
  fail "verifier-absent: gate did not fail on a non-executing verifier"
fi
grep -q 'systemd-analyze verify ' "$C/calls.log" \
  && fail "verifier-absent: the gate verified with no verifier available" \
  || ok "verifier-absent: nothing was verified"

# --- vacuous render ------------------------------------------------------
C="$(new_case vacuous-render)"
printf 'FIX_UNITS=missing\n' > "$C/config"
run_gate "$C"
if [ "$GATE_RC" -ne 0 ] && grep -q "unit set mismatch" <<< "$GATE_OUT"; then
  ok "vacuous-render: a render missing a unit fails the gate"
else
  fail "vacuous-render: gate accepted a partial render (rc=$GATE_RC)"
fi
grep -q 'systemd-analyze verify ' "$C/calls.log" \
  && fail "vacuous-render: the gate verified a partial unit set" \
  || ok "vacuous-render: nothing was verified"

# --- empty render --------------------------------------------------------
C="$(new_case empty-render)"
printf 'FIX_UNITS=empty\n' > "$C/config"
run_gate "$C"
if [ "$GATE_RC" -ne 0 ] && grep -q "rendered empty" <<< "$GATE_OUT"; then
  ok "empty-render: a unit that renders empty fails the gate"
else
  fail "empty-render: gate accepted an empty unit (rc=$GATE_RC)"
fi

# --- spaced checkout -----------------------------------------------------
# The gate resolves its repo from its own location, so the checkout has to
# actually live at the awkward path. `&` in a sed replacement means "the whole
# match" and `|` is the delimiter it used, so a path with both used to corrupt
# the render expression outright.
SPACED="$WORK/checkout dir & pipe|chars"
mkdir -p "$SPACED/scripts" "$SPACED/nixos" "$SPACED/stub" "$SPACED/out"
cp "$REPO/scripts/verify-units.sh" "$SPACED/scripts/verify-units.sh"
printf '# stub module\n' > "$SPACED/nixos/module.nix"
write_nix_stub "$SPACED/stub"
: > "$SPACED/config"
: > "$SPACED/calls.log"
: > "$SPACED/render-args.log"
GATE_OUT="$(PATH="$SPACED/stub:$PATH" TEST_WORK="$SPACED" CRUCIBLE_VERIFY_OUT="$SPACED/out" \
  bash "$SPACED/scripts/verify-units.sh" 2>&1)"
GATE_RC=$?
if [ "$GATE_RC" -eq 0 ]; then
  ok "spaced-checkout: a checkout path with spaces, & and | renders"
else
  fail "spaced-checkout: gate failed on an awkward checkout path (rc=$GATE_RC): $GATE_OUT"
fi
if [ -s "$SPACED/render-args.log" ] && grep -qF "render repo=$SPACED user=root" "$SPACED/render-args.log"; then
  ok "spaced-checkout: the awkward path reached the evaluator verbatim"
else
  fail "spaced-checkout: the evaluator did not receive the checkout path verbatim: $(tr '\n' ' ' < "$SPACED/render-args.log")"
fi
SEV="$(evidence_dir "$SPACED/out")" || SEV=""
if [ -n "$SEV" ] && [ -s "$SEV/root/crucible.service" ] && grep -qF "render from $SPACED" "$SEV/root/crucible.service"; then
  ok "spaced-checkout: the rendered evidence carries the verbatim path"
else
  fail "spaced-checkout: rendered evidence is missing or wrong"
fi

if [ "$status" -eq 0 ]; then
  echo "ALL OK"
else
  echo "SOME CHECKS FAILED"
fi
exit "$status"
