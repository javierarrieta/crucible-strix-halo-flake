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
      throw "services.crucible.modelProfile=${lib.generators.toPretty {} cfg.modelProfile} is not a known profile. Available: ${lib.concatStringsSep ", " profileNames}. Hosts may add entries to services.crucible.profiles.";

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
  #
  # A flat list of strings, matching the declared interface. The elements are
  # double-quoted interpolations of a path and an int: Nix renders those in
  # place as plain text (no store coercion), so each element stays a plain
  # "KEY=value" string.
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
  #
  # Every path is interpolated through toString: a raw "${currentLink}" in a
  # double-quoted string is coerced by Nix into a store path, which would
  # silently rewrite the guard to /nix/store/...-source/... .
  #
  # Exclude source: ONLY cfg.download.exclude. The per-profile `exclude` field
  # is deliberately NOT merged here, and not in the Task 4 weights script
  # either: `profiles` is an additive catalog (host entries may be added for
  # packs the catalog does not carry), so a per-profile glob would silently
  # change what a *different profile* fetches, while download.exclude is the
  # host-wide knob the operator set for this deployment. Both plan consumers
  # read cfg.download.exclude; that is the consistent contract, not an
  # oversight. A profile-local exclusion is a follow-up decision, not this
  # task's scope.
  weightsPreCheck =
    if versionedActive then
      "${pkgs.coreutils}/bin/test -d '${toString currentLink}'"
    else if cfg.download.enable then
      let
        excludeFlags = lib.concatMapStringsSep " " (g: " --exclude '${g}'") cfg.download.exclude;
      in
      "${pkgs.python3Packages.huggingface-hub}/bin/hf download ${toString effectiveRepo} --revision '${toString targetRevision}' --local-dir '${toString profileDir}'${excludeFlags}"
    else
      "${pkgs.coreutils}/bin/test -d '${toString profileDir}'";

  # Fetch the pinned revision, prune what it displaced, then move the server
  # onto it. Runs as root regardless of `user`: it restarts the role units via
  # systemctl try-restart, which a non-root user cannot do.
  #
  # Its generated text must be byte-identical across revision bumps within a
  # profile: the revision is run-time state read from the intent file, so only
  # a profile switch or a retention change may rewrite it. switch-to-
  # configuration restarts any unit whose text changed, and this unit owns the
  # server's weights, so a bump that rewrote it would stop the fetch unit and
  # hold the server behind it. tests/test-unit-invariance.sh pins all three.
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
    restartUnits=${lib.escapeShellArg (lib.concatMapStringsSep " " (u: u + ".service") roleUnitNames)}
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
    # run-time state, not build-time text (see the comment above).
    if [ ! -r "$intentFile" ]; then
      echo "crucible-weights: $intentFile not readable; nothing to do" >&2
      exit 1
    fi
    intentProfile="$(sed -n '1p' "$intentFile" | tr -d '[:space:]')"
    revision="$(sed -n '2p' "$intentFile" | tr -d '[:space:]')"

    # Profile-mismatch guard. A stale unit definition triggered against a
    # different profile's intent would sync the wrong repo into the wrong
    # layout; the reloaded unit is the one that handles the new intent. The
    # refusal exits non-zero so it stays visible, and the StartLimit bound
    # keeps it from churning.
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

    # Retention prune. Deletes unprotected version dirs — everything except the
    # protected names passed as arguments — oldest first, until at most `keep`
    # older trees remain. Protection is the symlink target only; there is no
    # container inspection here, because the bind mount pins the inode.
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

    # Free the space BEFORE the fetch: mid-transfer usage is then bounded at the
    # current retention setting plus the staged tree, whatever a higher previous
    # setting left behind.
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
        # A directory without the completion marker is NOT trusted as
        # complete: a crash between creating the tree and writing the marker
        # leaves an arbitrary partial there. Fall through to hf download,
        # which verifies and resumes from the existing files; the marker is
        # written only after that download succeeds.
        echo "crucible-weights: $targetDir present without marker; re-verifying via download (resumes from existing files)"
      fi
    fi

    write_metric pending
    echo "crucible-weights: fetching $repo @ $revision into $targetDir"
    # Idempotent, resumable: interrupted downloads resume from existing files.
    "$hf" download "$repo" --revision "$revision" --local-dir "$targetDir" "''${excludeFlags[@]}"

    # The completion marker is written immediately after the fetch succeeds,
    # before the symlink flip: a failed or superseded fetch never writes it, so
    # the next run sees the partial and resumes rather than trusting an
    # incomplete tree.
    echo "$expectedMarker" > "$markerFile"

    # Atomic swap. `ln -sf` onto an existing symlink-to-a-directory follows the
    # link and creates the new one INSIDE it; rename(2) over the link replaces
    # the link itself, so stage under a temp name and move.
    tmpLink="$currentLink.new.$$"
    ln -s "$targetDir" "$tmpLink"
    mv -T "$tmpLink" "$currentLink"
    echo "crucible-weights: $currentLink -> $targetDir"
    # The swap succeeded, so the live revision IS the new one; every metric
    # written from here (including the final `complete`) must report it,
    # not the pre-flip target.
    active="$revision"

    trap - EXIT

    # The new tree is on disk and linked; now it is safe to move the server onto
    # it. try-restart so a host that has the unit masked does not fail the sync.
    if [ -n "$restartUnits" ]; then
      echo "crucible-weights: restarting $restartUnits to load $revision"
      # try-restart exits 0 even for a unit that fails to come back, so the
      # outcome is checked rather than publishing `complete` over a dead server.
      if ! "$systemctl" try-restart $restartUnits; then
        echo "crucible-weights: restart of $restartUnits failed" >&2
        write_metric failed
        exit 1
      fi
      for _u in $restartUnits; do
        if ! "$systemctl" is-active --quiet "$_u"; then
          echo "crucible-weights: $_u is not active after the restart" >&2
          write_metric failed
          exit 1
        fi
      done
    fi

    # Prune only AFTER the restart succeeded and the units are verified
    # active: the pre-flip tree is rollback material the server may still be
    # running on, so deleting it earlier could strand a failed switch with no
    # way back. Now the new revision is proven live and retention governs
    # again — protecting just the live tree still enforces the setting even
    # for versionsToKeep=1 (the old tree becomes the next bump's victim).
    prune $((versionsToKeep - 1)) "$revision"

    write_metric complete

    # A bump that landed while this fetch was running is not silently dropped.
    # The path unit activates this service with StartUnit, a no-op while it is
    # already activating, so without this the newer intent would not be picked
    # up until the next change or a reboot. Exiting non-zero lets the restart
    # policy run the reconciler against the new intent. The metric says
    # `pending`: the newest desired revision is not synced yet.
    _nowProfile="$(sed -n '1p' "$intentFile" | tr -d '[:space:]')"
    _nowRevision="$(sed -n '2p' "$intentFile" | tr -d '[:space:]')"
    if [ "$_nowProfile" != "$expectedProfile" ] || [ "$_nowRevision" != "$revision" ]; then
      echo "crucible-weights: intent moved to $_nowProfile@$_nowRevision mid-run; requeueing" >&2
      write_metric pending
      exit 1
    fi
  '';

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
          "${toString mountSource}:/models:ro"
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
        # Interface contract: pull.enable defaults to true; mkEnableOption
        # defaults to false, so the default is overridden here.
        options.enable = lib.mkEnableOption ''
          a oneshot unit that pulls the pinned image before start, with
          in-script retries and an "already in local storage" fallback keyed
          on the MANIFEST digest (never the config id). The role units are
          ordered after it (After=/Wants=, never Requires=): a dead registry
          must not take a running server down.
        '' // { default = true; };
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
          # Interface contract: download.enable defaults to true, so hosts
          # get the managed versioned fetch unless they opt out.
          enable = lib.mkEnableOption "host-side hf download of the pinned revision" // { default = true; };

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
            message = "services.crucible: bindAddress ${lib.generators.toPretty {} cfg.bindAddress} is not loopback (127.0.0.1, ::1, localhost); set services.crucible.apiKeyFile to a SOPS-provisioned key file, or bind loopback.";
          }
          # Guarded attrsOf lookup (nixpkgs convention): an undeclared user
          # must produce this diagnostic, not an "attribute missing" crash.
          {
            assertion = !cfg.enable || cfg.user == "root"
              || (lib.hasAttr cfg.user config.users.users && config.users.users.${cfg.user}.uid != null);
            message = "services.crucible: user ${lib.generators.toPretty {} cfg.user} has no declared uid. Rootless podman needs XDG_RUNTIME_DIR=/run/user/<uid>; declare users.users.${cfg.user}.uid (llm01 uses 27002 for ollama).";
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
            message = "services.crucible.modelProfile=${lib.generators.toPretty {} cfg.modelProfile} is not a known profile. Available: ${lib.concatStringsSep ", " profileNames}. Hosts may add entries to services.crucible.profiles.";
          }
        ];
    })
    (lib.mkIf cfg.enable {
      systemd.services."crucible" = mkRoleUnit "crucible";
    })
    # The weights sync unit and its trigger. Both exist only under the versioned
    # layout; unversioned mode fetches in ExecStartPre instead, so there is
    # nothing to trigger and no intent to declare.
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
        # is read from the intent file at run time instead.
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
        # StartLimit* is a [Unit] directive, not a [Service] one. NixOS renders
        # serviceConfig into [Service], where systemd ignores unknown keys with
        # a warning, so declaring them there silently loses the bound.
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
  ];
}
