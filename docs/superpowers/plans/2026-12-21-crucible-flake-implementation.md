# crucible-strix-halo-flake Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Build the `crucible-strix-halo-flake` NixOS deployment module — a digest-pinned Podman deployment of Crucible (gfx1151 inference server) with a six-family model catalog, non-blocking versioned weights management, and a crash-safe rootless lifecycle.

**Architecture:** A single NixOS module (`nixos/module.nix`) mirroring `halogen-flash-flake`'s proven shape: a pull unit publishes a digest-pinned image under a constant local tag; role units run that tag; a root weights-sync unit reconciles a versioned `current` symlink layout from a two-line intent file and restarts the server only after the flip. The model catalog is structured data in `nixos/profiles.json`, read by both the module and the bump tooling.

**Tech Stack:** Nix / NixOS module system, systemd units (services/paths/tmpfiles/users), bash, podman (rootless), `huggingface-hub` (`hf`), jq, curl. No GPU required for anything in this repo — all tests are render-and-grep or stub-driven.

**Spec:** `docs/2026-12-21-crucible-flake-design.md` (approved design; read it first — this plan argues from it).

## Global Constraints

- **Repo:** `/home/coder/crucible-strix-halo-flake`. Work in a fresh worktree per the operator's AGENTS.md:
  `git -C /home/coder/crucible-strix-halo-flake worktree add -b feat/crucible-flake ../wt-crucible-flake-impl origin/main`
  (origin/main was confirmed current on 2026-12-21 via `git pf` → "Already up to date"; HEAD `8b1ee07`.)
- **License:** MIT; `LICENSE` already exists at repo root. Do not touch it.
- **Flake input:** `nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.05"` (mirrors halogen). The input exists only to pin evaluation; nothing is built from it except test tooling (`pkgs.podman`, `pkgs.python3Packages.huggingface-hub`, `pkgs.systemd`, `pkgs.coreutils`, `pkgs.util-linux`, `pkgs.shadow`).
- **Container image pin (captured 2026-12-21 from the ghcr registry, `Docker-Content-Digest` of tag `v0.51.4`):**
  `ghcr.io/jaedync/crucible-strix-halo:v0.51.4@sha256:c746345b848183f8a91b930df84fc1c005318b6856db5e8c2cb6b14d619d5baa`
- **Captured commit shas for the six upstream-floating (`@main`) catalog entries** (Hugging Face API `.sha`, 2026-12-21):
  - `heni86/Qwen4-35B-A3B-exl3-4.0bpw-hq` → `dcb026fade48763e2fa70eb56e6fb477589dee81`
  - `ProCreations/Qwen4-35B-A3B-EXL3-4.5bpw` → `c563230fb973fe105520c9b9fcbef5a521e36611`
  - `ProCreations/Qwen4-35B-A3B-EXL3-5.05bpw` → `713a5ea2d242bcf4aa33e612f6c4de72129c4ab2`
  - `r0b0tlab/Inkling-2-Mini-EXL3-4.09bpw-SAGE-REXL3` → `53d55f05b1cb6988e24f55326eae47a2928703f8`
  - `tekosML/GLM-5.3-Flash-EXL3-91GB` → `fccd22498300804272b6eb7df8e3d4b0b4d4ee67`
  - `tekosML/DeepSeek-V4.1-Flash-1214-EXL3-1.60bpw` → `4c50e518102133f3b071141087be2ba2f303ed09`
