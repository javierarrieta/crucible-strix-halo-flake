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
  download ? true,
  repo ? null,
  versionsToKeep ? 2,
  metricsDir ? "",
  bind ? null,
  apiKeyFile ? null,
  allowedHosts ? null,
  extraRunArgs ? [ ],
  exclude ? [ ],
  # Host-level served model ID (services.crucible.modelName): rendered as
  # `--model-id NAME` in the role unit's serve argv. null leaves upstream's
  # default (the detected model name) in place.
  modelName ? null,
  modelsBaseDir ? "/var/lib/crucible-models",
  # Host-level `environment` entries, merged over the active profile's. Used
  # to pin the merge precedence: a host key that collides with a profile key
  # must render the HOST value.
  envOverride ? { },
  # openFirewall is gated (default false); pass true/false to pin both sides
  # of the gate rather than only the open one.
  openFirewall ? null,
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
          modelsBaseDir = modelsBaseDir;
          modelProfile = profile;
          download = {
            enable = download;
            toVersionedDir = toVersioned;
            versionsToKeep = versionsToKeep;
          } // (if rev != null then { revision = rev; } else { }) // (
            if repo != null then { inherit repo; } else { }
          ) // (
            if exclude != [ ] then { inherit exclude; } else { }
          );
          metricsTextfileDir = metricsDir;
        } // (if image != null then { inherit image; } else { }) // (
          if pull != null then { pull.enable = pull; } else { }
        ) // (if user != null then { inherit user; } else { }) // (
          if bind != null then { bindAddress = bind; } else { }
        ) // (if apiKeyFile != null then { inherit apiKeyFile; } else { }) // (
          if allowedHosts != null then { inherit allowedHosts; } else { }) // (
          if extraRunArgs != [ ] then { inherit extraRunArgs; } else { }) // (
          if modelName != null then { inherit modelName; } else { }
        ) // (
          if envOverride != { } then { environment = envOverride; } else { }
        ) // (if openFirewall != null then { openFirewall = openFirewall; } else { });
      }
      # A complete valid rootless declaration on purpose: a bare
      # `users.users.<u>.uid` fails pinned nixpkgs' "exactly one of
      # isSystemUser/isNormalUser" assertion and renders an empty tmpfiles
      # group. Hosts pin a real id (llm01: 27002), so the harness does too.
      (lib.optionalAttrs (user != null) {
        users.groups.${user} = { };
        users.users.${user} = {
          isSystemUser = true;
          uid = 27002;
          group = user;
        };
      })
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
      # Uppercase, `-` -> `_`: the Task 4-5 pins grep `CRUCIBLE_CFG_*` /
      # `CRUCIBLE_WEIGHTS_*` / `CRUCIBLE_PULL_*` prefixes, so the casing is
      # part of the harness contract.
      p = lib.strings.toUpper (builtins.replaceStrings [ "-" ] [ "_" ] name);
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
  timerUnit = ev.config.systemd.timers."crucible-weights" or { };
  timerCfg = timerUnit.timerConfig or { };
in
''
  ### PROFILE=${profile} TOVERSIONED=${if toVersioned then "true" else "false"} DOWNLOAD=${if download then "true" else "false"}
  OPEN_FIREWALL=${if ev.config.services.crucible.openFirewall then "true" else "false"}
  FIREWALL_ALLOWED_TCP=${builtins.toString (ev.config.networking.firewall.allowedTCPPorts or [ ])}
  PINNED_IMAGE=${ev.config.services.crucible.image}
  RUN_IMAGE=${if ev.config.services.crucible.pull.enable then "local" else "pinned"}
  ${dumpUnit "crucible"}
  ${dumpUnit "crucible-weights"}
  ${dumpUnit "crucible-pull"}
  ### PATH crucible-weights
  PATH_description=${pathUnit.description or ""}
  PATH_wantedBy=${builtins.toString (pathUnit.wantedBy or [ ])}
  ${dumpSection "PATH_CFG" pathCfg}
  ### TIMER crucible-weights
  TIMER_description=${timerUnit.description or ""}
  TIMER_wantedBy=${builtins.toString (timerUnit.wantedBy or [ ])}
  ${dumpSection "TIMER_CFG" timerCfg}
  ### ETC
  ETC_TARGET=${ev.config.environment.etc."crucible/target-revision".text or "<none>"}
''
