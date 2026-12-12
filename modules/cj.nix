{ self, ... }:
{
  home =
    {
      config,
      lib,
      pkgs,
      ...
    }:
    let
      cfg = config.programs.cj;
    in
    {
      options.programs.cj = {
        enable = lib.mkEnableOption "cj, the sandboxed coding agent";

        package = lib.mkOption {
          type = lib.types.package;
          default = self.packages.${pkgs.stdenv.hostPlatform.system}.cj;
          defaultText = lib.literalExpression "self.packages.\${system}.cj";
          description = "The cj package.";
        };

        work = lib.mkEnableOption "the work profile inside cj";

        proxyUrl = lib.mkOption {
          type = lib.types.nullOr lib.types.str;
          default = null;
          example = "https://optiplex.tail.niko.ink/ai-raw/v1";
          description = ''
            Base URL of an API proxy that already runs on another host. When
            set, cj starts none of its own and needs no login on this host;
            null runs a local one per session.
          '';
        };
      };

      config = lib.mkIf cfg.enable {
        home.packages = map (p: p.override { inherit (cfg) proxyUrl work; }) [
          cfg.package
          self.packages.${pkgs.stdenv.hostPlatform.system}.cjo
        ];

        # Throwaway cj session in a temp dir named after argv, so the same tag
        # (or no tag) lands in the same dir again.
        programs.fish.functions.joc = ''
          set -q TMPDIR; or set -l TMPDIR /tmp
          set -l dir "$TMPDIR/joc-$argv"
          mkdir -p $dir; and cj $dir
        '';
      };
    };
}