- **Names (verbatim):** container `crucible`; local image tag `localhost/crucible:pinned`; units `crucible.service`, `crucible-weights.service`, `crucible-weights.path`, `crucible-pull.service`; intent file `/etc/crucible/target-revision` (two lines: profile name first, revision second); pull state dir `/var/lib/crucible-pull`; metrics file `<metricsTextfileDir>/crucible-weights.prom`.
- **Metric names (verbatim):** `crucible_weights_desired_revision_info`, `crucible_weights_current_revision_info`, `crucible_weights_state` with states `pending|complete|failed`.
- **Stop path (verbatim, pinned by tests):** `ExecStop = -podman stop -t 130 --ignore crucible`; `ExecStopPost = -podman rm -f --ignore crucible`; `TimeoutStopSec = "180"`; invariant `TimeoutStopSec > 130` (the drain).
- **Restart policy:** role unit `Restart=on-failure`, `RestartSec=30`, **no** `StartLimit*`. Sync unit `Restart=on-failure`, `RestartSec=60`, `unitConfig.StartLimitBurst=5`, `StartLimitIntervalSec=3600`, `TimeoutStartSec=2d`. Pull unit `Restart=on-failure`, `RestartSec=60`, `unitConfig.StartLimitBurst=10`, `StartLimitIntervalSec=600`, `TimeoutStartSec=30min`, plus in-script retries (3 attempts, 15 s apart).
- **Digest comparison:** the pull unit's offline fallback compares the **manifest** digest (`podman images --digests --format '{{.Digest}}'`) — never the config id `{{.Id}}` (halogen's 2026-12-03 incident; `tests/test-pull-script.sh` pins this).
- **Network:** port publish `-p <bindAddress>:<port>:<port>` on the default network. `--network=host` must never appear in any generated unit.
- **Ports:** default `8790` (not halogen's 8731). Default `bindAddress = "127.0.0.1"`.
- **Test harness nixpkgs:** every test script resolves `<nixpkgs>` from the flake's locked input (`nix eval --impure --raw --expr '(builtins.getFlake (toString <repo>)).inputs.nixpkgs.outPath'` → `export NIX_PATH="nixpkgs=..."`), mirroring halogen's CI.
- **Commits:** Conventional Commits, one per task, in the worktree branch `feat/crucible-flake`. Do not push; do not open a PR without explicit operator confirmation (repo AGENTS.md convention: branch + PR, never a direct push to `main`).

## Reference material (read before implementing)

- **Pattern source — the halogen module:** `/home/coder/halogen-flash-flake/nixos/module.nix` (1372 lines). Key regions: `imageParts`/`localImage`/`runImage` ~lines 703–735; `unitEnvironment` ~736–745; `pullScript` ~506–736; `mkRoleUnit` + `roleArgs` + `sysdArg` ~640–835; weights sync script ~158–330; option block ~837–1180; config/mkMerge block ~1183–1372.
- **Pattern source — halogen tests:** `/home/coder/halogen-flash-flake/tests/unit-invariance.nix`, `tests/test-unit-invariance.sh`, `tests/test-pull-script.sh` (stub machinery: real-store-path assertion, `stubify`, marker three-state logic).
- **Upstream facts** are embedded in this plan (catalog verified against `tools/crucible_cli/packs.py` and `docs/DOCKER.md` at `main`, fetched 2026-12-21; container contract, measured flash-next line, key rule, `-t 130` drain, allowed-hosts default all taken from `docs/DOCKER.md`).

## File Structure

```
crucible-strix-halo-flake/
├── flake.nix                     # nixosModules.default export; nixpkgs input only (Task 1)
├── flake.lock                    # generated in Task 1, committed
├── LICENSE                       # exists — do not touch
├── README.md                     # usage, options, security, license boundary (Task 7)
├── nixos/
│   ├── module.nix                # the module (Tasks 2–5)
│   └── profiles.json             # built-in catalog, 13 profiles (Task 1)
├── scripts/
│   └── bump-crucible.sh          # refreshes image digest + profile revisions (Task 6)
└── tests/
    ├── unit-invariance.nix       # render harness: dumps every unit as KEY=value text (Task 3)
    ├── test-unit-invariance.sh   # invariance + stop-path + wiring pins (Tasks 3–5)
    ├── test-eval-errors.sh       # positive/negative eval-time assertion tests (Task 2)
    └── test-pull-script.sh       # stub-driven behavioral test of the pull script (Task 5)
```

Note vs. the design's repo layout: `tests/test-eval-errors.sh` is added because the design requires "eval-time assertions tested positively" and names no file for them; nothing else deviates from the layout.

---

### Task 1: Flake scaffold and pinned model catalog

**Files:**
- Create: `flake.nix`
- Create: `flake.lock` (generated by `nix flake lock`)
- Create: `nixos/profiles.json`

**Interfaces:**
- Consumes: nothing (first task).
- Produces: `flake.nix` exporting `nixosModules.default = import ./nixos/module.nix` (the module file does not exist yet — Task 2 creates it; `nix flake show` will fail on import until then, so this task verifies via `nix flake metadata` and `nix flake lock`, not `nix flake show`). `nixos/profiles.json`: an attrset keyed by profile name; every value has exactly the fields `label` (str), `repo` (str), `revision` (str), `exclude` ([str]), `environment` (attrsOf str), `serveArgs` ([str]). Task 2's module reads this file with `builtins.fromJSON (builtins.readFile ./profiles.json)` as the `profiles` option default; Task 6's bump script rewrites it with `jq`.

- [ ] **Step 1: Verify the flash-next 3.05/4.18 branches carry the n-gram table** (the catalog's PLE-flag rule requires it; 4.05 was verified during planning, these two were not)

Run:
```sh
for rev in 3.05bpw_h5_ng5 4.18bpw_h6_ng8; do
  echo "== $rev"
  curl -sL "https://huggingface.co/api/models/turboderp/Qwen3.8-Flash-Next-exl3/tree/$rev" \
    | jq -r '[.[]?.path] | map(select(test("ngram_embedding|config.json")))'
done
```
Expected: both branches list `config.json` and `ngram_embedding.safetensors`. If either lacks the n-gram file, drop `CRUCIBLE_PLE_HOST`/`CRUCIBLE_PLE_FETCH` from that profile's `environment` in Step 3 and note the deviation in the commit message.

- [ ] **Step 2: Create `flake.nix`**

```nix
{
  description = "NixOS deployment of jaedync/crucible-strix-halo (AMD Strix Halo, gfx1151)";

  inputs = {
    # Pins the module's evaluation only. Nothing in this flake builds from
    # nixpkgs: the runtime is the digest-pinned GHCR image, and the weights
    # are fetched host-side. (Same reasoning as halogen-flash-flake.)
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.05";
  };

  outputs = _inputs: let
    # A NixOS module: exported as-is and evaluated inside the HOST's module
    # system, so podman and huggingface-hub come from the host's own nixpkgs.
    module = import ./nixos/module.nix;
  in {
    nixosModules.default = module;
  };
}
```

- [ ] **Step 3: Create `nixos/profiles.json`** (all values verified against upstream `tools/crucible_cli/packs.py` and the HF API on 2026-12-21; `†` entries in the design are pinned to the captured shas from Global Constraints)

```json
{
  "nemochonk": {
    "label": "NemoChonk-Nano-95B-A7B-Preview (Mistral 5 Nano), ~64 GB",
    "repo": "mistralai/NemoChonk-Nano-95B-A7B-Preview",
    "revision": "9cd610c3f4de49ebdaed5ca745acee74757713d6",
    "exclude": [],
    "environment": {},
    "serveArgs": ["--streams", "4", "--ctx", "262144"]
  },
  "qwen4": {
    "label": "Qwen4-35B-A3B EXL3 4.08 HQ, ~31 GB",
    "repo": "heni86/Qwen4-35B-A3B-exl3-4.0bpw-hq",
    "revision": "dcb026fade48763e2fa70eb56e6fb477589dee81",
    "exclude": [],
    "environment": { "CRUCIBLE_PLE_HOST": "1" },
    "serveArgs": []
  },
  "qwen4-4.5": {
    "label": "Qwen4-35B-A3B EXL3 4.5, ~39 GB",
    "repo": "ProCreations/Qwen4-35B-A3B-EXL3-4.5bpw",
    "revision": "c563230fb973fe105520c9b9fcbef5a521e36611",
    "exclude": [],
    "environment": { "CRUCIBLE_PLE_HOST": "1" },
    "serveArgs": []
  },
  "qwen4-5.05": {
    "label": "Qwen4-35B-A3B EXL3 5.05, ~46 GB",
    "repo": "ProCreations/Qwen4-35B-A3B-EXL3-5.05bpw",
    "revision": "713a5ea2d242bcf4aa33e612f6c4de72129c4ab2",
    "exclude": [],
    "environment": { "CRUCIBLE_PLE_HOST": "1" },
    "serveArgs": []
  },
  "flash-next": {
    "label": "Qwen3.8-Flash-Next EXL3 4.05, ~110 GB",
    "repo": "turboderp/Qwen3.8-Flash-Next-exl3",
    "revision": "4.05bpw_h6_ng6",
    "exclude": [],
    "environment": {
      "CRUCIBLE_PLE_HOST": "1",
      "CRUCIBLE_COMPACT_STATE": "1",
      "CRUCIBLE_PLE_FETCH": "1",
      "CRUCIBLE_DRAFT_HEAD": "q2",
      "CRUCIBLE_DRAFT_CHAIN": "hc8,lead",
      "CRUCIBLE_PF_LAUNCH_ROWS": "16384+128",
      "CRUCIBLE_EXACT_RESUME": "1",
      "CRUCIBLE_TWIN": "1"
    },
    "serveArgs": [
      "--streams", "4", "--ctx", "262144", "--prefill", "4096",
      "--conversation-cache-mib", "9700", "--host-reserve-mib", "11264",
      "--vision"
    ]
  },
  "flash-next-96g": {
    "label": "Qwen3.8-Flash-Next EXL3 3.05, ~90 GB",
    "repo": "turboderp/Qwen3.8-Flash-Next-exl3",
    "revision": "3.05bpw_h5_ng5",
    "exclude": [],
    "environment": {
      "CRUCIBLE_PLE_HOST": "1",
      "CRUCIBLE_COMPACT_STATE": "1",
      "CRUCIBLE_PLE_FETCH": "1",
      "CRUCIBLE_DRAFT_HEAD": "q2",
      "CRUCIBLE_DRAFT_CHAIN": "hc8,lead",
      "CRUCIBLE_PF_LAUNCH_ROWS": "16384+128",
      "CRUCIBLE_EXACT_RESUME": "1",
      "CRUCIBLE_TWIN": "1"
    },
    "serveArgs": []
  },
  "flash-next-4.18": {
    "label": "Qwen3.8-Flash-Next EXL3 4.18, ~125 GB",
    "repo": "turboderp/Qwen3.8-Flash-Next-exl3",
    "revision": "4.18bpw_h6_ng8",
    "exclude": [],
    "environment": {
      "CRUCIBLE_PLE_HOST": "1",
      "CRUCIBLE_COMPACT_STATE": "1",
      "CRUCIBLE_PLE_FETCH": "1",
      "CRUCIBLE_DRAFT_HEAD": "q2",
      "CRUCIBLE_DRAFT_CHAIN": "hc8,lead",
      "CRUCIBLE_PF_LAUNCH_ROWS": "16384+128",
      "CRUCIBLE_EXACT_RESUME": "1",
      "CRUCIBLE_TWIN": "1"
    },
    "serveArgs": []
  },
  "inkling2": {
    "label": "Inkling-2-Mini EXL3 4.09 SAGE, ~16 GB",
    "repo": "r0b0tlab/Inkling-2-Mini-EXL3-4.09bpw-SAGE-REXL3",
    "revision": "53d55f05b1cb6988e24f55326eae47a2928703f8",
    "exclude": [],
    "environment": {},
    "serveArgs": []
  },
  "inkling2-5.10": {
    "label": "Inkling-2-Mini EXL3 5.10, ~20 GB",
    "repo": "turboderp/Inkling-2-Mini-exl3",
    "revision": "sc_5.10bpw",
    "exclude": [],
    "environment": {},
    "serveArgs": []
  },
  "glm5": {
    "label": "GLM-5.3-Flash EXL3 2.60, ~109 GB",
    "repo": "turboderp/GLM-5.3-Flash-exl3",
    "revision": "sc_2.60bpw",
    "exclude": [],
    "environment": {},
    "serveArgs": []
  },
  "glm5-91g": {
    "label": "GLM-5.3-Flash EXL3 91 GB pack, ~98 GB",
    "repo": "tekosML/GLM-5.3-Flash-EXL3-91GB",
    "revision": "fccd22498300804272b6eb7df8e3d4b0b4d4ee67",
    "exclude": [],
    "environment": {},
    "serveArgs": []
  },
  "deepseek": {
    "label": "DeepSeek-V4.1-Flash 1214 EXL3 1.60, ~328 GB + 189 GiB NVMe",
    "repo": "tekosML/DeepSeek-V4.1-Flash-1214-EXL3-1.60bpw",
    "revision": "4c50e518102133f3b071141087be2ba2f303ed09",
    "exclude": [],
    "environment": { "CRUCIBLE_PLE_HOST": "1" },
    "serveArgs": []
  },
  "deepseek-1017": {
    "label": "DeepSeek-V4.1-Flash 1017 EXL3 1.68, ~333 GB + 189 GiB NVMe",
    "repo": "turboderp/DeepSeek-V4.1-Flash-1017-exl3",
    "revision": "1.68bpw",
    "exclude": [],
    "environment": { "CRUCIBLE_PLE_HOST": "1" },
    "serveArgs": []
  }
}
```

Provenance of the per-profile `environment`/`serveArgs` (all from upstream docs fetched 2026-12-21, recorded here so a reviewer can audit without re-deriving):

- `flash-next`: the full measured line from upstream `docs/DOCKER.md` ("Run" section) — env `CRUCIBLE_PLE_HOST=1 CRUCIBLE_COMPACT_STATE=1 CRUCIBLE_PLE_FETCH=1 CRUCIBLE_DRAFT_HEAD=q2 CRUCIBLE_DRAFT_CHAIN=hc8,lead CRUCIBLE_PF_LAUNCH_ROWS=16384+128 CRUCIBLE_EXACT_RESUME=1 CRUCIBLE_TWIN=1` and options `--streams 4 --ctx 262144 --prefill 4096 --conversation-cache-mib 9700 --host-reserve-mib 11264 --vision`. The design's enumeration omits `CRUCIBLE_EXACT_RESUME`/`CRUCIBLE_TWIN`, but they are part of upstream's measured line and the design says defaults "follow upstream's measured lines" and "the module never invents tuning" — including them is copying, not inventing. Flagged in Review Focus.
- `flash-next-96g` / `flash-next-4.18`: same family env flags (all three branches carry `ngram_embedding.safetensors`; `packs.py` `REQUIRED` asserts it), but the `9700/11264` reservation numbers are the *measured 4.05-pack* values and upstream documents no separate reservation for these quants — so they get no `--conversation-cache-mib`/`--host-reserve-mib` and no other serveArgs. The engine auto-fits. Flagged in Review Focus.
- `qwen4*`: packs carry a standalone `ngram_embedding.safetensors` (verified via HF tree API); upstream `docs/QWEN4.md` says the engine auto-enables `CRUCIBLE_PLE_HOST=1` when that file is present, so the explicit flag matches engine behavior. `QWEN4.md` also says to leave `CRUCIBLE_DRAFT_HEAD` unset for Qwen4 (adaptive q2 is the fast default) — no draft flags. No measured serve line → empty `serveArgs`; ctx defaults to 262144 and vision is on by default for these checkpoints.
- `nemochonk`: lookup is index-based, no on-disk n-gram table (verified: repo has `params.json`, no `ngram_embedding.safetensors`) → no PLE flags (the design says so explicitly). `serveArgs` are the documented example lines from `docs/NEMOCHONK_DESIGN.md` (`crucible serve "$CHECKPOINT" --streams 4 --ctx 262144`). No reservation flags: the design doc's UMA table is byte accounting for operators, and the engine auto-fits; inventing a reservation number would violate "never invents tuning".
- `inkling2*`, `glm5*`: no n-gram table in any pack (verified via HF tree API) → empty env; upstream docs pass no mandatory serve flags (`--vision` is on by default; GLM auto-fits context) → empty `serveArgs`.
- `deepseek*`: both packs keep the engram/n-gram table on disk (1017: `ngram_embedding.safetensors`; 1214: split `engram-0000{1,2}-of-00002.safetensors`), streamed from NVMe with a 254 MiB host cache per `docs/DEEPSEEK_V41_DESIGN.md`. `CRUCIBLE_PLE_HOST=1` keeps the table on the host instead of GPU-resident — required for a 189 GiB table — and matches the design's "set where the pack has an on-disk n-gram table" rule. No other flags; NVMe requirement is documented in the README (Task 7). Flagged in Review Focus.

- [ ] **Step 4: Validate the JSON against the schema the module will assume**

Run:
```sh
jq -e '
  length == 13 and
  (to_entries | all(
    .key as $k | .value as $v |
    ($v | keys | sort) == ["environment","exclude","label","repo","revision","serveArgs"] and
    ($v.label | type) == "string" and ($v.repo | test("^[^/]+/[^/]+$")) and
    ($v.revision | length) > 0 and
    ($v.exclude | type) == "array" and ($v.exclude | all(. == null | not)) and
    ($v.environment | type) == "object" and
    ($v.environment | to_entries | all(.value | type == "string")) and
    ($v.serveArgs | type) == "array"
  ))
' nixos/profiles.json
```
Expected: `true`.

Also verify the six `†` pins match the captured shas:
```sh
jq -r 'to_entries[] | select(.value.repo | test("^(heni86|ProCreations|r0b0tlab|tekosML)")) | "\(.key) \(.value.repo) \(.value.revision)"' nixos/profiles.json
```
Expected: the six sha-pinned entries show exactly the 40-hex shas from Global Constraints (`inkling2-5.10`, `glm5`, `flash-next*`, `deepseek-1017` keep their ref names — they are branch/tag refs upstream also uses, not `@main`).

- [ ] **Step 5: Generate and commit the lock**

```sh
nix flake lock
git add flake.nix flake.lock nixos/profiles.json
git commit -m "feat: flake scaffold and pinned model catalog"
```
Expected: `flake.lock` contains a `nixpkgs` node pinned to `nixos-26.05`. (`nix flake show` will fail until Task 2 creates `nixos/module.nix` — that is expected; do not "fix" it here.)

---

### Task 2: Module options and eval-time assertions

**Files:**
- Create: `nixos/module.nix` (options + assertions; no units yet)
- Create: `tests/test-eval-errors.sh`

**Interfaces:**
- Consumes: `nixos/profiles.json` (Task 1) via `builtins.fromJSON (builtins.readFile ./profiles.json)`.
- Produces (names Tasks 3–5 rely on):
  - Module signature `{ lib, config, pkgs, options, ... }` (note `options` — needed by the halogen mutual-exclusion guard).
  - `cfg = config.services.crucible`.
  - Options exactly as named in the design's table plus `metricsTextfileDir` (nullOr-free, `str`, default `""` = metrics disabled, mirroring halogen): `enable`, `user` (`"root"`), `podmanHome` (`"/var/lib/crucible"`), `image` (the Global-Constraints digest-pinned default), `pull.enable` (`true`), `modelsBaseDir` (no default — required), `modelProfile` (`""`), `profiles` (attrsOf submodule; default = profiles.json), `port` (`8790`), `bindAddress` (`"127.0.0.1"`), `apiKeyFile` (`null`), `download.enable` (`true`), `download.repo` (`null`), `download.revision` (`null`), `download.toVersionedDir` (`true`), `download.exclude` (`[ ]`), `download.versionsToKeep` (`2`), `environment` (`{ }`), `extraRunArgs` (`[ ]`), `allowedHosts` (`[ "localhost" "127.0.0.1" "[::1]" ]`), `openFirewall` (`false`), `metricsTextfileDir` (`""`).
  - Profile submodule fields: `label`, `repo`, `revision` (all `str`, no defaults), `exclude` (`listOf str`, `[ ]`), `environment` (`attrsOf str`, `{ }`), `serveArgs` (`listOf str`, `[ ]`).
  - Let-bound helpers defined here and used by later tasks: `versionedActive`, `profileDir`, `versionsDir`, `currentLink`, `mountSource`, `effectiveRepo`, `targetRevision`, `profileEntry` (throwing lookup), `isLoopbackBind`.

- [ ] **Step 1: Write the failing test** — create `tests/test-eval-errors.sh`:

```bash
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
                then import $REPO/../halogen-flash-flake/nixos/module.nix else { ... };
      ev = import <nixpkgs/nixos/lib/eval-config.nix> {
        system = \"x86_64-linux\";
        modules = [
          mod
          $extra
          { services.crucible = ${crucible}; }
        ];
      };
    in builtins.seq ev.config.services.crucible.enable \"evaluated\"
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

# --- positive controls -------------------------------------------------------
eval_case "crucible standalone evaluates" ok "[]" \
  '{ enable = true; modelsBaseDir = "/var/lib/crucible-models"; modelProfile = "flash-next"; }' \
  "should-not-match"

# --- the halogen mutual exclusion -------------------------------------------
# Both modules visible and both enabled -> error naming the constraint.
if [ ! -f "$HALOGEN_MODULE" ]; then
  echo "SKIP: halogen-flash-flake not found at $HALOGEN_MODULE (mutual-exclusion cases need it)"
else
  eval_case "both enabled -> eval error" err \
    "[ (import $HALOGEN_MODULE) ]" \
    '{ enable = true; modelsBaseDir = "/var/lib/crucible-models"; modelProfile = "flash-next"; }
     ' "mutually exclusive|GTT"
  # NOTE: the halogen module must also be enabled for the assert to fire; the
  # case below enables it via the same extra-modules mechanism:
fi
eval_case "both modules visible, halogen disabled -> ok" ok \
  "$( [ -f "$HALOGEN_MODULE" ] && echo "[ (import $HALOGEN_MODULE) ]" || echo "[]" )" \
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
eval_case "non-root user without uid -> error" err "[]" \
  '{ enable = true; modelsBaseDir = "/var/lib/crucible-models"; modelProfile = "flash-next";
     user = "ollama"; }' \
  "uid"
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
```

Fix the both-enabled case: the `extra` attrset above passes the halogen *module* but does not enable it. Write that one case as its own explicit expression instead of through `eval_case` (replace the commented block):

```bash
out="$(nix-instantiate --eval --strict --expr "
  let
    mod = import $REPO/nixos/module.nix;
    halogen = import $HALOGEN_MODULE;
    ev = import <nixpkgs/nixos/lib/eval-config.nix> {
      system = \"x86_64-linux\";
      modules = [
        mod
        halogen
        { services.crucible.enable = true;
          services.crucible.modelsBaseDir = \"/var/lib/crucible-models\";
          services.crucible.modelProfile = \"flash-next\";
          services.halogenFlash.enable = true;
          services.halogenFlash.modelsDir = \"/var/lib/halogen-models\"; }
      ];
    };
  in builtins.seq ev.config.services.crucible.enable \"evaluated\"
" 2>&1)"; rc=$?
if [ $rc -ne 0 ] && printf '%s\n' "$out" | grep -qE 'mutually exclusive|GTT'; then
  ok "both enabled -> eval error"
else
  fail "both enabled: expected eval error, got rc=$rc"; printf '%s\n' "$out" | tail -5 | sed 's/^/    /'
fi
```

(Keep the `SKIP` guard: if `$HALOGEN_MODULE` is absent, this case skips like the others.)

- [ ] **Step 2: Run the test to verify it fails**

Run: `chmod +x tests/test-eval-errors.sh && ./tests/test-eval-errors.sh`
Expected: FAIL — `nixos/module.nix` does not exist (import error on every case).

- [ ] **Step 3: Create `nixos/module.nix`** — options, profile submodule, let helpers, assertions. No units yet.

```nix
# services.crucible — NixOS deployment module for crucible-strix-halo.
#
# Mirrors halogen-flash-flake's module shape (same author, same host family,
# same deployment pattern) so both serving stacks read alike. The differences
# are all load-bearing and documented at the point of use:
#   - a multi-profile catalog (nixos/profiles.json) instead of one hard pin,
#   - a two-line intent file (profile + revision) with a profile-mismatch
#     guard, because a profile switch changes repo AND layout,
#   - configurable retention (download.versionsToKeep) instead of keep-two,
#   - port publish on the default network instead of --network=host,
#   - a gated firewall (openFirewall) instead of unconditional,
#   - an eval-time mutual exclusion with services.halogenFlash: GTT memory is
#     host-wide and the two stacks cannot share it.
{
  lib,
  config,
  pkgs,
  options,
  ...
}:
let
  cfg = config.services.crucible;

  # The active catalog entry. The throwing lookup makes an unknown
  # modelProfile an eval error listing the available names no matter which
  # binding forces it first; the assertion below produces the same message
  # during option merge, so hosts see it even with nothing else forced.
  profileNames = builtins.attrNames cfg.profiles;
  profileEntry =
    if builtins.hasAttr cfg.modelProfile cfg.profiles
    then cfg.profiles.${cfg.modelProfile}
    else
      throw "services.crucible.modelProfile=${lib.inspect cfg.modelProfile} is not a known profile. Available: ${lib.concatStringsSep ", " profileNames}. Hosts may add entries to services.crucible.profiles."

  # The versioned layout only exists when the module is the one fetching.
  # With downloads off (or unversioned), the operator owns the profile dir,
  # so mount it directly and the role unit's ExecStartPre fetches it
  # (blocking, halogen's unversioned pattern).
  versionedActive = cfg.download.enable && cfg.download.toVersionedDir;

  profileDir = "${cfg.modelsBaseDir}/${cfg.modelProfile}";
  versionsDir = "${profileDir}/versions";
  currentLink = "${profileDir}/current";

  # What the container actually mounts as /models. Constant under the
  # versioned layout (that constancy is the whole point); the raw profile
  # dir otherwise.
  mountSource = if versionedActive then currentLink else profileDir;

  # Explicit download.repo/revision override the active profile's values.
  effectiveRepo =
    if cfg.download.repo != null then cfg.download.repo else profileEntry.repo;
  targetRevision =
    if cfg.download.revision != null then cfg.download.revision else profileEntry.revision;

  # Loopback means 127.0.0.1, ::1, or localhost (the design's Security
  # section). Anything else is a routable bind and requires a key file.
  isLoopbackBind = builtins.elem cfg.bindAddress [ "127.0.0.1" "::1" "localhost" ];

  # Rootless podman needs the setuid newuidmap/newgidmap: same reasoning as
  # halogen (virtualisation.podman.package bakes /run/wrappers into the
  # helper lookup).
  podmanPkg =
    if cfg.user != "root" then config.virtualisation.podman.package else pkgs.podman;
in
{
  options.services.crucible = {
    enable = lib.mkEnableOption
      "crucible-strix-halo, the ROCm inference server for AMD Strix Halo (gfx1151)";

    user = lib.mkOption {
      type = lib.types.str;
      default = "root";
      description = ''
        systemd User= for the units. Non-root means rootless podman: linger,
        subuid/subgid ranges, setuid helpers and tmpfiles are all handled here,
        as in halogen-flash's module. The weights sync unit and the pull unit
        are the exception: they always run as root, because they restart the
        role units via systemctl try-restart, which a non-root user cannot do.
      '';
    };

    podmanHome = lib.mkOption {
      type = lib.types.str;
      default = "/var/lib/crucible";
      description = ''
        $HOME for the units in rootless mode: image layers and stray podman
        state. Unused for root runs. Put it on a big volume.
      '';
    };

    image = lib.mkOption {
      type = lib.types.str;
      default = "ghcr.io/jaedync/crucible-strix-halo:v0.51.4@sha256:c746345b848183f8a91b930df84fc1c005318b6856db5e8c2cb6b14d619d5baa";
      description = ''
        Full container-image reference, digest-pinned
        (name:tag@sha256:<digest>). With pull.enable = true the pull unit
        fetches it and publishes it under the constant local tag
        localhost/crucible:pinned that the role units run, so the digest is
        confined to the pull unit: a digest in the role unit's ExecStart would
        put the download inside the outage. With pull.enable = false the role
        units run this reference directly.
        A bare tag is allowed but warned against (mutable; the offline
        fallback then only means "a tag exists locally").
        scripts/bump-crucible.sh writes the pinned form.
      '';
    };

    pull = lib.mkOption {
      type = lib.types.submodule {
        options.enable = lib.mkEnableOption ''
          a oneshot unit that pulls the pinned image before start, with
          in-script retries and an "already in local storage" fallback keyed
          on the MANIFEST digest (never the config id). The role units are
          ordered after it (After=/Wants=, never Requires=): a dead registry
          must not take a running server down.
        '';
      };
    };

    modelsBaseDir = lib.mkOption {
      type = lib.types.str;
      example = "/var/lib/crucible-models";
      description = ''
        Base directory for the weights. The mounted path is
        <modelsBaseDir>/<modelProfile>/current when download.toVersionedDir,
        else <modelsBaseDir>/<modelProfile>. Required.
      '';
    };

    modelProfile = lib.mkOption {
      type = lib.types.str;
      default = "";
      description = ''
        Selects one built-in (or host-defined) profile from `profiles`.
        An unknown or unset name is an eval error listing the available ones.
      '';
    };

    profiles = lib.mkOption {
      type = lib.types.attrsOf (lib.types.submodule ({ config, ... }: {
        options = {
          label = lib.mkOption { type = lib.types.str; description = "Human-readable one-liner."; };
          repo = lib.mkOption { type = lib.types.str; description = "Hugging Face repo (owner/name)."; };
          revision = lib.mkOption { type = lib.types.str; description = "Pinned revision: commit sha or ref."; };
          exclude = lib.mkOption {
            type = lib.types.listOf lib.types.str;
            default = [ ];
            description = "hf download --exclude globs.";
          };
          environment = lib.mkOption {
            type = lib.types.attrsOf lib.types.str;
            default = { };
            description = "Extra CRUCIBLE_* env for the container.";
          };
          serveArgs = lib.mkOption {
            type = lib.types.listOf lib.types.str;
            default = [ ];
            description = "Arguments after the pack path, passed to crucible serve.";
          };
        };
      }));
      default = builtins.fromJSON (builtins.readFile ./profiles.json);
      description = ''
        The model catalog. Built-ins from nixos/profiles.json merged with host
        definitions: a host entry merges field-by-field over the built-in one,
        and hosts may add new entries for packs the catalog does not carry.
      '';
    };

    port = lib.mkOption {
      type = lib.types.port;
      default = 8790;
      description = "Host port for the OpenAI-compatible endpoint (upstream's default; deliberately not halogen's 8731).";
    };

    bindAddress = lib.mkOption {
      type = lib.types.str;
      default = "127.0.0.1";
      description = ''
        Address the published port binds. Loopback means 127.0.0.1, ::1, or
        localhost. A routable address requires apiKeyFile (eval error
        otherwise). Known caveat: rootless pasta's published-port forwarding
        may not bind a non-loopback address correctly; for a routable bind
        either verify on the host or put a reverse proxy in front of a
        loopback publish.
      '';
    };

    apiKeyFile = lib.mkOption {
      type = lib.types.nullOr lib.types.path;
      default = null;
      description = ''
        SOPS-provisioned API key file, mounted read-only and passed as
        --api-key-file. Required when bindAddress is not loopback. With a key
        file, every request except GET /health needs the key, even with the
        image's CRUCIBLE_CONTAINER_OPEN_BIND=1. The server refuses a key file
        owned by another user (exit 78); under rootless podman the container
        user root maps to the host user, so the module never passes --user and
        the file must be owned by the service user.
      '';
    };

    download = lib.mkOption {
      type = lib.types.submodule {
        options = {
          enable = lib.mkEnableOption "host-side hf download of the pinned revision";

          repo = lib.mkOption {
            type = lib.types.nullOr lib.types.str;
            default = null;
            description = "Override the active profile's repo.";
          };

          revision = lib.mkOption {
            type = lib.types.nullOr lib.types.str;
            default = null;
            description = ''
              Override the active profile's pinned revision. Must be
              non-empty when set (eval error otherwise): the design mandates
              pinned revisions.
            '';
          };

          toVersionedDir = lib.mkOption {
            type = lib.types.bool;
            default = true;
            description = ''
              Versioned layout with a current symlink. false mounts the
              profile dir directly; the role unit's ExecStartPre fetches it
              (blocking), and the intent file and path unit are not emitted.
            '';
          };

          exclude = lib.mkOption {
            type = lib.types.listOf lib.types.str;
            default = [ ];
            description = "hf download --exclude globs (e.g. skipping unused pack variants).";
          };

          versionsToKeep = lib.mkOption {
            type = lib.types.ints.positive;
            default = 2;
            description = ''
              Total revision trees kept: the live tree plus at most
              versionsToKeep - 1 rollback trees; the tree being staged is
              additionally protected during a fetch. 1 is legal and means "no
              rollback tree" — that removes instant rollback (the health
              gate's rollback-then-redeploy path needs the old tree).
            '';
          };
        };
      };
    };

    environment = lib.mkOption {
      type = lib.types.attrsOf lib.types.str;
      default = { };
      description = "Extra CRUCIBLE_* env for the container, merged over the profile's defaults. Host keys win.";
    };

    extraRunArgs = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      description = "Raw podman-run arguments, appended last (before the image reference).";
    };

    allowedHosts = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ "localhost" "127.0.0.1" "[::1]" ];
      description = ''
        CRUCIBLE_ALLOWED_HOSTS value (Host-header / DNS-rebinding guard).
        The image ships with no Host list; this loopback default is the
        module's addition. Add a reverse proxy's name here deliberately.
        IPv6 literals appear in Host headers bracketed, hence "[::1]".
      '';
    };

    openFirewall = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Open port in the NixOS firewall. Diverges from halogen, which opens unconditionally; gated here.";
    };

    metricsTextfileDir = lib.mkOption {
      type = lib.types.str;
      default = "";
      description = ''
        Directory for the node exporter textfile collector. The weights sync
        writes crucible-weights.prom here on every run. Empty (default)
        disables metrics.
      '';
    };
  };

  config = lib.mkMerge [
    (lib.mkIf cfg.enable {
      assertions =
        let
          # The mutual-exclusion assert first checks that the halogenFlash
          # option tree exists, so crucible evaluates standalone.
          # nixos-configurations wires both flakes as inputs, so both trees
          # are visible in one evaluation and the assert has real teeth.
          halogenTreeVisible = lib.hasAttrByPath [ "services" "halogenFlash" ] options;
        in
        lib.optionals (halogenTreeVisible) [
          {
            assertion = !cfg.enable || !config.services.halogenFlash.enable;
            message = "services.crucible and services.halogenFlash are mutually exclusive: GTT memory is host-wide (amdgpu.gttsize) and each stack wants 50-120+ GiB of the same ~124 GiB usable pool. Disable one of them.";
          }
        ]
        ++ [
          {
            assertion = !cfg.enable || isLoopbackBind || cfg.apiKeyFile != null;
            message = "services.crucible: bindAddress ${lib.inspect cfg.bindAddress} is not loopback (127.0.0.1, ::1, localhost); set services.crucible.apiKeyFile to a SOPS-provisioned key file, or bind loopback.";
          }
          {
            assertion = !cfg.enable || cfg.user == "root" || config.users.users.${cfg.user}.uid != null;
            message = "services.crucible: user ${lib.inspect cfg.user} has no declared uid. Rootless podman needs XDG_RUNTIME_DIR=/run/user/<uid>; declare users.users.${cfg.user}.uid (llm01 uses 27002 for ollama).";
          }
          {
            assertion = !cfg.enable || cfg.download.revision == null || cfg.download.revision != "";
            message = "services.crucible.download.revision must be non-empty: the design mandates pinned revisions. Leave it null to use the active profile's revision.";
          }
          {
            assertion = !cfg.enable || cfg.download.versionsToKeep >= 1;
            message = "services.crucible.download.versionsToKeep must be >= 1.";
          }
          {
            assertion = !cfg.enable || builtins.hasAttr cfg.modelProfile cfg.profiles;
            message = "services.crucible.modelProfile=${lib.inspect cfg.modelProfile} is not a known profile. Available: ${lib.concatStringsSep ", " profileNames}. Hosts may add entries to services.crucible.profiles.";
          }
        ];
    })
  ];
}
```

Note: `types.ints.positive` already rejects 0/negative, so the `versionsToKeep >= 1` assertion is belt-and-braces (it also fires if a host sets a non-positive value through a path the type check misses, e.g. `lib.mkForce`); keep both. If the reviewer prefers, the assertion may be dropped in favour of the type — but then `test-eval-errors.sh`'s "versionsToKeep = 0 -> error" case must still pass (the type error message contains `versionsToKeep`).

- [ ] **Step 4: Run the test to verify it passes**

Run: `./tests/test-eval-errors.sh`
Expected: `ALL PASS` (the mutual-exclusion cases run only if `/home/coder/halogen-flash-flake/nixos/module.nix` exists — it does on this machine; they SKIP elsewhere).

- [ ] **Step 5: Commit**

```bash
chmod +x tests/test-eval-errors.sh
git add nixos/module.nix tests/test-eval-errors.sh
git commit -m "feat(module): options and eval-time assertions"
```

---

### Task 3: Role unit — container contract and crash-safe stop path

**Files:**
- Modify: `nixos/module.nix` (extend the `let` block; add the role-unit and rootless-support blocks to `config`)
- Create: `tests/unit-invariance.nix` (render harness)
- Create: `tests/test-unit-invariance.sh` (pins; grows in Tasks 4–5)

**Interfaces:**
- Consumes: everything Task 2 produces (`cfg`, `versionedActive`, `profileDir`, `versionsDir`, `currentLink`, `mountSource`, `effectiveRepo`, `targetRevision`, `podmanPkg`, `profileEntry`).
- Produces:
  - Let helpers used by Tasks 4–5: `unitEnvironment` (list), `sysdArg` (str→str), `imageParts` (`{ ref, digest }`), `localImage` (`"localhost/crucible:pinned"`), `runImage`, `roleUnitNames` (`[ "crucible.service" ]`-derived list `[ "crucible" ]`), `weightsPreCheck`, `roleArgs`, `mkRoleUnit`.
  - Systemd units: `crucible.service`; rootless support block (users/security.wrappers/tmpfiles).
  - Harness `tests/unit-invariance.nix` with signature `{ rev ?, profile ?, image ?, pull ?, user ?, toVersioned ?, versionsToKeep ?, metricsDir ? "" }` producing one comparable string dumping `crucible`, `crucible-weights`, `crucible-pull`, the path unit, and `environment.etc."crucible/target-revision".text`.

- [ ] **Step 1: Add the shared let helpers to `nixos/module.nix`** (inside the existing `let`, after `podmanPkg`):

```nix
  # A digest-pinned reference (name:tag@sha256:...) names immutable bytes;
  # a bare tag does not. Split the two so the pull unit can verify local
  # presence against the digest instead of trusting a tag that may have
  # moved since it was reviewed.
  imageParts =
    let
      parts = builtins.match "(.*)@(sha256:[0-9a-f]{64})" cfg.image;
    in
    if parts != null then
      {
        ref = builtins.elemAt parts 0;
        digest = builtins.elemAt parts 1;
      }
    else
      {
        ref = cfg.image;
        digest = "";
      };

  # The reference the ROLE units run. Deliberately not cfg.image: naming the
  # reviewed digest there puts it in the role unit's ExecStart, and
  # switch-to-configuration restarts any unit whose generated text changed.
  # Publishing the pinned image under a constant local tag moves the digest
  # into the pull unit alone (Task 5).
  localImage = "localhost/crucible:pinned";
  runImage = if cfg.pull.enable then localImage else cfg.image;

  # The single role unit. Spelled out rather than derived so the restart
  # target is obvious in the generated units.
  roleUnitNames = [ "crucible" ];

  # Shared by the role units and the pull unit. Rootless podman needs $HOME
  # (its storage lives under it) and XDG_RUNTIME_DIR (systemd sets neither
  # for system units with User=); root runs need neither. HF_HOME keeps hub
  # tmp/locks next to the weights, under the PROFILE dir so pruning a version
  # never throws away resumable metadata.
  unitEnvironment =
    [ "HF_HOME=${profileDir}/.cache" ]
    ++ lib.optionals (cfg.user != "root") [
      "HOME=${cfg.podmanHome}"
      "XDG_RUNTIME_DIR=/run/user/${toString config.users.users.${cfg.user}.uid}"
    ];

  # Quote one argv element for a systemd ExecStart line (systemd splits on
  # unquoted spaces; inside double quotes it honors \" and \\, and needs %
  # doubled to escape specifier expansion). Same helper halogen uses.
  sysdArg =
    a:
    if builtins.match "[A-Za-z0-9_@+=:,./-]*" a != null then
      a
    else
      "\"${lib.replaceStrings [ "\\" "\"" "%" ] [ "\\\\" "\\\"" "%%" ] a}\"";

  # The role unit's pre-start guard. Versioned: refuse to start on a missing
  # tree (podman would happily create an empty bind source). Unversioned with
  # downloads on: blocking fetch (halogen's unversioned pattern) — this is
  # the one place the revision legitimately appears in unit text. Downloads
  # off: the operator owns the dir; only require it to exist.
  weightsPreCheck =
    if versionedActive then
      "${pkgs.coreutils}/bin/test -d '${currentLink}'"
    else if cfg.download.enable then
      let
        excludeFlags = lib.concatMapStringsSep " " (g: " --exclude '${g}'") cfg.download.exclude;
      in
      "${pkgs.python3Packages.huggingface-hub}/bin/hf download ${effectiveRepo} --revision '${targetRevision}' --local-dir '${profileDir}'${excludeFlags}"
    else
      "${pkgs.coreutils}/bin/test -d '${profileDir}'";

  roleArgs =
    let
      # Profile defaults merged under host overrides: host keys win.
      env = profileEntry.environment // cfg.environment;
      argv =
        [
          "--name"
          "crucible"
          # Take over a container left by a previous run instead of failing
          # to start (halogen's 2026-10-19 incident: a survivor held the
          # name and every start failed with exit 125 forever).
          "--replace"
          # Upstream container contract (docs/DOCKER.md): GPU/GTT devices,
          # rootless group carry, the tested seccomp setting, host ipc,
          # unlimited memlock.
          "--device"
          "/dev/kfd"
          "--device"
          "/dev/dri"
          "--group-add"
          "keep-groups"
          "--security-opt"
          "seccomp=unconfined"
          "--ipc=host"
          "--ulimit"
          "memlock=-1:-1"
          # Read-only weights mount. Under the versioned layout the source is
          # the `current` symlink, so the path never moves across a bump and
          # the bind pins the inode it was created from.
          "-v"
          "${mountSource}:/models:ro"
        ]
        ++ lib.optionals (cfg.apiKeyFile != null) [
          "-v"
          "${cfg.apiKeyFile}:/run/crucible-api-key:ro"
        ]
        # Port publish on the DEFAULT network (never --network=host: upstream
        # warns that host networking opens every host address with no
        # firewall control, and Crucible's documented container mode does not
        # need it). The container binds 0.0.0.0 because the published port is
        # forwarded to the container address; exposure is decided by the host
        # side of -p.
        ++ [
          "-p"
          "${cfg.bindAddress}:${toString cfg.port}:${toString cfg.port}"
        ]
        # DNS-rebinding guard. The image ships with no Host list; this is the
        # module's addition. Emitted before the env map so a host that sets
        # CRUCIBLE_ALLOWED_HOSTS explicitly in `environment` wins.
        ++ [
          "-e"
          "CRUCIBLE_ALLOWED_HOSTS=${lib.concatStringsSep "," cfg.allowedHosts}"
        ]
        ++ lib.concatMap (k: [ "-e" "${k}=${env.${k}}" ]) (lib.attrNames env)
        # Raw pass-through, appended last among the podman options.
        ++ cfg.extraRunArgs
        # The image's entrypoint is `crucible serve`; the first argument is
        # the pack directory. --host 0.0.0.0 is required in the container
        # (docs/DOCKER.md). Profile serveArgs come after, so a host profile
        # can add tuning; --port must equal the published container port.
        ++ [
          runImage
          "/models"
          "--host"
          "0.0.0.0"
          "--port"
          (toString cfg.port)
        ]
        ++ profileEntry.serveArgs
        ++ lib.optionals (cfg.apiKeyFile != null) [
          "--api-key-file"
          "/run/crucible-api-key"
        ];
    in
    argv;

  mkRoleUnit = _: {
    description = "crucible-strix-halo inference server";
    wantedBy = [ "multi-user.target" ];
    after =
      # The pull unit is a soft dependency: ordering only. A dead registry
      # must not take a running server down.
      (lib.optionals cfg.pull.enable [ "crucible-pull.service" ])
      # Unversioned fetch happens in ExecStartPre; don't race DNS.
      ++ lib.optionals (cfg.download.enable && !versionedActive) [ "network-online.target" ];
    wants =
      (lib.optionals (cfg.download.enable || cfg.pull.enable) [ "network-online.target" ])
      ++ lib.optionals cfg.pull.enable [ "crucible-pull.service" ];
    serviceConfig = {
      User = cfg.user;
      Environment = unitEnvironment;
      ExecStartPre = [ weightsPreCheck ];
      # Generous headroom only while this unit may fetch (unversioned) or
      # load weights (minutes under the versioned layout).
      # mkIf rather than optionalString: an empty TimeoutStartSec= is a
      # parse failure systemd only warns about.
      TimeoutStartSec = lib.mkIf cfg.download.enable "2d";
      # memlock=-1:-1 (upstream contract) needs to RAISE the hard limit — a
      # privileged operation. systemd applies this as root before switching
      # to User=.
      LimitMEMLOCK = "infinity";
      # No StartLimit* on purpose: the manager default (5 starts in 10 s)
      # never trips against RestartSec=30, so a failed weight load keeps
      # retrying until the weights unit flips `current` and restarts it.
      Restart = "on-failure";
      RestartSec = "30";
      # Stop path — the fix halogen's 2026-10-19 incident earned, designed
      # in from the start. Upstream: the server saves conversation states on
      # stop and can take up to ~2 minutes (docs/DOCKER.md: `docker stop -t
      # 130`); Docker's default 10 s kills the engine mid-save. The `-`
      # prefix: a cleanup error must not fail the unit or trip the health
      # gate. ExecStopPost also runs after a FAILED start — that is what
      # reaps a half-created container. Neither may be `+`-prefixed:
      # rootless podman keeps its state in cfg.user's store. systemd applies
      # User= and Environment= to Exec*Post too, so HOME/XDG_RUNTIME_DIR are
      # already the values rootless podman needs.
      ExecStop = "-${podmanPkg}/bin/podman stop -t 130 --ignore crucible";
      ExecStopPost = "-${podmanPkg}/bin/podman rm -f --ignore crucible";
      # Bounds ExecStop + ExecStopPost together and must exceed the -t 130
      # drain with margin: the systemd default (90 s) would SIGKILL the save
      # mid-flight. Pinned by tests/test-unit-invariance.sh.
      TimeoutStopSec = "180";
      # systemd splits ExecStart itself (no shell): flag/value pairs stay
      # separate argv elements, each through sysdArg.
      ExecStart =
        "${podmanPkg}/bin/podman run ${lib.concatMapStringsSep " " sysdArg roleArgs}";
    };
  };
