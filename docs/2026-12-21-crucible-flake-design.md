# crucible-strix-halo-flake — design

Date: 2026-12-21
Status: implemented — see README.md for current operator documentation (this file is the design record)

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
| `user` | str, `"root"` | systemd `User=` for the units. Non-root = rootless podman (linger, subuid/subgid, setuid helpers, tmpfiles all handled, as in halogen's module). llm01 will set `ollama`. Rootless users must be declared validly (exactly one of `isSystemUser`/`isNormalUser`, a `uid`, and a non-empty `group`/matching group; asserted at eval time). The weights sync unit and the pull unit are the exceptions: always root (see Weights lifecycle). |
| `podmanHome` | str, `/var/lib/crucible` | `$HOME` for the unit in rootless mode: image layers and stray state. Unused for root runs. |
| `image` | str, digest-pinned GHCR reference | Full `name:tag@sha256:...`. The pull unit fetches it and publishes it under a constant local tag (`localhost/crucible:pinned`) that the role units run, so the digest is confined to the pull unit — a digest in the role unit's ExecStart puts the download inside the outage. With `pull.enable = false`, the role units run `image` directly. A bare tag is allowed, but warned against in either pull mode (mutable; with the pull on the offline fallback only means "a tag exists locally", with the pull off the role units run the mutable reference directly; see pull semantics below). |
| `pull.enable` | bool, true | A oneshot unit pulls the pinned image before start, with retries and an "already local" fallback (see below). |
| `modelsBaseDir` | str, required | Base directory; the mounted path is `<modelsBaseDir>/<modelProfile>/current` when `download.enable` and `download.toVersionedDir` are both true, else `<modelsBaseDir>/<modelProfile>`. |
| `modelProfile` | str | Selects one built-in (or host-defined) profile. Unknown name = eval error listing the available ones. |
| `profiles` | attrsOf profile | Built-ins merged with host overrides; a host can add new entries (new family/pack). Fields: `label`, `repo`, `revision`, `exclude`, `environment`, `serveArgs`. |
| `port` | int, 8790 | Host port for the OpenAI-compatible endpoint (upstream default; deliberately not halogen's 8731). |
| `bindAddress` | str, `"127.0.0.1"` | Address the published port binds. See "Security". |
| `apiKeyFile` | null or str | SOPS-provisioned key file mounted read-only; required when `bindAddress` is not loopback. A runtime path string (quoted), never a Nix path literal — the latter would copy the key into the world-readable store; absolute path other than `/` asserted at eval time. |
| `download.enable` | bool, true | Host-side `hf download` of the pinned revision into the versioned layout. |
| `download.repo` / `download.revision` | str | Default from the active profile; explicit values override. `revision` must be non-empty and a safe single path component matching `[A-Za-z0-9][A-Za-z0-9._-]*` when set (full commit sha or simple tag; no `/`, no leading `.`, no whitespace; eval error otherwise): success criterion 3 mandates pinned revisions, revisions name directories under `versions/`, and upstream's floating-`main` catalog entries are pinned to captured commit shas (see Built-in profiles). `scripts/bump-crucible.sh` resolves refs to shas. |
| `download.toVersionedDir` | bool, true | Versioned layout with `current` symlink (see below). `false` = mount the profile dir directly; the role unit's `ExecStartPre` fetches it (blocking, halogen's unversioned pattern) and the intent file and path unit are not emitted. |
| `download.exclude` | [str] | `hf download --exclude` globs (e.g. skipping unused pack variants). |
| `download.versionsToKeep` | int, 2 | Steady-state retention after a successful flip and verified restart: the live tree plus at most `versionsToKeep - 1` older marked rollback trees (`versionsToKeep` total). Before a flip, the live tree, staged tree, and last verified-restart tree are protected in addition to up to `versionsToKeep - 1` older marked candidates, so the transient worst case is `versionsToKeep + 2` during reshuffles or failed-restart paths — see Prune policy. `1` is legal and means "no rollback tree" (documented). |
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
| `qwen4` | `heni86/Qwen4-35B-A3B-exl3-4.0bpw-hq@dcb026fade48763e2fa70eb56e6fb477589dee81` † | ~31 GB | Qwen4-35B-A3B; Apache-2.0. |
| `qwen4-4.5` | `ProCreations/Qwen4-35B-A3B-EXL3-4.5bpw@c563230fb973fe105520c9b9fcbef5a521e36611` † | ~39 GB | Same family, other quant. |
| `qwen4-5.05` | `ProCreations/Qwen4-35B-A3B-EXL3-5.05bpw@713a5ea2d242bcf4aa33e612f6c4de72129c4ab2` † | ~46 GB | Same family, other quant. |
| `flash-next` | `turboderp/Qwen3.8-Flash-Next-exl3@55a732e0c4c3d4614bc42b68493bb930d9b02c0a` † | ~110 GB | Qwen3.8-Flash-Next; Qwen Community License 1.0. |
| `flash-next-96g` | `turboderp/Qwen3.8-Flash-Next-exl3@69e33439ae950f17bcbe95c98f117d80f759ab6d` † | ~90 GB | Same family, other quant. |
| `flash-next-4.18` | `turboderp/Qwen3.8-Flash-Next-exl3@9796a106f998afbeb1cfd9adca0cdf057c7eae00` † | ~125 GB | Same family, other quant. |
| `inkling2` | `r0b0tlab/Inkling-2-Mini-EXL3-4.09bpw-SAGE-REXL3@53d55f05b1cb6988e24f55326eae47a2928703f8` † | ~16 GB | Inkling-2-Mini; Apache-2.0. |
| `inkling2-5.10` | `turboderp/Inkling-2-Mini-exl3@c5096665f698357a69c2b0eedf4ad090ce08ad7a` † | ~20 GB | Same family, other quant. |
| `glm5` | `turboderp/GLM-5.3-Flash-exl3@24781209f2862a939cc21e01d256c943bd1a58a3` † | ~109 GB | GLM-5.3-Flash; MIT. |
| `glm5-91g` | `tekosML/GLM-5.3-Flash-EXL3-91GB@fccd22498300804272b6eb7df8e3d4b0b4d4ee67` † | ~98 GB | Same family, other pack. |
| `deepseek` | `tekosML/DeepSeek-V4.1-Flash-1214-EXL3-1.60bpw@4c50e518102133f3b071141087be2ba2f303ed09` † | ~321 GB total (189 GiB NVMe engram) | Needs NVMe expert streaming; documented as a larger host commitment. |
| `deepseek-1017` | `turboderp/DeepSeek-V4.1-Flash-1017-exl3@4a72d55980fd56672eec4f9aabdff239fc961a29` † | ~327 GB total (189 GiB NVMe ngram) | Same family, other pack. |

† Upstream's catalog floats these entries on `main` (or on a moving tag).
`profiles.json` pins each to the full commit sha captured at pin time (Hugging
Face API / `git ls-remote`), and `scripts/bump-crucible.sh --set-profile`
refreshes one entry at a time (while `--check` verifies the pins, reporting a
mutable branch/tag ref `UNVERIFIED` like a bare mutable image tag) — consistent
with success criterion 3. Every catalog entry is a sha.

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
  4.05-pack reservation; it goes into `flash-next` alone, not globally
  (`flash-next-96g` and `flash-next-4.18` ship empty `serveArgs`).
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
  immediately. A `crucible-weights.path` unit watches the `/etc/crucible`
  directory (not the symlink: every activation re-points it, and an inotify
  watch on a symlink lands on an abandoned inode) and starts the background
  sync unit when it changes; a hourly `crucible-weights.timer` backstops the
  watch so a missed event converges within the hour instead of stalling.
- Revisions are single safe path components (full commit shas or simple
  tags matching `[A-Za-z0-9][A-Za-z0-9._-]*`; no `/`, no leading `.`, no
  whitespace): an eval-time assertion checks the effective target revision
  (profile revision or `download.revision`) and the sync script repeats the
  check on the intent file before touching a target directory. Ref names
  like `feature/x` are refused; `scripts/bump-crucible.sh` resolves refs to
  commit shas.
- The sync unit prunes displaced versions **before** fetching (bounding
  mid-transfer usage at the current retention setting plus the staged tree
  and the last verified-restart tree, whatever a higher previous setting left
  behind — at worst `versionsToKeep + 2` marked trees pre-flip), fetches the
  pinned revision (idempotent, resumable `hf download`), flips `current`,
  restarts the active server units via `systemctl try-restart` (inactive or
  masked units are left for their next start), verifies the active ones came
  back, and only then prunes again. It always runs as root, regardless of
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
- A verified restart writes a restart-completion marker beside the version
  trees: `<profile>/.crucible-restart-ok` naming the revision whose post-flip
  restart succeeded. The no-op exit requires all three: `current` is the
  intent, that tree's completion marker matches, and the restart marker names
  that revision. A failed restart leaves no matching marker, so the next run
  retries the flip/restart/prune instead of skipping; a non-no-op run that
  gets past the intent guards and targets the same revision as the marker
  removes it first, so a stale marker from an earlier verified restart cannot
  authorize a later no-op, while a marker for a different revision is kept
  until success so the pre-flip prune protects the last verified-restart
  tree.
- The intent file carries the profile name and the revision, two lines,
  profile first. A stale unit definition triggered against a different
  profile's intent refuses and defers to the reloaded unit. This guard is
  new crucible logic — halogen's intent file is revision-only.

### Prune policy (`download.versionsToKeep`)

- Before each fetch, delete unprotected version dirs — everything except the
  live `current` target, the revision being staged, and the last
  verified-restart tree (the revision in `.crucible-restart-ok`). Trees
  without a matching completion marker — unmarked or stale-marked — are
  removed outright and never counted: ranking them by mtime would let a newer
  partial evict an older complete tree and strand a failed switch with no way
  back. Marked trees are then deleted oldest first, until at most
  `versionsToKeep - 1` older trees remain besides the protected ones. Pruning
  before the fetch is halogen's order, for disk-space safety: mid-transfer
  usage is bounded at the current retention setting plus the staged tree and
  the last verified-restart tree, whatever a higher previous setting left
  behind. The live tree, staged tree, and last verified-restart tree can be
  three distinct protected names, so the pre-flip worst case is
  `versionsToKeep + 2` marked trees (three protected plus up to
  `versionsToKeep - 1` older marked candidates) during a reshuffle or on
  failed-restart paths. After a successful flip and verified restart, the
  post-flip prune keeps `versionsToKeep` total: the live tree plus at most
  `versionsToKeep - 1` older marked rollback trees.
- The pre-flip prune is skipped on the restart-retry path (`current` already
  is the complete intent and only the restart marker is missing): the server
  is still running on an older complete tree, so pruning before the retry
  could delete the rollback material it is bound to. The post-flip prune
  enforces retention once the retry's restart is verified.
- After the symlink flip and a verified restart, prune again, so retention
  is enforced even for `versionsToKeep = 1` — a pre-flip prune can never
  remove the tree that is still live, and pruning after the verified restart
  keeps the old tree available as rollback material while the switch is
  still unproven.
- Protection is the live symlink target plus, pre-flip only, the staged
  revision and the last verified-restart tree — no `podman inspect` of the
  running container. The bind mount pins the inode it was created from, so
  in steady state the running server is bound to the live target, and
  pruning never disturbs it.
- Default 2: after a verified flip, the live tree plus one older marked
  rollback tree. During a fetch up to four marked trees can exist
  transiently — live, staged, last verified-restart tree if distinct, plus
  one older marked candidate (`versionsToKeep + 2`).
- 1: legal; the old tree is removed once the new one is live. The README
  states plainly that this removes instant rollback (the health gate's
  rollback-then-redeploy path needs the old tree).
- 3+: cheap insurance at the cost of the selected profile's version trees —
  the catalog spans ~16 GB (inkling2) to ~327 GB (deepseek-1017); offered for
  hosts with spare volume.

### Metrics

Metrics exist only in the versioned layout (`download.enable` and
`download.toVersionedDir` both true): the weights sync unit is what writes
them. In unversioned or download-off mode `metricsTextfileDir` is inert and
the module emits an eval warning when it is set.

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
- `--group-add keep-groups` (rootless podman passes host video/render GIDs;
  the service user must be in the `video`/`render` groups that own
  `/dev/kfd` and `/dev/dri` — the README's rootless example declares them
  via `extraGroups`)
- `--ipc=host`, `--ulimit memlock=-1:-1`, `--security-opt seccomp=unconfined`
- `--replace` on start (backstop against a survivor holding the name)
- rootless: `User = cfg.user`, `HOME = podmanHome`,
  `XDG_RUNTIME_DIR=/run/user/<uid>` derived from the declared uid (halogen's
  null-uid lesson: the uid pin is not cosmetic — an eval-time assert
  requires a valid declared user when `user != "root"`: the user must exist,
  have a non-null uid, have exactly one of isSystemUser/isNormalUser true,
  and a non-empty group, with the complete example in the diagnostic).
  tmpfiles ownership of the profile dir depends on who writes it: in the
  VERSIONED layout the root weights unit owns the whole tree, so the dir
  stays root-owned `0755` (world-readable for the rootless runtime, never
  writable by the service account — it must not be able to replace the
  versioned sync state); only in the UNVERSIONED layout, where the role
  unit's own ExecStartPre fetch runs as the service user, does tmpfiles
  fix ownership recursively without changing modes (`Z <profileDir> - ...`).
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
  digest, listed with its image ID by
  `podman images --digests --format '{{.ID}} {{.Digest}}'`, never the config
  id `{{.Id}}` — halogen compared the two once, the fallback never fired, and
  a registry outage took the server down instead of being ignored (llm01,
  2026-12-03). On a manifest-digest match the resolved image ID is published
  under the constant local tag even when the exact reference is not in local
  storage. A mutable bare tag without the digest check only falls back to
  "tag exists locally" with a loud warning.
- Two retry layers, as halogen does: in-script retries (3 attempts, 15 s
  apart) and a bounded unit-level backstop — `Restart = on-failure` (a failed
  oneshot **is** restarted), `RestartSec = 60`,
  `StartLimitBurst = 10` / `StartLimitIntervalSec = 21h`, and
  `TimeoutStartSec = 2h`. The 2 h timeout leaves room for the 1800 s health
  wait. A 21 h window covers the worst-case span of ten slow starts (nine 2 h
  runs plus nine 60 s restart delays is 18h09m), so the burst limit cannot
  reset before the tenth start. The script's persisted hand-off state is the
  primary storm bound; systemd's start limit is only a backstop.
- The hand-off marker (`published-image-id`) records `pending:<id>` before the
  tag moves and before the restart; failure to write that pending marker is
  fatal before the tag moves or any restart ("refusing hand-off"), so a
  failed marker write cannot leave the tag moved with no pending marker for
  the next retry to skip as completed, and a failed restart can never be
  silently skipped as an absent marker. The separate `handoff-state` file
  records the pre-restart `ExecMainStartTimestamp` and distinguishes a
  baseline written before `try-restart` from a confirmed request. A retry
  resumes a confirmed hand-off instead of issuing another restart while the
  new process is loading; a crash before confirmation retries the restart.
  Completion requires a changed timestamp, `ActiveState=active`, and HTTP 200
  from `/health` with an allowed `Host` header. The pre-restart discovery inspects `ActiveState`
  and `SubState` so failed/auto-restart units are included in verification
  (an `is-active` check would return non-zero and skip exactly the failed
  hand-offs); genuinely inactive/dead boot-queued units are skipped.
- Role units `After=`/`Wants=` the pull unit (ordering only, never
  `Requires=`): a dead registry must not take a running server down.

Health gate integration:

- `/health` answers 200 once the server is up and the port is bound.
- The image pull hand-off also waits for this endpoint, not just systemd's
  `ActiveState`; a slow but progressing activation is not a reason to restart
  the engine again.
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
  time, and `bindAddress` itself is validated as a host (IPv4, hostname, or
  a well-formed bare/bracketed IPv6 literal — never a host:port pair, an
  empty string, or a malformed literal like `:::`). The file is provisioned
  by SOPS on the host, mounted read-only, and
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
├── .github/workflows/ci.yml # shell steps: six suites + verify-units gate
├── flake.nix            # nixosModules.default export; nixpkgs input only
├── flake.lock           # pinned nixpkgs input
├── LICENSE              # MIT
├── README.md            # usage, options, security, license boundary
├── docs/
│   └── 2026-12-21-crucible-flake-design.md # this design record
├── nixos/
│   ├── module.nix       # the module
│   └── profiles.json    # built-in catalog (all six families)
├── scripts/
│   ├── bump-crucible.sh # verifies pins (--check); rewrites the image default
│   │                    #   or one profile entry per invocation (--image /
│   │                    #   --set-profile)
│   └── verify-units.sh  # systemd-analyze verify gate over rendered units
└── tests/
    ├── fixtures/halogen-stub.nix # minimal halogen option surface for the
    │                             #   mutual-exclusion case when sibling absent
    ├── test-bump-script.sh       # offline bump-tool suite (stub curl/git)
    ├── test-eval-errors.sh       # eval-time assertions and exclusion case
    ├── test-profile-catalog.sh   # additive catalog semantics
    ├── test-pull-script.sh       # stub-driven pull behavior (digest fallback,
    │                             #   hand-off marker verification)
    ├── test-unit-invariance.sh   # ExecStop/ExecStart/unit-text pins
    ├── test-weights-script.sh    # stub-driven sync behavior (marker grammar,
    │                             #   rollback re-point, partial-vs-complete prune)
    └── unit-invariance.nix       # render harness for the shell suites
```

## Testing

- `tests/test-eval-errors.sh`: eval-time assertions tested positively and
  negatively (both stacks enabled → error; non-loopback bind without key file
  → error; rootless user without a declared uid or incomplete NixOS user
  declaration → error; unknown/unset `modelProfile` and empty/unsafe
  `download.revision` (slash, leading dot, `..`) → error, plus positive
  controls, the valid README-style rootless declaration verifying no failed
  `users.users.ollama` assertions, and rendered tmpfiles rules). The halogen
  mutual-exclusion case runs against the real sibling repo when present and
  against `tests/fixtures/halogen-stub.nix` otherwise, so it is never skipped
  in CI.
- `tests/test-profile-catalog.sh`: the additive catalog semantics — all 13
  built-ins evaluate by default; host-added families keep the built-ins;
  field and per-`environment` overrides preserve siblings and the other
  fields; unknown/unset `modelProfile` errors list the catalog plus host
  additions.
- `tests/test-unit-invariance.sh`: renders the module for root/user,
  versioned/unversioned and profile configurations, pinning ExecStop/
  ExecStopPost presence and `-`-prefix, `TimeoutStopSec` above the stop
  drain, `--replace`, the no-`--network=host` contract, loopback publish,
  rootless `HOME`/`XDG_RUNTIME_DIR`, unit-text byte-invariance across
  revision bumps, intent-file wiring including the profile-mismatch guard,
  the sync unit's root/StartLimit shape, and the digest confined to the pull
  unit.
- `tests/test-pull-script.sh`: stub-driven behavioral test of the real pull
  script — the manifest-digest fallback resolves the image ID from
  `podman images --digests --format '{{.ID}} {{.Digest}}'` and publishes it
  under `localhost/crucible:pinned` even when the exact reference is not in
  local storage, refuses a config id, and the bare-tag fallback warns
  (halogen's `{{.Id}}` confusion is the regression this pins). It also pins
  the hand-off marker: a failed restart leaves `pending:` and exits
  non-zero, `SubState=auto-restart` is a failed hand-off, a boot with the
  role unit still queued completes without waiting, a `try-restart` command
  failure leaves `pending:` and exits 1, a `podman tag` failure after the
  pending marker stays pending and is re-attempted on retry, a pending-marker
  write failure refuses the hand-off before the tag moves or any restart (run
  twice so the second run cannot skip as already handed off), and an absent
  marker with the current local tag takes the already-handed-off skip path.
- `tests/test-weights-script.sh`: stub-driven behavioral test of the real
  sync script — completion-marker grammar (`rev|repo|excl`), rollback and
  crash-before-flip re-pointing **without** re-fetch, stale/empty markers
  forcing a re-verify instead of aborting, a newer markerless partial never
  evicting an older complete tree, profile/revision refusals, and failed
  fetch/restart publishing `failed` rather than `complete`. Later cases pin
  the restart-completion marker and prune policy: failed-restart retry is
  gated by the marker, a stale-marked tree is removed as a partial, a
  restart retry skips the pre-flip prune, a stale restart marker is
  invalidated before a re-fetch, and the pre-flip prune protects the last
  verified-restart tree. Case 19 refuses unsafe intent revisions; case 20
  models an inactive/masked role unit (zero `try-restart`, flip/marker/
  complete metric still succeed). Cases 21-24 pin the post-flip restart
  verification (a failed, auto-restarting, or never-arriving unit each fail
  the run with `failed` and no restart marker) and the pre-flip prune skip
  while the live tree is unknowable and a unit is active.
- `tests/test-bump-script.sh`: offline suite for the real bump tool against a
  temp copy with stub curl/git — `--check` digest pins (ok/stale/
  unverified), bare mutable tag resolves as `UNVERIFIED` (exit 2) while a
  missing tag is `UNRESOLVABLE` (exit 1), profile sha pins via the HF revision
  endpoint (matching ok; differing/404 exit 1), and ref pins peel annotated
  tags but report `UNVERIFIED` (exit 2) as mutable refs (missing ref exit 1,
  git failure exit 2); `--set-profile` annotated tag →
  peeled commit (never tag object), branch beats a same-named tag,
  lightweight tag → commit, explicit `--rev main` via `ls-remote` (not the
  default-branch API), omitted `--rev` via the API, empty `--rev` refused
  with exit 3 and no writes, catalog fields preserved; `--image` rewrites
  only the module image default line and rejects unknown repos.
- `scripts/verify-units.sh` + CI (`.github/workflows/ci.yml`): the gate
  renders exactly the five units for `root` and `ollama` from the locked
  nixpkgs (asserting the sorted unit-name set matches) and runs the pinned
  `systemd-analyze verify`, failing on fatal markers and on a vacuous or
  mismatched render rather than trusting verify's noise-prone exit code. CI
  runs all six suites plus the gate on every pull request and push to `main`,
  as shell steps rather than flake `checks` (the suites resolve `<nixpkgs>`
  in the shell; hermetic sandbox builds would need nested Nix).
- No GPU is required for any test; the Nix tests are render-and-grep and the
  shell suites are stub-driven, the same discipline halogen's suite uses.

## Follow-up (out of scope, noted)

- llm01 adoption in `nixos-configurations`: new flake input, profile choice,
  first weight download, client migration (`halogen-current` → Crucible's
  model id), health-gate check swap, GTT mutual-exclusion rollout.
- Upstream weight-revision bumps (new `profiles.json` revisions) via the
  bump script.