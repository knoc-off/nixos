# Sieve, the label-filtering RSS reader (sieve/ in the private input), at
# https://sieve.optiplex.tail.niko.ink. sieved has no auth of its own, so
# loopback + this tailnet-only vhost is the access control (same as anki.nix).
# The name also needs its MagicDNS record in oink's headscale.nix.
{ config, ... }:
let
  ph = name: config.sops.placeholder.${name};
  port = 8090;
in
{
  sops.secrets."services/sieve/jev-api-key" = { };
  sops.secrets."services/sieve/voyage-api-key" = { };
  sops.templates."sieve.env" = {
    content = ''
      JEV_API_KEY=${ph "services/sieve/jev-api-key"}
      VOYAGE_API_KEY=${ph "services/sieve/voyage-api-key"}
    '';
    restartUnits = [ "sieve.service" ];
  };

  services.sieve = {
    enable = false;
    listenAddr = "127.0.0.1:${toString port}";
    environmentFile = config.sops.templates."sieve.env".path;
    settings = {
      # compat-proxy on this same host (services/ai.nix); no key needed.
      ANTHROPIC_BASE_URL = "http://127.0.0.1:${toString config.services.compat-proxy.port}";
      DAILY_CAP_USD = "1.00";
    };
  };

  services.caddy.virtualHosts."sieve.optiplex.tail.niko.ink" = {
    useACMEHost = "sieve.optiplex.tail.niko.ink";
    extraConfig = ''
      reverse_proxy localhost:${toString port}
    '';
  };
}