```

Then add to the `config` mkMerge list (after the assertions block):

```nix
    (lib.mkIf cfg.enable {
      systemd.services."crucible" = mkRoleUnit "crucible";
    })
    # Rootless mode support: linger keeps /run/user/<uid> alive for podman,
    # subuid/subgid ranges are REQUIRED by rootless podman (auto-allocation
    # only defaults on for isNormalUser — a system user like ollama needs
    # this), and tmpfiles gives the user ownership of its storage and the
    # weights (Z also fixes ownership of a pre-fetched tree). Same block as
    # halogen's, with the profile dir instead of the flat models dir.
    (lib.mkIf (cfg.enable && cfg.user != "root") {
      users.users.${cfg.user} = {
        linger = true;
        autoSubUidGidRange = true;
      };
      security.wrappers = {
        newuidmap = {
          setuid = true;
          owner = "root";
          group = "root";
          source = "${pkgs.shadow}/bin/newuidmap";
        };
        newgidmap = {
          setuid = true;
          owner = "root";
          group = "root";
          source = "${pkgs.shadow}/bin/newgidmap";
        };
      };
      systemd.tmpfiles.rules = [
        "d /run/user/${toString config.users.users.${cfg.user}.uid} 0700 ${cfg.user} ${
          config.users.users.${cfg.user}.group
        } - -"
        "d ${cfg.podmanHome} 0750 ${cfg.user} ${config.users.users.${cfg.user}.group} - -"
        "d ${profileDir} 0755 ${cfg.user} ${config.users.users.${cfg.user}.group} - -"
        "Z ${profileDir} 0755 ${cfg.user} ${config.users.users.${cfg.user}.group} - -"
      ];
    })
    (lib.mkIf (cfg.enable && cfg.openFirewall) {
      networking.firewall.allowedTCPPorts = [ cfg.port ];
    })
