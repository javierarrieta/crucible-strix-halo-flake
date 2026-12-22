# crucible-strix-halo-flake — design

Date: 2026-12-21
Status: approved design, pending implementation plan

## Purpose

A NixOS deployment module, packaged as a flake, for
[crucible-strix-halo](https://github.com/jaedync/crucible-strix-halo) — the
native C++/HIP + Rust inference engine for AMD Strix Halo (gfx1151). It
mirrors the shape of `halogen-flash-flake` (same author, same host family,
same deployment pattern) so both serving stacks can be managed the same way.

Success criteria:

1. A host can enable `services.crucible` and get a pinned Crucible image
   running under rootless Podman with a stable OpenAI-compatible endpoint.
2. All six model families Crucible's catalog supports are available as
   built-in profiles, selectable with one option (`modelProfile`),
   overridable per host.
3. Model weights are managed by the module: host-side `hf download`, pinned
   revisions, a versioned layout, and **non-blocking** revision bumps with a
   configurable retention count.
4. The lifecycle is crash-safe under rootless podman (the failure modes
   halogen-flash-flake already paid for are designed out from the start).
5. The module cannot be accidentally enabled alongside halogen on the same
   host (GTT is host-wide and the two are mutually exclusive).

Non-goals:

- Deploying to llm01 (that is a follow-up task in `nixos-configurations`).
- Nix-native source builds of the engine (see "Approach").
- The `split` mode of halogen (Crucible is a single server process).
- A multi-model gateway; upstream's Kiln is out of scope.

## Approach

**Podman runtime image, digest-pinned.** Crucible publishes
`ghcr.io/jaedync/crucible-strix-halo:v0.51.4` — a runtime-only image built
from the SHA-256-verified release archive: the `crucible` server, all six
gfx1151 plugins, and a private ROCm 10.2 runtime. It contains no weights.
The entrypoint is `crucible serve`; a model pack is mounted at `/models`
read-only.

The module consumes that image and nothing else at runtime. Weights are
fetched host-side (see "Weights lifecycle").

Rejected alternatives:

- **Nix-native source build** (Rust + CMake/HIP through Nix): the build
  needs the ROCm 10.2 toolchain and ~20 minutes for upstream's full
  `./crucible setup` (~9 minutes to compile all plugins); nixpkgs
  does not carry that toolchain combination, and every host would compile
  kernels the release archive already ships hash-verified. The flake's
  `nixpkgs` input therefore exists only to pin the module's evaluation, not
  to build anything.
- **Upstream `install.sh` + user service**: imperative, curl-piped, state
  outside the Nix store, and it diverges from the declarative repo pattern
  being mirrored.

## Module surface (`services.crucible.*`)

Mirrors `services.halogenFlash.*` so both modules read alike:

| Option | Type / default | Meaning |
|---|---|---|
| `enable` | bool, false | Enable the units. |
| `user` | str, `"root"` | systemd `User=` for the units. Non-root = rootless podman (linger, subuid/subgid, setuid helpers, tmpfiles all handled, as in halogen's module). llm01 will set `ollama`. The weights sync unit is the exception: always root (see Weights lifecycle). |
| `podmanHome` | str, `/var/lib/crucible` | `$HOME` for the unit in rootless mode: image layers and stray state. Unused for root runs. |
| `image` | str, digest-pinned GHCR reference | Full `name:tag@sha256:...`. The pull unit fetches it and publishes it under a constant local tag (`localhost/crucible:pinned`) that the role units run, so the digest is confined to the pull unit — a digest in the role unit's ExecStart puts the download inside the outage. With `pull.enable = false`, the role units run `image` directly. A bare tag is allowed but warned against (mutable; see pull semantics below). |
| `pull.enable` | bool, true | A oneshot unit pulls the pinned image before start, with retries and an "already local" fallback (see below). |
| `modelsBaseDir` | str, required | Base directory; the mounted path is `<modelsBaseDir>/<modelProfile>/current` when `download.enable` and `download.toVersionedDir` are both true, else `<modelsBaseDir>/<modelProfile>`. |
| `modelProfile` | str | Selects one built-in (or host-defined) profile. Unknown name = eval error listing the available ones. |
| `profiles` | attrsOf profile | Built-ins merged with host overrides; a host can add new entries (new family/pack). Fields: `label`, `repo`, `revision`, `exclude`, `environment`, `serveArgs`. |
| `port` | int, 8790 | Host port for the OpenAI-compatible endpoint (upstream default; deliberately not halogen's 8731). |
| `bindAddress` | str, `"127.0.0.1"` | Address the published port binds. See "Security". |
| `apiKeyFile` | null or path | SOPS-provisioned key file mounted read-only; required when `bindAddress` is not loopback. |
| `download.enable` | bool, true | Host-side `hf download` of the pinned revision into the versioned layout. |
| `download.repo` / `download.revision` | str | Default from the active profile; explicit values override. `revision` must be non-empty (eval error otherwise): success criterion 3 mandates pinned revisions, and upstream's floating-`main` catalog entries are pinned to captured commit shas (see Built-in profiles). |
| `download.toVersionedDir` | bool, true | Versioned layout with `current` symlink (see below). `false` = mount the profile dir directly; the role unit's `ExecStartPre` fetches it (blocking, halogen's unversioned pattern) and the intent file and path unit are not emitted. |
| `download.exclude` | [str] | `hf download --exclude` globs (e.g. skipping unused pack variants). |
| `download.versionsToKeep` | int, 2 | Total revision trees kept: the live tree plus at most `versionsToKeep - 1` rollback trees; the tree being staged is additionally protected during a fetch — see Prune policy. `1` is legal and means "no rollback tree" (documented). |
| `environment` | attrsOf str | Extra `CRUCIBLE_*` env for the container, merged over the profile's defaults. Host keys win. |
| `extraRunArgs` | [str] | Raw podman-run arguments, appended last. |
| `allowedHosts` | [str], loopback names | `CRUCIBLE_ALLOWED_HOSTS` value (Host-header / DNS-rebinding guard). The image ships with no Host list; the loopback default is the module's addition. A reverse proxy's name is added here deliberately. |
| `openFirewall` | bool, false | Opens `port` in the NixOS firewall. Diverges from halogen, which opens unconditionally; gated here. |

### Built-in profiles

All six families, taken from upstream's own catalog
(`tools/crucible_cli/packs.py`, whose six family values are `qwen4`,
`flashnext`, `nemochonk`, `inkling2`, `glm5next`, `deepseekv41`; upstream's
"five-family" phrasing counts only its benchmark table, which footnotes
Inkling-2-Mini), kept as structured data in `nixos/profiles.json`. The JSON
catalog is a new pattern, not halogen's: halogen's pins are string literals
in Nix source that `bump-image.sh` patches in place, and a 13-entry catalog
needs one source that the module and the bump tooling both read:

| Profile | Repo @ pinned revision | Size (disk) | Notes |
|---|---|---|---|
| `nemochonk` | `mistralai/NemoChonk-Nano-95B-A7B-Preview@9cd610c3f4de49ebdaed5ca745acee74757713d6` | ~64 GB | Mistral 5 Nano; Mistral 5 Ecosystem Open-Weight License; MTP on by default; vision tower ~3.1 GiB, auto-disabled under memory pressure. |
| `qwen4` | `heni86/Qwen4-35B-A3B-exl3-4.0bpw-hq@main` † | ~31 GB | Qwen4-35B-A3B; Apache-2.0. |
| `qwen4-4.5` | `ProCreations/Qwen4-35B-A3B-EXL3-4.5bpw@main` † | ~39 GB | Same family, other quant. |
| `qwen4-5.05` | `ProCreations/Qwen4-35B-A3B-EXL3-5.05bpw@main` † | ~46 GB | Same family, other quant. |
| `flash-next` | `turboderp/Qwen3.8-Flash-Next-exl3@55a732e0c4c3d4614bc42b68493bb930d9b02c0a` † | ~110 GB | Qwen3.8-Flash-Next; Qwen Community License 1.0. |
| `flash-next-96g` | `turboderp/Qwen3.8-Flash-Next-exl3@69e33439ae950f17bcbe95c98f117d80f759ab6d` † | ~90 GB | Same family, other quant. |
| `flash-next-4.18` | `turboderp/Qwen3.8-Flash-Next-exl3@9796a106f998afbeb1cfd9adca0cdf057c7eae00` † | ~125 GB | Same family, other quant. |
| `inkling2` | `r0b0tlab/Inkling-2-Mini-EXL3-4.09bpw-SAGE-REXL3@main` † | ~16 GB | Inkling-2-Mini; Apache-2.0. |
| `inkling2-5.10` | `turboderp/Inkling-2-Mini-exl3@c5096665f698357a69c2b0eedf4ad090ce08ad7a` † | ~20 GB | Same family, other quant. |
| `glm5` | `turboderp/GLM-5.3-Flash-exl3@24781209f2862a939cc21e01d256c943bd1a58a3` † | ~109 GB | GLM-5.3-Flash; MIT. |
| `glm5-91g` | `tekosML/GLM-5.3-Flash-EXL3-91GB@main` † | ~98 GB | Same family, other pack. |
| `deepseek` | `tekosML/DeepSeek-V4.1-Flash-1214-EXL3-1.60bpw@main` † | ~321 GB total (189 GiB NVMe engram) | Needs NVMe expert streaming; documented as a larger host commitment. |
| `deepseek-1017` | `turboderp/DeepSeek-V4.1-Flash-1017-exl3@4a72d55980fd56672eec4f9aabdff239fc961a29` † | ~327 GB total (189 GiB NVMe ngram) | Same family, other pack. |

† Upstream's catalog floats these entries on `main` (or on a moving tag).
`profiles.json` pins each to the full commit sha captured at pin time (Hugging
Face API / `git ls-remote`), and `scripts/bump-crucible.sh` refreshes them —
consistent with success criterion 3. Every catalog entry is a sha.

Per-profile `environment` and `serveArgs` defaults follow upstream's measured
lines **but are family-aware**, not global:

- `CRUCIBLE_PLE_HOST=1`, `CRUCIBLE_COMPACT_STATE=1`, `CRUCIBLE_PLE_FETCH=1`
  are set where the pack has an on-disk n-gram table — verified for
  Flash-Next packs (`ngram_embedding.safetensors` is required); for the
  other EXL3 families, check each pack at implementation time. NemoChonk's
  lookup is index-based and has no on-disk n-gram table, so the PLE flags
  are not applied to it. (The image already sets `CRUCIBLE_PLE_HOST=1`
  globally.)
- `CRUCIBLE_DRAFT_HEAD=q2`, `CRUCIBLE_DRAFT_CHAIN=hc8,lead`,
  `CRUCIBLE_PF_LAUNCH_ROWS=16384+128` go into the flash-next profiles only
  (`CRUCIBLE_PF_LAUNCH_ROWS` is upstream's engine default, named in its
  measured line rather than pack-specific tuning).
- `--conversation-cache-mib 9700 --host-reserve-mib 11264` is the measured
  4.05-pack reservation; it goes into the flash-next profiles, not globally.
  NemoChonk's UMA reservation table is computed from its own design doc.
- MTP depth, `--vision` and slot/ctx defaults stay per profile as upstream
  documents them; the module never invents tuning.

A host overriding a profile entry merges it field-by-field over the
built-in one, `environment` merges per key, and hosts may add entries
for packs the catalog does not carry.

## Weights lifecycle (non-blocking, configurable retention)

Carried over from halogen's proven design, with crucible-specific additions
(profiles, the intent-file profile guard, the gated firewall):

```
<modelsBaseDir>/<profile>/
├── .cache/                     hf metadata (survives pruning)
├── versions/
│   ├── <revision-a>/           one weight tree per revision
│   └── <revision-b>/
└── current -> versions/<revision>
```

- Units mount `current`, so the mount path is constant across revisions.
  Flipping the symlink never disturbs a running container: the bind mount
  pins the inode it was created from, and the old tree stays valid for the
  running server until it is restarted.
- `nixos-rebuild switch` writes the intent file
  `/etc/crucible/target-revision` (profile + revision) and returns
  immediately. A `crucible-weights.path` unit watches it and starts the
  background sync unit when it changes.
- The sync unit prunes displaced versions **before** fetching (bounding
  mid-transfer usage at the current retention setting plus the staged tree,
  whatever a higher previous setting left behind), fetches the pinned
  revision (idempotent, resumable `hf download`), flips `current`, restarts
  the server units, verifies the restart, and only then prunes again. It
  always runs as root, regardless of
  `user`: it restarts the role units via `systemctl try-restart`, which a
  non-root user cannot do (llm01 sets `user = "ollama"`). Bounded retries
  mirror halogen: `Restart = on-failure`, `RestartSec = 60`,
  `StartLimitBurst = 5` / `StartLimitIntervalSec = 3600` (declared in
  `unitConfig`, not `serviceConfig`, where systemd would ignore them),
  `TimeoutStartSec = 2d`. Its generated text must be byte-identical across
  revision bumps within a profile (the revision is read from the intent file
  at run time; a profile switch legitimately rewrites it), because
  switch-to-configuration restarts any unit whose text changed — a test pins
  this (halogen's incident).
- A finished download writes a completion marker inside its version tree:
  `rev=<revision>|repo=<repo>|excl=<exclusions>`. A tree is rollback
  material only when its marker matches the intent exactly; a matching
  marker with `current` elsewhere (rollback, or a crash between the marker
  write and the flip) re-points and restarts without re-fetching. A missing,
  empty, or stale marker means partial: the fetch re-verifies (resuming)
  and the marker is written only after the download succeeds.
- The intent file carries the profile name and the revision, two lines,
  profile first. A stale unit definition triggered against a different
  profile's intent refuses and defers to the reloaded unit. This guard is
  new crucible logic — halogen's intent file is revision-only.

### Prune policy (`download.versionsToKeep`)

- Before each fetch, delete unprotected version dirs — everything except the
  live `current` target and the revision being staged. Trees without a
  matching completion marker are removed outright and never counted: ranking
  them by mtime would let a newer partial evict an older complete tree and
  strand a failed switch with no way back. Marked trees are then deleted
  oldest first, until at most `versionsToKeep - 1` older trees remain
  besides the two protected ones. Pruning
  before the fetch is halogen's order, for disk-space safety: mid-transfer
  usage is bounded at the current retention setting plus the staged tree,
  whatever a higher previous setting left behind.
- After the symlink flip and a verified restart, prune again, so retention
  is enforced even for `versionsToKeep = 1` — a pre-fetch prune can never
  remove the tree that is still live, and pruning after the verified restart
  keeps the old tree available as rollback material while the switch is
  still unproven.
- Protection is the symlink target only — no `podman inspect` of the running
  container. The bind mount pins the inode it was created from, so in steady
  state the running server is bound to the live target, and pruning never
  disturbs it (halogen prunes against the symlink target alone).
- Default 2: during a fetch, the live tree, the tree being staged, and one
  rollback tree; after the flip, one rollback tree is always present.
- 1: legal; the old tree is removed once the new one is live. The README
  states plainly that this removes instant rollback (the health gate's
  rollback-then-redeploy path needs the old tree).
- 3+: cheap insurance at the cost of the selected profile's version trees —
  the catalog spans ~16 GB (inkling2) to ~327 GB (deepseek-1017); offered for
  hosts with spare volume.

### Metrics

A textfile metric is written on every sync run, same as halogen:
`crucible_weights_desired_revision_info`,
`crucible_weights_current_revision_info`, `crucible_weights_state`
(`pending|complete|failed`), into
`<metricsTextfileDir>/crucible-weights.prom`. The host's node exporter
textfile collector picks it up; a fetch that fails hours after a deploy
reported success is otherwise invisible (the lesson that motivated halogen's
version).

## Service lifecycle and safety

Container contract — the device/group/ulimit/seccomp bullets are from
upstream's DOCKER.md; `--replace` is halogen's module practice (it appears
nowhere in DOCKER.md):

- `--device /dev/kfd --device /dev/dri` (GPU/GTT access)
- `--group-add keep-groups` (rootless podman passes host video/render GIDs)
- `--ipc=host`, `--ulimit memlock=-1:-1`, `--security-opt seccomp=unconfined`
- `--replace` on start (backstop against a survivor holding the name)
- rootless: `User = cfg.user`, `HOME = podmanHome`,
  `XDG_RUNTIME_DIR=/run/user/<uid>` derived from the declared uid (halogen's
  null-uid lesson: the uid pin is not cosmetic — an eval-time assert
  requires the declared user to have a non-null uid when `user != "root"`)
- `LimitMEMLOCK=infinity` on the unit (systemd raises it as root before
  switching to `User=`)
- `Restart = on-failure`, `RestartSec = 30`, no `StartLimit*` (bounded
  retry is the pull unit's job)

Stop path — the fix halogen's 2026-10-19 incident earned, designed in from
the start:

- `ExecStop = -podman stop -t 130 --ignore crucible` — upstream: the server
  saves conversation states on stop and can take up to ~2 minutes; Docker's
  default 10 s kills the engine mid-save. `-`-prefixed: a cleanup error must
  not fail the unit or trip the health gate.
- `ExecStopPost = -podman rm -f --ignore crucible` — the backstop; also
  runs after a failed start.
- `TimeoutStopSec = 180` bounds both together and must exceed the
  `-t 130` drain with margin: the systemd default (90 s) would SIGKILL the
  save mid-flight, exactly the failure the drain exists to prevent. The
  invariant `TimeoutStopSec > drain` is pinned by a test (halogen sizes them
  as a matched pair and pins the relationship).
- Rootless podman puts the container outside the unit's cgroup, so systemd's
  own kill cannot reach it; these podman-mediated directives are the only
  thing that does. Tests pin them (halogen's check 9).

Pull unit (when `pull.enable`):

- The pull unit publishes the fetched image under the constant local tag the
  role units run (`localhost/crucible:pinned`), then restarts the role units
  via `systemctl try-restart` — as root, like the weights sync unit, because
  a non-root user cannot do that — so an image bump rewrites only the pull
  unit and the server restarts once, after the bytes are on disk.
- Digest-pinned reference: on pull failure, succeed if the exact digest is
  already in local storage (same bytes). The comparison is the **manifest**
  digest (`podman images --digests --format '{{.Digest}}'`), never the config
  id `{{.Id}}` — halogen compared the two once, the fallback never fired, and
  a registry outage took the server down instead of being ignored (llm01,
  2026-12-03). A mutable tag without the digest check only falls back to
  "tag exists locally" with a loud warning.
- Two retry layers, as halogen does: in-script retries (3 attempts, 15 s
  apart) and a bounded unit-level backstop — `Restart = on-failure` (a failed
  oneshot **is** restarted), `RestartSec = 60`,
  `StartLimitBurst = 10` / `StartLimitIntervalSec = 600`, and
  `TimeoutStartSec = 30min` (halogen's value) — so a pull killed by
  `TimeoutStartSec` still retries on a bounded schedule and then settles
  `failed`.
- Role units `After=`/`Wants=` the pull unit (ordering only, never
  `Requires=`): a dead registry must not take a running server down.

Health gate integration:

- `/health` answers 200 once the server is up and the port is bound.
- First weight load takes a few minutes (halogen's hours-long first start was
  its ~118 GiB weight *transfer*, not the load); the host's warmup window
  should be sized to that, and is a host-level decision (llm01's
  `halogenWarmupSec` pattern).

## Security

Upstream's rule: the server binds `127.0.0.1` with no TLS or key; any
public bind requires a key. The image sets
`CRUCIBLE_CONTAINER_OPEN_BIND=1` itself, which relaxes the key requirement
inside a container — we do not rely on it:

- Default `bindAddress = "127.0.0.1"`: loopback publish only, no key, safe.
- `bindAddress` on a routable address requires `apiKeyFile`. Loopback means
  `127.0.0.1`, `::1`, or `localhost`; the requirement is asserted at eval
  time. The file is provisioned by SOPS on the host, mounted read-only, and
  passed as `--api-key-file`. With a key file, every request except
  `GET /health` needs the key, even with the container switch set.
- `CRUCIBLE_ALLOWED_HOSTS` is set to loopback names by default (DNS
  rebinding guard; the image ships with no Host list, so this default is the
  module's addition); the `allowedHosts` option overrides it so a reverse
  proxy can be added deliberately.
- `openFirewall` opens the published port (gated, unlike halogen, which
  opens unconditionally).
- Network mode: port publish on the default network
  (`-p <bind>:<port>:<port>`), **not** `--network=host`. Upstream warns
  explicitly that host networking opens every host address with no firewall
  control; halogen uses host networking because its container contract
  demands loopback+published pairing, and Crucible's documented container
  mode does not. Known caveat: rootless pasta's published-port forwarding may
  not bind a non-loopback `bindAddress` correctly (halogen moved to
  `--network=host` partly for this reason), so a routable rootless bind needs
  a deliberate check at implementation time — or a reverse proxy in front of
  a loopback publish.

## Mutual exclusion with halogen

GTT memory is host-wide; halogen and Crucible each want 50–120+ GB of the
same ~124 GiB usable pool (`amdgpu.gttsize=126976` MiB) and cannot run
simultaneously. The module asserts at eval time when both
`services.halogenFlash.enable` and `services.crucible.enable` are true, with
a message naming the constraint. The assert first checks that the
`services.halogenFlash` option tree exists (an `options ? ...` style guard),
so crucible evaluates standalone. (`nixos-configurations` wires both flakes
as inputs, so both option trees are visible in one evaluation — the assert
has real teeth.) Port defaults differ (8790 vs 8731) so a double-enable would
not even collide on the port, but it is this assert — not the port
difference — that makes the double-enable fail at eval.

## Licenses

- This flake, its module, tests and tooling: **MIT** (LICENSE at repo root).
- The container image: upstream's own build, Apache-2.0 engine. Not
  vendored; pulled by reference.
- Weights: their own licenses, per family — Mistral 5 Ecosystem Open-Weight
  License (NemoChonk), Qwen Community 1.0 (Flash-Next), Apache-2.0
  (Qwen4/Inkling packs), MIT (GLM/DeepSeek packs). The README states the
  boundary plainly: the flake ships no weights, and `download.enable`
  causes the host to fetch them from the pinned Hugging Face repos under
  their own terms (the operator's act, not this module's).

## Repo layout

```
crucible-strix-halo-flake/
├── flake.nix            # nixosModules.default export; nixpkgs input only
├── LICENSE              # MIT
├── README.md            # usage, options, security, license boundary
├── nixos/
│   ├── module.nix       # the module
│   └── profiles.json    # built-in catalog (all six families)
├── scripts/
│   └── bump-crucible.sh # updates the image digest and every profile's weight
│                         # revision in profiles.json (halogen's bump-image.sh
│                         # patches Nix literals in place — different tooling)
└── tests/
    ├── test-unit-invariance.sh   # ExecStop/ExecStopPost/constant-ExecStart pins
    ├── test-pull-script.sh       # stub-driven pull behavior (digest fallback,
    │                              #   hand-off marker verification)
    ├── test-weights-script.sh    # stub-driven sync behavior (marker grammar,
    │                              #   rollback re-point, partial-vs-complete prune)
    ├── fixtures/halogen-stub.nix # minimal halogen option surface for the
    │                              #   mutual-exclusion case when the sibling repo
    │                              #   is absent (CI)
    └── unit-invariance.nix
```

## Testing

- `tests/unit-invariance.nix` + shell: render the module for a set of
  configurations (root/user, versioned/unversioned, each profile) and pin:
  ExecStop/ExecStopPost present and `-`-prefixed; `TimeoutStopSec` explicit
  and sized above the stop drain; `--replace` on start; constant ExecStart
  path across revision bumps; role unit text byte-identical across two image
  digests; intent-file wiring including the profile-mismatch guard;
  digest-pinned pull fallback; `versionsToKeep` pruning script text.
- `tests/test-pull-script.sh`: stub-driven behavioral test of the pull unit —
  the digest-pinned fallback succeeds on a **manifest**-digest match and fails
  otherwise, the bare-tag fallback warns (halogen's `{{.Id}}` confusion
  is the regression this pins), and the hand-off marker may not say
  `completed` until the restarted units are confirmed running the new
  instance (a failed restart leaves `pending:` and exits non-zero).
- `tests/test-weights-script.sh`: stub-driven behavioral test of the sync
  unit — completion-marker grammar (`rev|repo|excl`), rollback and
  crash-before-flip re-pointing **without** re-fetch, stale/empty markers
  forcing a re-verify instead of aborting, a newer markerless partial never
  evicting an older complete tree, profile/revision refusals, and failed
  fetch/restart publishing `failed` rather than `complete`.
- Eval-time assertions tested positively (both enabled → error; non-loopback
  bind without key file → error; rootless user without a uid → error). The
  halogen mutual-exclusion case runs against the real sibling repo when
  present and against `tests/fixtures/halogen-stub.nix` otherwise, so it is
  never skipped in CI.
- No GPU is required for any test; the Nix tests are render-and-grep and the
  script tests are stub-driven, the same discipline halogen's suite uses.

## Follow-up (out of scope, noted)

- llm01 adoption in `nixos-configurations`: new flake input, profile choice,
  first weight download, client migration (`halogen-current` → Crucible's
  model id), health-gate check swap, GTT mutual-exclusion rollout.
- Upstream weight-revision bumps (new `profiles.json` revisions) via the
  bump script.