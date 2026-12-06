# Anthropic/OpenAI-compatible endpoint over the tailnet, backed by this
# host's own Claude Code subscription (see compat-proxy.nix in the private input for the
# actual service, credential handling and usage-window session pings).
#
# Two paths on the same vhost, both tailnet-only:
#   /ai      -> LiteLLM (services/misc/litellm.nix), OpenAI *and* Anthropic
#               shaped requests both work here.
#   /ai-raw  -> compat-proxy directly. For native Anthropic clients (opencode,
#               Zed, anything setting ANTHROPIC_BASE_URL) that don't need
#               LiteLLM's translation layer, which can drop Anthropic-only
#               request fields on the way through.
#   /jev     -> TypeSafe's System One endpoint with the key added by Caddy,
#               for clients that must not hold it (userscripts on the phone).
#               POST the same JSON body as the upstream API.
#
# No API-key check at any layer -- compat-proxy never reads inbound headers,
# and LiteLLM has no master_key configured, so it accepts any bearer token as
# valid. Anything that can reach the tailnet can spend this host's Claude
# subscription quota and the Jev key; the Caddy tailnet-only firewall rule
# (default.nix) is the only access control.
{ config, ... }:
{
  sops.templates."caddy-jev.env" = {
    content = ''
      JEV_API_KEY=${config.sops.placeholder."jev/api-key"}
    '';
    restartUnits = [ "caddy.service" ];
  };
  services.caddy.environmentFile = config.sops.templates."caddy-jev.env".path;

  services.compat-proxy = {
    enable = true;
    ntfyTokenFile = config.sops.secrets."services/ntfy/publish-token".path;
    token.expiresAt = 1821299396000;
  };

  # LiteLLM >= 1.108 refuses to start with no master_key. Keyless is the
  # intended design here (see the header), so opt back in explicitly.
  services.litellm.settings.general_settings.dangerously_permit_weak_or_unset_master_key = true;

  services.caddy.virtualHosts."optiplex.tail.niko.ink" = {
    useACMEHost = "optiplex.tail.niko.ink";
    extraConfig = ''
      handle_path /ai/* {
        reverse_proxy localhost:${toString config.services.compat-proxy.litellmPort}
      }
      handle_path /ai-raw/* {
        reverse_proxy localhost:${toString config.services.compat-proxy.port}
      }
      # The JSON content type is the cross-site guard: a web page can only
      # send it after a CORS preflight, which lands on the 415 below.
      @jev {
        path /jev
        method POST
        header Content-Type application/json*
      }
      handle @jev {
        rewrite * /v1/systemone
        reverse_proxy https://api.typesafe.ai {
          header_up Authorization "Bearer {env.JEV_API_KEY}"
        }
      }
      respond /jev* 415
    '';
  };
}