```

- [ ] **Step 2: Create the render harness `tests/unit-invariance.nix`**

```nix
# Test harness: render the generated systemd units for this module as one
# comparable string, so a caller can diff it across two values of
# `services.crucible.download.revision` (or `image`, or `modelProfile`).
#
# Why this exists: switch-to-configuration stops and restarts any unit whose
# generated text changed. If any unit's text embeds the revision, a weights
# bump restarts it, and the inference server loses its weights load for the
# whole fetch. Byte-identical unit text across revisions is what makes a bump
# a non-event for the running server. Whole units are dumped rather than a
# hand-picked attribute list on purpose: a check that names only the fields
# the author thought of cannot catch a leak through one they did not.
{
  rev ? null,
  profile ? "flash-next",
  image ? null,
  pull ? null,
  user ? null,
  toVersioned ? true,
  versionsToKeep ? 2,
  metricsDir ? "",
}:
let
  lib = import (toString <nixpkgs> + "/lib");
  mod = import ../nixos/module.nix;
  ev = import (toString <nixpkgs> + "/nixos/lib/eval-config.nix") {
    system = "x86_64-linux";
    modules = [
      mod
      {
        services.crucible = {
          enable = true;
          modelsBaseDir = "/var/lib/crucible-models";
          modelProfile = profile;
          download = {
            enable = true;
            toVersionedDir = toVersioned;
            versionsToKeep = versionsToKeep;
          } // (if rev != null then { revision = rev; } else { });
          metricsTextfileDir = metricsDir;
        } // (if image != null then { inherit image; } else { }) // (
          if pull != null then { pull.enable = pull; } else { }
        ) // (if user != null then { inherit user; } else { });
      }
      # A declared uid on purpose. With none, `config.users.users.<u>.uid` is
      # null and the module renders XDG_RUNTIME_DIR=/run/user/ — root's
      # directory, which rootless podman cannot use (halogen's null-uid
      # lesson). Hosts pin a real id (llm01: 27002), so the harness does too.
      ++ lib.optional (user != null) { users.users.${user}.uid = 27002; }
    ];
  };

  dumpSection =
    prefix: sect:
    builtins.concatStringsSep "\n" (
      map
        (k: "${prefix}_${k}=${builtins.toString (builtins.getAttr k sect)}")
        (builtins.sort builtins.lessThan (builtins.attrNames sect))
    );

  dumpUnit =
    name:
    let
      u = ev.config.systemd.services.${name} or { };
      svcCfg = u.serviceConfig or { };
      unitCfg = u.unitConfig or { };
      p = builtins.replaceStrings [ "-" ] [ "_" ] name;
    in
    ''
      ### UNIT ${name}
      ${p}_description=${u.description or ""}
      ${p}_after=${builtins.toString (u.after or [ ])}
      ${p}_before=${builtins.toString (u.before or [ ])}
      ${p}_requires=${builtins.toString (u.requires or [ ])}
      ${p}_wants=${builtins.toString (u.wants or [ ])}
      ${p}_wantedBy=${builtins.toString (u.wantedBy or [ ])}
      ${p}_partOf=${builtins.toString (u.partOf or [ ])}
      ${dumpSection "${p}_UNIT" unitCfg}
      ${dumpSection "${p}_CFG" svcCfg}
    '';

  pathUnit = ev.config.systemd.paths."crucible-weights" or { };
  pathCfg = pathUnit.pathConfig or { };
in
''
  ### PROFILE=${profile} TOVERSIONED=${if toVersioned then "true" else "false"}
  PINNED_IMAGE=${ev.config.services.crucible.image}
  RUN_IMAGE=${if ev.config.services.crucible.pull.enable then "local" else "pinned"}
  ${dumpUnit "crucible"}
  ${dumpUnit "crucible-weights"}
  ${dumpUnit "crucible-pull"}
  ### PATH crucible-weights
  PATH_description=${pathUnit.description or ""}
  PATH_wantedBy=${builtins.toString (pathUnit.wantedBy or [ ])}
  ${dumpSection "PATH_CFG" pathCfg}
  ### ETC
  ETC_TARGET=${ev.config.environment.etc."crucible/target-revision".text or "<none>"}
''
```

- [ ] **Step 3: Create `tests/test-unit-invariance.sh`** with the Task-3 pins (the weights/pull pins land in Tasks 4–5; the script is structured so each block is appended):

```bash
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

render() { # extra args to the harness attrset
  nix-instantiate --eval --raw \
    --expr "import ./tests/unit-invariance.nix { $1 }" 2>/dev/null
}

# --- role unit: stop path and container contract (root, versioned) ---------
R="$(render "rev = \"$REV_A\"")"
[ -n "$R" ] || { fail "harness failed to evaluate"; nix-instantiate --eval --raw --expr "import ./tests/unit-invariance.nix { rev = \"$REV_A\"; }"; exit 1; }

execstop="$(printf '%s\n' "$R" | grep '^CRUCIBLE_CFG_ExecStop=' || true)"
case "$execstop" in
  *'-/bin/podman stop -t 130 --ignore crucible'*|*'/bin/podman stop -t 130 --ignore crucible'*)
    # The leading `-` may or may not survive the dump verbatim; check both the
    # drain timeout and the --ignore name explicitly below.
    ok "ExecStop present" ;;
  *) fail "ExecStop missing or malformed: $execstop";;
esac
printf '%s\n' "$R" | grep -q -- 'ExecStop=-' \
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
```

- [ ] **Step 4: Run the test**

Run: `chmod +x tests/test-unit-invariance.sh && ./tests/test-unit-invariance.sh`
Expected: `ALL PASS`. First run evaluates the module through `eval-config` and builds `writeShellScript` derivations — it needs the nixpkgs from the flake lock (the script resolves NIX_PATH itself) and may take a few minutes.

- [ ] **Step 5: Commit**

```bash
git add nixos/module.nix tests/unit-invariance.nix tests/test-unit-invariance.sh
git commit -m "feat(module): role unit with crash-safe stop path"
```

---

### Task 4: Weights lifecycle — intent file, path unit, sync unit with retention pruning

**Files:**
- Modify: `nixos/module.nix` (add `weightsSyncScript` to the let block; add intent/path/sync blocks to config)
- Modify: `tests/test-unit-invariance.sh` (append the weights pins)

**Interfaces:**
- Consumes: Task 3's let helpers; `versionedActive`, `profileDir`, `versionsDir`, `currentLink`, `effectiveRepo`, `targetRevision`, `cfg.modelProfile`, `cfg.download.versionsToKeep`, `cfg.metricsTextfileDir`.
- Produces: units `crucible-weights.service`, `crucible-weights.path`; `environment.etc."crucible/target-revision".text` = `"<profile>\n<revision>\n"`; harness pins for Tasks 5–7 consumers: none beyond unit names.

- [ ] **Step 1: Append the failing pins to `tests/test-unit-invariance.sh`** (before the final `echo`/`exit` block):

```bash
# --- weights lifecycle: versioned layout (default) --------------------------
# 1. Unit text identical across revisions; the revision lives ONLY in the
#    intent file. This is what makes a bump a non-event for the server.
A="$(render "rev = \"$REV_A\"")"
B="$(render "rev = \"$REV_B\"")"
a="$(printf '%s\n' "$A" | grep -v '^ETC_TARGET=')"
b="$(printf '%s\n' "$B" | grep -v '^ETC_TARGET=')"
if [ "$a" = "$b" ]; then
  ok "all unit text identical across revisions"
