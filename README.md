# crucible-strix-halo-flake

## 1. What this is

A NixOS module, packaged as a flake, for
[crucible-strix-halo](https://github.com/jaedync/crucible-strix-halo) — the
native C++/HIP + Rust inference engine for AMD Strix Halo (gfx1151), run as a
digest-pinned Podman container under systemd.

It mirrors `halogen-flash-flake`'s deployment pattern (same author, same host
family, same shape) so both serving stacks are managed the same way. The flake
**ships no weights and builds nothing from source**: the runtime is the
digest-pinned GHCR image, and the model weights are fetched host-side. The
`nixpkgs` input exists only to pin the module's evaluation — nothing this
flake ships is built from it. The exception is the test tooling: the suites
resolve `<nixpkgs>` from this locked input and build derivations with it
(see [Testing](#10-testing)).

## 2. Quick start

Add the flake as an input and pass its module to your host's module list:

```nix
# flake.nix
inputs.crucible = {
  url = "github:javierarrieta/crucible-strix-halo-flake"; # or path:../crucible-strix-halo-flake
  inputs.nixpkgs.follows = "nixpkgs";
};

outputs = { nixpkgs, crucible, ... }: {
  nixosConfigurations.my-host = nixpkgs.lib.nixosSystem {
    system = "x86_64-linux";
    modules = [
      ./configuration.nix
      crucible.nixosModules.default
    ];
  };
};
```

Then declare the service — and, for rootless mode, a complete NixOS user and
group:

```nix
users.groups.ollama = { };

users.users.ollama = {
  isSystemUser = true;
  uid = 27002;
  group = "ollama";
  # GPU device access for the rootless runtime: /dev/kfd and the /dev/dri
  # render nodes belong to the video/render groups on NixOS, and rootless
  # podman passes the user's supplementary GIDs through (keep-groups).
  extraGroups = [ "video" "render" ];
};

services.crucible = {
  enable = true;
  user = "ollama";
  modelsBaseDir = "/var/lib/crucible-models";
  modelProfile = "flash-next";
};
```

`nixos-rebuild switch` writes the deploy intent and returns immediately. The
**first start downloads the whole pack** — tens of GiB, minutes to hours
depending on the profile — in the background `crucible-weights` unit. The
server unit (`crucible.service`) refuses to start until
`<modelsBaseDir>/<modelProfile>/current` exists, so a first boot leaves the
server down while the weights arrive; size the host's warmup window to the
first weight load plus the engine load (minutes), not to the transfer.

With a non-root `user`, the module also handles what rootless podman needs:
linger, subuid/subgid ranges, the setuid `newuidmap`/`newgidmap` wrappers,
`$HOME` (`podmanHome`) and `XDG_RUNTIME_DIR`, and ownership of the weights
directories (in the unversioned layout tmpfiles preserve existing modes
while fixing ownership; in the versioned layout the weights stay root-owned
and world-readable — the service account reads them, it does not own them).
You still supply a valid NixOS user declaration — exactly one of
`isSystemUser`/`isNormalUser`, a `uid`, and a non-empty `group` with the
group declared, as in the snippet above — plus the host supplementary
groups that own `/dev/kfd` and `/dev/dri` (`video` and `render` on NixOS,
declared via `extraGroups` as above; without them the rootless runtime
cannot see the GPU). The module asserts the user declaration at eval time
with a diagnostic showing the complete example.

## 3. Options (`services.crucible.*`)

| Option | Type / default | Meaning |
|---|---|---|
| `enable` | bool, false | Enable the units. |
| `user` | str, `"root"` | systemd `User=` for the units. Non-root = rootless podman (linger, subuid/subgid, setuid helpers, tmpfiles all handled, as in halogen's module); declare a valid user with exactly one of `isSystemUser`/`isNormalUser`, a `uid`, a non-empty `group`, and the matching group (see [Quick start](#2-quick-start)). The weights sync unit and the pull unit are the exceptions: always root, because they restart the role units via `systemctl try-restart`, which a non-root user cannot do. |
| `podmanHome` | str, `/var/lib/crucible` | `$HOME` for the units in rootless mode: image layers and stray state. Unused for root runs. Put it on a big volume. |
| `image` | str, digest-pinned GHCR reference | Full `name:tag@sha256:...`. The pull unit fetches it and publishes it under a constant local tag (`localhost/crucible:pinned`) that the role units run, so the digest is confined to the pull unit — a digest in the role unit's `ExecStart` puts the download inside the outage. With `pull.enable = false`, the role units run `image` directly. A bare tag is allowed, but warned against in either pull mode (mutable: with the pull on, the offline fallback then only means "a tag exists locally"; with the pull off, the role units run the mutable reference directly). |
| `pull.enable` | bool, true | A oneshot unit pulls the pinned image before start, with retries and an "already in local storage" fallback keyed on the **manifest** digest (never the config id). The role units are ordered after it (`After=`/`Wants=`, never `Requires=`): a dead registry must not take a running server down. |
| `modelsBaseDir` | str, required | Base directory; the mounted path is `<modelsBaseDir>/<modelProfile>/current` when `download.enable` **and** `download.toVersionedDir` are both true, else `<modelsBaseDir>/<modelProfile>`. |
| `modelProfile` | str, `""` | Selects one built-in (or host-defined) profile. Unknown **or unset** name = eval error listing the available ones. |
| `profiles` | attrsOf profile, the built-in catalog | The 13 built-ins from `nixos/profiles.json` as an **additive catalog**: a host definition merges in field-by-field over the built-in one, `environment` merges per key, and hosts may add new entries — see [Built-in profiles](#4-built-in-profiles). Fields per entry: `label`, `repo`, `revision`, `exclude`, `environment`, `serveArgs`. A profile `revision` must be one safe path component (full commit sha or simple tag; no `/`, no leading `.`, no whitespace); the eval-time assertion enforces this when that profile is the active target revision (see [Weights lifecycle](#5-weights-lifecycle)). |
| `port` | int, 8790 | Host port for the OpenAI-compatible endpoint (upstream default; deliberately not halogen's 8731). |
| `modelName` | null or str, `null` | The base model ID the OpenAI-compatible API serves (upstream's `--model-id`). `null` keeps upstream's default: the detected model name (e.g. `qwen3.8-flash-next`), the `crucible` fallback, plus the family short aliases. A non-null value must be one safe token (`[A-Za-z0-9][A-Za-z0-9._-]*`); combining it with `--model-id` in `profiles.*.serveArgs` is an eval error. |
| `bindAddress` | str, `"127.0.0.1"` | Address the published port binds. Loopback means `127.0.0.1`, `::1` (bracketed or bare), or `localhost`; IPv6 literals are bracketed in the `-p` spec automatically. See [Security](#6-security). |
| `apiKeyFile` | null or str, `null` | SOPS-provisioned key file mounted read-only and passed as `--api-key-file`; required when `bindAddress` is not loopback. A **runtime** path string — write it quoted (`apiKeyFile = "/run/crucible-api-key";`), never a Nix path literal, which would copy the key into the world-readable Nix store; an absolute path other than `/` is asserted at eval time. |
| `download.enable` | bool, true | Host-side `hf download` of the pinned revision into the versioned layout. |
| `download.repo` | null or str, `null` | Override the active profile's repo. |
| `download.revision` | null or str, `null` | Override the active profile's pinned revision. Must be non-empty and a safe single path component matching `[A-Za-z0-9][A-Za-z0-9._-]*` when set (full commit sha or simple tag; no `/` refs, no leading `.`, no whitespace; eval error otherwise): pinned revisions are the point, and revisions name directories under `versions/`. `scripts/bump-crucible.sh` resolves branch/tag refs to commit shas. Leave null to use the active profile's revision. |
| `download.toVersionedDir` | bool, true | Versioned layout with a `current` symlink, and only when `download.enable` is also true — the module owns the layout only when it is the one fetching. `false` = mount the bare profile dir directly, with no `current` symlink and no intent file or path unit; the role unit's `ExecStartPre` is then a blocking `hf download` fetch (halogen's unversioned pattern). With `download.enable = false` the same bare profile dir is mounted, nothing is fetched, and `ExecStartPre` is a guard script that refuses both a missing dir and a stale versioned layout (a `versions/`+`current` left behind by `toVersionedDir` would otherwise mount an empty `/models` instead of erroring). |
| `download.exclude` | [str], `[ ]` | `hf download --exclude` globs (e.g. skipping unused pack variants). This is the only exclusion source the fetch honours — see [Built-in profiles](#4-built-in-profiles). |
| `download.versionsToKeep` | int, 2 | Steady-state retention after a successful flip and verified restart: the live tree plus at most `versionsToKeep - 1` older marked rollback trees, so `versionsToKeep` total. Before a flip, prune protects the live tree, the staged tree, and the last verified-restart tree in addition to up to `versionsToKeep - 1` older marked candidates, so the transient worst case is `versionsToKeep + 2` marked trees during reshuffles or failed-restart paths. `1` is legal and means "no rollback tree" — which removes instant rollback. |
| `environment` | attrsOf str, `{ }` | Extra `CRUCIBLE_*` env for the container, merged over the profile's defaults. Host keys win. |
| `extraRunArgs` | [str], `[ ]` | Raw podman-run arguments, appended last (before the image reference). |
| `allowedHosts` | [str], `[ "localhost" "127.0.0.1" "[::1]" ]` | `CRUCIBLE_ALLOWED_HOSTS` value (Host-header / DNS-rebinding guard). The image ships with no Host list; the loopback default is the module's addition. A reverse proxy's name is added here deliberately. IPv6 literals appear in Host headers bracketed, hence `"[::1]"`. |
| `openFirewall` | bool, false | Opens `port` in the NixOS firewall. Diverges from halogen, which opens unconditionally; gated here. |
| `metricsTextfileDir` | str, `""` | Directory for the node exporter textfile collector. The versioned weights sync writes `crucible-weights.prom` here on every run. Empty (default) disables metrics. Metrics exist only in the versioned layout (`download.enable` and `download.toVersionedDir` both true); in unversioned or download-off mode this option is inert and the module emits an eval warning when it is set. |

## 4. Built-in profiles

All six families Crucible's catalog supports, taken from upstream's own catalog
(`tools/crucible_cli/packs.py`) and kept as structured data in
`nixos/profiles.json` — one source that both the module and the bump tooling
read. Revisions are as shipped in this repo:

| Profile | Repo @ pinned revision | Size (disk) | License (family) |
|---|---|---|---|
| `nemochonk` | `mistralai/NemoChonk-Nano-95B-A7B-Preview@9cd610c3f4de49ebdaed5ca745acee74757713d6` | ~64 GB | Mistral 5 Ecosystem Open-Weight |
| `qwen4` | `heni86/Qwen4-35B-A3B-exl3-4.0bpw-hq@dcb026fade48763e2fa70eb56e6fb477589dee81` † | ~31 GB | Apache-2.0 |
| `qwen4-4.5` | `ProCreations/Qwen4-35B-A3B-EXL3-4.5bpw@c563230fb973fe105520c9b9fcbef5a521e36611` † | ~39 GB | Apache-2.0 |
| `qwen4-5.05` | `ProCreations/Qwen4-35B-A3B-EXL3-5.05bpw@713a5ea2d242bcf4aa33e612f6c4de72129c4ab2` † | ~46 GB | Apache-2.0 |
| `flash-next` | `turboderp/Qwen3.8-Flash-Next-exl3@55a732e0c4c3d4614bc42b68493bb930d9b02c0a` † | ~110 GB | Qwen Community License 1.0 |
| `flash-next-96g` | `turboderp/Qwen3.8-Flash-Next-exl3@69e33439ae950f17bcbe95c98f117d80f759ab6d` † | ~90 GB | Qwen Community License 1.0 |
| `flash-next-4.18` | `turboderp/Qwen3.8-Flash-Next-exl3@9796a106f998afbeb1cfd9adca0cdf057c7eae00` † | ~125 GB | Qwen Community License 1.0 |
| `inkling2` | `r0b0tlab/Inkling-2-Mini-EXL3-4.09bpw-SAGE-REXL3@53d55f05b1cb6988e24f55326eae47a2928703f8` † | ~16 GB | Apache-2.0 |
| `inkling2-5.10` | `turboderp/Inkling-2-Mini-exl3@c5096665f698357a69c2b0eedf4ad090ce08ad7a` † | ~20 GB | Apache-2.0 |
| `glm5` | `turboderp/GLM-5.3-Flash-exl3@24781209f2862a939cc21e01d256c943bd1a58a3` † | ~109 GB | MIT |
| `glm5-91g` | `tekosML/GLM-5.3-Flash-EXL3-91GB@fccd22498300804272b6eb7df8e3d4b0b4d4ee67` † | ~98 GB | MIT |
| `deepseek` | `tekosML/DeepSeek-V4.1-Flash-1214-EXL3-1.60bpw@4c50e518102133f3b071141087be2ba2f303ed09` † | ~321 GB total (189 GiB NVMe engram) | MIT |
| `deepseek-1017` | `turboderp/DeepSeek-V4.1-Flash-1017-exl3@4a72d55980fd56672eec4f9aabdff239fc961a29` † | ~327 GB total (189 GiB NVMe ngram) | MIT |

† Upstream's catalog floats these entries on `main` (or on a moving tag).
This repo pins each to the full commit sha captured at pin time (Hugging Face
API / `git ls-remote`), and `scripts/bump-crucible.sh` refreshes them. Every
catalog entry is a sha; `--check` verifies each against the revision endpoint.

Per-profile `environment` and `serveArgs` defaults follow upstream's measured
lines and are **family-aware, not global**: the PLE/on-disk-n-gram flags go
only where the pack carries an on-disk table, the flash-next draft/env flags
go into all three flash-next profiles, and the reservation numbers
(`--conversation-cache-mib 9700 --host-reserve-mib 11264`) go into
`flash-next` alone — `flash-next-96g` and `flash-next-4.18` ship empty
`serveArgs` — and the module never invents tuning. Where upstream documents
no serve line for a pack, that profile ships an empty `serveArgs` rather
than a guess.

### Adding or overriding a profile

The catalog is **additive**: the built-ins are supplied at `lib.mkDefault`
priority, so host definitions merge into them rather than replacing them. A
host may add a new family or override specific fields of a built-in. Scalars
and lists (`label`, `repo`, `revision`, `exclude`, `serveArgs`) replace when
the host sets them; otherwise the built-in value is used. `environment`
merges **per key**, so setting one variable keeps its siblings:

```nix
# Add a pack the catalog does not carry. label, repo and revision are
# required; the other 13 built-ins are untouched.
services.crucible.profiles.hostpack = {
  label = "Host pack";
  repo = "owner/repo";
  revision = "0000000000000000000000000000000000000000";
};

# Override one field of a built-in; its other fields keep their values.
services.crucible.profiles.inkling2.label = "my label";

# Override one environment variable of a built-in; siblings are kept.
services.crucible.profiles."flash-next".environment.CRUCIBLE_TWIN = "0";
```

`tests/test-profile-catalog.sh` pins this semantics: the default catalog
evaluates with all 13 built-ins, a host addition keeps them all, a field
override preserves the built-in's other fields, and one env-var override
keeps its siblings.

One caveat about the per-profile `exclude` field: it is part of the entry
schema, but the fetch does **not** read it. Exclusions come from the
host-wide `download.exclude`, because a per-profile glob would silently change
what a *different* profile fetches. Set `download.exclude` for what you want
skipped.

## 5. Weights lifecycle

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
  `/etc/crucible/target-revision` — **two lines, profile name first, revision
  second** — and returns immediately. A `crucible-weights.path` unit watches
  the `/etc/crucible` **directory** and starts the background sync unit when
  it changes; a hourly `crucible-weights.timer` backstops the watch. The
  directory, not the file: `environment.etc` materialises the intent as a
  symlink that every activation re-points (unlink + rename), and an inotify
  watch on a symlink lands on an inode the next activation abandons — a
  `PathChanged` on the file would fire at most once in the system's life.
  The timer turns any missed event into an hourly delay instead of a
  permanent stall (hourly rather than faster because every trigger spends
  one of the sync unit's `StartLimitBurst=5/3600s` budget). The intent file
  carries the profile name because a stale unit definition triggered against a
  *different* profile's intent would sync the wrong repo into the wrong
  layout; the sync unit refuses to sync and defers to the reloaded unit
  instead.
- Revisions must be a single safe path component (full commit sha or simple
  tag matching `[A-Za-z0-9][A-Za-z0-9._-]*`): no `/`, no leading `.`, no
  whitespace. The eval-time assertion enforces this on the effective target
  revision (profile revision or `download.revision`), and the sync script
  repeats the check on the intent file at run time before touching anything;
  refs like `feature/x` must be resolved to a commit sha first (the bump tool
  does this).
- The sync unit (`crucible-weights.service`) prunes displaced versions
  **before** fetching (skipped on a restart retry; see
  [Prune policy](#prune-policy-downloadversionstokeep)), fetches the pinned
  revision (idempotent, resumable `hf download`), flips `current`, restarts
  the active server units via `systemctl try-restart` (inactive or masked
  units are left for their next start), verifies the active ones came back,
  and only then prunes again. It always runs as root,
  regardless of `user`, because it restarts the role units via `systemctl
  try-restart`. Its generated unit text is byte-identical across revision
  bumps within a profile — the revision is run-time state read from the
  intent file — because switch-to-configuration restarts any unit whose text
  changed. A profile switch legitimately rewrites it; a revision bump is a
  non-event.
- A finished download writes a **completion marker** inside its version tree:
  `rev=<revision>|repo=<repo>|excl=<exclusions>`. A tree counts as rollback
  material only when its marker matches the intent exactly. A matching marker
  with `current` pointing elsewhere — a rollback, or a crash between the
  marker write and the symlink flip — **re-points and restarts without
  re-fetching**; the old code called that state "complete" and exited, which
  made rollback a permanent no-op. A missing, empty, or stale marker means
  the tree is a partial: the fetch re-verifies it (resuming from existing
  files) and the marker is written only after the download succeeds.
- A verified restart writes a **restart-completion marker** beside the
  version trees: `<profile>/.crucible-restart-ok` holds the revision whose
  post-flip restart succeeded. The no-op exit requires all three: `current`
  is the intent, that tree's completion marker matches, and the restart
  marker names that revision. A failed restart leaves no marker naming the
  new revision, so the next run retries the flip/restart/prune instead of
  skipping as already complete. A run that gets past the intent guards and
  does not take the no-op exit removes a restart marker naming its target
  revision before touching anything else (under `set -e`, so a failed removal
  fails the run): a marker from an earlier successful restart of that same
  revision can never authorize a later no-op after a re-fetch with a stale
  tree marker and a failed restart. A marker naming a different revision is
  kept until the run succeeds, so the pre-flip prune protects the last
  verified-restart tree the server may still be running.

### Prune policy (`download.versionsToKeep`)

- **Before each fetch**, delete unprotected version dirs — everything except
  the live `current` target, the revision being staged, and the last
  verified-restart tree (the revision in `.crucible-restart-ok`). **Trees
  without a matching completion marker — unmarked or stale-marked — are
  removed outright and never counted**: ranking them by mtime would let a
  newer partial evict an older complete tree, stranding a failed switch with
  no way back. Marked trees are then deleted oldest first, until at most
  `versionsToKeep - 1` older trees remain besides the protected ones. Pruning
  before the fetch bounds mid-transfer usage at the current retention setting
  plus the staged tree and the last verified-restart tree, whatever a higher
  previous setting left behind. The live tree, staged tree, and last
  verified-restart tree can be three distinct protected names, so the pre-flip
  worst case is `versionsToKeep + 2` marked trees (three protected plus up to
  `versionsToKeep - 1` older marked candidates) during a reshuffle or on
  failed-restart paths. After a successful flip and verified restart, the
  post-flip prune keeps `versionsToKeep` total: the live tree plus at most
  `versionsToKeep - 1` older marked rollback trees.
- **The pre-flip prune is skipped on the restart-retry path** (when `current`
  already is the complete intent and only the restart marker is missing): the
  server is still running on an older complete tree, so pruning before the
  retry could delete the rollback material it is bound to. The post-flip
  prune enforces retention once the retry's restart is verified.
- **After the symlink flip and a verified restart**, prune again, protecting
  only the live tree. That is what enforces retention for
  `versionsToKeep = 1`, and doing it after the restart is what keeps the old
  tree available as rollback material while the switch is still unproven.
- Protection is the live symlink target plus, pre-flip only, the staged
  revision and the last verified-restart tree — no `podman inspect` of the
  running container. The bind mount pins the inode it was created from.
- Default 2: after a verified flip, the live tree plus one older marked
  rollback tree. During a fetch up to four marked trees can exist
  transiently — the live tree, the staged tree, the last verified-restart
  tree if distinct, plus one older marked candidate (`versionsToKeep + 2`).
- **`1` is legal and removes instant rollback.** The old tree is deleted once
  the new one is live, so there is no previous revision on disk to point
  `current` back at — a health gate's rollback-then-redeploy path needs that
  old tree. Use 2 or 3 if you want a way back.
- 3+ is cheap insurance at the cost of the selected profile's version trees —
  the catalog spans ~16 GB (inkling2) to ~327 GB (deepseek-1017).

### Metrics

Metrics exist only in the versioned layout (`download.enable` and
`download.toVersionedDir` both true), because the weights sync unit is what
writes them. In unversioned or download-off mode `metricsTextfileDir` is
inert and the module emits an eval warning when it is set.

With `metricsTextfileDir` set, every sync run writes
`<metricsTextfileDir>/crucible-weights.prom` for the node exporter textfile
collector:

- `crucible_weights_desired_revision_info{revision="..."}` — the intent file's revision
- `crucible_weights_current_revision_info{revision="..."}` — what `current` points at
- `crucible_weights_state{state="..."}` — one of `pending`, `complete`, `failed`

A fetch that fails hours after a deploy reported success is otherwise
invisible; the metric is what makes it visible.

### Image pull hand-off

The pull unit publishes the pinned image and requests one role-unit restart.
It then waits for a changed `ExecMainStartTimestamp`, `ActiveState=active`,
and HTTP 200 from `/health`; `ActiveState=active` alone does not mean the
engine has finished loading weights. The default health-wait budget is 1800
seconds, and `crucible-pull.service` has a 2 hour start timeout to leave room
for the pull and stop drain.

The `handoff-state` file records the pre-restart process timestamp and whether
the restart was confirmed. If a health wait times out, a later pull-unit run
resumes a confirmed hand-off instead of issuing another `try-restart`. A crash
before the restart is confirmed is retried; another restart is also made when
the unit is confirmed failed/auto-restarting. The health probe sends an allowed
`Host` header from the effective `CRUCIBLE_ALLOWED_HOSTS` list. The
`StartLimitBurst=10` / `StartLimitIntervalSec=21h` settings remain a backstop,
not the primary protection against a restart storm.

## 6. Security

Upstream's rule: the server binds `127.0.0.1` with no TLS or key; **any public
bind requires a key**. The image sets `CRUCIBLE_CONTAINER_OPEN_BIND=1` itself,
which relaxes the key requirement inside a container — **this module does not
rely on it.**

- **Loopback by default.** `bindAddress = "127.0.0.1"`: loopback publish only,
  no key, safe. Loopback means `127.0.0.1`, `::1` (bracketed or bare), or
  `localhost`; anything else is a routable bind and requires `apiKeyFile`,
  asserted at eval time.
- **The key file, and who may own it.** `apiKeyFile` is provisioned by SOPS on
  the host, mounted read-only, and passed as `--api-key-file`. It is a
  runtime path string: write it quoted (`"/run/crucible-api-key"`), because a
  Nix path literal would be copied into the Nix store with the key inside.
  With a key
  file, every request except `GET /health` needs the key, even with the
  container switch set. The server **refuses a key file owned by another user
  and exits 78**; under rootless podman the container's `root` maps to the
  host user, so the file must be owned by the service user. The module never
  passes `--user` — the container root *is* the host user, and forcing a
  different one is what breaks the ownership check.
- **Host headers / DNS rebinding.** `CRUCIBLE_ALLOWED_HOSTS` is set to loopback
  names by default (the image ships with no Host list, so this default is the
  module's addition). To front the server with a reverse proxy, add the
  proxy's name to `allowedHosts` deliberately — that option replaces the
  default list rather than extending it.
- **Firewall is gated.** `openFirewall = false` by default; it opens `port`
  only when you ask. Halogen opens unconditionally; this module diverges on
  purpose.
- **Network mode.** Port publish on the default network
  (`-p <bindAddress>:<port>:<port>`), **never `--network=host`** — upstream
  warns that host networking opens every host address with no firewall
  control, and Crucible's documented container mode does not need it.
- **Known pasta caveat.** Rootless pasta's published-port forwarding may not
  bind a non-loopback `bindAddress` correctly (halogen moved to
  `--network=host` partly for this reason). For a routable rootless bind,
  either verify on the host that the published port actually listens on the
  address you chose, or put a reverse proxy in front of a loopback publish —
  the proxy terminates the public address and talks to Crucible over
  `127.0.0.1`.

## 7. Mutual exclusion with halogen

GTT memory is host-wide: halogen and Crucible each want 50–120+ GiB of the same
~124 GiB usable pool (`amdgpu.gttsize`) and cannot run simultaneously. Enabling
both `services.crucible` and `services.halogenFlash` is an **eval error** whose
message names the constraint. The assert first checks that the
`services.halogenFlash` option tree exists, so this module evaluates standalone
when halogen is not wired in — and `nixos-configurations` wires both flakes as
inputs, so on a real host the assert has teeth. The port defaults differ (8790
vs 8731) so a double-enable would not even collide on the port, but it is this
assert, not the port difference, that makes the double-enable fail. For a
drop-in cutover, set `port = 8731` and `modelName` to the ID your halogen
clients already send; the served ID is otherwise the detected model name.

## 8. DeepSeek: a larger host commitment

Both `deepseek` and `deepseek-1017` need roughly **189 GiB of NVMe for the
streamed engram table** on top of **~118 GB (1214 pack) / ~124 GB (1017 pack)
of model weights** — about **321 GB / 327 GB of disk per profile** in total.
The engine keeps the engram/n-gram table on disk and streams it from NVMe
rather than holding it GPU-resident
(`CRUCIBLE_PLE_HOST=1` in both profiles); a table that size cannot live in VRAM
or in page cache. Plan the volume for the table *and* the weights *and* the
retention copies from `download.versionsToKeep` before selecting either
profile.

## 9. Bumping pins

`scripts/bump-crucible.sh` refreshes the pins this flake ships. Four modes;
three of them write:

```bash
scripts/bump-crucible.sh --check                                  # read-only
scripts/bump-crucible.sh --auto                                   # discovers and rewrites changed pins
scripts/bump-crucible.sh --image <name:tag>                       # rewrites nixos/module.nix
scripts/bump-crucible.sh --set-profile <name> --repo <owner/repo> [--rev <ref>]
                                                                   # rewrites nixos/profiles.json
```

- **`--check`** verifies that every pin in `nixos/module.nix` and
  `nixos/profiles.json` resolves upstream. **It writes nothing.** Exit codes:
  `0` every pin verified current, `1` a pin is stale or unresolvable (the
  registry answered definitively — including a missing bare image tag), `2`
  nothing stale but at least one pin could not be verified (including a bare
  mutable image tag that resolves, or a resolvable branch/tag profile
  revision, both reported `UNVERIFIED` rather than ok), `3` usage or tooling
  error. An unreachable upstream is never reported as stale — only a
  definitive answer marks a pin bad.
- **`--image <name:tag>`** resolves the tag's manifest digest and rewrites the
  `image` option default in `nixos/module.nix`, in place, and nothing else on
  that line. Only the crucible image repository is accepted. Re-run
  `./tests/test-eval-errors.sh` and `./tests/test-unit-invariance.sh`
  afterwards; no test pins the default digest, so they should pass unchanged.
- **`--set-profile <name> --repo <owner/repo> [--rev <ref>]`** rewrites the
  catalog entry in `nixos/profiles.json`: `repo` and `revision`, leaving the
  entry's other fields alone (a new entry is created with defaults, `label`
  defaulting to the name). An omitted `--rev` uses the repository's default
  branch via the Hugging Face API; an explicit branch or tag resolves via
  `git ls-remote` (and a full sha is checked via the revision endpoint), with
  the commit sha written. A branch name wins over a tag of the same name, and
  an unresolvable revision is refused rather than guessed. Note that the
  rewrite goes through `jq --indent 2`, which normalizes JSON layout,
  including inline arrays and objects: the first `--set-profile` write can therefore
  show formatting-only churn across `nixos/profiles.json` alongside the actual
  change. Re-run the suites — the catalog feeds the rendered units, so
  `./tests/test-unit-invariance.sh` and `./tests/test-eval-errors.sh` are the
  ones that can notice.
- **`--auto`** discovers the newest published Crucible image tag and the
  `nemochonk` Hugging Face default-branch revision, then rewrites only pins
  that moved. `.github/workflows/bump-crucible.yml` runs it daily and on manual
  dispatch, and opens a reviewable PR for image-only, weights-only, or combined
  changes. Only `nemochonk` is included; the other profiles remain manual.
  The workflow never merges, pulls, deploys, or restarts anything. It runs the
  existing Nix/shell suites and `scripts/verify-units.sh` before pushing, so a
  bot-created PR does not depend on approval-required `pull_request` automation.
  GHCR tag listing follows same-origin `Link` pagination, including manual
  targets on later pages. `scripts/bump-crucible-pr.sh` performs duplicate
  preflight, commit, push, and PR creation: an open PR skips, while a branch
  without a PR or an API failure
  is nonzero. Auto weights updates replace only the old revision value and
  preserve the catalog's formatting. Its PR body contains pin changes, review
  text, and links to the Crucible release notes and pinned NemoChonk commit;
  it never copies upstream release-note prose or author names. Mention-shaped
  handles are refused before publication.

## 10. Testing

Nine files under `tests/` — seven runnable suites, plus the halogen fixture
stub and the Nix render harness they share. **None requires a GPU**: the Nix
tests are render-and-grep and the script suites are stub-driven, the same
discipline halogen's suite uses.

| File | What it pins |
|---|---|
| `tests/test-eval-errors.sh` | The eval-time assertions, positively and negatively: unknown and unset `modelProfile` (with the available-profiles listing), non-loopback bind without `apiKeyFile`, rootless user without a declared uid or incomplete NixOS user declaration, empty and unsafe `download.revision` (`feature/x`, `..`, leading dot), `versionsToKeep = 0`, the valid README-style rootless declaration (no failed `users.users.ollama` assertions when forcing `config.assertions`) and rendered tmpfiles ownership rules, plus the positive controls, the halogen mutual exclusion (against the real sibling repo when present, else `tests/fixtures/halogen-stub.nix`, so the case runs in CI instead of skipping), the `modelsBaseDir`/rootless-`podmanHome` absolute-path assertions, the unsafe host-profile-key check, and the digest-warning matrix (an unpinned image warns with the pull on and with the pull off; a digest-pinned or uppercase-digest image never warns). |
| `tests/test-profile-catalog.sh` | The additive catalog semantics: the default catalog evaluates with all 13 built-ins; a host-added family keeps every built-in; overriding a built-in field preserves its `repo`/`exclude`/`environment`/`serveArgs`; overriding one `environment` key keeps its siblings; an unknown `modelProfile` lists the built-ins plus host additions; a host-added `modelProfile` evaluates. |
| `tests/test-unit-invariance.sh` | The generated unit text: the crash-safe stop path (`ExecStop` `-`-prefixed with the `-t 130` drain, `ExecStopPost` backstop, `TimeoutStopSec` above the drain), `--replace`, the container contract, no `--network=host`, the loopback publish, rootless `HOME`/`XDG_RUNTIME_DIR`/`User=`, byte-invariance of every unit across revision bumps, the intent file's two lines and the path unit's wiring, the sync unit's root/`[Unit]` `StartLimit*`/no-`RemainAfterExit` shape, the retention numbers baked into the script, the unversioned render's blocking `ExecStartPre` fetch, `sysdArg` escaping of exclude globs and `%` in paths, the profile switch legitimately rewriting the weights unit, the digest confined to the pull unit (pull `StartLimitIntervalSec=21h`, valid 64-hex image digests, uppercase digests normalised to lowercase), the directory-watch path unit and its hourly timer backstop, the download-off render (no weights/path/timer units; the guard script refuses a missing dir and a stale versioned layout), and the restart-verification needles (`ExecMainStartTimestamp`, `CRUCIBLE_RESTART_WAIT`, `metricDone`). |
| `tests/test-pull-script.sh` | Executes the real rendered pull script against stub `podman`/`systemctl`/`runuser`/`curl`/`date`: the happy path (including the exact `podman pull --quiet <image>` argv), the manifest-digest offline fallback succeeding on a manifest match, resolving the image id from the `<id> <digest>` listing and publishing it under the local tag even when the exact reference is not in local storage, and **refusing** a config id, the bare-tag fallback warning, all three hand-off marker states (completed, pending, and absent-marker skip), in-script retries, the privilege drop targeting the declared service user, the pending-marker write failure refusing the hand-off before the tag moves or any restart, run twice so the second run cannot skip as already handed off (case 13), a `try-restart` command failure leaving the marker `pending:` and exiting 1 (case 12), a `podman tag` failure after the pending marker leaving it `pending:` and re-attempting the tag on retry (case 14), the absent-marker + current-local-tag skip (case 15), and the hand-off verification: a restart that fails after enqueue leaves the marker `pending:` and exits 1, a unit in `SubState=auto-restart` is treated as a failed hand-off instead of waiting out the timeout, and a failed-state unit fails through failed-state detection rather than the timeout, while a boot with the role unit still queued completes without waiting, and the hand-off verification timeout (case 16): a restart issued but never confirmed active within `CRUCIBLE_HANDOFF_WAIT` exits 1 with the marker still `pending:`. The slow-activation case also verifies that a retry resumes `/health` waiting without a second role-unit restart. Additional cases pin the allowed `Host` header, recovery from a crash before `try-restart`, and wall-clock accounting for curl latency. Every absolute store path it stubs is first proved to exist and be executable. |
| `tests/test-weights-script.sh` | Executes the real rendered weights sync script against stub `hf`/`systemctl`: the first-fetch happy path (argv, marker grammar, flip, restart, metric), the no-op re-run, **rollback to an older complete tree re-points and restarts without re-fetching**, the crash-between-marker-and-flip case finishing the flip without re-fetching, stale and empty markers forcing a re-fetch instead of aborting, a **newer markerless partial never evicting an older complete tree**, profile-mismatch and empty-revision refusals, fetch and restart failures publishing `failed` (never `complete`), and a mid-run intent change requeueing with `pending` while the metric reports the new desired revision against the fetched current one (case 12). Cases 14-18 pin the restart-completion marker and prune policy: a failed-restart retry is gated by the restart marker (14), a stale-marked tree is removed as a partial (15), a restart retry skips the pre-flip prune (16), a stale restart marker is invalidated so a re-fetch plus failed restart cannot be wrongly skipped (17), and the pre-flip prune protects the last verified-restart tree (18). Case 19 refuses unsafe intent revisions (`feature/x`, `../x`, `-x`, `x y` — the whitespace case pins that the script no longer sanitises the raw intent line before the guard sees it) with no fetch or restart; case 20 models an inactive/masked role unit (zero `try-restart` calls, flip/marker/complete metric still succeed); cases 21-23 pin the post-flip restart verification (a unit that comes back failed, one stuck in `auto-restart`, and one that never confirms active within `CRUCIBLE_RESTART_WAIT` each fail the run with `failed` and no restart marker); case 24 skips the pre-flip prune while the live tree is unknowable and a unit is active. |
| `tests/test-bump-script.sh` | Offline regression suite for `scripts/bump-crucible.sh` against a temp copy with stub `curl`/`git`: `--check` digest pins (ok/stale/unverified), a bare mutable tag that resolves reported `UNVERIFIED` (exit 2) versus a missing tag `UNRESOLVABLE` (exit 1), profile sha pins via the HF revision endpoint (matching ok; differing/404 exit 1), ref pins peeling annotated tags to a commit sha while reported `UNVERIFIED` (exit 2) as mutable refs, with a missing ref `UNRESOLVABLE` (exit 1) and a git failure `UNVERIFIED` (exit 2); `--set-profile` annotated tag -> peeled commit (never the tag object), branch wins over a same-named tag, lightweight tag resolves to its commit, explicit `--rev main` resolves via `ls-remote` (not the default-branch API), omitted `--rev` uses the API, empty `--rev` refused with exit 3 and no writes, catalog fields preserved; `--image` rewrites only the module image default line and rejects other repos; a 200 whose body is not a JSON object reports `UNVERIFIED` (exit 2), never `UNRESOLVABLE`; `--auto` covers independent image/weights probes, moved digests, malformed and missing catalog entries, semantic tag selection, paginated tag selection and later-page failures, formatting-preserving updates, and behavioral PR-helper duplicate/error/mention cases. |
| `tests/fixtures/halogen-stub.nix` | The minimal halogen option surface (`services.halogenFlash.enable`, `.modelsDir`) used when the sibling `halogen-flash-flake` checkout is absent, so the mutual-exclusion case has teeth in CI. Declares nothing the module does not actually read. |
| `tests/unit-invariance.nix` | The render harness: evaluates the module for a configuration and dumps every generated unit as `KEY=value` text for the shell suites to grep. Not a suite itself. |

### The systemd verification gate

`scripts/verify-units.sh` renders the five crucible units for both `root` and
`ollama` from this flake's locked nixpkgs and runs the pinned
`systemd-analyze verify` over them. Because verify's exit status also fails on
environmental noise (unrealized store paths, `Unit sysinit.target not found`),
the gate does not trust it: it fails when the invocation itself errors, and
otherwise only on fatal markers — `Unbalanced quoting`, `bad unit file
setting`, `fatal error` — and guards against verifying the wrong set at all
(the rendered unit-name set must equal exactly `crucible.service`,
`crucible-pull.service`, `crucible-weights.path`, `crucible-weights.service`,
and `crucible-weights.timer` per user; a missing or extra unit fails the gate).
It needs nothing beyond `nix` and `jq`: no GPU, root, or network beyond what
`nix` itself needs to fetch the pin and the pinned systemd. Run it directly:

```bash
bash scripts/verify-units.sh
```

CI (`.github/workflows/ci.yml`) runs all seven suites plus the gate on every
pull request and push to `main`, as shell steps rather than flake `checks`:
the suites resolve `<nixpkgs>` and build with it in the shell, and hermetic
sandbox builds would need nested Nix.

## 11. License boundary

- **This flake** — module, tests, tooling, docs: **MIT** (`LICENSE` at repo root).
- **The container image** is upstream's own Apache-2.0 build. It is not
  vendored and nothing here rebuilds it; it is pulled by reference from GHCR at
  the pinned digest.
- **The weights** carry their own licenses, per family: Mistral 5 Ecosystem
  Open-Weight License (NemoChonk), Qwen Community License 1.0 (Flash-Next),
  Apache-2.0 (Qwen4 and Inkling packs), MIT (GLM and DeepSeek packs).

The boundary stated plainly: this flake ships no weights. `download.enable`
causes **the host** to fetch them from the pinned Hugging Face repositories
under their own terms. That is the operator's act, not this module's.

## 12. Out of scope / follow-ups

Not implemented here, deliberately:

- **llm01 adoption in `nixos-configurations`**: wire the flake as an input,
  choose a profile, run the first weight download, migrate clients from
  `halogen-current` to Crucible's model id, swap the health-gate check, and do
  the GTT mutual-exclusion rollout.
