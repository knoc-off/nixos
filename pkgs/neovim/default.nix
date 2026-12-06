# Neovim configuration built via nixvim
{
  lib,
  pkgs,
  inputs,
  vimUtils,
  fetchFromGitHub,
}:
let
  myLib = import ../../lib { inherit lib; };
  inherit (myLib) color-lib math rustAnalyzerSettings;
  theme = import ../../theme.nix { inherit lib color-lib; };

  neovim-plugins = import ./plugins-overlay.nix { inherit vimUtils fetchFromGitHub inputs; };

  customPkgs = import inputs.nixpkgs-unstable {
    system = pkgs.stdenv.hostPlatform.system;
    config = {
      allowUnfree = true;
    };
    overlays = [
      inputs.nixneovimplugins.overlays.default
      neovim-plugins.overlay
      # hadolint 2.15.1 on nixos-unstable fails to build (spdx and
      # language-docker: Cabal-8010, missing Cabal-syntax) and took every
      # desktop toplevel down with it in nix-autobuild. Stable's 2.14.0 is cached.
      # TODO: drop once nixos-unstable's hadolint builds again.
      (_: _: { inherit (pkgs) hadolint; })
    ];
  };

  nixvim = inputs.nixvim.legacyPackages.${pkgs.stdenv.hostPlatform.system};
in
nixvim.makeNixvimWithModule {
  pkgs = customPkgs;
  extraSpecialArgs = { inherit color-lib theme rustAnalyzerSettings; };
  module = {
    imports = [ ./configurations/minimal.nix ];
    package = inputs.neovim-nightly-overlay.packages.${pkgs.stdenv.hostPlatform.system}.default;
  };
}