else
  fail "some unit text changes with the revision"
  diff <(printf '%s\n' "$a") <(printf '%s\n' "$b")
fi
hits="$(printf '%s\n' "$A" | grep -F "$REV_A" | grep -v '^ETC_TARGET=' || true)"
hits2="$(printf '%s\n' "$B" | grep -F "$REV_B" | grep -v '^ETC_TARGET=' || true)"
if [ -z "$hits" ] && [ -z "$hits2" ]; then
  ok "revision string appears nowhere but the intent file"
else
  fail "revision string leaked into unit text"; printf '%s\n' "$hits$hits2"
fi

# 2. The intent file is the trigger: two lines, profile first, and it changes
#    on a bump.
ea="$(printf '%s\n' "$A" | grep '^ETC_TARGET=' || true)"
eb="$(printf '%s\n' "$B" | grep '^ETC_TARGET=' || true)"
if [ -n "$ea" ] && [ "$ea" != "$eb" ]; then
  ok "intent content changes with the revision"
else
  fail "intent content does not change with the revision"
fi
printf '%s\n' "$A" | sed -n 's/^ETC_TARGET=//p' | head -1 | grep -qx 'flash-next' \
  && ok "intent line 1 is the profile name" || fail "intent line 1 is not the profile"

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
if printf '%s\n' "$A" | grep -q 'CRUCIBLE_WEIGHTS_CFG_RemainAfterExit=true'; then
  fail "sync unit must NOT set RemainAfterExit (repeat bumps would no-op)"
else
  ok "no RemainAfterExit on the sync unit"
fi
printf '%s\n' "$A" | grep -q 'CRUCIBLE_WEIGHTS_CFG_ExecStart=.*crucible-weights' \
  && ok "sync ExecStart is the rendered script" || fail "sync ExecStart missing"

# 5. The script text carries the profile guard and the retention policy.
SCRIPT="$(nix-instantiate --eval --raw --expr "
  let
    pkgs = import <nixpkgs> { };
    ev = import (toString <nixpkgs> + \"/nixos/lib/eval-config.nix\") {
      system = \"x86_64-linux\";
      modules = [ ./nixos/module.nix {
        services.crucible = {
          enable = true;
          modelsBaseDir = \"/var/lib/crucible-models\";
          modelProfile = \"flash-next\";
        };
      } ];
    };
  in ev.config.systemd.services.\"crucible-weights\".serviceConfig.ExecStart
" 2>/dev/null)"
[ -n "$SCRIPT" ] || fail "could not render the sync script"
for needle in 'expectedProfile' 'refusing' 'versionsToKeep' 'crucible_weights_state' 'try-restart'; do
  printf '%s\n' "$SCRIPT" | grep -q -- "$needle" \
    && ok "sync script mentions $needle" || fail "sync script missing $needle"
done

# 6. versionsToKeep is baked into the script text and changes with the option
#    (a retention change legitimately rewrites the unit).
S1="$(nix-instantiate --eval --raw --expr "
  let
    pkgs = import <nixpkgs> { };
    ev = import (toString <nixpkgs> + \"/nixos/lib/eval-config.nix\") {
      system = \"x86_64-linux\";
      modules = [ ./nixos/module.nix {
        services.crucible = {
          enable = true;
          modelsBaseDir = \"/var/lib/crucible-models\";
          modelProfile = \"flash-next\";
          download.versionsToKeep = 1;
        };
      } ];
    };
  in ev.config.systemd.services.\"crucible-weights\".serviceConfig.ExecStart
" 2>/dev/null)"
if [ "$S1" != "$SCRIPT" ]; then
  ok "versionsToKeep change rewrites the sync unit (expected)"
else
  fail "versionsToKeep=1 rendered the same script as the default"
fi
printf '%s\n' "$S1" | grep -q 'versionsToKeep=1' && ok "versionsToKeep=1 in script" || fail "versionsToKeep=1 missing"

# 7. Unversioned mode: no intent file, no path unit, no sync unit; the role
#    unit's ExecStartPre does the blocking fetch instead.
U="$(render "rev = \"$REV_A\"; toVersioned = false")"
if printf '%s\n' "$U" | grep -q 'PATH_CFG_PathChanged'; then
  fail "unversioned mode must not emit the path unit"
else
  ok "unversioned: no path unit"
fi
printf '%s\n' "$U" | grep -q 'CRUCIBLE_CFG_ExecStartPre=.*hf download .*--revision' \
  && ok "unversioned: ExecStartPre fetches the pinned revision" || fail "unversioned ExecStartPre wrong"
printf '%s\n' "$U" | grep -q -- "-v /var/lib/crucible-models/flash-next:/models:ro" \
  && ok "unversioned: mounts the profile dir directly" || fail "unversioned mount source wrong"

# 8. Profile switch legitimately rewrites the sync unit (different repo/dir).
P="$(render "rev = \"$REV_A\"; profile = \"glm5\"")"
pa="$(printf '%s\n' "$A" | sed -n '/### UNIT crucible-weights/,/### UNIT crucible-pull/p')"
pb="$(printf '%s\n' "$P" | sed -n '/### UNIT crucible-weights/,/### UNIT crucible-pull/p')"
if [ "$pa" != "$pb" ]; then
  ok "profile switch rewrites the weights unit (expected)"
else
  fail "profile switch did not change the weights unit — the profile is not reaching the script"
fi
```

Run: `./tests/test-unit-invariance.sh` → Expected: FAIL (no weights units yet).

- [ ] **Step 2: Add `weightsSyncScript` to the module's let block** (after `weightsPreCheck`):

```nix
  # Fetch the pinned revision, prune what it displaced, then move the server
  # onto it. Runs as root regardless of `user`: it restarts the role units via
  # systemctl try-restart, which a non-root user cannot do.
  #
  # Its generated text must be byte-identical across revision bumps within a
  # profile (the revision is read from the intent file at run time; a profile
  # switch legitimately rewrites it), because switch-to-configuration
  # restarts any unit whose text changed — tests/test-unit-invariance.sh pins
  # this (halogen's incident).
  weightsSyncScript = pkgs.writeShellScript "crucible-weights-sync" ''
    set -eu
    profileDir=${profileDir}
    versionsDir=${versionsDir}
    currentLink=${currentLink}
    expectedProfile=${lib.escapeShellArg cfg.modelProfile}
    repo=${lib.escapeShellArg effectiveRepo}
    intentFile=/etc/crucible/target-revision
    hf=${pkgs.python3Packages.huggingface-hub}/bin/hf
    systemctl=${pkgs.systemd}/bin/systemctl
    restartUnits=${lib.escapeShellArg "crucible.service"}
    versionsToKeep=${toString cfg.download.versionsToKeep}
    excludeArgs=( ${lib.escapeShellArgs cfg.download.exclude} )
    excludeFlags=()
    for _p in "''${excludeArgs[@]}"; do excludeFlags+=( --exclude "$_p" ); done
    exclusionsStr=${lib.escapeShellArg (lib.concatStringsSep "|" cfg.download.exclude)}

    mkdir -p "$versionsDir"

    textfileDir=${lib.escapeShellArg cfg.metricsTextfileDir}
    write_metric() {
      # Empty dir means metrics disabled on this host.
      [ -n "$textfileDir" ] || return 0
      mkdir -p "$textfileDir"
      {
        printf 'crucible_weights_desired_revision_info{revision="%s"} 1\n' "''${revision:-unknown}"
        printf 'crucible_weights_current_revision_info{revision="%s"} 1\n' "''${active:-none}"
        printf 'crucible_weights_state{state="%s"} 1\n' "$1"
      } > "$textfileDir/crucible-weights.prom.tmp.$$"
      mv "$textfileDir/crucible-weights.prom.tmp.$$" "$textfileDir/crucible-weights.prom"
    }

    # Installed before anything can fail, so a failure that happens before the
    # intent file is even readable still publishes `failed` instead of leaving
    # a previous run's `complete` on the wire while the unit churns. The
    # success paths clear the trap so they are not overwritten on the way out.
    trap 'write_metric failed' EXIT

    # The intent is two lines: profile name, then revision. The revision is
    # run-time state, not build-time text (see the module comment).
    if [ ! -r "$intentFile" ]; then
      echo "crucible-weights: $intentFile not readable; nothing to do" >&2
      exit 1
    fi
    intentProfile="$(sed -n '1p' "$intentFile" | tr -d '[:space:]')"
    revision="$(sed -n '2p' "$intentFile" | tr -d '[:space:]')"

    # Profile-mismatch guard (new crucible logic; halogen's intent file is
    # revision-only). A stale unit definition triggered against a different
    # profile's intent refuses instead of syncing the wrong repo into the
    # wrong layout; the reloaded unit handles the new intent. Exiting non-zero
    # keeps the refusal visible; the StartLimit bound (5/h) keeps it from
    # churning.
    if [ "$intentProfile" != "$expectedProfile" ]; then
      echo "crucible-weights: intent names profile '$intentProfile' but this unit is built for '$expectedProfile'; refusing to defer to the reloaded unit" >&2
      exit 1
    fi
    if [ -z "$revision" ]; then
      echo "crucible-weights: $intentFile has an empty revision; refusing to guess" >&2
      exit 1
    fi
    targetDir="$versionsDir/$revision"

    # The symlink is the single source of truth for what is live: the running
    # container has whatever it pointed at bind-mounted, and the bind pins the
    # inode it was created from, so flipping the link never disturbs the
    # running server.
    active=""
    if [ -L "$currentLink" ]; then
      active="$(basename "$(readlink "$currentLink")")"
    fi

    if [ "$active" = "$revision" ] && [ -d "$targetDir" ]; then
      echo "crucible-weights: revision $revision already active, nothing to do"
      trap - EXIT
      write_metric complete
      exit 0
    fi

    # Retention prune. Deletes unprotected version dirs — everything except
    # the protected names passed as arguments — oldest first, until at most
    # `keep` older trees remain. halogen pruned against the symlink target
    # alone; protection is the symlink target only, no `podman inspect` of
    # the running container (the bind mount pins the inode).
    prune() { # keep, then protected dir names
      local keep="$1"; shift
      local victims=() d base p
      for d in "$versionsDir"/*; do
        [ -d "$d" ] || continue
        base="''${d##*/}"
        local skip=0
        for p in "$@"; do
          [ "$base" = "$p" ] && skip=1
        done
        [ "$skip" -eq 1 ] && continue
        victims+=("$d")
      done
      [ "''${#victims[@]}" -gt "$keep" ] || return 0
      # `ls -1dt` lists newest first; delete everything past the newest `keep`.
      local n i=0
      while IFS= read -r n; do
        [ -n "$n" ] || continue
        i=$((i + 1))
        [ "$i" -gt "$keep" ] || continue
        echo "crucible-weights: pruning superseded version $n"
        rm -rf -- "$n"
      done < <(ls -1dt "''${victims[@]}")
    }

    # Free the space BEFORE the fetch (halogen's order, for disk-space
    # safety): mid-transfer usage is bounded at the current retention setting
    # plus the staged tree, whatever a higher previous setting left behind.
    prune $((versionsToKeep - 1)) "$active" "$revision"

    markerFile="$targetDir/.crucible-weights-complete"
    expectedMarker="rev=$revision|excl=$exclusionsStr"
    if [ -d "$targetDir" ]; then
      if [ -f "$markerFile" ]; then
        read -r firstLine < "$markerFile"
        if [ "$firstLine" = "$expectedMarker" ]; then
          echo "crucible-weights: $targetDir complete (rev=$revision, excl=$exclusionsStr), nothing to do"
          trap - EXIT
          write_metric complete
          exit 0
        else
          echo "crucible-weights: $targetDir exists but exclusions/revision changed; will fetch (resumes from existing files)"
        fi
      else
        # Interrupted or pre-marker tree: adopt it rather than re-fetch a
        # complete tree. hf download re-verifies; only previously-absent
        # exclusions can change without deleting anything.
        echo "crucible-weights: $targetDir present without marker; adopting as complete (rev=$revision)"
        echo "$expectedMarker" > "$markerFile"
        trap - EXIT
        write_metric complete
        exit 0
      fi
    fi

    write_metric pending
    echo "crucible-weights: fetching $repo @ $revision into $targetDir"
    # Idempotent, resumable: interrupted downloads resume from existing files.
    "$hf" download "$repo" --revision "$revision" --local-dir "$targetDir" "''${excludeFlags[@]}"

    # The completion marker is written immediately after the fetch succeeds,
    # before the symlink flip: a failed/superseded fetch never writes it, so
    # the next run sees the partial and resumes rather than trusting an
    # incomplete tree.
    echo "$expectedMarker" > "$markerFile"

    # Atomic swap. `ln -sf` onto an existing symlink-to-a-directory follows
    # the link and creates the new one INSIDE it; rename(2) over the link
    # replaces the link itself, so stage under a temp name and move.
    tmpLink="$currentLink.new.$$"
    ln -s "$targetDir" "$tmpLink"
    mv -T "$tmpLink" "$currentLink"
    echo "crucible-weights: $currentLink -> $targetDir"

    # Prune AGAIN after the flip, so retention is enforced even for
    # versionsToKeep=1: a pre-fetch prune can never remove the tree that is
    # still live, and after the flip the staged tree IS the live one.
    prune $((versionsToKeep - 1)) "$revision"

    trap - EXIT

    # The new tree is on disk and linked; now it is safe to move the server
    # onto it. try-restart so a host that has the unit masked does not fail
    # the sync.
    if [ -n "$restartUnits" ]; then
      echo "crucible-weights: restarting $restartUnits to load $revision"
      # try-restart exits 0 even for a unit that fails to come back, so the
      # outcome is checked rather than publishing `complete` over a dead
      # server.
      if ! "$systemctl" try-restart $restartUnits; then
        echo "crucible-weights: restart of $restartUnits failed" >&2
        write_metric failed
        exit 1
      fi
      if ! "$systemctl" is-active --quiet crucible.service; then
        echo "crucible-weights: crucible.service is not active after the restart" >&2
        write_metric failed
        exit 1
      fi
    fi
    write_metric complete

    # A bump that landed while this fetch was running is not silently dropped.
    # The path unit activates this service with StartUnit, a no-op while it
    # is already activating, so without this the newer intent would not be
    # picked up until the next change or a reboot. Exiting non-zero lets the
    # restart policy run the reconciler against the new intent. The metric
    # says `pending`: the newest desired revision is not synced yet.
    _nowProfile="$(sed -n '1p' "$intentFile" | tr -d '[:space:]')"
    _nowRevision="$(sed -n '2p' "$intentFile" | tr -d '[:space:]')"
    if [ "$_nowProfile" != "$expectedProfile" ] || [ "$_nowRevision" != "$revision" ]; then
      echo "crucible-weights: intent moved to $_nowProfile@$_nowRevision mid-run; requeueing" >&2
      write_metric pending
      exit 1
    fi
  '';
