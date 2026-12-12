# ov-berlin.info original-language showtime watcher.
#
# Subscriptions are managed over ntfy on a single topic: publish
# "+spiderman imax ov" to watch a film, "?" to list, "-" to drop, "=" to
# replace filters. The daemon records the ids of its own published messages
# and skips them when draining, so sharing one topic does not feed back.
#
# Filter tokens are ANDed: languages (ov, omu, omeu), formats (imax, 70mm,
# 3d, ...), cinema:name, after:HH:MM, before:HH:MM, weekday names, weekend,
# weekday, and afterwork. The last means weekdays from 17:00 onward with
# weekends unrestricted, which the other tokens cannot express because
# after: applies to every day alike.
#
# The site is a static Astro build. Each /movies/<id>-<slug>/ page embeds its
# screenings as schema.org ScreeningEvent in one application/ld+json block, so
# no HTML scraping is involved. /diag.json carries a generatedAt stamp that
# changes only on rebuild, which short-circuits the loop: a quiet tick costs
# one small JSON request, and movie pages are pulled only when it changes.
#
# Scoring is optional and entirely local taste: hall quality, how much you
# like the place, its reviews, minus travel cost. The feed carries cinema and
# format but never a hall, so a hall is only identified when a format pins it
# (IMAX, 70mm) or the cinema has a single rated hall; otherwise the range
# across candidates is shown. Thresholding and ordering both use the
# optimistic end, since discarding a good screening over an ambiguous hall is
# the expensive error.
#
# A new subscription records every showing as already-seen, not just the ones
# matching its filters, and notifies a one-line summary. Otherwise subscribing
# to a busy film fires seventy notifications at once, and widening a filter
# later would do it again.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  inherit (lib)
    getExe
    literalExpression
    mkEnableOption
    mkIf
    mkOption
    optional
    types
    ;
  cfg = config.services.ovwatch;

  # The stream's idle read timeout doubles as the sweep clock, so it has to
  # be shorter than the sweep interval or sweeps would drift late. Capped
  # at 5 min so a silently dropped connection is noticed reasonably soon.
  readTimeout = lib.min 300 cfg.siteIntervalSeconds;

  # Unset options are dropped rather than serialised as null, so the
  # Python side can rely on a missing key meaning "inherit".
  pruneNulls = lib.filterAttrs (_: v: v != null);

  scoringJson = builtins.toJSON {
    inherit (cfg.scoring)
      enable
      weights
      neutral
      minScore
      ;
    cinemas = lib.mapAttrs (
      _: c:
      pruneNulls {
        inherit (c)
          match
          bias
          review
          travel
          ;
        halls = map (
          h:
          pruneNulls {
            inherit (h)
              name
              score
              formats
              bias
              review
              travel
              ;
          }
        ) c.halls;
      }
    ) cfg.scoring.cinemas;
  };

  pollScript =
    pkgs.writers.writePython3Bin "ovwatch"
      {
        flakeIgnore = [ "E501" ];
      }
      (builtins.readFile ./ovwatch.py);
