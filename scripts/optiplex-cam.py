#!/usr/bin/env nix-shell
#!nix-shell -i python3 -p "python3.withPackages (p: [ p.pygame ])"
# View optiplex's webcam locally. security-cam.service owns the camera and
# mirrors its H.264 to udp://127.0.0.1:5600; ffmpeg on the remote turns that
# into MJPEG on stdout, ssh carries it back, pygame shows it.
import io
import subprocess

import pygame

# fatal: joining mid-stream logs a PPS error per frame until the next keyframe.
remote = (
    "nix run nixpkgs#ffmpeg-headless -- -loglevel fatal -fflags nobuffer"
    " -i udp://127.0.0.1:5600 -c:v mjpeg -q:v 4 -f mjpeg -"
)
proc = subprocess.Popen(["ssh", "root@optiplex", remote], stdout=subprocess.PIPE)

pygame.display.init()
pygame.display.set_caption("optiplex cam")
screen = None
buf = b""
try:
    while proc.poll() is None:
        if any(e.type == pygame.QUIT for e in pygame.event.get()):
            break
        chunk = proc.stdout.read1(1 << 16)
        if not chunk:
            break
        buf += chunk
        # 0xFF in JPEG entropy data is byte-stuffed, so FFD9 only marks end-of-image.
        frame = None
        while (end := buf.find(b"\xff\xd9")) != -1:
            frame, buf = buf[: end + 2], buf[end + 2 :]
        if frame is None:
            continue
        # Only the newest frame is drawn, so a slow display drops frames instead of lagging.
        img = pygame.image.load(io.BytesIO(frame), "frame.jpg")
        if screen is None:
            screen = pygame.display.set_mode(img.get_size())
        screen.blit(img, (0, 0))
        pygame.display.flip()
finally:
    proc.terminate()
