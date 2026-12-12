# The TV's desktop background: a frame from the shows and films below, rolled
# again every time the tv session starts and from the controller's ring menu
# (tv-remote wallpaper; on its Wallpaper page, "Not this" is tv-remote wallpaper
# nope and "Browse" picks a frame from a grid, tv-hud/browser.luau). A nightly
# index ranks every shot of the library (wallpaper.py), and the chosen frame
# is rendered at 4K through mpv's upscaling shaders. Each roll renders the
# next frame once it has set its own, so the next roll, at boot too, needs no
# wait. Any configured wallpaper
# also replaces Noctalia's bundled one, the "splash" shown when none is set.
#
# Tuning: `tv-wallpaper sheet` (as tv) writes a contact sheet of each show's
# pool to ~/.local/state/tv-wallpaper/sheets. To try other settings without a
# deploy, copy the json named in `cat "$(command -v tv-wallpaper)"`, edit it
# and run `tv-wallpaper --config my.json sheet` (or roll).
# Vibecoded (AI-written, reviewed only by testing it on the TV).
{
  config,
  lib,
  pkgs,
  upkgs,
  ...
}:
let
  shaders = "${upkgs.mpv-shim-default-shaders}/share/mpv-shim-default-shaders/shaders";

  settings = {
    # Each source is equally likely, however many episodes it has. `kind`
    # picks the descriptions and shaders below.
    sources = [
      {
        path = "/srv/media/tv/Scavengers Reign (2023) [tvdbid-421287]";
        kind = "animation";
      }
      {
        path = "/srv/media/tv/Blue Planet II (2017) [tvdbid-330942]";
        kind = "nature";
      }
      {
        path = "/srv/media/tv/Blue Planet III (2026) [tvdbid-423909]";
        kind = "nature";
      }
      {
        path = "/srv/media/tv/Andor (2022) [tvdbid-393189]";
        kind = "film";
      }
      {
        path = "/srv/media/movies/Rogue One A Star Wars Story (2016) [tmdbid-330459]";
        kind = "film";
      }
    ];

    # A frame's score is its LAION aesthetic score (roughly 3-7) plus
    # prompt_weight times the share of CLIP's vote that goes to `good` when
    # it has to choose among all of good and bad, minus up to still_weight for
    # a shot that moves (a pan, action; nothing for a held frame). The roll
    # picks evenly among the `pool` best of a show.
    # Shaders: the heavy variants that drop frames in playback (see the mpv
    # profiles in default.nix) are fine for one still. They only run when the
    # frame is upscaled, so 4K sources skip them.
    kinds = {
      animation = {
        pool = 40;
        prompt_weight = 2.0;
        # TODO: still_weight is untuned; check each kind's sheet after the reindex.
        still_weight = 1.0;
        good = [
          "a painted landscape from an animated film"
          "a wide shot of a strange alien world with giant plants"
          "beautiful background art of an animated series"
        ];
        bad = [
          "a close-up of a cartoon character's face"
          "a dark, murky frame"
          "text on a black screen"
        ];
        shaders = map (s: "${shaders}/${s}") [
          "Anime4K_Clamp_Highlights.glsl"
          "Anime4K_Restore_CNN_VL.glsl"
          "Anime4K_Upscale_CNN_x2_VL.glsl"
        ];
      };
      nature = {
        pool = 40;
        prompt_weight = 2.0;
        still_weight = 1.0;
        good = [
          "a wide shot of the ocean with marine wildlife"
          "a beautiful underwater scene with fish and coral"
          "a nature documentary landscape in golden light"
        ];
        bad = [
          "a close-up of a person's face"
          "a dark, murky underwater frame"
          "text on a black screen"
        ];
        shaders = [ "${shaders}/FSRCNNX_x2_16-0-4-1.glsl" ];
      };
      film = {
        pool = 40;
        prompt_weight = 3.0;
        # Kept below prompt_weight: the stillest film shots are people talking.
        still_weight = 1.0;
        good = [
          "a wide establishing shot of a science fiction landscape"
          "a spaceship above a planet"
          "a cinematic wide shot of a city at dusk"
        ];
        bad = [
          "a close-up of a person's face"
          "two people talking in a room"
          "a dark, murky frame"
          "text on a black screen"
        ];
        shaders = [ "${shaders}/FSRCNNX_x2_16-0-4-1.glsl" ];
      };
    };

    # The browser (Browse on the ring's Wallpaper page) shows each show's pool and
    # past it every frame within this of the show's best score: about 80-600
    # per show at 1.0. Relative, as scores of different kinds do not compare.
    browse_within = 1.0;

    # Mean thumbnail brightness (0-255) below which a frame never comes up.
    min_luma = 40;
    # Two frames whose CLIP embeddings are closer than this count as the same
    # picture: only the better one enters the pool.
    distinct = 0.92;
    # "Not this": every frame of any show whose similarity to a banned one is
    # above ban_from loses up to ban_weight points, the full amount at 1.0.
    ban_from = 0.85;
    ban_weight = 3.0;

    clip = pkgs.fetchurl {
      url = "https://huggingface.co/timm/vit_large_patch14_clip_224.openai/resolve/main/open_clip_model.safetensors";
      hash = "sha256-nOLoqOv/83k9fTda1tPDXLmuvz3nrOD8cwisyrfNIH4=";
    };
    aesthetic = pkgs.fetchurl {
      name = "laion-aesthetic-l14.pth";
      url = "https://github.com/christophschuhmann/improved-aesthetic-predictor/raw/main/sac+logos+ava1-l14-linearMSE.pth";
      hash = "sha256-Id1ZDzzNxkbw1TEgd4spYBOwlqA1onGMnLDVEb/w8eA=";
    };
    # The Arc A310, which decodes and scales the index pass.
    vaapi = "/dev/dri/by-path/pci-0000:04:00.0-render";
  };

  python = pkgs.python3.withPackages (ps: [
    ps.numpy
    ps.open-clip-torch
    ps.pillow
  ]);

  tvWallpaper = pkgs.writeShellApplication {
    name = "tv-wallpaper";
    runtimeInputs = [
      pkgs.ffmpeg
      pkgs.mpv
      config.home-manager.users.tv.programs.noctalia.package
    ];
    text = ''
      # The weights come from the store; never reach for the network.
      export HF_HUB_OFFLINE=1
      exec ${lib.getExe python} ${./wallpaper.py} --config ${pkgs.writeText "tv-wallpaper.json" (builtins.toJSON settings)} "$@"
    '';
  };

  userUnit = description: cmd: {
    Unit = {
      Description = description;
      After = [
        "noctalia.service"
        "graphical-session.target"
      ];
      PartOf = [ "graphical-session.target" ];
    };
    Service = {
      Type = "oneshot";
      ExecStart = "${lib.getExe tvWallpaper} ${cmd}";
    };
  };