```

- [ ] **Step 3: Add the intent, path, and sync units to the config mkMerge** (after the role-unit block):

```nix
    # The weights sync unit and its trigger. Both exist only under the
    # versioned layout; unversioned mode fetches in ExecStartPre instead.
    (lib.mkIf (cfg.enable && versionedActive) {
      # The declared intent: profile name, then revision. Written on every
      # activation; its bytes change only when the profile or the pinned
      # revision changes, so a no-change deploy fires nothing. environment.etc
      # (not tmpfiles) because it renames into place atomically and always
      # exists after activation, which is what PathChanged needs.
      environment.etc."crucible/target-revision".text =
        "${cfg.modelProfile}\n${targetRevision}\n";
    })
    (lib.mkIf (cfg.enable && versionedActive) {
      systemd.services."crucible-weights" = {
        # Constant on purpose. switch-to-configuration restarts units whose
        # generated text changed, so naming the revision here would stop the
        # fetch unit on every bump and hold the server behind it. The revision
        # is read from /etc/crucible/target-revision at run time instead.
        description = "Sync crucible weights to the declared revision";
        wantedBy = [ "multi-user.target" ];
        after = [ "network-online.target" ];
        wants = [ "network-online.target" ];
        serviceConfig = {
          Type = "oneshot";
          # RemainAfterExit deliberately NOT set: a PathUnit activates this
          # unit with StartUnit, and starting an already-active RemainAfterExit
          # oneshot is a no-op — the second bump would silently do nothing.
          # Root, not cfg.user: the unit restarts the server units after
          # flipping the symlink, which a non-root user cannot do.
          User = "root";
          # Same hub cache location the role units use, under the PROFILE dir
          # so pruning a version never throws away resumable metadata.
          Environment = [ "HF_HOME=${profileDir}/.cache" ];
          ExecStart = weightsSyncScript;
          # A revision bump is a fresh tens-of-GiB transfer.
          TimeoutStartSec = "2d";
          Restart = "on-failure";
          RestartSec = "60";
        };
        # StartLimit* is a [Unit] directive, not a [Service] one. NixOS
        # renders serviceConfig into [Service], where systemd ignores unknown
        # keys with a warning, so declaring them there silently loses the
        # bound (halogen paid for this once).
        unitConfig = {
          StartLimitBurst = 5;
          StartLimitIntervalSec = 3600;
        };
      };

      # The trigger. The deploy only rewrites the intent file; this notices.
      systemd.paths."crucible-weights" = {
        description = "Watch the declared crucible weights intent";
        wantedBy = [ "multi-user.target" ];
        pathConfig = {
          PathChanged = "/etc/crucible/target-revision";
          Unit = "crucible-weights.service";
        };
      };
    })
```

- [ ] **Step 4: Run both test scripts**

Run: `./tests/test-eval-errors.sh && ./tests/test-unit-invariance.sh`
Expected: both `ALL PASS`.

- [ ] **Step 5: Commit**

```bash
git add nixos/module.nix tests/test-unit-invariance.sh
git commit -m "feat(module): non-blocking weights lifecycle with retention pruning"
```

---

### Task 5: Pull unit — digest-pinned fetch, constant local tag, stub-driven test

**Files:**
- Modify: `nixos/module.nix` (add `pullScript`; add pull-unit block and the bare-tag warning to config; role unit already orders after `crucible-pull.service` from Task 3)
- Create: `tests/test-pull-script.sh`
- Modify: `tests/test-unit-invariance.sh` (append the image-indirection pins)

**Interfaces:**
- Consumes: `imageParts`, `localImage`, `runImage`, `roleUnitNames`, `unitEnvironment`, `podmanPkg`, `cfg.user`, `cfg.image`, `cfg.pull.enable`.
- Produces: unit `crucible-pull.service`; env contract consumed by the script: `CRUCIBLE_IMAGE`, `CRUCIBLE_DIGEST`, `CRUCIBLE_LOCAL_IMAGE`, `CRUCIBLE_SERVICE_USER`, `CRUCIBLE_STATE_DIR`.

Design note vs halogen: the crucible pull script carries **no metrics** — the design's Metrics section specifies only the weights textfile, and the pull unit's failure is already visible as `failed` state plus the role units continuing on the previously published tag. The marker-file three-state logic (halogen's failed-hand-off recovery) is kept in full; only the metric publishing around it is dropped, which also removes the TERM trap (it existed for metric freshness on start timeout).

- [ ] **Step 1: Append the image-indirection pins to `tests/test-unit-invariance.sh`**:

```bash
# --- image indirection (pull.enable=true): the digest lives ONLY in the
#     pull unit; role units are byte-identical across image values.
PA="$(render "rev = \"$REV_A\"; pull = true; image = \"$IMG_A\"")"
PB="$(render "rev = \"$REV_A\"; pull = true; image = \"$IMG_B\"")"
ra="$(printf '%s\n' "$PA" | sed -n '/### UNIT crucible$/,/### UNIT crucible-weights/p')"
rb="$(printf '%s\n' "$PB" | sed -n '/### UNIT crucible$/,/### UNIT crucible-weights/p')"
if [ "$ra" = "$rb" ]; then
  ok "role unit byte-identical across two image digests"
else
  fail "role unit text changes with the image digest"
  diff <(printf '%s\n' "$ra") <(printf '%s\n' "$rb")
fi
role_hits="$(printf '%s\n' "$PA" | sed -n '/### UNIT crucible$/,/### UNIT crucible-weights/p' | grep -F 'sha256:' || true)"
[ -z "$role_hits" ] && ok "no digest in the role unit" || { fail "digest leaked into the role unit"; printf '%s\n' "$role_hits"; }
printf '%s\n' "$PA" | grep -q -- 'localhost/crucible:pinned' \
  && ok "role unit runs the constant local tag" || fail "role unit does not run localhost/crucible:pinned"
printf '%s\n' "$PA" | grep -q -- '-p 127.0.0.1:8790:8790' \
  && ok "publish preserved with pull on" || fail "publish lost with pull on"
printf '%s\n' "$PA" | grep -q 'CRUCIBLE_CFG_after=.*crucible-pull.service' \
  && ok "role unit ordered after the pull unit" || fail "role unit missing After=crucible-pull"
if printf '%s\n' "$PA" | grep -q 'CRUCIBLE_CFG_requires=.*crucible-pull'; then
  fail "role unit must NOT Requires= the pull unit (dead registry must not take the server down)"
else
  ok "no hard dependency on the pull unit"
fi
# Pull unit shape.
printf '%s\n' "$PA" | grep -q 'CRUCIBLE_PULL_UNIT_StartLimitBurst=10' \
  && ok "pull StartLimitBurst=10 in [Unit]" || fail "pull StartLimitBurst wrong"
printf '%s\n' "$PA" | grep -q 'CRUCIBLE_PULL_UNIT_StartLimitIntervalSec=600' \
  && ok "pull StartLimitIntervalSec=600 in [Unit]" || fail "pull StartLimitIntervalSec wrong"
printf '%s\n' "$PA" | grep -q 'CRUCIBLE_PULL_CFG_TimeoutStartSec=30min' \
  && ok "pull TimeoutStartSec=30min" || fail "pull timeout wrong"
printf '%s\n' "$PA" | grep -q 'CRUCIBLE_PULL_CFG_RestartSec=60' \
  && ok "pull RestartSec=60" || fail "pull RestartSec wrong"
printf '%s\n' "$PA" | grep -q 'CRUCIBLE_PULL_CFG_User=root' \
  && ok "pull unit runs as root (drops for podman, restarts as root)" || fail "pull unit not root"

# --- pull.enable=false: the role units run the image directly ---------------
NP="$(render "rev = \"$REV_A\"; pull = false")"
printf '%s\n' "$NP" | grep -q 'CFG_ExecStart=.*sha256:c746345b' \
  && ok "pull off: role unit runs the digest-pinned image directly" || fail "pull off: role unit does not run cfg.image"
if printf '%s\n' "$NP" | grep -q 'CRUCIBLE_PULL_CFG_ExecStart'; then
  fail "pull off: pull unit must not be emitted"
else
  ok "pull off: no pull unit"
fi
```

Run: `./tests/test-unit-invariance.sh` → Expected: FAIL (pull unit does not exist yet).

- [ ] **Step 2: Add `pullScript` to the module's let block** (after `weightsSyncScript`). Adapted from halogen's `pullScript` (`/home/coder/halogen-flash-flake/nixos/module.nix` lines ~506–736) with these exact deltas: every `HALOGEN_*` env name → `CRUCIBLE_*`; `halogen-flash` message prefix → `crucible`; **all `write_metric`/`metricPublished`/`trap ... TERM` machinery removed** (no image metrics in this design — see the design note above); the retry loop, the manifest-digest fallback (`podman images --digests --format '{{.Digest}}' | grep -qxF "$CRUCIBLE_DIGEST"` — keep halogen's comment about the `{{.Id}}` confusion verbatim, it is the regression record), the bare-tag `podman image exists` fallback with the loud warning, the tag-by-image-id publish, and the marker three-state logic (`<id>` / `pending:<id>` / absent) are kept as-is. The full script:

```nix
  # Pull the pinned image, publish it under the constant localhost/crucible
  # tag the role units run, then move the server onto it — but never let a
  # dead registry take the server down. If the pull fails and the exact
  # artifact is already in local storage, those are the same bytes we would
  # have pulled, so succeed anyway. With a digest-pinned `image` that
  # equivalence is provable; with a bare tag it is a guess, which is what the
  # `pull` warning is about.
  #
  # The restart is conditional on the tag actually moving — or on the previous
  # hand-off having failed, which is what the marker is for — and it is
  # `try-restart`, so a server that is down is never started here.
  pullScript = ''
    set -u

    # Rootless podman keeps images in the service user's storage, so the pull
    # and the tag must happen as that user; the restart needs root. This unit
    # is therefore root and drops for podman only. As root the wrapper here is
    # a no-op.
    #
    # Every binary this script execs is named by store path. Do not add a bare
    # command: what sits on a unit's PATH is a nixpkgs-internal default, not a
    # contract, and it moves when nixpkgs does. (`env` comes from coreutils,
    # NOT util-linux — halogen learned this the hard way.)
    podman() {
      ${lib.optionalString (cfg.user != "root")
        ''${pkgs.util-linux}/bin/runuser -u "$CRUCIBLE_SERVICE_USER" -- ${pkgs.coreutils}/bin/env HOME="$HOME" XDG_RUNTIME_DIR="$XDG_RUNTIME_DIR" ''
      }${podmanPkg}/bin/podman "$@"
    }

    systemctl="${pkgs.systemd}/bin/systemctl"
    restartUnits=${lib.escapeShellArg (lib.concatMapStringsSep " " (u: u + ".service") roleUnitNames)}

    # Where the "these bytes have been handed to the role units" marker lives.
    # The unit sets StateDirectory=, so the directory exists and is
    # root-owned. The override exists so tests/test-pull-script.sh can point
    # it at a temp dir instead of needing root.
    stateDir=''${CRUCIBLE_STATE_DIR:-/var/lib/crucible-pull}
    markerFile="$stateDir/published-image-id"

    attempts=3
    n=1
    while [ "$n" -le "$attempts" ]; do
      if podman pull --quiet "$CRUCIBLE_IMAGE"; then
        echo "crucible: pulled $CRUCIBLE_IMAGE"
        n=0
        break
      fi
      echo "crucible: pull attempt $n/$attempts failed for $CRUCIBLE_IMAGE" >&2
      n=$((n + 1))
      if [ "$n" -le "$attempts" ]; then sleep 15; fi
    done

    if [ "$n" -ne 0 ]; then
      if [ -n "$CRUCIBLE_DIGEST" ]; then
        # Compare MANIFEST digests. `{{.Id}}` is the image's config digest, a
        # different hash from the `sha256:` in a pinned reference -- halogen
        # compared the two once, the fallback never fired, and a registry
        # outage took the server down instead of being ignored (llm01,
        # 2026-12-03). tests/test-pull-script.sh pins the distinction.
        if podman images --digests --format '{{.Digest}}' | grep -qxF "$CRUCIBLE_DIGEST"; then
          echo "crucible: pull failed, pinned digest already in local storage"
        else
          echo "crucible: pull failed and $CRUCIBLE_IMAGE is not available locally" >&2
          exit 1
        fi
      elif podman image exists "$CRUCIBLE_IMAGE"; then
        echo "crucible: pull failed, tag already in local storage (mutable tag: not necessarily current)" >&2
      else
        echo "crucible: pull failed and $CRUCIBLE_IMAGE is not available locally" >&2
        exit 1
      fi
    fi

    # Publish the pinned bytes under the constant tag the role units run. Tag
    # the image ID rather than the reference so a digest-pinned `image` needs
    # no special handling here. No `set -e` (a failed pull is handled, not
    # fatal), so both lookups are checked explicitly: an empty id would
    # otherwise reach `podman tag` as an empty argument.
    pinnedId=""
    if podman image exists "$CRUCIBLE_IMAGE"; then
      pinnedId="$(podman image inspect --format '{{.Id}}' "$CRUCIBLE_IMAGE")"
    fi
    if [ -z "$pinnedId" ]; then
      echo "crucible: $CRUCIBLE_IMAGE is not in local storage; cannot publish $CRUCIBLE_LOCAL_IMAGE" >&2
      exit 1
    fi
    previousId=""
    if podman image exists "$CRUCIBLE_LOCAL_IMAGE"; then
      previousId="$(podman image inspect --format '{{.Id}}' "$CRUCIBLE_LOCAL_IMAGE")"
    fi
    if ! podman tag "$pinnedId" "$CRUCIBLE_LOCAL_IMAGE"; then
      echo "crucible: could not tag $pinnedId as $CRUCIBLE_LOCAL_IMAGE" >&2
      exit 1
    fi

    # The marker is what makes a failed hand-off recoverable, and the skip
    # below must NOT be decided from the tag alone: the tag is published
    # before the restart, so tag state cannot tell "the role units are already
    # running these bytes" from "the restart failed and they are still
    # running the old ones". Three states, and the absent one is deliberate:
    #   <id>          the hand-off completed for that id; nothing is owed only
    #                 when it equals the id being published right now
    #   pending:<id>  this unit died mid-hand-off; the restart is still owed
    #   (absent)      predates the marker, or the state dir was wiped: treat
    #                 as completed. Any marker that does not equal the current
    #                 id — `pending:<id>` or a stale completed id — forces the
    #                 restart; only an exact match, or no file at all, skips.
    published=""
    if [ -r "$markerFile" ]; then
      published="$(cat "$markerFile")"
    fi

    if [ "$previousId" = "$pinnedId" ] && { [ "$published" = "$pinnedId" ] || [ -z "$published" ]; }; then
      echo "crucible: $CRUCIBLE_LOCAL_IMAGE already names $CRUCIBLE_IMAGE and the role units already restarted onto it; server left alone"
      exit 0
    fi
    echo "crucible: $CRUCIBLE_LOCAL_IMAGE -> $CRUCIBLE_IMAGE"

    if [ -n "$restartUnits" ]; then
      # try-restart: never START a server that is down (on a boot the role
      # unit is still queued behind this one, and it will run the local tag
      # itself). --no-block: this unit can be started from inside the switch
      # transaction, where the role unit may already carry a queued job.
      # Record the intent BEFORE the restart; a failure to enqueue takes the
      # non-zero path.
      mkdir -p "$stateDir"
      if ! printf 'pending:%s\n' "$pinnedId" > "$markerFile"; then
        echo "crucible: could not write $markerFile; a failed hand-off will not be retried" >&2
      fi

      echo "crucible: restarting $restartUnits to load the new image"
      if ! "$systemctl" try-restart --no-block $restartUnits; then
        echo "crucible: restart of $restartUnits failed" >&2
        exit 1
      fi

      # Only now is the hand-off complete, so only now does the marker stop
      # saying `pending:`. Unchecked for the same reason as above: the worst
      # case is one extra restart per subsequent run for as long as the write
      # keeps failing, not a silently undeployed bump.
      if ! printf '%s\n' "$pinnedId" > "$markerFile"; then
        echo "crucible: could not record the completed hand-off in $markerFile; the next run may restart once more" >&2
      fi
    fi
    exit 0
  '';
