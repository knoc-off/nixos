# Records the USB webcam 24/7 into 15-minute segments under /srv/cache/cam,
# kept about a day. The camera encodes H.264 itself, so ffmpeg only copies the
# stream (~0.6 Mbit/s for a still room, ~7 GB/day). NVMe rather than the media
# HDD: constant writes would keep the HDD from ever spinning down.
#
# The camera can only be opened once, so the same stream also goes to
# udp://127.0.0.1:5600 for live viewing (scripts/optiplex-cam.py); with no
# listener the packets are just dropped.
{
  lib,
  pkgs,
  ...
}:
let
  dir = "/srv/cache/cam";
  dev = "/dev/v4l/by-id/usb-HD_WEBCAM_Web_Camera_20210125-video-index0";
in
{
  users.users.cam = {
    isSystemUser = true;
    group = "cam";
    extraGroups = [ "video" ];
  };
  users.groups.cam = { };

  # Age 1d: systemd-tmpfiles-clean runs daily, so segments live 1-2 days.
  systemd.tmpfiles.rules = [ "d ${dir} 0750 cam cam 1d" ];

  systemd.services.security-cam = {
    description = "Record the webcam continuously";
    wantedBy = [ "multi-user.target" ];
    serviceConfig = {
      ExecStart = lib.escapeShellArgs [
        (lib.getExe' pkgs.ffmpeg-headless "ffmpeg")
        "-loglevel"
        "error"
        "-f"
        "v4l2"
        "-input_format"
        "h264"
        "-video_size"
        "1920x1080"
        "-framerate"
        "30"
        "-i"
        dev
        "-map"
        "0:v"
        "-c"
        "copy"
        "-f"
        "tee"
        # mkv so a segment cut short by a crash or power loss still plays.
        # %% because systemd expands % specifiers in ExecStart.
        "[f=segment:segment_time=900:strftime=1:reset_timestamps=1:segment_format=matroska]${dir}/%%Y-%%m-%%d_%%H-%%M-%%S.mkv|[f=mpegts:onfail=ignore]udp://127.0.0.1:5600?pkt_size=1316"
      ];
      User = "cam";
      Group = "cam";
      # Covers an unplugged camera too: it keeps retrying until it is back.
      Restart = "always";
      RestartSec = 5;
    };
  };
}
