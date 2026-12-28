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

  # The built-in catalog, supplied per FIELD at lib.mkDefault priority via
  # imported modules. Option defaults are dropped wholesale by any host
  # assignment before the attrsOf per-key merge runs (a host setting one
  # field would replace the whole catalog); mkDefault definitions instead
  # lose per key, so a host entry merges field-by-field over the built-in
  # one, `environment` merges per key, and hosts may add new entries.
  builtinProfiles = builtins.fromJSON (builtins.readFile ./profiles.json);
  builtinModules = lib.flatten (lib.mapAttrsToList (name: entry:
    lib.mapAttrsToList (field: value:
      if field == "environment"
      then lib.mapAttrsToList (k: v: {
             config.services.crucible.profiles.${name}.environment.${k} = lib.mkDefault v;
           }) value
      else { config.services.crucible.profiles.${name}.${field} = lib.mkDefault value; }
    ) entry
  ) builtinProfiles);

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

  # A revision names a single directory directly under versions/ (prune
  # enumerates immediate children and flips current to that tree), so it must
  # be one safe path component: no '/', no leading '.', no whitespace, and
  # non-empty. Full commit shas and simple tags pass.
  revisionIsSafe = builtins.match "[A-Za-z0-9][A-Za-z0-9._-]*" targetRevision != null;

  # Loopback means 127.0.0.1, ::1, or localhost (the design's Security
  # section), with an IPv6 literal accepted either bare or bracketed. Anything
  # else is a routable bind and requires a key file.
  bindAddressNormalized =
    let
      b = cfg.bindAddress;
      bracketed = lib.hasPrefix "[" b && lib.hasSuffix "]" b;
    in
    if bracketed then builtins.substring 1 (builtins.stringLength b - 2) b else b;
  isLoopbackBind = builtins.elem bindAddressNormalized [ "127.0.0.1" "::1" "localhost" ];

  # The address podman publishes on. An IPv6 literal must be bracketed in a
  # -p spec (a bare "::1:8790:8790" does not parse as host:host:container),
  # and "localhost" is normalised to 127.0.0.1 so the publish binds an
  # address rather than a name whose resolution is not this module's to
  # decide. Any normalized address containing ":" is an IPv6 literal.
  publishAddress =
    if bindAddressNormalized == "localhost" then "127.0.0.1"
    else if lib.hasInfix ":" bindAddressNormalized then "[${bindAddressNormalized}]"
    else bindAddressNormalized;

  # bindAddress is a HOST, never a host:port -- the port comes from cfg.port.
  # An unvalidated value hands podman a malformed -p spec instead of failing:
  # "" renders "-p :8790:8790" and publishes on EVERY interface, and
  # "[::1]:8790" renders "-p [[::1]:8790]:8790:8790". Accept an IPv4
  # literal, a hostname, or an IPv6 literal (bare or bracketed), and refuse
  # anything else at eval time. This does not weaken the loopback assertion
  # below -- it only rejects shapes that were never valid to begin with.
  bindAddressColonCount =
    (builtins.stringLength bindAddressNormalized)
    - (builtins.stringLength (lib.replaceStrings [ ":" ] [ "" ] bindAddressNormalized));
  bindAddressIsWellFormed =
    let
      b = bindAddressNormalized;
      # Excludes '[', ']', '/', whitespace and every other character that
      # would corrupt the -p spec.
      noBadChars = builtins.match "[A-Za-z0-9.:_-]*" b != null;
      isIPv4OrHostname = builtins.match "[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?" b != null;
      # A conservative IPv6 literal parser: NixOS has no eval-time address
      # helper to lean on, and the previous permissive
      # [0-9A-Fa-f:.]*:[0-9A-Fa-f:.]* accepted ANY colon-rich hex-ish
      # string -- ":::", "fe80:::1", "1::2::3" and "::::" all passed and
      # rendered as broken -p specs. The rules here are the real ones: up to
      # 8 groups of 1-4 hex digits separated by single colons, or at most
      # one "::" compressing one or more all-zero groups (both sides
      # together at most 7 groups). A dotted-quad IPv4-mapped tail
      # (::ffff:192.0.2.1) is rejected too: no documented crucible bind
      # needs one, and accepting it would widen the parser past what this
      # module can verify.
      hexGroup = g: builtins.match "[0-9A-Fa-f]{1,4}" g != null;
      # One side of a "::" split (or the whole address without one): the
      # colon-separated run of groups. builtins.split interleaves [] capture
      # markers, so keep only the string fields; an empty run is zero groups.
      sideGroups =
        run:
        if run == "" then [ ] else builtins.filter builtins.isString (builtins.split ":" run);
      halves = builtins.filter builtins.isString (builtins.split "::" b);
    in
    b != ""
    && noBadChars
    && (
      if bindAddressColonCount == 0 then isIPv4OrHostname
      # Exactly one colon is a host:port pair, which this option is not.
      else if bindAddressColonCount == 1 then false
      else if builtins.length halves == 1 then
        # No "::": the full form, exactly 8 hex groups.
        let groups = sideGroups b; in
        builtins.length groups == 8 && builtins.all hexGroup groups
      else if builtins.length halves == 2 then
        # One "::": both sides are valid group runs and together name at most
        # 7 groups, since "::" stands for at least one.
        let
          l = sideGroups (builtins.elemAt halves 0);
          r = sideGroups (builtins.elemAt halves 1);
        in
        builtins.all hexGroup l && builtins.all hexGroup r
        && builtins.length l + builtins.length r <= 7
      else false
    );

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
      # Uppercase hex is accepted and normalised to lowercase: registries and
      # podman's manifest-digest listing serve lowercase, and CRUCIBLE_DIGEST
      # is compared against that listing, so an uppercase pin must still be
      # recognised as pinned — and matched — rather than silently demoted to
      # "bare tag".
      parts = builtins.match "(.*)@(sha256:[0-9a-fA-F]{64})" cfg.image;
    in
    if parts != null then
      {
        ref = builtins.elemAt parts 0;
        digest = lib.toLower (builtins.elemAt parts 1);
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

  # The pull unit checks readiness through the host-published endpoint. Wildcard
  # binds are reached through loopback; a specific address is used as configured.
  healthHost =
    if bindAddressNormalized == "0.0.0.0" then "127.0.0.1"
    else if bindAddressNormalized == "::" then "::1"
    else bindAddressNormalized;
  healthUrl =
    let host = if lib.hasInfix ":" healthHost then "[${healthHost}]" else healthHost;
    in "http://${host}:${toString cfg.port}/health";

  # The probe connects to healthUrl, but Crucible validates the HTTP Host
  # header against the effective allowlist. Use the first non-empty entry;
  # entries without a port match any port, including the published cfg.port.
  # An environment override replaces allowedHosts for the container as well.
  effectiveEnvironment = profileEntry.environment // cfg.environment;
  allowedHostsValue =
    if effectiveEnvironment ? CRUCIBLE_ALLOWED_HOSTS
    then effectiveEnvironment.CRUCIBLE_ALLOWED_HOSTS
    else lib.concatStringsSep "," cfg.allowedHosts;
  healthHostHeader =
    let
      hosts = lib.filter (h: h != "") (map lib.strings.trim (lib.splitString "," allowedHostsValue));
    in
    if hosts == [ ] then healthHost else lib.head hosts;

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
  # doubled to escape specifier expansion and $ doubled to escape environment
  # variable expansion). Same helper halogen uses, extended with the $ escape.
  sysdArg =
    a:
    if builtins.match "[A-Za-z0-9_@+=:,./-]*" a != null then
      a
    else
      "\"${lib.replaceStrings [ "\\" "\"" "%" "$" ] [ "\\\\" "\\\"" "%%" "$$" ] a}\"";

  # One element of the completion marker's exclusion field, made unambiguous.
  # The marker serialises `download.exclude` as a single field, and a plain
  # '|'-joined list is NOT injective: ["a|b"] and ["a","b"] both render `a|b`,
  # so a tree fetched with one exclusion set is accepted as complete for the
  # other and the server runs on a tree whose files were never fetched.
  # Escaping the field's own characters makes the list -> string map
  # decodable, hence injective: `a\|b` can only have come from the single
  # glob `a|b`, and `a|b` only from the two globs `a` and `b`.
  escapeMarkerPattern = p: lib.replaceStrings [ "\\" "|" ] [ "\\\\" "\\|" ] p;

  # The role unit's pre-start guard. Versioned: refuse to start on a missing
  # tree (podman would happily create an empty bind source). Unversioned with
  # downloads on: blocking fetch (halogen's unversioned pattern) — this is
  # the one place the revision legitimately appears in unit text. Downloads
  # off: the operator owns the dir; require it to exist AND to be free of the
  # versioned layout — a profile dir left over from toVersionedDir holds its
  # pack under versions/<revision>/, and mounting it directly would hand the
  # server an empty /models instead of an error.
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
      lib.concatStringsSep " " (map sysdArg [ "${pkgs.coreutils}/bin/test" "-d" (toString currentLink) ])
    else if cfg.download.enable then
      let
        hfArgv =
          [
            "${pkgs.python3Packages.huggingface-hub}/bin/hf"
            "download"
            (toString effectiveRepo)
            "--revision"
            (toString targetRevision)
            "--local-dir"
            (toString profileDir)
          ]
          ++ lib.concatMap (g: [ "--exclude" g ]) cfg.download.exclude;
      in
      lib.concatStringsSep " " (map sysdArg hfArgv)
    else
      # A script rather than an argv guard: the versioned-layout check is
      # multi-step and its message has to tell the operator what to do about
      # a stale layout. The text embeds profileDir (never the revision), so
      # the unit stays byte-invariant across revision bumps.
      pkgs.writeShellScript "crucible-weights-precheck" ''
        set -eu
        dir=${lib.escapeShellArg (toString profileDir)}
        if [ ! -d "$dir" ]; then
          echo "crucible: weights dir $dir does not exist; with download.enable = false the operator owns this directory" >&2
          exit 1
        fi
        if [ -e "$dir/versions" ] || [ -L "$dir/current" ]; then
          echo "crucible: $dir still holds the VERSIONED weights layout (versions/ or current)." >&2
          echo "crucible: with download.enable = false this module mounts $dir directly as /models, and the server would find no pack there." >&2
          echo "crucible: move the pack files to the top level of $dir and remove versions/ and current, or re-enable download.enable to keep the managed layout." >&2
          exit 1
        fi
      '';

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
    # The overrides exist so tests/test-weights-script.sh can point them at
    # a temp tree instead of needing /etc and /var/lib (same pattern as
    # CRUCIBLE_STATE_DIR in the pull script). On a real host the defaults are
    # used and no override is set; the baked-in defaults keep the unit text
    # byte-stable across revision bumps. CRUCIBLE_PROFILE_DIR replaces the
    # whole profile directory (the one holding versions/ and current), not the
    # models base dir it lives under.
    profileDir=''${CRUCIBLE_PROFILE_DIR:-${profileDir}}
    versionsDir="$profileDir/versions"
    currentLink="$profileDir/current"
    expectedProfile=${lib.escapeShellArg cfg.modelProfile}
    repo=${lib.escapeShellArg effectiveRepo}
    intentFile=''${CRUCIBLE_INTENT_FILE:-/etc/crucible/target-revision}
    hf=${pkgs.python3Packages.huggingface-hub}/bin/hf
    systemctl=${pkgs.systemd}/bin/systemctl
    markerName=.crucible-weights-complete
    # Records the revision whose post-flip restart was verified live. Kept
    # constant-path (revision is the file's content, not its name) so the
    # unit text stays byte-identical across revision bumps.
    restartMarkerFile="$profileDir/.crucible-restart-ok"
    restartUnits=${lib.escapeShellArg (lib.concatMapStringsSep " " (u: u + ".service") roleUnitNames)}
    versionsToKeep=${toString cfg.download.versionsToKeep}
    excludeArgs=( ${lib.escapeShellArgs cfg.download.exclude} )
    excludeFlags=()
    for _p in "''${excludeArgs[@]}"; do excludeFlags+=( --exclude "$_p" ); done
    # Injective (see escapeMarkerPattern): ['a|b'] and ['a','b'] must not
    # produce the same completion marker.
    exclusionsStr=${lib.escapeShellArg (lib.concatStringsSep "|" (map escapeMarkerPattern cfg.download.exclude))}

    textfileDir=${lib.escapeShellArg cfg.metricsTextfileDir}
    write_metric() {
      # Empty dir means metrics disabled on this host.
      [ -n "$textfileDir" ] || return 0
      mkdir -p "$textfileDir" || return 1
      {
        printf 'crucible_weights_desired_revision_info{revision="%s"} 1\n' "''${revision:-unknown}"
        printf 'crucible_weights_current_revision_info{revision="%s"} 1\n' "''${active:-none}"
        printf 'crucible_weights_state{state="%s"} 1\n' "$1"
      } > "$textfileDir/crucible-weights.prom.tmp.$$" || return 1
      mv "$textfileDir/crucible-weights.prom.tmp.$$" "$textfileDir/crucible-weights.prom"
    }

    # Every metric write is checked, never fatal: by the time most of them run
    # the fetch has already happened, so a metrics-directory problem must not
    # take the sync down with it. `metricDone` is raised ONLY by a TERMINAL
    # write whose publish actually succeeded (the `complete` that ends a good
    # run, or the requeue's `pending`); until one lands, the trap below keeps
    # the wire honest.
    publish_metric() { # state, 1 when this write is the run's terminal outcome
      if write_metric "$1"; then
        if [ "''${2:-0}" -eq 1 ]; then metricDone=1; fi
      else
        echo "crucible-weights: could not publish the $1 metric; the next run republishes the true state" >&2
      fi
      return 0
    }

    # Installed BEFORE the first fallible versions-directory operation
    # (`mkdir -p "$versionsDir"` below), so a failure that happens before the
    # intent file is even readable still publishes `failed` instead of leaving
    # a previous run's `complete` on the wire while the unit churns — and it
    # stays armed to the last line: a run that dies in the post-flip prune has
    # already moved `current` and restarted the server, and the wire must not
    # keep reporting the pre-flip `pending` as if nothing happened. The flag
    # is what the success paths raise instead of disarming the trap, so the
    # trap only ever fires for runs that ended without publishing their own
    # outcome successfully.
    metricDone=0
    trap 'if [ "$metricDone" -eq 0 ]; then write_metric failed || true; fi' EXIT

    mkdir -p "$versionsDir"

    # Is a server unit CONFIRMED not running? `systemctl is-active` cannot
    # answer that: it exits non-zero for a failed unit, for one still in
    # `activating`, and for one parked in `auto-restart` — exactly the units
    # whose hand-off still has to be verified — so using it alone silently
    # drops them and the script can record a completion it never checked.
    # Ask for the explicit states instead and fail CLOSED: only a unit
    # systemd positively reports as inactive/dead/masked/not-found may be
    # skipped, and a probe that cannot be answered counts as running.
    unit_confirmed_stopped() { # unit name
      local _st _ss
      _st="$("$systemctl" show "$1" --property=ActiveState --value 2>/dev/null || echo unknown)"
      _ss="$("$systemctl" show "$1" --property=SubState --value 2>/dev/null || echo unknown)"
      # A unit waiting out RestartSec is coming back; never treat it as down.
      [ "$_ss" = auto-restart ] && return 1
      case "$_st" in
        inactive|dead|masked|not-found) return 0 ;;
        # active, reloading, activating, failed, unknown, anything else.
        *) return 1 ;;
      esac
    }

    # One open of the intent file, both lines from the same snapshot. The file
    # is a symlink that setup-etc re-points on every activation, so two
    # separate `sed` opens could straddle that re-point and pair an OLD
    # profile with a NEW revision — syncing one profile's repo into another's
    # layout. Read it once, then validate the shape it came back with.
    read_intent() { # -> INTENT_PROFILE, INTENT_REVISION, INTENT_LINES
      local _raw
      _raw="$(cat -- "$intentFile" 2>/dev/null || true)"
      INTENT_LINES="$(printf '%s\n' "$_raw" | wc -l)"
      INTENT_PROFILE="$(printf '%s\n' "$_raw" | sed -n '1p' | tr -d '\r')"
      INTENT_REVISION="$(printf '%s\n' "$_raw" | sed -n '2p' | tr -d '\r')"
    }

    # The intent is two lines: profile name, then revision. The revision is
    # run-time state, not build-time text (see the comment above).
    if [ ! -r "$intentFile" ]; then
      echo "crucible-weights: $intentFile not readable; nothing to do" >&2
      exit 1
    fi
    read_intent
    # Exactly two lines. A third line means the file is not the intent this
    # unit was built against (a hand edit, a foreign file, a truncated write
    # plus a stale tail); guessing which two of N lines matter is how an
    # old-profile/new-revision pair gets fetched.
    if [ "$INTENT_LINES" -ne 2 ]; then
      echo "crucible-weights: $intentFile is not a two-line profile/revision intent (read $INTENT_LINES line(s)); refusing to guess" >&2
      exit 1
    fi
    # Normalisation strips ONLY carriage returns (a CRLF-edited intent must
    # still parse). Nothing else: whitespace inside the revision is unsafe
    # content the guard below has to see and refuse — `tr -d '[:space:]'`
    # here once turned a hand-edited 'x y' into the safe-looking 'xy' and
    # walked straight past the guard (test-weights case 19 pins it).
    intentProfile="$INTENT_PROFILE"
    revision="$INTENT_REVISION"

    # Profile-mismatch guard. A stale unit definition triggered against a
    # different profile's intent would sync the wrong repo into the wrong
    # layout; the reloaded unit is the one that handles the new intent. The
    # refusal exits non-zero so it stays visible, and the StartLimit bound
    # keeps it from churning.
    if [ "$intentProfile" != "$expectedProfile" ]; then
      echo "crucible-weights: intent names profile '$intentProfile' but this unit is built for '$expectedProfile'; refusing to sync; deferring to the reloaded unit" >&2
      exit 1
    fi
    if [ -z "$revision" ]; then
      echo "crucible-weights: $intentFile has an empty revision; refusing to guess" >&2
      exit 1
    fi
    # Defense in depth for the eval-time revision assertion: a revision is a
    # single directory name under versions/. The two patterns mirror the eval
    # regex [A-Za-z0-9][A-Za-z0-9._-]* exactly — a leading character outside
    # [A-Za-z0-9] ('.', '-', '_', '/', whitespace) or ANY character outside
    # the allowed set — so a hand-edited intent cannot pass what the module
    # would have refused at eval time.
    case "$revision" in
      [^A-Za-z0-9]*|*[!A-Za-z0-9._-]*)
        echo "crucible-weights: unsafe revision '$revision' in $intentFile; refusing to sync (revisions must be a single safe path component)" >&2
        exit 1
        ;;
    esac
    targetDir="$versionsDir/$revision"

    # Finish an interrupted publication before anything reads the tree. The
    # fetch below stages under a dot-prefixed name (see there), so a run that
    # died between the two renames leaves the published path MISSING and the
    # bytes under `.<revision>.stage.<pid>`. Nothing else ever removes those:
    # the prune globs `versionsDir/*`, which does not match a leading dot.
    # Sweep them here -- the one belonging to THIS revision goes back into the
    # published path when that path is gone (completing the publication rather
    # than re-downloading tens of GiB), and every other staged generation is
    # residue of an intent that is no longer declared and is removed.
    for _staged in "$versionsDir"/.*.stage.*; do
      [ -d "$_staged" ] || continue
      case "$_staged" in
        "$versionsDir"/."$revision".stage.*)
          if [ ! -e "$targetDir" ]; then
            mv -- "$_staged" "$targetDir"
          else
            rm -rf -- "$_staged"
          fi
          ;;
        *) rm -rf -- "$_staged" ;;
      esac
    done

    # The symlink is the single source of truth for what is live: the running
    # container has whatever it pointed at bind-mounted, and the bind pins the
    # inode it was created from, so flipping the link never disturbs the
    # running server.
    active=""
    liveKnown=0
    if [ -L "$currentLink" ]; then
      active="$(basename "$(readlink "$currentLink")")"
      liveKnown=1
    fi

    # Completion marker: identifies the tree as a finished download of THIS
    # repo at THIS revision with THIS exclusion set. Written immediately after
    # the fetch succeeds, before the symlink flip; a failed or superseded fetch
    # never writes it.
    markerFile="$targetDir/$markerName"
    expectedMarker="rev=$revision|repo=$repo|excl=$exclusionsStr"

    # A tree is rollback material ONLY if its marker matches. An unmarked (or
    # mismatched) tree is a partial: the fetch resumes over it, and the prune
    # below may discard it — it must never displace a complete older tree.
    needFetch=1
    if [ -d "$targetDir" ]; then
      if [ -s "$markerFile" ]; then
        firstLine="$(head -n 1 -- "$markerFile" 2>/dev/null || true)"
        if [ "$firstLine" = "$expectedMarker" ]; then
          needFetch=0
          echo "crucible-weights: $targetDir complete (rev=$revision, repo=$repo, excl=$exclusionsStr)"
        else
          echo "crucible-weights: $targetDir exists but its marker is stale; will fetch (resumes from existing files)"
        fi
      else
        # A directory without a readable completion marker is NOT trusted as
        # complete: a crash between creating the tree and writing the marker
        # leaves an arbitrary partial there. Fall through to hf download,
        # which verifies and resumes from the existing files; the marker is
        # written only after that download succeeds.
        echo "crucible-weights: $targetDir present without marker; re-verifying via download (resumes from existing files)"
      fi
    fi

    # Restart-completion marker: a revision whose flip succeeded but whose
    # restart failed is already live-and-complete on disk, so without this
    # marker a systemd retry would take the no-op path below and never
    # re-issue the restart, leaving the server on the old weights.
    restartOk=""
    if [ -r "$restartMarkerFile" ]; then
      restartOk="$(head -n 1 -- "$restartMarkerFile" 2>/dev/null || true)"
    fi

    # Nothing to do only when the live tree IS the intent, that tree is
    # proven complete, AND the post-flip restart for that revision completed.
    # A matching weights marker with `current` pointing elsewhere is the
    # rollback / crash-before-flip case: fall through and re-point (and
    # restart) without re-fetching. A stale weights marker on the live
    # revision re-fetches with the new exclusion set. An active complete tree
    # without a matching restart marker is the retry of a failed restart:
    # skip the fetch, redo the flip/restart/verification, prune, and record
    # the marker.
    if [ "$active" = "$revision" ] && [ "$needFetch" -eq 0 ] && [ "$restartOk" = "$revision" ]; then
      echo "crucible-weights: revision $revision already active and complete, nothing to do"
      publish_metric complete 1
      exit 0
    fi

    # A non-no-op run that targets the same revision as the persistent
    # restart marker is about to redo that revision's work (fetch, flip,
    # and/or restart), so clear the marker before touching the tree: a marker
    # left by an earlier verified restart of this same revision must not
    # authorize a later no-op if this run re-fetches (e.g. a stale tree marker
    # or a newer exclusion set) and then fails its restart. Under `set -e` an
    # rm failure fails the run rather than leaving a marker that could
    # authorize a wrong skip. A marker for a DIFFERENT revision is kept: it
    # names the last verified-restart tree, which the pre-flip prune below
    # protects while the server may still be bound to it; a successful run
    # overwrites it with the new revision. The in-memory `restartOk` is kept
    # for the pre-flip prune in both cases.
    if [ "$restartOk" = "$revision" ]; then
      rm -f -- "$restartMarkerFile"
    fi

    # Retention prune. Deletes unprotected version dirs — everything except the
    # protected names passed as arguments — oldest first, until at most `keep`
    # older trees remain. Protection is exactly the names the caller passes
    # (the live tree, the staged revision, and pre-flip the last verified
    # restart tree); there is no container inspection here, because the bind
    # mount pins the inode.
    # A tree is a rollback candidate ONLY when its marker matches that
    # directory's revision, this repo, and this exclusion set. Unmarked OR
    # stale-marked trees are partials and are removed outright: counting them
    # (by mtime) would let a newer partial evict a complete older tree,
    # stranding a failed switch with no way back.
    prune() { # keep, then protected dir names
      local keep="$1"; shift
      local candidates=() partials=() d base p markerLine=""
      for d in "$versionsDir"/*; do
        [ -d "$d" ] || continue
        base="''${d##*/}"
        local skip=0
        for p in "$@"; do
          [ "$base" = "$p" ] && skip=1
        done
        [ "$skip" -eq 1 ] && continue
        markerLine=""
        if [ -s "$d/$markerName" ]; then
          markerLine="$(head -n 1 -- "$d/$markerName" 2>/dev/null || true)"
        fi
        if [ "$markerLine" = "rev=$base|repo=$repo|excl=$exclusionsStr" ]; then
          candidates+=("$d")
        else
          partials+=("$d")
        fi
      done
      for d in "''${partials[@]}"; do
        echo "crucible-weights: removing incomplete version tree $d"
        rm -rf -- "$d"
      done
      [ "''${#candidates[@]}" -gt "$keep" ] || return 0
      # `ls -1dt` lists newest first; delete everything past the newest `keep`.
      local n i=0
      while IFS= read -r n; do
        [ -n "$n" ] || continue
        i=$((i + 1))
        [ "$i" -gt "$keep" ] || continue
        echo "crucible-weights: pruning superseded version $n"
        rm -rf -- "$n"
      done < <(ls -1dt "''${candidates[@]}")
    }

    # Free the space BEFORE the fetch: mid-transfer usage is then bounded at the
    # current retention setting plus the staged tree and the last verified
    # restart tree — the pre-flip worst case of `versionsToKeep + 2` marked
    # trees (three protected names plus up to versionsToKeep - 1 older marked
    # candidates), whatever a higher previous setting left behind. Protection
    # includes `$restartOk`: on a path that does fetch (stale tree marker,
    # newer intent) while the server's last verified tree is older than
    # `$active`, that tree is rollback material the running server may still
    # be bound to. Skip it on the restart-retry path (active IS the complete
    # target, only the restart marker is missing): the server is still
    # running on an older complete tree, and the pre-flip prune protects only
    # the flipped target plus the last verified tree, so it could delete
    # the very tree the server may still be bound to. When NO restart marker
    # exists at all, `$restartOk` is empty and the protection names nothing
    # about the bound tree either; the guard below skips the prune entirely
    # in that case. The post-flip prune enforces retention once the restart
    # is verified.
    if [ "$active" != "$revision" ] || [ "$needFetch" -eq 1 ]; then
      # Fail closed on the pre-flip prune whenever the tree a running server is
      # bound to cannot be named. The protected set {active, revision,
      # restartOk} only covers the tree the server is on if those three names
      # agree, and three independent things can break that:
      #   - `current` is not a symlink (missing, or a real directory): `$active`
      #     is empty, so the protection names no tree at all;
      #   - no restart has EVER been verified (`$restartOk` empty): the server
      #     may predate the last flip, so the live link names a tree it is not
      #     on;
      #   - `$active` and `$restartOk` DISAGREE: this unit flipped `current`
      #     and its restart was never verified, and anything else can have
      #     restarted the server since — the pull unit's own try-restart, the
      #     role unit's Restart=on-failure, an operator. Whichever tree that
      #     restart bound is not necessarily named by either marker.
      # In all three cases skipping is the safe direction: retention is still
      # enforced by the post-flip prune once a restart is verified.
      skipPrune=0
      skipWhy=""
      if [ "$liveKnown" -eq 0 ]; then
        skipWhy="$currentLink is not a symlink, so the live tree is unknowable"
      elif [ -z "$restartOk" ]; then
        skipWhy="no verified restart is recorded, so the tree a running server is bound to is unknown"
      elif [ "$active" != "$restartOk" ]; then
        skipWhy="$currentLink names $active but the last verified restart is $restartOk, so a restart from outside this unit may have bound a tree neither names"
      fi
      if [ -n "$skipWhy" ] && [ -n "$restartUnits" ]; then
        for _u in $restartUnits; do
          if ! unit_confirmed_stopped "$_u"; then
            skipPrune=1
            skipWhy="$skipWhy and a server unit is not confirmed stopped"
            break
          fi
        done
      fi
      if [ "$skipPrune" -eq 1 ]; then
        echo "crucible-weights: $skipWhy, skipping the pre-flip prune" >&2
      else
        prune $((versionsToKeep - 1)) "$active" "$revision" "$restartOk"
      fi
    fi

    if [ "$needFetch" -eq 1 ]; then
      publish_metric pending
      # Fetch into a FRESH STAGING GENERATION, never into the published tree.
      # The old code pointed `hf download --local-dir` straight at
      # `$versionsDir/$revision`, which is the tree `current` names when this is
      # a stale-marker re-fetch of the LIVE revision: a repo or exclusion
      # change then rewrote the bytes a running server has bind-mounted, and a
      # fetch that died halfway left the live tree partial with no way to tell.
      #
      # Staging costs no extra disk, because the existing tree is MOVED into the
      # staging name rather than copied: `hf download` is idempotent and
      # resumable, so it verifies and resumes over the bytes already there.
      # The published path therefore appears exactly once, complete and marked.
      #
      # The staging name is dot-prefixed so the retention prune's
      # `versionsDir/*` glob cannot see or count it, and carries `$$` so two
      # runs never collide. A run that dies in between leaves the published path
      # missing; the sweep near the top of the script finishes that publication
      # on the next run instead of re-downloading.
      stageDir="$versionsDir/.$revision.stage.$$"
      if [ -d "$targetDir" ]; then
        mv -- "$targetDir" "$stageDir"
      else
        mkdir -p "$stageDir"
      fi
      echo "crucible-weights: fetching $repo @ $revision into $stageDir"
      # Idempotent, resumable: interrupted downloads resume from existing files.
      if ! "$hf" download "$repo" --revision "$revision" --local-dir "$stageDir" "''${excludeFlags[@]}"; then
        # Put the tree back: a failed fetch must never leave the published path
        # missing. Whatever was there before (a stale-marked tree, a partial,
        # nothing at all) is exactly what the next run expects to find, and the
        # staged bytes stay resumable either way.
        if [ ! -e "$targetDir" ]; then
          mv -- "$stageDir" "$targetDir" || true
        fi
        echo "crucible-weights: fetch into the staged generation failed; the published tree is left as it was" >&2
        exit 1
      fi
      # The marker is written INSIDE the staged tree, before it is published, so
      # a complete tree can never appear at the published path unmarked.
      printf '%s\n' "$expectedMarker" > "$stageDir/$markerName"
      # Publish: one rename, same filesystem (the staging dir is a sibling under
      # versions/), so the published path flips from the old tree to the new one
      # atomically.
      mv -- "$stageDir" "$targetDir"
    fi

    # A crash between the `ln -s` and the `mv -T` below leaves a stray
    # `current.new.<pid>` symlink behind, and nothing else ever removes it --
    # the prune globs only versionsDir/*. Sweep stale staging links before
    # creating this run's, so the litter is bounded and self-healing rather
    # than accumulating one symlink per crashed run. Only SYMLINKS matching
    # the pattern are removed: a real directory, and the live `current` link
    # itself, are never touched. An unmatched glob stays literal and fails the
    # -L test, so the loop is a no-op on a clean tree. The unit is a oneshot,
    # so systemd does not run two of these concurrently.
    for _stale in "$currentLink".new.*; do
      [ -L "$_stale" ] || continue
      rm -f -- "$_stale"
    done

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

    # The new tree is on disk and linked; now it is safe to move the active
    # server units onto it. Only units that are active right now are
    # try-restarted: an inactive or masked unit must not fail the sync (it
    # will load the flipped current on its next start). But try-restart
    # exiting 0 proves nothing about the new instance — the role unit is
    # Type=simple, so the job completes as soon as podman run has forked, and
    # a container that dies while loading weights still leaves the unit
    # `active` for a moment. Verification is therefore the same evidence the
    # pull unit waits for: ActiveState=active with a CHANGED
    # ExecMainStartTimestamp, i.e. a NEW main process. A unit that reports
    # failed or auto-restart fails the run at once; a unit still mid-restart
    # is waited for (the stop drain alone is TimeoutStopSec=180, so the
    # default wait is sized above it); a timeout fails the run. Failure
    # exits need no explicit metric write: the EXIT trap publishes `failed`,
    # and the restart marker below is only written after verification, so a
    # retry redoes the restart.
    if [ -n "$restartUnits" ]; then
      # Enumerate by explicit state, not by `is-active`: a unit that is
      # `activating`, `failed`, or parked in `auto-restart` makes `is-active`
      # exit non-zero, and dropping it here would leave `activeRestartUnits`
      # empty and record `complete` plus the restart marker for a hand-off that
      # was never verified. Only a unit CONFIRMED stopped is skipped.
      activeRestartUnits=""
      declare -A beforeTs
      for _u in $restartUnits; do
        if ! unit_confirmed_stopped "$_u"; then
          activeRestartUnits="$activeRestartUnits $_u"
          beforeTs[$_u]="$("$systemctl" show "$_u" --property=ExecMainStartTimestamp --value 2>/dev/null || echo none)"
        fi
      done
      if [ -n "$activeRestartUnits" ]; then
        echo "crucible-weights: restarting$activeRestartUnits to load $revision"
        if ! "$systemctl" try-restart $activeRestartUnits; then
          echo "crucible-weights: restart of$activeRestartUnits failed" >&2
          exit 1
        fi
        # The bounds are overridable so the test harness can exercise the
        # timeout without waiting minutes (same pattern as the pull unit's
        # CRUCIBLE_HANDOFF_WAIT).
        restartWait=''${CRUCIBLE_RESTART_WAIT:-300}
        restartInterval=''${CRUCIBLE_RESTART_INTERVAL:-5}
        waited=0
        while :; do
          allNew=1
          anyFailed=0
          for _u in $activeRestartUnits; do
            _state="$("$systemctl" show "$_u" --property=ActiveState --value 2>/dev/null || echo unknown)"
            _substate="$("$systemctl" show "$_u" --property=SubState --value 2>/dev/null || echo unknown)"
            _ts="$("$systemctl" show "$_u" --property=ExecMainStartTimestamp --value 2>/dev/null || echo none)"
            if [ "$_state" = failed ] || [ "$_substate" = auto-restart ]; then
              anyFailed=1
              allNew=0
            elif [ "$_state" != active ] || [ "$_ts" = "''${beforeTs[$_u]}" ] || [ "$_ts" = none ]; then
              # Not up yet, or still the pre-restart instance.
              allNew=0
            fi
          done
          if [ "$allNew" -eq 1 ]; then
            break
          fi
          if [ "$anyFailed" -eq 1 ]; then
            echo "crucible-weights: a restarted unit is failed or in auto-restart" >&2
            exit 1
          fi
          if [ "$waited" -ge "$restartWait" ]; then
            echo "crucible-weights: restarted units are not confirmed active within ''${restartWait}s" >&2
            exit 1
          fi
          sleep "$restartInterval"
          waited=$((waited + restartInterval))
        done
      else
        echo "crucible-weights: no active server unit among$restartUnits; skipping restart (inactive or masked units load current on next start)"
      fi
    fi

    # Prune only AFTER the restart succeeded and the units are verified
    # active: the pre-flip tree is rollback material the server may still be
    # running on, so deleting it earlier could strand a failed switch with no
    # way back. Now the new revision is proven live and retention governs
    # again — protecting just the live tree still enforces the setting even
    # for versionsToKeep=1 (the old tree becomes the next bump's victim).
    prune $((versionsToKeep - 1)) "$revision"

    # Record that the server is running this revision, but only after the
    # post-flip prune: a run that dies while pruning must still redo the prune
    # on retry. An unchecked write failure costs at most one extra restart,
    # never a wrong skip (the no-op gate requires the marker to name the
    # intent's revision). It also leaves the NEXT run with an empty
    # `$restartOk`, which skips that run's pre-flip prune — retention is
    # enforced later, never wrongly.
    if ! printf '%s\n' "$revision" > "$restartMarkerFile"; then
      echo "crucible-weights: could not record the completed restart in $restartMarkerFile; the next run may restart once more" >&2
    fi

    # Requeue check BEFORE the terminal metric, from ONE snapshot of the intent
    # file: the run must not publish `complete` for a revision that has already
    # been superseded, and the two lines must not come from two different
    # generations of a symlink that setup-etc re-points underneath us.
    #
    # A bump that landed while this fetch was running is not silently dropped.
    # The path unit activates this service with StartUnit, a no-op while it is
    # already activating, so without this the newer intent would not be picked
    # up until the next change or a reboot. Exiting non-zero lets the restart
    # policy run the reconciler against the new intent.
    read_intent
    _moved=0
    if [ "$INTENT_LINES" -ne 2 ]; then
      # The intent is malformed. Still "moved": requeue rather than call the
      # run complete against an intent that cannot be read, and never put an
      # unvalidated string on the metrics wire.
      _nowProfile=unknown
      _nowRevision=unknown
      _moved=1
    else
      _nowProfile="$INTENT_PROFILE"
      _nowRevision="$INTENT_REVISION"
      [ "$_nowProfile" != "$expectedProfile" ] && _moved=1
      [ "$_nowRevision" != "$revision" ] && _moved=1
    fi
    if [ "$_moved" -eq 1 ]; then
      echo "crucible-weights: intent moved to $_nowProfile@$_nowRevision mid-run; requeueing" >&2
      # The metric must report the NEW desired revision while `active` stays on
      # the revision that was actually fetched and restarted. This is the run's
      # terminal outcome, so it is the one that disarms the trap -- but only if
      # the publish actually landed.
      revision="$_nowRevision"
      publish_metric pending 1
      exit 1
    fi

    # Nothing moved: this run's outcome is `complete`, and it is terminal, so it
    # is what raises `metricDone` -- and only when the write succeeded.
    publish_metric complete 1
  '';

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
  #
  # No metrics here, unlike the weights sync: the design's Metrics section
  # specifies only the weights textfile, and this unit's failure is already
  # visible as `failed` state plus the role units continuing on the
  # previously published tag. That also drops the TERM trap the metric
  # freshness needed.
  pullScript = ''
    set -u

    # Rootless podman keeps images in the service user's storage, so the pull
    # and the tag must happen as that user; the restart needs root. This unit
    # is therefore root and drops for podman only. As root the wrapper here is
    # a no-op.
    #
    # Every binary whose absence breaks this unit outright — podman, systemctl,
    # runuser, env, curl, date — is named by store path. Do not add another one bare: what
    # sits on a unit's PATH is a nixpkgs-internal default, not a contract, and
    # it moves when nixpkgs does. (`env` comes from coreutils, NOT util-linux —
    # halogen learned this the hard way.)
    #
    # The script does also run bare sleep/cat/mkdir, so this unit does
    # depend on that default PATH (as of this lock it resolves to coreutils,
    # findutils, gnugrep, gnused, systemd — note the missing util-linux, which
    # is exactly why runuser above is store-pathed). That dependency is
    # deliberate and bounded: a nixpkgs reshuffle would cost a retry backoff or
    # a text comparison, not the podman call that decides which bytes the
    # server runs.
    podman() {
      ${lib.optionalString (cfg.user != "root")
        ''${pkgs.util-linux}/bin/runuser -u "$CRUCIBLE_SERVICE_USER" -- ${pkgs.coreutils}/bin/env HOME="$HOME" XDG_RUNTIME_DIR="$XDG_RUNTIME_DIR" ''
      }${podmanPkg}/bin/podman "$@"
    }

    systemctl="${pkgs.systemd}/bin/systemctl"
    curl="${pkgs.curl}/bin/curl"
    date="${pkgs.coreutils}/bin/date"
    healthUrl="$CRUCIBLE_HEALTH_URL"
    healthHostHeader="$CRUCIBLE_HEALTH_HOST"
    restartUnits=${lib.escapeShellArg (lib.concatMapStringsSep " " (u: u + ".service") roleUnitNames)}

    # Where the "these bytes have been handed to the role units" marker lives.
    # The unit sets StateDirectory=, so the directory exists and is
    # root-owned. The override exists so tests/test-pull-script.sh can point
    # it at a temp dir instead of needing root.
    stateDir=''${CRUCIBLE_STATE_DIR:-/var/lib/crucible-pull}
    markerFile="$stateDir/published-image-id"
    handoffStateFile="$stateDir/handoff-state"
    # Image id resolved from the manifest-digest listing when the offline
    # fallback fires. Empty unless a digest match proved the bytes are local.
    digestId=""

    # Atomic marker publish. A bare `>` truncates first, so a crash between the
    # truncate and the write leaves an EMPTY marker -- and an empty marker is
    # exactly the shape the absent-marker upgrade compatibility below would
    # read as "nothing owed". Write a sibling temp file and rename(2) it over
    # the marker: readers see either the whole old marker or the whole new one.
    # `mv -T` refuses to rename onto a directory, so an unwritable marker path
    # still fails loudly instead of silently writing inside it.
    write_marker() { # content
      local _tmp="$markerFile.tmp.$$"
      if ! printf '%s\n' "$1" > "$_tmp"; then
        rm -f -- "$_tmp"
        return 1
      fi
      if ! mv -T -- "$_tmp" "$markerFile"; then
        rm -f -- "$_tmp"
        return 1
      fi
    }

    # Persist the pre-restart process timestamp before requesting a restart.
    # The phase distinguishes a baseline written before try-restart from a
    # request confirmed by systemd. A later pull-unit run can then resume a
    # confirmed hand-off without killing the instance that is still loading
    # weights. Subsequent lines are unit=timestamp pairs.
    write_handoff_state() { # phase
      local _phase="$1" _tmp="$handoffStateFile.tmp.$$" _u
      {
        printf '%s:%s\n' "$_phase" "$pinnedId"
        for _u in $runningUnits; do
          printf '%s=%s\n' "$_u" "''${beforeTs[$_u]}"
        done
      } > "$_tmp" || { rm -f -- "$_tmp"; return 1; }
      if ! mv -T -- "$_tmp" "$handoffStateFile"; then
        rm -f -- "$_tmp"
        return 1
      fi
    }

    # Bounded self-healing for a run killed between the temp write and the
    # rename. Only files matching this run's marker name AND a numeric pid are
    # removed; the marker itself is never touched.
    for _leftover in "$stateDir"/published-image-id.tmp.* "$stateDir"/handoff-state.tmp.*; do
      [ -f "$_leftover" ] || continue
      rm -f -- "$_leftover"
    done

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
        # 2026-12-03). tests/test-pull-script.sh pins the distinction. The
        # listing carries `<image id> <digest>` per local image so the offline
        # path also knows which id to publish under the local tag; the digest
        # is matched as an exact whole field, never merely present somewhere
        # on the line, so a config id can never satisfy it.
        while read -r _id _digest; do
          if [ "$_digest" = "$CRUCIBLE_DIGEST" ]; then
            digestId="$_id"
            break
          fi
        done < <(podman images --digests --format '{{.ID}} {{.Digest}}' 2>/dev/null || true)
        if [ -n "$digestId" ]; then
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

    # Resolve the pinned image id. The exact reference is preferred; the
    # offline manifest-digest fallback resolved an id from the digest listing
    # and uses that when the reference itself is not in local storage. No
    # `set -e` (a failed pull is handled, not fatal), so both lookups are
    # checked explicitly: an empty id would otherwise reach `podman tag` as an
    # empty argument.
    pinnedId=""
    if podman image exists "$CRUCIBLE_IMAGE"; then
      pinnedId="$(podman image inspect --format '{{.Id}}' "$CRUCIBLE_IMAGE")"
    fi
    if [ -z "$pinnedId" ] && [ -n "$digestId" ]; then
      pinnedId="$digestId"
    fi
    if [ -z "$pinnedId" ]; then
      echo "crucible: $CRUCIBLE_IMAGE is not in local storage; cannot publish $CRUCIBLE_LOCAL_IMAGE" >&2
      exit 1
    fi
    previousId=""
    if podman image exists "$CRUCIBLE_LOCAL_IMAGE"; then
      previousId="$(podman image inspect --format '{{.Id}}' "$CRUCIBLE_LOCAL_IMAGE")"
    fi

    # The marker is what makes a failed hand-off recoverable, and the skip
    # below must NOT be decided from the tag alone: the tag is published
    # before the restart, so tag state cannot tell "the role units are already
    # running these bytes" from "the restart failed and they are still
    # running the old ones". Three states, and the absent one is deliberate:
    #   <id>          the hand-off completed for that id; nothing is owed only
    #                 when it equals the id being published right now
    #   pending:<id>  this unit died mid-hand-off; the restart is still owed
    #   (path absent) predates the marker, or the state dir was wiped: treat as
    #                 completed, which is the deliberate upgrade compatibility.
    # Anything else — `pending:<id>`, a stale completed id, an EMPTY marker,
    # an unreadable one, a truncated one — forces the restart. The distinction
    # that matters is `markerPresent`: an empty or unreadable marker is NOT the
    # absent case. Reading it as "nothing owed" is how a truncated write turns
    # into a silently undeployed bump, so a present-but-unusable marker falls
    # through to the hand-off. A confirmed saved handoff-state resumes that
    # hand-off; an unconfirmed baseline or a legacy pending marker without
    # state gets a controlled restart.
    markerPresent=0
    if [ -e "$markerFile" ] || [ -L "$markerFile" ]; then
      markerPresent=1
    fi
    published=""
    if [ "$markerPresent" -eq 1 ] && [ -r "$markerFile" ]; then
      published="$(head -n 1 -- "$markerFile" 2>/dev/null || true)"
    fi

    if [ "$previousId" = "$pinnedId" ] && { [ "$published" = "$pinnedId" ] || [ "$markerPresent" -eq 0 ]; }; then
      echo "crucible: $CRUCIBLE_LOCAL_IMAGE already names $CRUCIBLE_IMAGE and the role units already restarted onto it; server left alone"
      exit 0
    fi

    # A hand-off is needed. Write the pending marker BEFORE the tag moves: if
    # this write fails, the tag is still the old one, so the next retry sees
    # previousId != pinnedId and comes back through here instead of treating
    # the moved tag plus an absent marker as an already-completed hand-off.
    # With the tag published first, a failed marker write orphaned the
    # hand-off: the retry saw previousId == pinnedId and skipped the restart.
    mkdir -p "$stateDir"
    if ! write_marker "pending:$pinnedId"; then
      echo "crucible: could not write $markerFile; refusing hand-off (no tag moved, no restart issued)" >&2
      exit 1
    fi

    # Publish the pinned bytes under the constant tag the role units run. Tag
    # the image ID rather than the reference so a digest-pinned `image` needs
    # no special handling here.
    if ! podman tag "$pinnedId" "$CRUCIBLE_LOCAL_IMAGE"; then
      echo "crucible: could not tag $pinnedId as $CRUCIBLE_LOCAL_IMAGE" >&2
      exit 1
    fi
    echo "crucible: $CRUCIBLE_LOCAL_IMAGE -> $CRUCIBLE_IMAGE"

    if [ -n "$restartUnits" ]; then
      # try-restart: never START a server that is down (on a boot the role
      # unit is still queued behind this one, and it will run the local tag
      # itself). --no-block: this unit can be started from inside the switch
      # transaction, where the role unit may already carry a queued job. A
      # failure to enqueue takes the non-zero path (the marker already says
      # pending).

      # Is a server unit CONFIRMED not running? This is an allowlist inversion
      # on purpose. Naming the states to include (active, reloading, failed,
      # auto-restart) leaves a hole: a unit in plain `activating` — a stop
      # drain, a daemon-reload, a slow ExecStartPre — or one whose state
      # cannot be read at all (`unknown`) is dropped, runningUnits comes back
      # empty, and the script records `completed` for a hand-off it never
      # checked. Only the states systemd positively reports as stopped may be
      # skipped; everything else, including a probe that fails, is verified.
      # On a boot the role unit is genuinely inactive/dead (still queued
      # behind this one): skip it, because waiting for it here would deadlock
      # the switch transaction this unit may be running inside.
      unit_confirmed_stopped() { # unit name
        local _st _ss
        _st="$("$systemctl" show "$1" --property=ActiveState --value 2>/dev/null || echo unknown)"
        _ss="$("$systemctl" show "$1" --property=SubState --value 2>/dev/null || echo unknown)"
        # A unit waiting out RestartSec is coming back; never treat it as down.
        [ "$_ss" = auto-restart ] && return 1
        case "$_st" in
          inactive|dead|masked|not-found) return 0 ;;
          # active, reloading, activating, failed, unknown, anything else.
          *) return 1 ;;
        esac
      }

      runningUnits=""
      declare -A beforeTs currentTs currentState currentSubstate savedBeforeTs
      for _u in $restartUnits; do
        if ! unit_confirmed_stopped "$_u"; then
          runningUnits="$runningUnits $_u"
          currentTs[$_u]="$("$systemctl" show "$_u" --property=ExecMainStartTimestamp --value 2>/dev/null || echo none)"
          currentState[$_u]="$("$systemctl" show "$_u" --property=ActiveState --value 2>/dev/null || echo unknown)"
          currentSubstate[$_u]="$("$systemctl" show "$_u" --property=SubState --value 2>/dev/null || echo unknown)"
          beforeTs[$_u]="''${currentTs[$_u]}"
        fi
      done

      # A state file is written before the restart request. On a later run a
      # confirmed request resumes instead of killing the new instance; an
      # unconfirmed baseline is retried. A baseline is written before try-restart; requested is written after
      # systemd accepts the request. This makes a crash in between recoverable
      # without confusing an in-flight restart with a restart that never ran.
      handoffResume=0
      handoffPhase=""
      if [ -r "$handoffStateFile" ]; then
        _stateHeader="$(head -n 1 -- "$handoffStateFile" 2>/dev/null || true)"
        case "$_stateHeader" in
          "restart-requested:$pinnedId") handoffPhase="requested" ;;
          "handoff-baseline:$pinnedId") handoffPhase="baseline" ;;
        esac
        if [ -n "$handoffPhase" ]; then
          handoffResume=1
          while IFS= read -r _line; do
            case "$_line" in
              handoff-baseline:*|restart-requested:*) ;;
              *=*) savedBeforeTs["''${_line%%=*}"]="''${_line#*=}" ;;
            esac
          done < "$handoffStateFile"
        fi
      fi
      if [ "$handoffResume" -eq 1 ]; then
        for _u in $runningUnits; do
          if [ -z "''${savedBeforeTs[$_u]+x}" ]; then
            handoffResume=0
            break
          fi
          _state="''${currentState[$_u]}"
          _substate="''${currentSubstate[$_u]}"
          # Only a confirmed failed unit is a controlled-restart case. An
          # active unit with the old timestamp is not proof of a new process,
          # so a confirmed request remains resumable rather than being killed.
          if [ "$_state" = failed ] || [ "$_substate" = auto-restart ]; then
            handoffResume=0
            break
          fi
        done
      fi
      if [ "$handoffResume" -eq 1 ] && [ "$handoffPhase" = baseline ]; then
        # With only a baseline, an unchanged active old process means the
        # previous run died before it could enqueue the restart. If any unit
        # is activating or has a new timestamp, the request may be in flight;
        # resume instead of killing a process that may be loading weights.
        _baselineAllOldActive=1
        for _u in $runningUnits; do
          if [ "''${currentTs[$_u]}" != "''${savedBeforeTs[$_u]}" ] \
            || [ "''${currentState[$_u]}" != active ]; then
            _baselineAllOldActive=0
            break
          fi
        done
        if [ "$_baselineAllOldActive" -eq 1 ]; then
          handoffResume=0
        fi
      fi
      for _u in $runningUnits; do
        if [ "$handoffResume" -eq 1 ]; then
          beforeTs[$_u]="''${savedBeforeTs[$_u]}"
        else
          beforeTs[$_u]="''${currentTs[$_u]}"
        fi
      done

      if [ "$handoffResume" -eq 0 ]; then
        # Persist the baseline before asking systemd to restart. If this write
        # fails, do not issue a restart that a retry could not resume safely.
        if ! write_handoff_state "handoff-baseline"; then
          echo "crucible: could not record the hand-off baseline; refusing restart" >&2
          exit 1
        fi
        echo "crucible: restarting $restartUnits to load the new image"
        if ! "$systemctl" try-restart --no-block $restartUnits; then
          echo "crucible: restart of $restartUnits failed" >&2
          # The request was not confirmed, so a later run may make a controlled
          # retry instead of treating this as an in-flight hand-off.
          rm -f -- "$handoffStateFile" || true
          exit 1
        fi
        # The request is confirmed now. If this secondary write fails, keep
        # the baseline: a changed timestamp on retry proves progress, while
        # an unchanged active old process is safe to retry.
        if ! write_handoff_state "restart-requested"; then
          echo "crucible: could not record confirmed hand-off phase; will reconcile from process timestamps on retry" >&2
        fi
      else
        echo "crucible: resuming hand-off for $pinnedId without another restart"
      fi

      # --no-block returned when the job was ENQUEUED, not when it finished.
      # The completed marker may only be written once every running unit has
      # a new main process AND /health returns 200. A failed or auto-restarting
      # unit fails the hand-off immediately. A timeout leaves `pending:` and
      # handoff-state so a later run resumes a confirmed request without
      # another restart. A confirmed failed/auto-restarting unit or an
      # unconfirmed baseline gets a controlled restart. A failed try-restart
      # command clears its unconfirmed baseline for retry.
      # The default 1800 s wall-clock budget covers weight loading, including
      # time spent in curl. The pull unit's 2 h start timeout leaves margin for
      # the pull, stop drain, and health wait; both bounds are overridable for
      # the test harness.
      handoffWait=''${CRUCIBLE_HANDOFF_WAIT:-1800}
      handoffInterval=''${CRUCIBLE_HANDOFF_INTERVAL:-5}
      if [ -n "$runningUnits" ]; then
        # Use a wall-clock deadline: curl time and scheduler delays count just
        # like sleep time. Each probe gets only the remaining budget.
        handoffDeadline=$(( $( "$date" +%s ) + handoffWait ))
        while :; do
          now="$("$date" +%s)"
          if [ "$now" -ge "$handoffDeadline" ]; then
            echo "crucible: restarted units are not confirmed active within $handoffWait seconds or /health did not return 200; hand-off left pending" >&2
            # Keep handoff-state: a later run must resume this request rather
            # than killing an engine that may still be loading.
            exit 1
          fi
          remaining=$((handoffDeadline - now))
          probeTimeout=5
          if [ "$remaining" -lt "$probeTimeout" ]; then
            probeTimeout="$remaining"
          fi
          allNew=1
          anyFailed=0
          for _u in $runningUnits; do
            state="$("$systemctl" show "$_u" --property=ActiveState --value 2>/dev/null || echo unknown)"
            substate="$("$systemctl" show "$_u" --property=SubState --value 2>/dev/null || echo unknown)"
            ts="$("$systemctl" show "$_u" --property=ExecMainStartTimestamp --value 2>/dev/null || echo none)"
            # ActiveState alone is not readiness: podman can report a new main
            # process while the engine is still loading weights. Poll /health
            # even during activation, but require all three conditions below.
            if "$curl" --fail --silent --show-error --max-time "$probeTimeout" \
              -H "Host: $healthHostHeader" "$healthUrl" >/dev/null 2>&1; then
              healthOK=1
            else
              healthOK=0
            fi
            if [ "$state" = failed ] || [ "$substate" = auto-restart ]; then
              anyFailed=1
              allNew=0
            elif [ "$state" != active ] || [ "$ts" = "''${beforeTs[$_u]}" ] || [ "$ts" = none ] || [ "$healthOK" -eq 0 ]; then
              # Not up yet, still the pre-restart instance, or not healthy.
              allNew=0
            fi
          done
          if [ "$allNew" -eq 1 ]; then
            break
          fi
          if [ "$anyFailed" -eq 1 ]; then
            echo "crucible: a restarted unit is failed or in auto-restart; hand-off left pending" >&2
            exit 1
          fi
          now="$("$date" +%s)"
          if [ "$now" -ge "$handoffDeadline" ]; then
            echo "crucible: restarted units are not confirmed active within $handoffWait seconds or /health did not return 200; hand-off left pending" >&2
            exit 1
          fi
          remaining=$((handoffDeadline - now))
          sleepFor="$handoffInterval"
          if [ "$sleepFor" -gt "$remaining" ]; then
            sleepFor="$remaining"
          fi
          if [ "$sleepFor" -gt 0 ]; then
            sleep "$sleepFor"
          fi
        done
      fi

      # Only now is the hand-off complete, so only now does the marker stop
      # saying `pending:`. If this write fails, keep handoff-state and exit
      # nonzero: the next run must resume the verified hand-off rather than
      # issuing another restart. The marker write is atomic, so a crash cannot
      # leave an EMPTY marker that the skip path would read as "nothing owed".
      if ! write_marker "$pinnedId"; then
        echo "crucible: could not record the completed hand-off in $markerFile; hand-off left pending for a resume-only retry" >&2
        exit 1
      fi
      # The completed marker is authoritative. Cleanup failure must not turn a
      # completed hand-off back into a restart request on the next run.
      rm -f -- "$handoffStateFile" || true
    fi
    exit 0
  '';

  roleArgs =
    let
      # Profile defaults merged under host overrides: host keys win.
      env = effectiveEnvironment;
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
          "${publishAddress}:${toString cfg.port}:${toString cfg.port}"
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
        # can add tuning; modelName (when set) renders --model-id after
        # serveArgs, and the conflict assertion keeps the pair from naming
        # two IDs; --port must equal the published container port.
        ++ [
          runImage
          "/models"
          "--host"
          "0.0.0.0"
          "--port"
          (toString cfg.port)
        ]
        ++ profileEntry.serveArgs
        ++ lib.optionals (cfg.modelName != null) [ "--model-id" cfg.modelName ]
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
  imports = builtinModules;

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
      default = "ghcr.io/jaedync/crucible-strix-halo:v0.62.0@sha256:7eb1e6eb2646617dec8f30c7e57154876197a4b10e1b3f2670c0fd4bfbc11518";
      description = ''
        Full container-image reference, digest-pinned
        (name:tag@sha256:<digest>). With pull.enable = true the pull unit
        fetches it and publishes it under the constant local tag
        localhost/crucible:pinned that the role units run, so the digest is
        confined to the pull unit: a digest in the role unit's ExecStart would
        put the download inside the outage. With pull.enable = false the role
        units run this reference directly.
        A bare tag is allowed, but warned against in either pull mode
        (mutable: with pull.enable = true the offline fallback only means "a
        tag exists locally"; with pull.enable = false the role units run the
        mutable reference directly).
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
        <modelsBaseDir>/<modelProfile>/current when download.enable and
        download.toVersionedDir are both true, else
        <modelsBaseDir>/<modelProfile>. Required.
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
          revision = lib.mkOption {
            type = lib.types.str;
            description = ''
              Pinned revision: a full commit sha or a simple tag that is one
              safe directory-name component (must match
              [A-Za-z0-9][A-Za-z0-9._-]*: no '/', no leading '.', no
              whitespace). Ref names containing '/' are rejected at eval time
              when that profile is the active target revision; an explicit
              download.revision is checked instead.
              scripts/bump-crucible.sh resolves refs to commit shas.
            '';
          };
          exclude = lib.mkOption {
            type = lib.types.listOf lib.types.str;
            default = [ ];
            description = ''
              Reserved and not read by the fetch. Exclusions come from the
              host-wide `download.exclude`: a per-profile glob would silently
              change what a different profile fetches.
            '';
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
      description = ''
        The model catalog. Built-ins from nixos/profiles.json arrive at
        mkDefault priority, so they merge with host definitions instead of
        being replaced by them: a host setting one field of a built-in
        keeps the built-in's other fields, `environment` merges per key, and
        hosts may add new entries for packs the catalog does not carry.
      '';
    };

    port = lib.mkOption {
      type = lib.types.port;
      default = 8790;
      description = "Host port for the OpenAI-compatible endpoint (upstream's default; deliberately not halogen's 8731).";
    };

    modelName = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = ''
        The base model ID the OpenAI-compatible API serves (upstream's
        `--model-id NAME`). null (the default) keeps upstream behaviour:
        the first ID is the detected model name (e.g. `qwen3.8-flash-next`),
        falling back to `crucible`, and the server also accepts `crucible`
        and the family short aliases. A non-null value must be one safe
        token ([A-Za-z0-9][A-Za-z0-9._-]*): it is client-visible and is
        rendered verbatim into the role unit's argv. Do not also pass
        --model-id through profiles.<name>.serveArgs -- that combination
        is an eval error; serveArgs alone remains the per-profile escape
        hatch.
      '';
    };

    bindAddress = lib.mkOption {
      type = lib.types.str;
      default = "127.0.0.1";
      description = ''
        Address the published port binds. Loopback means 127.0.0.1, ::1
        (bracketed or bare), or localhost. IPv6 literals are bracketed in the
        -p spec automatically. A routable address requires apiKeyFile (eval
        error otherwise). Known caveat: rootless pasta's published-port
        forwarding may not bind a non-loopback address correctly; for a
        routable bind either verify on the host or put a reverse proxy in
        front of a loopback publish.
      '';
    };

    apiKeyFile = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      example = "/run/crucible-api-key";
      description = ''
        SOPS-provisioned API key file, mounted read-only and passed as
        --api-key-file. Required when bindAddress is not loopback. With a key
        file, every request except GET /health needs the key, even with the
        image's CRUCIBLE_CONTAINER_OPEN_BIND=1. The server refuses a key file
        owned by another user (exit 78); under rootless podman the container
        user root maps to the host user, so the module never passes --user and
        the file must be owned by the service user.

        A RUNTIME path string, written quoted:
        `apiKeyFile = "/run/crucible-api-key";`. Deliberately not a Nix
        path: a path literal (/run/crucible-api-key) is copied into the Nix
        store when it reaches the unit text, which would put the provisioned
        key world-readable in /nix/store and mount the store copy instead of
        the runtime file. An absolute path other than / is asserted at eval
        time.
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
              Override the active profile's pinned revision. Must be non-empty
              when set and a safe single directory-name component matching
              [A-Za-z0-9][A-Za-z0-9._-]* (full commit sha or simple tag; no
              '/', no leading '.', no whitespace), both eval errors otherwise:
              the revision names the tree under versions/ and the design
              mandates pinned revisions. scripts/bump-crucible.sh resolves
              refs to commit shas. Leave null to use the active profile's
              revision.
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
              Revision trees kept in steady state (after a successful flip and
              verified restart, the post-flip prune keeps the live tree plus at
              most versionsToKeep - 1 older marked rollback trees, so
              versionsToKeep total). Before a flip, the pre-flip prune protects
              the live tree, the tree being staged, and the last
              verified-restart tree in addition to up to versionsToKeep - 1
              older marked candidates, so the transient worst case is
              versionsToKeep + 2 marked trees during a reshuffle or on the
              failed-restart paths. 1 is legal and means "no rollback tree" —
              that removes instant rollback (the health gate's
              rollback-then-redeploy path needs the old tree).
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
        disables metrics. Metrics and the weights sync exist only in the
        versioned layout (download.enable and download.toVersionedDir both
        true); in unversioned or download-off mode this option is inert, and
        the module emits an eval warning when it is set.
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
          # Guarded rootless-user lookups: an undeclared user must produce
          # this diagnostic, not an "attribute missing" crash. NixOS itself
          # requires exactly one of isSystemUser/isNormalUser and a non-empty
          # group, and tmpfiles needs a real group name.
          rootlessUserPresent = lib.hasAttr cfg.user config.users.users;
          rootlessUser = if rootlessUserPresent then config.users.users.${cfg.user} else { };
          rootlessUserIsClassified =
            ((if (rootlessUser.isSystemUser or false) then 1 else 0)
              + (if (rootlessUser.isNormalUser or false) then 1 else 0)) == 1;
          rootlessUserComplete =
            rootlessUserPresent
            && (rootlessUser.uid or null) != null
            && rootlessUserIsClassified
            && ((rootlessUser.group or "") != "");
          # Only evaluate targetRevision's path-safety when it can be resolved:
          # an unknown profile with no download.revision is reported by the
          # modelProfile assertion alone, not by an early profile lookup throw.
          revisionCheckable = cfg.download.revision != null
            || builtins.hasAttr cfg.modelProfile cfg.profiles;
          # The profile name is interpolated into the weights paths
          # (<modelsBaseDir>/<modelProfile>/versions), so a host-added
          # catalog key must be as safe as a revision: one path component,
          # no traversal. The empty name is left to the known-profile
          # assertion, whose message lists the available profiles.
          profileIsSafe = builtins.match "[A-Za-z0-9][A-Za-z0-9._-]*" cfg.modelProfile != null;
          # The served model ID is client-visible text rendered verbatim
          # into the role unit's argv, so it gets the same one-safe-token
          # charset as revisions and profile names.
          modelNameIsSafe = cfg.modelName != null
            && builtins.match "[A-Za-z0-9][A-Za-z0-9._-]*" cfg.modelName != null;
          # The serveArgs-conflict check needs the active profile resolved;
          # an unknown profile is reported by the modelProfile assertion
          # alone, not by an early profile lookup throw (same guard as
          # revisionCheckable).
          modelNameCheckable = builtins.hasAttr cfg.modelProfile cfg.profiles;
          serveArgsCarryModelId =
            builtins.any (a: lib.hasPrefix "--model-id" a) profileEntry.serveArgs;
        in
        lib.optionals (halogenTreeVisible) [
          {
            assertion = !cfg.enable || !config.services.halogenFlash.enable;
            message = "services.crucible and services.halogenFlash are mutually exclusive: GTT memory is host-wide (amdgpu.gttsize) and each stack wants 50-120+ GiB of the same ~124 GiB usable pool. Disable one of them.";
          }
        ]
        ++ [
          {
            assertion = !cfg.enable || bindAddressIsWellFormed;
            message = "services.crucible.bindAddress ${lib.generators.toPretty {} cfg.bindAddress} is not a well-formed host. Give a host only (127.0.0.1, localhost, 0.0.0.0, ::1, [::1], 2001:db8::1) -- never a host:port pair, because the port comes from services.crucible.port; never an empty string, which podman reads as 'publish on every interface'; and never a malformed IPv6 literal like \":::\" (at most one \"::\", at most 8 groups of 1-4 hex digits).";
          }
          {
            assertion = !cfg.enable || isLoopbackBind || cfg.apiKeyFile != null;
            message = "services.crucible: bindAddress ${lib.generators.toPretty {} cfg.bindAddress} is not loopback (127.0.0.1, ::1, [::1], localhost); set services.crucible.apiKeyFile to a SOPS-provisioned key file, or bind loopback.";
          }
          {
            assertion = !cfg.enable || cfg.apiKeyFile == null
              || (lib.hasPrefix "/" cfg.apiKeyFile && cfg.apiKeyFile != "/");
            message = "services.crucible.apiKeyFile must be an absolute runtime path other than /: it is mounted into the container verbatim, so an empty or relative value would mount the wrong host path, and a Nix path literal would copy the provisioned key into the world-readable Nix store. Use a quoted string, e.g. apiKeyFile = \"/run/crucible-api-key\";";
          }
          # Guarded attrsOf lookup (nixpkgs convention): an undeclared user
          # must produce this diagnostic, not an "attribute missing" crash.
          {
            assertion = !cfg.enable || cfg.user == "root" || rootlessUserComplete;
            message = "services.crucible: user ${lib.generators.toPretty {} cfg.user} has no declared uid or an incomplete NixOS user declaration. Rootless podman needs XDG_RUNTIME_DIR=/run/user/<uid> and tmpfiles needs a real group; declare, e.g., users.groups.${cfg.user} = { }; users.users.${cfg.user} = { isSystemUser = true; uid = 27002; group = \"${cfg.user}\"; extraGroups = [ \"video\" \"render\" ]; }; -- the extraGroups carry the /dev/kfd and /dev/dri device access the rootless runtime needs (llm01 uses 27002 for ollama).";
          }
          {
            assertion = !cfg.enable || cfg.download.revision == null || cfg.download.revision != "";
            message = "services.crucible.download.revision must be non-empty: the design mandates pinned revisions. Leave it null to use the active profile's revision.";
          }
          {
            assertion = !cfg.enable || !revisionCheckable || revisionIsSafe;
            message = "services.crucible: target revision ${lib.generators.toPretty {} targetRevision} is not a safe single path component (must match [A-Za-z0-9][A-Za-z0-9._-]*: no '/', no leading '.', no whitespace, non-empty). Revisions name directories under versions/; commit shas and simple tags pass, and scripts/bump-crucible.sh resolves ref names to commit shas.";
          }
          {
            assertion = !cfg.enable || builtins.hasAttr cfg.modelProfile cfg.profiles;
            message = "services.crucible.modelProfile=${lib.generators.toPretty {} cfg.modelProfile} is not a known profile. Available: ${lib.concatStringsSep ", " profileNames}. Hosts may add entries to services.crucible.profiles.";
          }
          {
            assertion = !cfg.enable || cfg.modelProfile == "" || profileIsSafe;
            message = "services.crucible: modelProfile ${lib.generators.toPretty {} cfg.modelProfile} is not a safe single path component (must match [A-Za-z0-9][A-Za-z0-9._-]*: no '/', no leading '.', no whitespace). Profile names are interpolated into the weights directory (<modelsBaseDir>/<modelProfile>/versions), so a host-added catalog key must be one safe name.";
          }
          {
            assertion = !cfg.enable || cfg.modelName == null || modelNameIsSafe;
            message = "services.crucible.modelName ${lib.generators.toPretty {} cfg.modelName} is not a safe served model ID (must match [A-Za-z0-9][A-Za-z0-9._-]*: the base ID clients send in the model field and /v1/models lists, rendered verbatim into the role unit's argv; no whitespace, no '/', no leading '-').";
          }
          {
            assertion = !cfg.enable || cfg.modelName == null || !modelNameCheckable || !serveArgsCarryModelId;
            message = "services.crucible: modelName and the active profile's serveArgs both name a --model-id; pick one. modelName is the declared served ID (rendered after serveArgs); leaving it null lets profiles.<name>.serveArgs carry --model-id as raw argv.";
          }
          {
            assertion = !cfg.enable || (lib.hasPrefix "/" cfg.modelsBaseDir && cfg.modelsBaseDir != "/");
            message = "services.crucible.modelsBaseDir must be an absolute path other than /: the weights sync creates <modelsBaseDir>/<modelProfile>/versions as root, so an empty, relative, or / value would fetch into the filesystem root.";
          }
          {
            assertion = !cfg.enable || cfg.user == "root" || (lib.hasPrefix "/" cfg.podmanHome && cfg.podmanHome != "/");
            message = "services.crucible.podmanHome must be an absolute path other than / in rootless mode: it becomes the service user's HOME and a tmpfiles-managed directory, so an empty or relative value puts podman storage at an unpredictable path.";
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
      # revision changes. environment.etc because it is declarative and
      # always exists after activation — but note that it materialises as a
      # SYMLINK that every activation re-points, which is why the watch below
      # lives on the DIRECTORY, not on the file.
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

      # The trigger. Two mechanisms, because the intent file is a symlink
      # that every activation re-points:
      #
      # - The path unit watches the /etc/crucible DIRECTORY, not the file.
      #   environment.etc materialises the intent as a symlink into
      #   /etc/static, and setup-etc re-points that symlink (unlink + rename)
      #   on every activation while /etc/static itself moves to a new store
      #   path. An inotify watch added on the symlink FOLLOWS it at watch
      #   time and lands on an inode the next activation abandons, so
      #   PathChanged on the file would fire at most once in the system's
      #   life. The directory is a real, stable directory, and the rename
      #   that replaces the symlink inside it fires the watch on every
      #   switch (a no-change deploy re-points it too; the sync unit's
      #   no-op path makes that harmless).
      # - The timer backstops the watch: if it ever misses a change (an /etc
      #   that cannot be re-pointed, a lost watch), the sync still converges
      #   within the hour — and a sync that died mid-fetch (host reboot, a
      #   network outage past the StartLimit budget) is retried without
      #   waiting for the next deploy. Hourly rather than faster because
      #   every trigger spends one of the unit's StartLimitBurst=5/3600s
      #   budget, and a no-op run is pure overhead.
      systemd.paths."crucible-weights" = {
        description = "Watch the declared crucible weights intent";
        wantedBy = [ "multi-user.target" ];
        pathConfig = {
          PathChanged = "/etc/crucible";
          Unit = "crucible-weights.service";
        };
      };

      systemd.timers."crucible-weights" = {
        description = "Periodic crucible weights sync backstop";
        wantedBy = [ "multi-user.target" ];
        timerConfig = {
          OnCalendar = "hourly";
          Unit = "crucible-weights.service";
        };
      };
    })
    # The pull unit. Runs only when the pull is enabled; the role units are
    # already ordered after it (Task 3), so this fills in the other side of
    # the soft dependency.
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
          # Holds published-image-id and handoff-state, which keep a failed
          # restart recoverable without repeatedly killing a loading engine.
          # Deliberately NOT cfg.podmanHome: that is the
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
            "CRUCIBLE_HEALTH_URL=${healthUrl}"
            "CRUCIBLE_HEALTH_HOST=${healthHostHeader}"
          ];
          ExecStart = pkgs.writeShellScript "crucible-pull" pullScript;
          # The image is the engine only (no weights); generous but bounded
          # well below the weight-fetch timeout on the sync unit.
          TimeoutStartSec = "2h";
          # A failed oneshot IS restarted by Restart=on-failure: a pull killed
          # by TimeoutStartSec still retries on a bounded schedule and then
          # settles `failed`.
          Restart = "on-failure";
          RestartSec = "60";
        };
        # Bound the retry storm without resetting the window before a slow
        # handoff can finish. A start may consume the full 2 h TimeoutStartSec;
        # ten starts can therefore span 18h09m (nine 2 h runs plus nine 60 s
        # RestartSec delays). A 21 h window keeps StartLimitBurst=10 effective
        # for that worst case while still allowing later recovery.
        unitConfig = {
          StartLimitBurst = 10;
          StartLimitIntervalSec = "21h";
        };
      };
    })
    (lib.mkIf (cfg.enable && imageParts.digest == "") {
      warnings = [
        (if cfg.pull.enable then
          ''
            services.crucible.pull is enabled but services.crucible.image
            (${cfg.image}) is not digest-pinned. The pull unit fetches a mutable
            tag, so the container that starts is whatever the registry served at
            that moment — not necessarily the release that was reviewed — and the
            "already in local storage" fallback is a guess rather than a proof.
            Pin it as `name:tag@sha256:<digest>` (scripts/bump-crucible.sh writes
            this form) or disable the pull.''
        else
          ''
            services.crucible.image (${cfg.image}) is not digest-pinned and
            services.crucible.pull is disabled: the role units run this reference
            directly, so the container that starts is whatever the registry
            served at that moment — not necessarily the release that was
            reviewed. Pin it as `name:tag@sha256:<digest>`
            (scripts/bump-crucible.sh writes this form).''
        )
      ];
    })
    # Rootless mode support: linger keeps /run/user/<uid> alive for podman,
    # subuid/subgid ranges are REQUIRED by rootless podman (auto-allocation
    # only defaults on for isNormalUser — a system user like ollama needs
    # this), and tmpfiles gives the user ownership of its storage. The
    # weights dir ownership is layout-dependent (see the rules below):
    # root-owned in the versioned layout, service-user-owned in the
    # unversioned one. Same block as halogen's, with the profile dir
    # instead of the flat models dir.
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
      ]
      # Who owns the weights directory depends on who writes it.
      # VERSIONED mode: the root weights-sync unit owns everything under
      # profileDir -- versions/, the current symlink and the completion
      # markers are root-written sync state. Handing them to the service
      # user would let that account replace the very trees and markers that
      # gate what the server is served, so the directory stays root-owned
      # 0755: world-readable, which is what the rootless container needs to
      # read the weights, and NOT writable by the service account.
      # UNVERSIONED mode: the role unit's own ExecStartPre fetch runs as the
      # service user, so there the service user owns the directory, and Z
      # fixes ownership recursively while mode '-' leaves existing modes
      # alone: forcing 0755 recursively here would make the weights and
      # .cache world-readable (and directories world-executable).
      ++ lib.optionals (!versionedActive) [
        "d ${profileDir} 0755 ${cfg.user} ${config.users.users.${cfg.user}.group} - -"
        "Z ${profileDir} - ${cfg.user} ${config.users.users.${cfg.user}.group} - -"
      ]
      ++ lib.optionals versionedActive [
        "d ${profileDir} 0755 root root - -"
      ];
    })
    (lib.mkIf (cfg.enable && cfg.metricsTextfileDir != "" && !versionedActive) {
      warnings = [
        ''
          services.crucible.metricsTextfileDir (${cfg.metricsTextfileDir}) is
          set but metrics are only written by the versioned weights sync unit,
          which is inactive (download.enable and download.toVersionedDir must
          both be true). The setting is inert in unversioned or download-off
          mode.''
      ];
    })
    (lib.mkIf (cfg.enable && cfg.openFirewall) {
      networking.firewall.allowedTCPPorts = [ cfg.port ];
    })
  ];
}