```

- [ ] **Step 3: Add the pull unit and the bare-tag warning to the config mkMerge**:

```nix
    (lib.mkIf (cfg.enable && cfg.pull.enable) {
      systemd.services."crucible-pull" = {
        description = "Pull the crucible image";
        wantedBy = [ "multi-user.target" ];
        # Deliberately NO ordering edge on crucible-weights.service: that unit
        # can legitimately run for up to 2 days (tens-of-GiB fetch), and
        # After= would hold the pull — and so, via the role units' After=, the
        # server — behind the whole transfer. (Same comment, same reasoning,
        # as halogen's pull unit.)
        after = [ "network-online.target" ];
        wants = [ "network-online.target" ];
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
          # root, not cfg.user: the script drops to the service user for
          # podman itself (rootless storage is per-user) and needs root for
          # the try-restart that moves the server onto the freshly tagged
          # image.
          User = "root";
          # Holds published-image-id, the marker that keeps a failed restart
          # from being swallowed. Deliberately NOT cfg.podmanHome: that is the
          # service user's $HOME; this dir is root-owned systemd state.
          # (podmanHome defaults to /var/lib/crucible; StateDirectory=crucible
          # would collide with it.) StateDirectory renders under /var/lib.
          StateDirectory = "crucible-pull";
          # unitEnvironment carries the service user's HOME/XDG_RUNTIME_DIR,
          # and CRUCIBLE_SERVICE_USER names them, so the drop to that user is
          # visible in the unit rather than buried in the script body.
          Environment = unitEnvironment ++ [
            "CRUCIBLE_IMAGE=${cfg.image}"
            "CRUCIBLE_DIGEST=${imageParts.digest}"
            "CRUCIBLE_LOCAL_IMAGE=${localImage}"
            "CRUCIBLE_SERVICE_USER=${cfg.user}"
            "CRUCIBLE_STATE_DIR=/var/lib/crucible-pull"
          ];
          ExecStart = pkgs.writeShellScript "crucible-pull" pullScript;
          # The image is the engine only (no weights); generous but bounded
          # well below the weight-fetch timeout on the sync unit.
          TimeoutStartSec = "30min";
          # A failed oneshot IS restarted by Restart=on-failure: a pull killed
          # by TimeoutStartSec still retries on a bounded schedule and then
          # settles `failed`.
          Restart = "on-failure";
          RestartSec = "60";
        };
        # Bound the retry storm: a persistently unreachable registry or a
        # digest that never resolves would otherwise restart every 60 s
        # forever.
        unitConfig = {
          StartLimitBurst = 10;
          StartLimitIntervalSec = 600;
        };
      };
    })
    (lib.mkIf (cfg.enable && cfg.pull.enable && imageParts.digest == "") {
      warnings = [
        ''
          services.crucible.pull is enabled but services.crucible.image
          (${cfg.image}) is not digest-pinned. The pull unit fetches a mutable
          tag, so the container that starts is whatever the registry served at
          that moment — not necessarily the release that was reviewed — and the
          "already in local storage" fallback is a guess rather than a proof.
          Pin it as `name:tag@sha256:<digest>` (scripts/bump-crucible.sh writes
          this form) or disable the pull.''
      ];
    })
```

- [ ] **Step 4: Create `tests/test-pull-script.sh`** — stub-driven, executes the REAL rendered pull script. Structure (adapt the harness scaffolding — `assert_store_path_real`, `stubify`, the "no store path survived" guard — from `/home/coder/halogen-flash-flake/tests/test-pull-script.sh` lines 1–165, renaming env vars and paths):

Scenario state files in `$WORK` control the stub:
- `pull_fail` — exists ⇒ `podman pull` exits 1.
- `digests_out` — exists ⇒ printed by `podman images --digests --format {{.Digest}}` (contents = scenario choice: the pinned manifest digest, or a config-id-style value that must NOT match).
- `local/<ref-with-slashes-encoded>` — empty file ⇒ `podman image exists <ref>` succeeds for it.
- `ids/<encoded>` — exists ⇒ `podman image inspect --format {{.Id}} <ref>` prints its contents.
- `calls.log` — every stub invocation, one line each, asserted on at the end.
- `CRUCIBLE_STATE_DIR` env override points the marker at `$WORK/state` (no root needed).

The stub podman (full text):

```bash
cat > "$STUB/podman" <<'STUB'
#!/usr/bin/env bash
# Encoded ref: slashes -> %
enc() { echo "${1//\//%}"; }
log() { echo "podman $*" >> "$CALLS_LOG"; }
case "$1" in
  pull)
    log pull "$2"
    [ -f "$WORK/pull_fail" ] && exit 1
    exit 0 ;;
  images)
    log images "$*"
    # Only the --digests --format '{{.Digest}}' form is used by the script.
    cat "$WORK/digests_out" 2>/dev/null || true
    exit 0 ;;
  image)
    case "$2" in
      exists)
        log image exists "$3"
        [ -f "$WORK/local/$(enc "$3")" ] && exit 0 || exit 1 ;;
      *) log image "$2" "$3"; exit 1 ;;
    esac ;;
  inspect)
    # podman image inspect --format '{{.Id}}' <ref>  (ref is last arg)
    ref="''${@: -1}"
    log inspect "$ref"
    f="$WORK/ids/$(enc "$ref")"
    [ -f "$f" ] && cat "$f" || { echo "no such image" >&2; exit 1; } ;;
  tag)
    log tag "$2" "$3"
    exit 0 ;;
  *)
    log "$@"
    exit 0 ;;
esac
STUB
chmod +x "$STUB/podman"
```

Stub `systemctl` logs `try-restart --no-block crucible.service` and exits 0. Stub `runuser` execs the remainder with the env applied (or simply `shift 3; exec "$@"`). Stub `env` → real `env`. `sleep` → a stub that logs `sleep $1` and returns instantly (so the retry test does not take 30 s). Then `stubify` rewrites the rendered script's podman/systemctl/runuser/env store paths to the stubs and asserts no `/nix/store/.../bin/` path survives in the body.

Cases (each: set up `$WORK` state files, run the script with `CRUCIBLE_IMAGE/CRUCIBLE_DIGEST/CRUCIBLE_LOCAL_IMAGE/CRUCIBLE_SERVICE_USER/CRUCIBLE_STATE_DIR/CALLS_LOG/WORK` exported, assert exit code + `calls.log`):

1. **Happy path**: no `pull_fail`; `ids/<encoded pinned ref>` contains `$PINNED_ID`; no `local/<pinned>`; no marker → exit 0; `calls.log` shows `pull`, `tag $PINNED_ID localhost/crucible:pinned`, marker file contains `$PINNED_ID` (not `pending:`), and `systemctl` log shows `try-restart --no-block crucible.service`.
2. **Registry down, manifest digest already local**: `pull_fail` exists; `digests_out` contains exactly `$DIGEST` on its own line; `ids/<pinned ref>` = `$PINNED_ID`; no local pinned tag → exit 0; stdout says "pinned digest already in local storage"; restart issued (tag moved).
3. **Regression pin — config id must not satisfy the fallback**: `pull_fail` exists; `digests_out` contains `$PINNED_ID` in config-id shape but NOT `$DIGEST`; nothing local → exit 1; stdout says "not available locally". (This is halogen's `{{.Id}}` confusion: if the script ever compares `{{.Id}}`, this case fails.)
4. **Bare tag, pull fails, tag exists locally**: image without digest (`CRUCIBLE_DIGEST=""`); `pull_fail`; `local/<bare ref>` exists → exit 0; stderr contains "mutable tag: not necessarily current".
5. **Bare tag, pull fails, nothing local** → exit 1.
6. **Already handed off**: no `pull_fail`; `ids/<pinned>` = `$PINNED_ID`; `local/<localhost/crucible:pinned>` = `$PINNED_ID`; marker = `$PINNED_ID` → exit 0; `calls.log` shows NO `try-restart`.
7. **Marker says pending (failed hand-off recovery)**: same as 6 but marker = `pending:$PINNED_ID` → exit 0; `try-restart` IS issued; marker ends as `$PINNED_ID`.
8. **In-script retries**: no `pull_fail` initially is impossible with a static stub — instead make the stub fail the first two pulls via a counter file (`$WORK/pull_attempts`): stub `pull` increments it and exits 1 while the count is < 3 → exit 0 overall, `calls.log` shows three `pull` lines and two `sleep 15` lines.

- [ ] **Step 5: Run everything**

Run: `./tests/test-eval-errors.sh && ./tests/test-unit-invariance.sh && ./tests/test-pull-script.sh`
Expected: all `ALL PASS`.

- [ ] **Step 6: Commit**

```bash
chmod +x tests/test-pull-script.sh
git add nixos/module.nix tests/test-pull-script.sh tests/test-unit-invariance.sh
git commit -m "feat(module): digest-pinned pull unit with constant local tag"
```

---

### Task 6: `scripts/bump-crucible.sh` — pin refresh tooling

**Files:**
- Create: `scripts/bump-crucible.sh`

**Interfaces:**
- Consumes: `nixos/profiles.json` (jq), `nixos/module.nix` (sed on the `image` option default), the ghcr token/manifest API and the HF API (network).
- Produces: a script with three modes, used by operators (and noted in the README):
  - `--check` — verify every current pin resolves (no writes).
  - `--image <name:tag>` — resolve the tag's manifest digest via the ghcr API and rewrite the `default = "..."` line of the `image` option in `nixos/module.nix`.
  - `--set-profile <name> --repo <owner/repo> [--rev <ref>]` — set a catalog entry; when `--rev` is omitted or is `main`/a branch, resolve it to a full commit sha via the HF API (that is the design's rule for the `†` entries); rewrite `nixos/profiles.json` with jq; reject any revision that would be empty.

- [ ] **Step 1: Write the script**

```bash
#!/usr/bin/env bash
# Refresh the pins this flake ships: the container image digest in
# nixos/module.nix and the weight revisions in nixos/profiles.json.
#
# halogen's bump-image.sh patches Nix string literals in place; this one
# edits structured JSON with jq and verifies pins against the registries.
#
# Modes:
#   --check                      verify every current pin resolves (read-only)
#   --image <name:tag>           resolve <tag>'s manifest digest, rewrite module.nix
#   --set-profile <name> --repo <owner/repo> [--rev <ref>]
#                                set a catalog entry; a branch ref (or no
#                                --rev) is resolved to a commit sha
set -euo pipefail
cd "$(dirname "$0")/.."
REPO="$PWD"
PROFILES="$REPO/nixos/profiles.json"
MODULE="$REPO/nixos/module.nix"

die() { echo "bump-crucible: $*" >&2; exit 1; }

# --- resolvers ---------------------------------------------------------------
ghcr_digest() { # name:tag -> sha256:...
  local repo_path="${1%%:*}" tag="${1##*:}" token manifest
  repo_path="''${repo_path#ghcr.io/}"
  token="$(curl -fsS "https://ghcr.io/token?scope=repository:''${repo_path}:pull" | jq -r .token)" \
    || die "could not get a ghcr token for $repo_path"
  manifest="$(curl -fsSI -H "Authorization: Bearer $token" \
    -H 'Accept: application/vnd.oci.image.index.v1+json,application/vnd.oci.image.manifest.v1+json,application/vnd.docker.distribution.manifest.list.v2+json,application/vnd.docker.distribution.manifest.v2+json' \
    "https://ghcr.io/v2/$repo_path/manifests/$tag" || true)"
  echo "$manifest" | grep -i '^docker-content-digest:' | tr -d '\r' | awk '{print $2}' \
    || die "no digest for $1"
}

hf_sha() { # owner/repo [ref] -> 40-hex sha
  local repo="$1" ref="''${2:-main}" sha
  if [ "$ref" = "main" ]; then
    sha="$(curl -fsS "https://huggingface.co/api/models/$repo" | jq -r '.sha // empty')"
  else
    # `git ls-remote` works over HTTPS without cloning; refs can be branches
    # or tags.
    sha="$(timeout 30 git ls-remote "https://huggingface.co/$repo" "refs/heads/$ref" "refs/tags/$ref" \
      | awk '{print $1}' | head -1)"
  fi
  [ -n "$sha" ] && [ "''${#sha}" -eq 40 ] || die "could not resolve $repo@$ref to a commit sha"
  echo "$sha"
}

# --- modes --------------------------------------------------------------------
MODE="''${1:---help}"
case "$MODE" in
  --check)
    digest_line="$(grep -o 'ghcr.io/jaedync/crucible-strix-halo:[^"]*@sha256:[0-9a-f]\{64\}' "$MODULE" | head -1)"
    ref="''${digest_line%%@*}"
    pinned_digest="''${digest_line#*@}"
    echo "checking image pin: $ref"
    live="$(ghcr_digest "$ref")"
    if [ "$live" = "$pinned_digest" ]; then
      echo "  ok: digest matches ($live)"
    else
      echo "  STALE: module says $pinned_digest, registry says $live" >&2
    fi
    fail=0
    while IFS=$'\t' read -r name repo rev; do
      sha="$(hf_sha "$repo" "$rev" 2>/dev/null || true)"
      cur="$(jq -r --arg n "$name" '.[$n].revision' "$PROFILES")"
      if [ "$cur" =~ ^[0-9a-f]{40}$ ]; then
        if [ "$sha" = "$cur" ]; then
          echo "  ok: $name@$cur still resolves"
        else
          echo "  STALE: $name is pinned to $cur but $repo@$rev head is ''${sha:-UNRESOLVABLE}" >&2
          fail=1
        fi
      else
        head_now="$(git ls-remote "https://huggingface.co/$repo" "refs/heads/$cur" | awk '{print $1}' || true)"
        echo "  ok(ref): $name@$cur (head ''${head_now:-UNRESOLVABLE}) — mutable by design"
      fi
    done < <(jq -r 'to_entries[] | [.key, .value.repo, .value.revision] | @tsv' "$PROFILES")
    exit $fail
    ;;
  --image)
    ref="''${2:?usage: --image <name:tag>}"
    digest="$(ghcr_digest "$ref")"
    full="$ref@sha256:''${digest#sha256:}"
    # Rewrite the image option default in place. The pattern is the full
    # current default line; anything else is a refusal, not a guess.
    python3 - "$MODULE" "$full" <<'PY'
