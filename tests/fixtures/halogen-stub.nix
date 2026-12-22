# Minimal stand-in for halogen-flash-flake's module, used by
# tests/test-eval-errors.sh when the sibling repo is absent (as in CI).
#
# Crucible's mutual-exclusion assert reads exactly two things from the
# halogen tree: the option path services.halogenFlash must exist
# (lib.hasAttrByPath), and services.halogenFlash.enable. This stub declares
# both — plus modelsDir, which the test sets — so the assert has the same
# teeth it has when the real module is present. It deliberately declares
# nothing else: if crucible ever reads more of the halogen option surface,
# the eval fails loudly here instead of silently skipping the case.
{ lib, ... }:

{
  options.services.halogenFlash = {
    enable = lib.mkEnableOption "halogen flash inference server (test stub)";
    modelsDir = lib.mkOption {
      type = lib.types.str;
      default = "/var/lib/halogen-models";
      description = "Model directory (test stub).";
    };
  };
}