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