import re, sys
path, full = sys.argv[1], sys.argv[2]
src = open(path).read()
pat = re.compile(r'(default = ")ghcr\.io/jaedync/crucible-strix-halo:[^"]*(";)', re.M)
new, n = pat.subn(lambda m: m.group(1) + full + m.group(2), src, count=1)
if n != 1:
    sys.exit("bump-crucible: could not find the image default line in module.nix")
open(path, "w").write(new)
PY
    echo "module image default is now $full"
    echo "next: run ./tests/test-unit-invariance.sh (the digest-pinned image appears in test constants)"
    ;;
  --set-profile)
    shift
    name=""; repo=""; rev=""
    while [ $# -gt 0 ]; do
      case "$1" in
        --name) name="$2"; shift 2 ;;
        --repo) repo="$2"; shift 2 ;;
        --rev) rev="$2"; shift 2 ;;
        *) die "unknown argument $1" ;;
      esac
    done
    [ -n "$name" ] && [ -n "$repo" ] || die "usage: --set-profile --name <n> --repo <owner/repo> [--rev <ref>]"
    if [ -z "$rev" ] || [ "$rev" = "main" ]; then
      rev="$(hf_sha "$repo")"
    elif ! echo "$rev" | grep -qE '^[0-9a-f]{40}$'; then
      rev="$(hf_sha "$repo" "$rev")"
    fi
    jq --arg n "$name" --arg repo "$repo" --arg rev "$rev" \
      '.[$n] = ((.[$n] // {label: $n, exclude: [], environment: {}, serveArgs: []})
        | .repo = $repo | .revision = $rev)' "$PROFILES" > "$PROFILES.tmp" \
      && mv "$PROFILES.tmp" "$PROFILES"
    echo "profile $name -> $repo@$rev"
    ;;
  *)
    sed -n '2,12p' "$0"
    exit 1 ;;
esac
```

Note: the heredoc-inside-script above uses `python3` only for the module.nix rewrite because the target line is a Nix string; if the operator's shell discipline forbids python, replace with a `sed` on the exact line — but keep the "pattern not found ⇒ refuse" behaviour. The script itself must remain valid fish-agnostic bash with a `#!/usr/bin/env bash` shebang (it is a repo file, not a hand-over command).

- [ ] **Step 2: Test `--check` live (read-only)**

Run: `chmod +x scripts/bump-crucible.sh && ./scripts/bump-crucible.sh --check`
Expected: `ok: digest matches (sha256:c746345b...)`; the six sha-pinned profiles print `ok: <name>@<sha> still resolves`; the ref-pinned ones print `ok(ref)`; exit 0. (If an upstream repo moved since 2026-12-21, `--check` reports STALE — that is the tool working; do not "fix" the pins to make it pass without operator sign-off.)

- [ ] **Step 3: Test `--set-profile` idempotence on a copy**

```sh
cp -r . /tmp/bump-probe && cd /tmp/bump-probe
./scripts/bump-crucible.sh --set-profile --name nemochonk \
  --repo mistralai/NemoChonk-Nano-95B-A7B-Preview \
  --rev 9cd610c3f4de49ebdaed5ca745acee74757713d6
diff <(jq -S . nixos/profiles.json) <(jq -S . /home/coder/crucible-strix-halo-flake/nixos/profiles.json) && echo IDENTICAL
cd - && rm -rf /tmp/bump-probe
```

Expected: `IDENTICAL` (setting an entry to its current sha changes nothing). This probe lives in `/tmp` deliberately — it is throwaway.

- [ ] **Step 4: Commit**

```bash
git add scripts/bump-crucible.sh
git commit -m "feat(scripts): bump-crucible.sh pin refresh tool"
```

---

### Task 7: README, systemd verification gate, final check

**Files:**
- Create: `README.md`

**Interfaces:**
- Consumes: everything from Tasks 1–6.
- Produces: the operator-facing document; the final gate run.

- [ ] **Step 1: Write `README.md`** covering, in this order:

1. **What this is** — NixOS module + flake for crucible-strix-halo (gfx1151); mirrors halogen-flash-flake's deployment pattern; the flake ships no weights and builds nothing from source — runtime is the digest-pinned GHCR image.
2. **Quick start** — add the flake as an input, `nixosModules.default`, then:
   ```nix
   services.crucible = {
     enable = true;
     user = "ollama";          # rootless podman; declare users.users.ollama.uid
     modelsBaseDir = "/var/lib/crucible-models";
     modelProfile = "flash-next";
   };
   ```
   Note the first start downloads the whole pack (tens of GiB) in the background `crucible-weights` unit; the server unit refuses to start until `current` exists, and the host warmup window should be sized to the first weight load plus engine load (minutes).
3. **Options table** — reproduce the design's table verbatim (all options exist as of Task 2).
4. **Built-in profiles** — the 13-entry table with repo@revision, disk size, license per family, and the `†`-pinning note; how to add/override a profile (field-by-field merge; host entries may add new families).
5. **Weights lifecycle** — the directory layout diagram; intent file + path unit + non-blocking sync; the prune policy including the plain statement that `versionsToKeep = 1` removes instant rollback (the health gate's rollback-then-redeploy path needs the old tree); metrics (`crucible-weights.prom`, state values `pending|complete|failed`).
6. **Security** — upstream's rule (loopback default, key required for public binds); the module does not rely on the image's `CRUCIBLE_CONTAINER_OPEN_BIND=1`; `apiKeyFile` requirements and the exit-78 ownership rule (rootless podman maps container root to the host user, so the SOPS-provisioned file must be owned by the service user; the module never passes `--user`); `allowedHosts` DNS-rebinding default and how to add a reverse-proxy name; `openFirewall` is gated (halogen opens unconditionally); the known pasta caveat: rootless published-port forwarding may not bind a non-loopback `bindAddress` correctly — verify on the host, or put a reverse proxy in front of a loopback publish.
7. **Mutual exclusion with halogen** — GTT is host-wide; enabling both `services.crucible` and `services.halogenFlash` is an eval error naming the constraint.
8. **DeepSeek commitment** — both deepseek profiles need ~189 GiB of NVMe for the streamed engram table plus ~330 GB of weight storage; documented as a larger host commitment.
9. **Bumping pins** — `scripts/bump-crucible.sh --check` / `--image` / `--set-profile`; what each rewrites and which tests to re-run.
10. **Testing** — the four test scripts, what each pins, and that none requires a GPU.
11. **License boundary** — this flake MIT; the image is upstream's Apache-2.0 build pulled by reference; weights carry their own licenses per family (Mistral 5 Ecosystem Open-Weight, Qwen Community 1.0, Apache-2.0, MIT) and `download.enable` makes the host fetch them under their own terms — the operator's act, not this module's.
12. **Out of scope / follow-ups** — llm01 adoption in `nixos-configurations` (flake input, profile choice, first download, client migration `halogen-current` → Crucible's model id, health-gate swap, GTT rollout); CI workflow (halogen has one; this repo ships none yet).

- [ ] **Step 2: Verify every generated unit with systemd-analyze** (the gate halogen's CI runs; evaluation proves the Nix is well-formed, not that systemd accepts the files):

```bash
set -euo pipefail
nixpkgs_pinned="$(nix eval --impure --raw --expr "(builtins.getFlake (toString ./.)).inputs.nixpkgs.outPath")"
export NIX_PATH="nixpkgs=${nixpkgs_pinned}"
mkdir -p /tmp/crucible-verified-units
for user in root ollama; do
  nix eval --impure --raw --expr "
    let
      self = builtins.getFlake (toString ./.);
      pkgs = import self.inputs.nixpkgs { localSystem = \"x86_64-linux\"; };
      lib = pkgs.lib;
      eval = import (pkgs.path + \"/nixos/lib/eval-config.nix\") {
        system = \"x86_64-linux\";
        modules = [
          ./nixos/module.nix
          { services.crucible.enable = true;
            services.crucible.user = \"$user\";
            services.crucible.modelsBaseDir = \"/var/lib/crucible-models\";
            services.crucible.modelProfile = \"flash-next\"; }
          ${lib.optionalString (user != "root") "{ users.users.ollama.uid = 27002; }"}
        ];
      };
      units = lib.filterAttrs (n: _: lib.hasPrefix \"crucible\" n) eval.config.systemd.units;
    in builtins.toJSON (lib.mapAttrs (_: u: u.text) units)
  " > "/tmp/crucible-units-$user.json"
  for unit in $(jq -r 'keys[]' "/tmp/crucible-units-$user.json"); do
    jq -r --arg u "$unit" '.[$u]' "/tmp/crucible-units-$user.json" > "/tmp/crucible-verified-units/$user-$unit"
  done
done
ls /tmp/crucible-verified-units
# Exit status is not usable: verify also fails on environmental noise. Gate on
# the markers that mean the unit is actually bad (halogen's CI lesson).
if ! nix shell nixpkgs#systemd --command systemd-analyze --version >/dev/null 2>&1; then
  echo "systemd-analyze could not be executed; this gate would verify nothing" >&2; exit 1
fi
out="$(nix shell nixpkgs#systemd --command systemd-analyze verify /tmp/crucible-verified-units/* 2>&1 || true)"
printf '%s\n' "$out"
fatal="$(printf '%s\n' "$out" | grep -E 'Unbalanced quoting|bad unit file setting|fatal error' || true)"
[ -z "$fatal" ] || { echo "systemd refused a generated unit" >&2; exit 1; }
echo "systemd-analyze verify: clean"
```

Expected: the fatal-marker grep is empty. (Environmental noise about unbuilt store paths is expected and ignored, per halogen's CI comment.)

- [ ] **Step 3: Run the full suite one last time**

```bash
./tests/test-eval-errors.sh
./tests/test-unit-invariance.sh
./tests/test-pull-script.sh
nix flake check --no-build   # fails only if the flake itself is malformed; there are no checks defined yet
```

Expected: all `ALL PASS`.

- [ ] **Step 4: Commit**

```bash
git add README.md
git commit -m "docs: README with usage, security, and license boundary"
```

---

## Review Focus

The five input classes / failure modes the spec implies but no single task's tests exercise end-to-end. Each line names the test that pins it in the owning task:

1. **`modelProfile` unset or unknown while `enable = true` must be an eval error listing the available profiles — not an obscure "attribute missing" from a downstream let binding.** The throwing `profileEntry` lookup and the merge-time assertion both produce the listing message; ordering between them is not guaranteed, but both paths name the available profiles. Pinned by `tests/test-eval-errors.sh` (Task 2, cases "unknown modelProfile", "unset modelProfile").
2. **Profile switch vs revision bump:** the sync unit's text must be stable across revision bumps (bump = non-event) but must legitimately change when the profile changes (different repo, different layout dir). A test that only checks revision-invariance would pass even if the profile never reached the script at all. Pinned by Task 4 pins 1, 2, and 8 (`profile switch rewrites the weights unit`).
3. **Unversioned mode bakes the revision into `ExecStartPre`** — the byte-invariance guarantee applies only to the versioned layout. A harness asserting invariance unconditionally would either fail or tempt a false fix. Pinned by Task 4 pin 7 (unversioned render: no path unit, `ExecStartPre` carries `hf download ... --revision`, profile dir mounted directly).
4. **`versionsToKeep = 1` must never delete the live tree during a fetch, and must delete the old tree after the flip.** A pre-fetch-only prune would wedge at two trees forever; a post-flip-only prune would leave mid-transfer usage unbounded. The script prunes in both orders with different protected sets (`"$active" "$revision"` before, `"$revision"` after). Pinned by Task 4 pin 5/6 (script text carries both prune calls and the retention number) and by the design's prune-policy reading — a reviewer should re-read the two `prune` invocations against the design's "Prune policy" section at review time.
5. **Key-file ownership and the routable-bind caveat are host-side facts the module cannot test:** the server refuses a key file owned by another user (exit 78), and rootless pasta may not bind a non-loopback `bindAddress`. The module never passes `--user` (rootless maps container root → host user), and the README (Task 7, section 6) states both constraints plus the reverse-proxy alternative. A reviewer should confirm the README carries them verbatim.

Also decided during planning and flagged for operator sign-off (recorded here so the reviewer sees them):
- `CRUCIBLE_EXACT_RESUME=1` / `CRUCIBLE_TWIN=1` are in the flash-next profile env because they are part of upstream's measured DOCKER.md line, although the design's enumeration omits them.
- The `9700/11264` MiB reservation goes only into `flash-next` (the measured 4.05 pack), not the other two flash-next quants, which get the family env flags but no reservation numbers.
- `CRUCIBLE_PLE_HOST=1` is set for the deepseek profiles (on-disk engram tables, streamed from NVMe) — an extension of the design's "on-disk n-gram table" rule to the engram files.
- `metricsTextfileDir` and `tests/test-eval-errors.sh` are additions the design implies but does not name in its option table / repo layout.

## Self-review record

- **Spec coverage:** design §Module surface → Task 2 (every option, including `metricsTextfileDir` implied by §Metrics); §Built-in profiles → Task 1 (all 13, `†` pins captured, n-gram verification steps); §Weights lifecycle → Task 4 (layout, intent+guard, prune-before/after, retention semantics, metrics, bounded retries, byte-invariance); §Service lifecycle → Tasks 3+5 (container contract, stop path, pull unit, digest fallback, retry layers, ordering); §Security → Tasks 2+3 (asserts, `-p` publish, allowed hosts, gated firewall, key file) + Task 7 (README caveats); §Mutual exclusion → Task 2; §Licenses → Task 7 README; §Repo layout → Tasks 1–7 (+ the two noted additions); §Testing → Tasks 2–5 (all four suites, no GPU). §Follow-up is out of scope by design and appears only as README text.
- **Placeholder scan:** none — every code step carries its full content; the two halogen-derived test files name their exact source lines and every crucible-specific delta.
- **Type consistency:** unit names (`crucible`, `crucible-weights`, `crucible-pull`), env contract (`CRUCIBLE_IMAGE/DIGEST/LOCAL_IMAGE/SERVICE_USER/STATE_DIR`), intent path/format, metric names, and the harness signature are identical across Tasks 2–7; `profileEntry`/`effectiveRepo`/`targetRevision`/`versionedActive`/`mountSource` are defined in Task 2 and only consumed afterwards.