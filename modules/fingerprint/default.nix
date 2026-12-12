{ self, ... }: {
  nixos =
    {
      config,
      pkgs,
      lib,
      ...
    }:
    let
      inherit (self.packages.${pkgs.stdenv.hostPlatform.system}) grosshack;

      pam_fprintd_grosshackSo = "${grosshack}/lib/security/pam_fprintd_grosshack.so";

      # PAM services to enable grosshack fingerprint auth on.
      # greetd is excluded -- its gnome-keyring integration adds extra pam_unix
      # (unix-early) before grosshack, causing multiple password prompts.
      #
      # "noctalia-shell" is the pre-v5 PAM service name; v5 registers as
      # "noctalia" (pam_authenticator.cpp). Left both rather than pruning: an
      # unused PAM service entry is inert, so there's no cost to keeping it
      # against the chance anything else on the system still calls pam_start
      # under the old name.
      pamServices = [
        "sudo"
        "login"
        "polkit-1"
        "swaylock"
        "noctalia"
        "noctalia-shell"
        "system-local-login"
      ];

      mkGrosshackService = name: {
        ${name} = {
          # Disable the default sequential pam_fprintd.so -- grosshack replaces it.
          fprintAuth = false;

          # Insert grosshack immediately before pam_unix in the auth chain.
          # grosshack starts the fingerprint reader in a background thread and
          # returns immediately, so pam_unix can prompt for the password while
          # the reader is active.
          rules.auth.fprintd-grosshack = {
            order = config.security.pam.services.${name}.rules.auth.unix.order - 10;
            control = "sufficient";
            modulePath = pam_fprintd_grosshackSo;

            # Both negative values map to UINT_MAX -- no time limit, no retry
            # limit -- so the reader stays armed instead of giving up after
            # 30s / 3 tries and degrading to password-only.
            #
            # timeout=-1 only works because pkgs/grosshack carries
            # infinite-timeout.patch; unpatched, the fork overflows on the
            # ULONG_MAX sentinel and dies with "An unknown error occurred".
            #
            # Password fallback is unaffected: typing a password sets
            # PAM_AUTHTOK and raises SIGUSR1, and the loop breaks on
            # stop_got_pw regardless of the timeout (pam_fprintd.c:503,742).
            settings = {
              timeout = -1;
              max-tries = -1;
            };
          };
        };
      };
    in
    {
      services.fprintd.enable = true;

      security.pam.services = lib.mkMerge (
        [
          # Explicitly disable standard fprintd on the greeter.
          { greetd.fprintAuth = false; }
          # nixpkgs' greetd module substacks "login", which would pull grosshack
          # in through the back door and desync tuigreet ("expected Args or
          # Cancel, got: PamResponse"). Give greetd its own default stack again.
          {
            greetd = {
              useDefaultRules = lib.mkForce true;
              startSession = true;
              rules = lib.genAttrs [ "auth" "account" "password" "session" ] (_: {
                login.enable = false;
              });
            };
          }
        ]
        ++ (map mkGrosshackService pamServices)
      );

      # Restart fprintd after resume from suspend/hibernate.
      # Lock screens that poll fprintd leave the dbus session in a broken state
      # after suspend because calls are interrupted mid-operation. Restarting
      # fprintd recovers the fingerprint reader cleanly.
      systemd.services.fprintd-resume = {
        description = "Restart fprintd after resume";
        after = [
          "suspend.target"
          "hibernate.target"
          "hybrid-sleep.target"
          "suspend-then-hibernate.target"
        ];
        wantedBy = [
          "suspend.target"
          "hibernate.target"
          "hybrid-sleep.target"
          "suspend-then-hibernate.target"
        ];
        serviceConfig = {
          Type = "oneshot";
          ExecStart = "${pkgs.systemd}/bin/systemctl restart fprintd.service";
        };
      };
    };
}
