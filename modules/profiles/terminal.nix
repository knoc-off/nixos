# Everything I use in a shell, and nothing that needs a display, so it is safe
# on a headless host. A user file imports this instead of the modules listed
# here: importing one of them a second time defines its settings twice, which
# doubles every list- and lines-typed one.
{ self, ... }:
{
  home =
    { pkgs, lib, ... }:
    {
      imports = [
        self.homeModules.cli-tools
        self.homeModules.pueue

        self.homeModules.shell
        self.homeModules.scripts
        self.homeModules.fish

        self.homeModules.yazi

        self.homeModules.editor
        # The neovim Rust LSP runs through lspmux-attach.
        self.homeModules.lspmux

        self.homeModules.cj

        self.homeModules.git
        self.homeModules.starship
      ];

      programs = {
        cj.enable = lib.mkDefault true;
        nix-index.enable = true;
        home-manager.enable = true;
      };

      home.packages = with pkgs; [
        self.packages.${pkgs.stdenv.hostPlatform.system}.neovim

        usbutils
        watchexec

        sops # should maybe source this package somewhere common.
      ];
    };
}
