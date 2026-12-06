{ ... }:
{
  nixos =
    {
      pkgs,
      inputs,
      ...
    }:
    let
      upkgs = inputs.nixpkgs-unstable.legacyPackages.${pkgs.stdenv.hostPlatform.system};
    in
    {
      services.crowdsec = {
        enable = true;
        package = upkgs.crowdsec;
        autoUpdateService = true;

        # caddy access logs are group-readable by caddy only.
        extraGroups = [ "caddy" ];

        hub.collections = [
          "crowdsecurity/caddy"
          "crowdsecurity/sshd"
          "crowdsecurity/linux"
          "crowdsecurity/base-http-scenarios"
        ];

        settings = {
          config = {
            # The pre-26.11 module kept everything (crowdsec.db, hub, both
            # credential files) in /var/lib/crowdsec/state; the rewrite defaults
            # to .../data. Pointing data_dir at the old place keeps the database,
            # the registered bouncer and the CAPI registration.
            config_paths.data_dir = "/var/lib/crowdsec/state";
            # port 8081 -- Trilium occupies 8080
            api.server = {
              enable = true;
              listen_uri = "127.0.0.1:8081";
              online_client.credentials_path = "/var/lib/crowdsec/state/online_api_credentials.yaml";
            };
          };

          parsers.s02Enrich = [
            {
              name = "custom/tailnet-whitelist";
              description = "Whitelist trusted tailnet subnets";
              whitelist = {
                reason = "Trusted tailnet peer";
                cidr = [
                  "100.64.0.0/10"
                  "fd7a:115c:a1e0::/48"
                ];
              };
            }
          ];

          acquisitions = [
            {
              filenames = [ "/var/log/caddy/access-*.log" ];
              labels.type = "caddy";
            }
            {
              source = "journalctl";
              journalctl_filter = [ "_SYSTEMD_UNIT=sshd.service" ];
              labels.type = "syslog";
            }
          ];

          profiles = [
            {
              name = "default_ip_remediation";
              filters = [ "Alert.Remediation == true && Alert.GetScope() == \"Ip\"" ];
              decisions = [
                {
                  type = "ban";
                  duration = "24h";
                }
              ];
              on_success = "break";
            }
          ];
        };
      };

      # nftables mode -- kernel has nf_tables but lacks ip_set and nft_ct/nft_log,
      # so iptables mode and networking.nftables both fail. set-only=false lets
      # the bouncer create its own table via netlink.
      services.crowdsec-firewall-bouncer = {
        enable = true;
        registerBouncer.enable = true;
        settings = {
          mode = "nftables";
          api_url = "http://127.0.0.1:8081/";
          nftables.ipv4.set-only = false;
          nftables.ipv6.set-only = false;
        };
      };

      # The bouncer races crowdsec at boot, exits 1 before LAPI is up.
      systemd.services.crowdsec-firewall-bouncer = {
        after = [ "crowdsec.service" ];
        requires = [ "crowdsec.service" ];
        serviceConfig = {
          Restart = "on-failure";
          RestartSec = "10s";
        };
      };

      # The 26.11 module rewrite made the old workarounds here obsolete: it links
      # /etc/crowdsec/config.yaml itself (so cscli finds the LAPI DB), and the
      # bouncer-register unit no longer declares a `crowdsec` StateDirectory.
    };
}