in
{
  home-manager.users.tv = {
    home.packages = [ tvWallpaper ];
    systemd.user.services = {
      tv-wallpaper = userUnit "Frame from the media library as the TV wallpaper" "roll" // {
        Install.WantedBy = [ "graphical-session.target" ];
      };
      tv-wallpaper-nope = userUnit "Ban the TV wallpaper and its look-alikes, then roll again" "nope";
    };
    # The slideshow (tv-remote slideshow): Hyprland starts and stops it.
    systemd.user.timers.tv-wallpaper-slideshow = {
      Unit = {
        Description = "A new TV wallpaper every few minutes of the slideshow";
        PartOf = [ "graphical-session.target" ];
      };
      Timer = {
        Unit = "tv-wallpaper.service";
        OnActiveSec = "3min";
        OnUnitActiveSec = "3min";
      };
    };
  };

  # The first run decodes the whole library (~2 h on the GPU) and scores ~30k
  # shots on the CPU (~0.5 s each); later nights only see new files. Until a
  # show is indexed, its rolls are random moments.
  systemd.services.tv-wallpaper-index = {
    description = "Rank frames of the media library for the TV wallpaper";
    unitConfig.RequiresMountsFor = "/srv/media";
    serviceConfig = {
      Type = "oneshot";
      User = "tv";
      ExecStart = "${lib.getExe tvWallpaper} index";
      Nice = 19;
      CPUSchedulingPolicy = "idle";
      IOSchedulingClass = "idle";
    };
  };
  systemd.timers.tv-wallpaper-index = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "*-*-* 03:00";
      # Also catches up at boot after a night the box was off.
      Persistent = true;
    };
  };
}
