# knoff on any host, headless included: home-manager wiring, identity and the
# terminal profile. users/knoff.nix adds the desktop half on top. The system
# account (users.users.knoff) is declared by each host.
{
  inputs,
  self,
}:
{
  nixos =
    { upkgs, ... }:
    let
      user = "knoff";
    in
    {
      imports = [
        inputs.home-manager.nixosModules.home-manager
      ];

      home-manager = {
        backupFileExtension = "bak";
        useGlobalPkgs = true;
        useUserPackages = true;
        extraSpecialArgs = { inherit self inputs upkgs; };

        users.${user} = {
          imports = [
            self.homeModules.profiles.terminal
          ];

          programs.git.settings.user = {
            name = user;
            email = "selby@niko.ink";
          };

          home = {
            username = user;
            homeDirectory = "/home/${user}";
            stateVersion = "23.05";
          };

          systemd.user.startServices = "sd-switch";
        };
      };
    };
}
