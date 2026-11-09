{ config, ... }: {
  virtualisation = {
    podman = {
      enable = true;
      autoPrune.enable = true;
      dockerCompat = true;
      defaultNetwork.settings.dns_enabled = true;
    };

    oci-containers.backend = "podman";
    oci-containers.containers.kitchenowl = {
      # v0.8.1
      image = "tombursch/kitchenowl@sha256:6a048135399691da25aec04ea107666cb7ce8eb46f5fed9a46a5ac254fe23073";
      ports = [ "127.0.0.1:3043:8080" ];
      environmentFiles = [
        config.sops.secrets."services/kitchenowl/jwt-secret".path
      ];
      volumes = [
        "/var/lib/kitchenowl:/data"
      ];
    };
  };

  systemd.tmpfiles.rules = [
    # Since v0.8.1 the entrypoint chowns /data to its in-image kitchenowl user
    # (uid 1000) and drops root; matching it keeps tmpfiles from undoing that.
    "d /var/lib/kitchenowl 0755 1000 1000 -"
  ];

  services.caddy.virtualHosts."kitchenowl.niko.ink" = {
    useACMEHost = "niko.ink";
    extraConfig = ''
      import security-headers
      import auth-public
      reverse_proxy localhost:3043
    '';
  };
}
