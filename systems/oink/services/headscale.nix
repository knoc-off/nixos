# Headscale control plane + embedded DERP relay. Runs on the public hub
# (oink). Tailscale clients on every node point at https://headscale.niko.ink
# (reverse-proxied by Caddy on :443). MagicDNS serves the niko.ink service
# names to tailnet IPs via extra_records, replacing the old dnsmasq split DNS.
#
# extra_records values come from lib/tailnet.nix, the single source of truth for
# Headscale-assigned tailnet IPs. Headscale allocates from 100.64.0.0/10 in
# registration order; after enrolling a node run `headscale nodes list` and
# correct the entry there, not here.
{ self, ... }:
let
  inherit (self.lib) tailnet;
in
{
  services.headscale = {
    enable = true;
    address = "127.0.0.1";
    port = 8085;

    settings = {
      server_url = "https://headscale.niko.ink";

      # Fully self-hosted relay: enable the embedded DERP and drop the
      # default upstream (Tailscale-operated) DERP map.
      derp = {
        urls = [ ];
        server = {
          enabled = true;
          region_id = 999;
          region_code = "headscale";
          region_name = "Headscale Embedded DERP";
          stun_listen_addr = "0.0.0.0:3478";
          private_key_path = "/var/lib/headscale/derp_server_private.key";
        };
      };

      dns = {
        magic_dns = true;
        override_local_dns = true;
        base_domain = "tail.niko.ink";
        nameservers.global = [
          "1.1.1.1"
          "9.9.9.9"
        ];

        # Routing domain: outranks the `~.` that tailscale0 and the work VPN
        # both claim, so extra_records win instead of racing.
        search_domains = [ "niko.ink" ];

        # Split-horizon: tailnet members resolve these service names to the
        # node that serves them; everything else falls through to the global
        # resolvers (so public names like ntfy.niko.ink keep hitting the
        # public IP). A/AAAA only — the sole record types MagicDNS processes.
        extra_records = [
          # home (Home Assistant) is served locally by the Pi.
          {
            name = "home.niko.ink";
            type = "A";
            value = tailnet.rpi-4b-plus;
          }
          # z2m (Zigbee2MQTT frontend, token-gated) also served locally by the Pi.
          {
            name = "z2m.niko.ink";
            type = "A";
            value = tailnet.rpi-4b-plus;
          }
          # kitchenowl + notes run on the hub; tailnet clients reach the hub
          # over the tailnet so Caddy sees a trusted source and skips OAuth.
          {
            name = "kitchenowl.niko.ink";
            type = "A";
            value = tailnet.oink;
          }
          {
            name = "notes.niko.ink";
            type = "A";
            value = tailnet.oink;
          }
          # anki-sync-server on optiplex. MagicDNS only auto-names a node's
          # own hostname (optiplex.tail.niko.ink); a subdomain of that still
          # needs its own record, same as any other service name here.
          {
            name = "anki.optiplex.tail.niko.ink";
            type = "A";
            value = tailnet.optiplex;
          }
          # Sieve RSS reader on optiplex (systems/optiplex/services/sieve.nix).
          {
            name = "sieve.optiplex.tail.niko.ink";
            type = "A";
            value = tailnet.optiplex;
          }
          # No mc.niko.ink record on purpose: Gate on the hub is the only
          # player-facing entrypoint, and optiplex's firewall only accepts the
          # game port from Gate's address. A split-horizon record here would
          # create a second path that the firewall would then reject anyway.
        ]
        # nixflix web UIs (optiplex's services/usenet.nix).
        ++
          map
            (s: {
              name = "${s}.optiplex.tail.niko.ink";
              type = "A";
              value = tailnet.optiplex;
            })
            [
              "sonarr"
              "radarr"
              "prowlarr"
              "sabnzbd"
              "jellyfin"
            ];
      };
    };
  };
}
