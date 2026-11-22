# Usenet acquisition stack via nixflix: Prowlarr (indexers) -> Sonarr/Radarr
# -> SABnzbd. nixflix wires the apps together through their REST APIs
# (indexer sync, download client, categories, root folders), so nothing has
# to be clicked through in the UIs. Recyclarr keeps the TRaSH profiles synced.
#
# Completed downloads and the library share the /srv/media filesystem (the
# HDD, see default.nix) so imports are hardlinks/atomic renames instead of
# copies. SABnzbd's incomplete dir is on the NVMe (/srv/cache): download,
# par2 and unpack churn stays on flash and the HDD sees one sequential write
# per release.
#
# Secrets are { _secret = path; } refs: nixflix reads them as root
# (LoadCredential / ExecStartPre=+), so plain root-owned sops secrets work
# and no sops template is needed.
{
  config,
  inputs,
  lib,
  pkgs,
  ...
}:
let
  domain = "optiplex.tail.niko.ink";
  secret = name: { _secret = config.sops.secrets.${name}.path; };
in
{
  imports = [ inputs.nixflix.nixosModules.default ];

  sops.secrets = lib.genAttrs [
    "services/sonarr/api-key"
    "services/sonarr/password"
    "services/radarr/api-key"
    "services/radarr/password"
    "services/prowlarr/api-key"
    "services/prowlarr/password"
    "services/sabnzbd/api-key"
    "services/sabnzbd/nzb-key"
    "services/sabnzbd/password"
    "services/indexers/nzbgeek/api-key"
    "services/indexers/nzbfinder/api-key"
    "services/indexers/drunkenslug/api-key"
    "services/indexers/ninjacentral/api-key"
    "services/usenet/frugal/username"
    "services/usenet/frugal/password"
    "services/usenet/bulknews/username"
    "services/usenet/bulknews/password"
    "services/jellyfin/api-key"
    "services/jellyfin/password"
  ] (_: { });

  nixflix = {
    enable = true;
    mediaDir = "/srv/media";
    downloadsDir = "/srv/media/downloads";
    mediaUsers = [ "tv" ];

    # Only for the vhosts nixflix generates; certificates come from
    # caddy-common's lego DNS-01 via the useACMEHost overrides below.
    caddy = {
      enable = true;
      inherit domain;
      tls.enable = true;
    };

    sonarr = {
      enable = true;
      config = {
        apiKey = secret "services/sonarr/api-key";
        hostConfig.password = secret "services/sonarr/password";
      };
    };

    radarr = {
      enable = true;
      config = {
        apiKey = secret "services/radarr/api-key";
        hostConfig.password = secret "services/radarr/password";
      };
    };

    prowlarr = {
      enable = true;
      config = {
        apiKey = secret "services/prowlarr/api-key";
        hostConfig.password = secret "services/prowlarr/password";
        # Prowlarr tests every indexer on add, so a wrong key fails
        # prowlarr-config. `name` must match a Prowlarr schema; anything else
        # uses schemaName = "Generic Newznab" with its own baseUrl.
        indexers = [
          {
            name = "NZBgeek";
            apiKey = secret "services/indexers/nzbgeek/api-key";
          }
          {
            name = "NZBFinder";
            apiKey = secret "services/indexers/nzbfinder/api-key";
          }
          {
            name = "DrunkenSlug";
            apiKey = secret "services/indexers/drunkenslug/api-key";
          }
          {
            name = "NinjaCentral";
            apiKey = secret "services/indexers/ninjacentral/api-key";
          }
        ];
      };
    };

    usenetClients.sabnzbd = {
      enable = true;
      settings = {
        misc = {
          api_key = secret "services/sabnzbd/api-key";
          nzb_key = secret "services/sabnzbd/nzb-key";
          username = "tv";
          password = secret "services/sabnzbd/password";
          download_dir = "/srv/cache/sabnzbd-incomplete";
        };
        # Both use the same Frugal account. The bonus server sits on a
        # different backbone (UsenetFarm), so it fills articles missing from
        # the main one; priority 1 + optional keeps it as a fallback only,
        # which matters because it has a monthly data cap.
        servers =
          let
            frugal = {
              port = 563;
              ssl = true;
              username = secret "services/usenet/frugal/username";
              password = secret "services/usenet/frugal/password";
              # SABnzbd works through the queue one job at a time, so the
              # pre-check (one tiny STAT per article) is bound by round trips,
              # not bandwidth: with 1 request in flight per connection it ran
              # at ~2 articles/s/conn against Frugal. SABnzbd's docs suggest
              # 5-10 for high-latency servers.
              pipelining_requests = 10;
            };
          in
          [
            (
              frugal
              // {
                # Amsterdam: the closest Frugal endpoint to Berlin. Frugal
                # allows up to 100 (billing.frugalusenet.com/page/newsreader);
                # 60 measured ~80 MB/s, so 90 aims at the full gigabit line.
                name = "frugal-eu";
                host = "eunews.frugalusenet.com";
                connections = 90;
                priority = 0;
              }
            )
            (
              frugal
              // {
                # Up to 50 allowed; it only sees articles missing from eunews.
                name = "frugal-bonus";
                host = "bonus.frugalusenet.com";
                connections = 20;
                priority = 1;
                optional = true;
              }
            )
            {
              # Prepaid block (6000 GB, never renews), so it comes last: only
              # articles both Frugal servers lack are paid for. The plan
              # allows 30 connections from at most 2 IPs.
              name = "bulknews";
              host = "news.bulknews.eu";
              port = 563;
              ssl = true;
              username = secret "services/usenet/bulknews/username";
              password = secret "services/usenet/bulknews/password";
              connections = 20;
              priority = 2;
              optional = true;
            }
          ];
      };
    };

    # 4K first (the projector is 4K, HDR is 10-bit at 24/25 Hz), 1080p fallback.
    # TRaSH blocks 1080p x265 and AV1 outright (-10000); here they get a bonus big
    # enough to beat the guide's release-group tiers (up to +1700 vs x264), because
    # space efficiency is the goal. Size only breaks ties after quality and score,
    # so preferred_ratio = 0 picks the smallest among equals and caps do the rest.
    recyclarr = let
      efficient = profile: ids: noHdr: [
        {
          trash_ids = ids;
          assign_scores_to = [{ name = profile; score = 1000; }];
        }
        # SDR x265 below 2160p also matches this one at -10000, which would
        # cancel the bonus (net -9000, rejected).
        {
          trash_ids = [ noHdr ];
          assign_scores_to = [{ name = profile; score = 0; }];
        }
      ];
    in {
      enable = true;
      radarrQuality = "4K";
      sonarrQuality = "4K";
      # Moves items off the stock "Any" profile and deletes the unmanaged ones.
      cleanupUnmanagedProfiles.enable = true;
      config.radarr.radarr = {
        # Movies keep the guide's sqp-streaming caps (~27 GB per 2 h at 2160p);
        # remux, full disc and lossless audio stay blocked by the profile.
        quality_definition.preferred_ratio = 0.0;
        custom_formats = efficient "[SQP] SQP-1 (2160p)" [
          "dc98083864ea246d05a42df0d05f81cc" # x265 (HD)
          "cae4ca30163749b891686f95532519bd" # AV1
        ] "839bea857ed2c0a8e084f3cbdbd65ecb"; # x265 (no HDR/DV)
      };
      config.sonarr.sonarr = {
        # The "series" guide sizes are effectively uncapped; MB per minute:
        # 150 is ~7.5 GB per 50 min 4K episode, 60 is ~8 Mbps at 1080p. An
        # override keeps the guide's preferred (995) unless set, and recyclarr
        # rejects preferred > max. The guide's Bluray mins (50.4/94.6) would
        # reject the small x265 encodes this is meant to prefer.
        quality_definition = let
          size = min: max: name: { inherit name min max; preferred = min; };
        in {
          preferred_ratio = 0.0;
          qualities =
            map (size 25 150) [ "WEBDL-2160p" "WEBRip-2160p" "Bluray-2160p" ]
            ++ map (size 15 60) [ "WEBDL-1080p" "WEBRip-1080p" "Bluray-1080p" ];
        };
        custom_formats = efficient "WEB-2160p (Alternative)" [
          "47435ece6b99a0b477caf360e79ba0bb" # x265 (HD)
          "15a05bc7c1a36e2b57fd628f8977e2fc" # AV1
        ] "9b64dff695c2115facf1b6ea59c9bd07"; # x265 (no HDR/DV)
      };
    };

    # nixflix runs its own jellyfin unit (not nixpkgs' services.jellyfin):
    # it completes the setup wizard, creates the Shows/Movies libraries from
    # the Sonarr/Radarr root folders, and has Sonarr/Radarr ping Jellyfin to
    # rescan after each import. It already adds the video/render groups for
    # /dev/dri and runs in the "media" library group.
    jellyfin = {
      enable = true;
      # 10.11's ContainsSubPath is an unanchored substring test, so the
      # /media library below makes every scan drop /srv/media/{movies,tv} as
      # "duplicate paths" and new imports never appear. Backport of upstream
      # 4e1c5503 (in 12.x); drop once nixflix's jellyfin is >= 12.
      package =
        assert lib.assertMsg (pkgs.jellyfin.version == "10.11.11")
          "jellyfin is ${pkgs.jellyfin.version}: drop ./jellyfin-contains-subpath.patch if it has upstream 4e1c5503";
        pkgs.jellyfin.overrideAttrs (old: {
          patches = (old.patches or [ ]) ++ [ ./jellyfin-contains-subpath.patch ];
        });
      apiKey = secret "services/jellyfin/api-key";
      # LAN clients (phone app, other TVs) and their 1900/7359 UDP discovery.
      openFirewall = true;
      users.tv = {
        password = secret "services/jellyfin/password";
        policy.isAdministrator = true;
      };
      # VA-API on the Arc A310 via intel-media-driver (see hardware.intelgpu in
      # default.nix). Only matters for remote clients; the local app
      # direct-plays.
      encoding = {
        hardwareAccelerationType = "vaapi";
        # By PCI path: while the iGPU is still enabled in the BIOS it takes
        # renderD128, the default here.
        vaapiDevice = "/dev/dri/by-path/pci-0000:04:00.0-render";
        hardwareDecodingCodecs = [
          "h264"
          "hevc"
          "mpeg2video"
          "vc1"
          "vp9"
          "av1"
        ];
        # Without this, an HDR10 source transcoded for an SDR client (most
        # phones on mobile data, browsers) is only relabelled bt709 and looks
        # washed out. OpenCL tone mapping runs on the Arc via the default
        # compute runtime set in default.nix.
        enableTonemapping = true;
      };
    };
  };

  # Keep downloads/unpacking from competing with mpv and Jellyfin.
  # shortcut: the idle IO class only takes effect under bfq; nvme0n1 runs
  # "none" and the HDD mq-deadline, so switch sda to bfq via udev if playback
  # stutters while a release unpacks onto it.
  #
  # /srv/media is a nofail mount (default.nix): without the HDD the rest would
  # otherwise start on the empty mountpoint and write into the NVMe.
  systemd.services = {
    sabnzbd.serviceConfig = {
      IOSchedulingClass = "idle";
      Nice = 10;
    };
    sabnzbd.unitConfig.RequiresMountsFor = [ "/srv/media" ];
    sonarr.unitConfig.RequiresMountsFor = [ "/srv/media" ];
    radarr.unitConfig.RequiresMountsFor = [ "/srv/media" ];
    jellyfin.unitConfig.RequiresMountsFor = [ "/srv/media" ];
    nixflix-setup-dirs.unitConfig.RequiresMountsFor = [ "/srv/media" ];
  };

  services.caddy.virtualHosts = lib.genAttrs (map (s: "${s}.${domain}") [
    "sonarr"
    "radarr"
    "prowlarr"
    "sabnzbd"
    "jellyfin"
  ]) (name: { useACMEHost = name; });
}
