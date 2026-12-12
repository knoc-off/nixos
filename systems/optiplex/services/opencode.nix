# knoff's cjo as a headless opencode server, for the other tailnet devices:
#   opencode --server https://optiplex.tail.niko.ink:4096
# or the same URL in a browser. /api/* wants basic auth, user `opencode`,
# password the shared `rcjo` secret; the web UI shell itself is open.
# opencode listens on loopback only; Caddy adds TLS and the firewall keeps
# the port to tailscale0.
{
  config,
  pkgs,
  self,
  ...
}:
let
  envFile = config.sops.templates."cjo-serve.env".path;
  publicPort = 4096;
  servePort = 4097;
  project = "/home/knoff/project";
in
{
  sops.secrets.rcjo.sopsFile = self.lib.sharedSecrets;
  sops.templates."cjo-serve.env" = {
    content = "OPENCODE_SERVER_PASSWORD=${config.sops.placeholder.rcjo}";
    owner = "knoff";
  };

  # Starts the user manager at boot, so the server runs without a login.
  users.users.knoff.linger = true;
  systemd.tmpfiles.rules = [ "d ${project} 0755 knoff users -" ];

  home-manager.users.knoff =
    { config, ... }:
    let
      cfg = config.programs.cj;
      cjo = self.packages.${pkgs.stdenv.hostPlatform.system}.cjo.override {
        inherit (cfg) proxyUrl work;
      };
    in
    {
      systemd.user.services.cjo-serve = {
        Unit.Description = "cjo: opencode server for the tailnet";
        Service = {
          ExecStart = "${cjo}/bin/cjo --name serve --serve ${toString servePort} ${project}";
          EnvironmentFile = envFile;
          # The jail strictly forwards TERM, which systemd does not set.
          Environment = [ "TERM=dumb" ];
          Restart = "on-failure";
          RestartSec = 5;
        };
        Install.WantedBy = [ "default.target" ];
      };
    };

  services.caddy.virtualHosts."optiplex.tail.niko.ink:${toString publicPort}" = {
    useACMEHost = "optiplex.tail.niko.ink";
    extraConfig = ''
      reverse_proxy localhost:${toString servePort}
    '';
  };
  networking.firewall.interfaces.tailscale0.allowedTCPPorts = [ publicPort ];
}
