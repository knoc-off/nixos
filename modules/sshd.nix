# sshd for a host I shell into from Ghostty: key-only logins, and the remote
# side of Ghostty's terminal support.
{ ... }:
{
  nixos =
    { pkgs, lib, ... }:
    {
      services.openssh = {
        enable = lib.mkDefault true;
        settings = {
          PasswordAuthentication = lib.mkDefault false;
          KbdInteractiveAuthentication = lib.mkDefault false;
          # What Ghostty's ssh-env shell integration sends; sshd drops client
          # environment variables that are not listed here.
          AcceptEnv = [
            "COLORTERM"
            "TERM_PROGRAM"
            "TERM_PROGRAM_VERSION"
          ];
        };
      };

      # xterm-ghostty for every account, root included, so TERM works without
      # Ghostty copying the entry into each user's ~/.terminfo on first login.
      environment.systemPackages = [ pkgs.ghostty.terminfo ];
    };
}
