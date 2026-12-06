{ ... }: {
  home =
    {
      config,
      lib,
      ...
    }:
    {
      home = {
        file = {
          mnt = {
            recursive = true;
            source = config.lib.file.mkOutOfStoreSymlink "/run/media/${config.home.username}";
          };

          nixos = {
            recursive = true;
            source = config.lib.file.mkOutOfStoreSymlink "/etc/nixos/";
          };
        };

        sessionVariables = {
          # Lets `sops` edit what this host can read, using the host's own key.
          SOPS_AGE_KEY_CMD = "sudo cat /var/lib/sops-nix/key.txt";

          XDG_CURRENT_DESKTOP = "Hyprland";
          XDG_SESSION_DESKTOP = "Hyprland";
          XDG_SESSION_TYPE = "wayland";

          XDG_CACHE_HOME = "\${HOME}/.cache";
          XDG_CONFIG_HOME = "\${HOME}/.config";
          XDG_BIN_HOME = "\${HOME}/.local/bin";
          XDG_DATA_HOME = "\${HOME}/.local/share";
        };
      };
    };
}