in
{
  options.services.ovwatch = {
    enable = mkEnableOption "ov-berlin.info original-language showtime watcher";

    siteIntervalSeconds = mkOption {
      type = types.ints.positive;
      default = 3600;
      description = ''
        How often ov-berlin.info is polled, in seconds. Commands are
        handled off a held connection and are unaffected by this, so it can
        stay conservative. A due sweep costs one /diag.json request and only
        fetches movie pages when that stamp has changed. New subscriptions
        are seeded immediately regardless of this.
      '';
    };

    baseUrl = mkOption {
      type = types.str;
      default = "https://ov-berlin.info";
      description = ''
        Site to watch, without a trailing slash. The same software serves
        the other cities, so e.g. https://munich.ov-berlin.info also works.
      '';
    };

    userAgent = mkOption {
      type = types.str;
      default = "ovwatch/1.0 (personal showtime watcher)";
      description = ''
        User-Agent sent with every request. Consider adding a contact
        address so they can reach you if this ever causes them trouble.
      '';
    };

    crawlDelay = mkOption {
      type = types.number;
      default = 1;
      description = ''
        Minimum seconds between requests, honouring the `Crawl-delay: 1` in
        their robots.txt. Applies across all fetches in a tick.
      '';
    };

    replyDelay = mkOption {
      type = types.number;
      default = 1.1;
      description = ''
        Seconds to wait before answering a command. Replies otherwise
        arrive fast enough that a client may show them level with, or
        above, the command that caused them: ntfy timestamps have second
        granularity, so a reply sharing the command's second leaves the
        client no stable order to sort on. This must exceed a full second
        to guarantee a later timestamp, because the command may have
        arrived anywhere within its own second. Set to 0 to reply as fast
        as possible and accept the occasional inversion.
      '';
    };

    maxSubscriptions = mkOption {
      type = types.ints.positive;
      default = 50;
      description = ''
        Upper bound on watched films. A rebuild costs one page fetch per
        subscription, serialised by crawlDelay, so this bounds tick length.
      '';
    };

    scoring = {
      enable = mkEnableOption ''
        weighted scoring of showings. Each showing is scored from your own
        ratings of the hall, the cinema, and how far it is; the score is
        shown in the notification, digests are ordered best first, and
        `minScore` can suppress the rest
      '';

      weights = {
        hall = mkOption {
          type = types.number;
          default = 0.60;
          description = "Weight on the hall's own score (screen, sound, seats).";
        };
        bias = mkOption {
          type = types.number;
          default = 0.25;
          description = "Weight on your personal preference for the place.";
        };
        review = mkOption {
          type = types.number;
          default = 0.15;
          description = "Weight on the public review score.";
        };
        travel = mkOption {
          type = types.number;
          default = 1.0;
          description = ''
            Multiplier on travel cost, which is subtracted rather than
            added. With the default weights a travel cost of 1.0 cancels
            out roughly 1.7 points of hall quality.
          '';
        };
      };

      minScore = mkOption {
        type = types.nullOr types.number;
        default = null;
        example = 6.5;
        description = ''
          Suppress showings scoring below this. Compared against the
          optimistic end of a range, so an ambiguous hall is never the
          reason a good screening is withheld. Suppressed showings are
          still recorded, so raising this and lowering it again does not
          replay old ones. Null notifies about everything.
        '';
      };

      neutral = {
        hall = mkOption {
          type = types.number;
          default = 5.0;
          description = "Assumed hall score at an unrated cinema.";
        };
        bias = mkOption {
          type = types.number;
          default = 5.0;
          description = "Assumed bias at an unrated cinema.";
        };
        review = mkOption {
          type = types.number;
          default = 5.0;
          description = "Assumed review score at an unrated cinema.";
        };
        travel = mkOption {
          type = types.number;
          default = 0.0;
          description = "Assumed travel cost at an unrated cinema.";
        };
      };

      cinemas = mkOption {
        default = { };
        description = ''
          Your ratings, keyed by any name you like. Showings whose cinema
          matches none of these are scored from `neutral` and marked "?"
          rather than dropped.

          The feed gives cinema and format but never the hall, so a hall is
          only identified when a format pins it (IMAX, 70mm) or the cinema
          has one rated hall. Otherwise every candidate is scored and the
          notification shows a range. Note that `iSense` and `ScreenX`
          never appear in the feed's format field, so those halls cannot be
          distinguished from a plain screening.

          `bias`, `review` and `travel` may be set per cinema and
          overridden per hall, since one multiplex can hold both a screen
          worth crossing town for and one worth avoiding.
        '';
        example = literalExpression ''
          {
            "Zoo Palast" = {
              match = [ "zoo palast" ];
              bias = 9; review = 9.2; travel = 0.60;
              halls = [ { name = "Saal 1"; score = 8.9; formats = [ "70mm" ]; } ];
            };
            "UCI East Side Gallery" = {
              match = [ "east side gallery" ];
              review = 8.3; travel = 1.20;
              halls = [
                { name = "Saal 1 IMAX"; score = 10.0; bias = 7; formats = [ "IMAX" ]; }
                { name = "Saal 2 iSense"; score = 8.0; bias = 7; }
                { name = "Saal 4 ScreenX"; score = 5.3; bias = 4; }
              ];
            };
            "CineStar CUBIX" = {
              match = [ "cubix" ];
              review = 3.3; travel = 0.12;
              halls = [
                { name = "Saal 9"; score = 8.4; bias = 6; }
                { name = "Saal 7"; score = 6.4; bias = 5; }
              ];
            };
          }
        '';
        type = types.attrsOf (
          types.submodule (
            { name, ... }:
            {
              options = {
                match = mkOption {
                  type = types.listOf types.str;
                  default = [ name ];
                  description = ''
                    Case-insensitive substrings matched against the
                    cinema name in the feed, which is often longer than
                    the everyday one ("UCI Kinowelt Berlin East Side
                    Gallery"). The longest match across all cinemas wins,
                    so a specific venue is not swallowed by a generic
                    prefix. Defaults to the attribute name.
                  '';
                };
                bias = mkOption {
                  type = types.nullOr types.number;
                  default = null;
                  description = "How much you like the place, 0-10.";
                };
                review = mkOption {
                  type = types.nullOr types.number;
                  default = null;
                  description = "Public review score, 0-10.";
                };
                travel = mkOption {
                  type = types.nullOr types.number;
                  default = null;
                  description = ''
                    Cost of getting there, subtracted from the score.
                    Same units as the score itself, so 0.6 means "worth
                    0.6 points of quality to me".
                  '';
                };
                halls = mkOption {
                  default = [ ];
                  description = ''
                    Rated halls. A cinema with exactly one is always
                    scored exactly; more than one needs a format to
                    disambiguate, or the score becomes a range.
                  '';
                  type = types.listOf (
                    types.submodule {
                      options = {
                        name = mkOption {
                          type = types.str;
                          description = "Hall name, for your own reference.";
                        };
                        score = mkOption {
                          type = types.number;
                          description = "Quality of the hall itself, 0-10.";
                        };
                        formats = mkOption {
                          type = types.listOf types.str;
                          default = [ ];
                          example = [ "IMAX" ];
                          description = ''
                            Formats only this hall can show. Matched
                            case-insensitively against the feed's format
                            field; recognised tokens are IMAX, 70mm, 3D,
                            iSense, ScreenX, Dolby and 4DX, though only
                            IMAX, 70mm and 3D actually occur there. A hall
                            listing a format is excluded from screenings
                            that name none, so a plain showing never
                            inherits the IMAX hall's score.
                          '';
                        };
                        bias = mkOption {
                          type = types.nullOr types.number;
                          default = null;
                          description = "Overrides the cinema's bias.";
                        };
                        review = mkOption {
                          type = types.nullOr types.number;
                          default = null;
                          description = "Overrides the cinema's review score.";
                        };
                        travel = mkOption {
                          type = types.nullOr types.number;
                          default = null;
                          description = "Overrides the cinema's travel cost.";
                        };
                      };
                    }
                  );
                };
              };
            }
          )
        );
      };
    };

    ntfy = {
      url = mkOption {
        type = types.str;
        default = "https://ntfy.niko.ink";
        description = "Base URL of the ntfy server, without a trailing slash.";
      };

      topic = mkOption {
        type = types.str;
        default = "ovwatch";
        description = ''
          Topic used for both notifications and inbound commands. The token
          in `tokenFile` needs read-write access to it.

          Commands are "+<film> [filters]" to watch, "-<film>" to drop,
          "=<film> [filters]" to replace filters, and "?" to list. Filter
          tokens are ANDed: `ov`/`omu`/`omeu`, formats such as `imax` or
          `70mm`, `cinema:zoo`, `after:HH:MM`, `before:HH:MM`, day names,
          `weekend`, `weekday`, and `afterwork` for weekdays from 17:00
          with weekends unrestricted.
        '';
      };

      tokenFile = mkOption {
        type = types.nullOr types.path;
        default = null;
        description = ''
          Path (sops secret) to a file whose first line is an ntfy token
          with read-write access to `topic`. Read access is required, not
          just write: commands arrive on the same topic. Null talks to ntfy
          unauthenticated.
        '';
      };
    };
  };

  config = mkIf cfg.enable {
    systemd.services.ovwatch = {
      description = "ov-berlin.info showtime watch";
      after = [ "network-online.target" ];
      wants = [ "network-online.target" ];
      wantedBy = [ "multi-user.target" ];

      # Reconnects are handled internally with backoff, so repeated
      # restarts mean something is actually wrong; do not rate-limit the
      # unit into a permanent failed state over a long outage.
      # Belongs to [Unit], not [Service] -- systemd ignores it in
      # serviceConfig and logs "Unknown key ... ignoring".
      unitConfig.StartLimitIntervalSec = 0;

      environment = {
        OVW_BASE = cfg.baseUrl;
        OVW_UA = cfg.userAgent;
        OVW_NTFY_URL = cfg.ntfy.url;
        OVW_NTFY_TOPIC = cfg.ntfy.topic;
        OVW_CRAWL_DELAY = toString cfg.crawlDelay;
        OVW_SITE_INTERVAL = toString cfg.siteIntervalSeconds;
        OVW_READ_TIMEOUT = toString readTimeout;
        OVW_MAX_SUBS = toString cfg.maxSubscriptions;
        OVW_REPLY_DELAY = toString cfg.replyDelay;
        OVW_SCORING = mkIf cfg.scoring.enable scoringJson;
      };

      serviceConfig = {
        # Long-running rather than a timer: the daemon holds an ntfy
        # streaming connection so commands are answered in well under a
        # second, which polling cannot match without a silly tick rate.
        Type = "simple";
        ExecStart = getExe pollScript;
        Restart = "always";
        RestartSec = "10s";

        DynamicUser = true;
        StateDirectory = "ovwatch";
        LoadCredential = optional (cfg.ntfy.tokenFile != null) "ntfy-token:${toString cfg.ntfy.tokenFile}";

        # Hardening.
        NoNewPrivileges = true;
        ProtectSystem = "strict";
        ProtectHome = true;
        PrivateTmp = true;
        ProtectKernelTunables = true;
        ProtectKernelModules = true;
        ProtectControlGroups = true;
        RestrictSUIDSGID = true;
        RestrictNamespaces = true;
        LockPersonality = true;
        RestrictAddressFamilies = [
          "AF_INET"
          "AF_INET6"
          "AF_UNIX"
        ];
      };
    };

  };
}
