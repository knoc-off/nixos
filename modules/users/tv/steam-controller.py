"""Custom keymap for the Steam Controller's built-in mouse/keyboard mode.

Vibecoded (AI-written, reviewed only by testing it on the TV).

The controller (2015, wireless dongle) emulates a mouse and keyboard by
itself ("lizard mode"), with a fixed default keymap. The firmware takes a
different one at runtime, but only keeps it in RAM, and hid-steam resets it
on every connect unless a client (normally Steam) has the controller's
hidraw open. So this holds those hidraws open, sends the keymap, and sends
it again whenever a controller (re)connects. The keymap replaces the stock
one entirely: list every button that should do something.

usage: steam-controller-keymap BUTTON=key:NAME|mouse:NAME ...
  e.g. A=key:RETURN X=key:F5 LGRIP=mouse:SCROLL_UP

The firmware ignored VOLUP..PREV (tested 2026-12-11); F1-F12 work.

The stick is not in the keymap: the firmware turns any small push into an
arrow, two at once on a diagonal. The open hidraw also receives the raw
controller state, so the stick is read here instead and becomes arrow taps
on a virtual keyboard: one direction at a time, a deadzone, and a slow
repeat while held.

Protocol constants are from SDL (src/joystick/hidapi/steam/), the state
packet layout from hid-steam (steam_do_input_event).
"""

import errno
import fcntl
import glob
import os
import select
import signal
import struct
import subprocess
import sys
import time

from evdev import UInput, ecodes

# DigitalIO order, the source of a mapping. PAD_* are the left pad's click
# quadrants, LPAD_*/RPAD_* its touch directions. SDL's IO_DIGITAL_BUTTON_ESCAPE
# is the right-hand Start button and _MENU the left-hand Back one (tested).
DIRECTIONS = "N NE E SE S SW W NW".split()
BUTTONS = (
    "RT LT Y B X A RB LB STICK START STEAM BACK "
    "STICK_UP STICK_DOWN STICK_LEFT STICK_RIGHT "
    "PAD_UP PAD_RIGHT PAD_LEFT PAD_DOWN LGRIP RGRIP"
).split() + [f"LPAD_{d}" for d in DIRECTIONS] + [f"RPAD_{d}" for d in DIRECTIONS] + (
    "LPAD_DOUBLE_TAP RPAD_DOUBLE_TAP LPAD_OUTER RPAD_OUTER LPAD_CLICK RPAD_CLICK"
).split()
assert BUTTONS.index("RGRIP") == 21 and BUTTONS.index("RPAD_CLICK") == 43

# HIDKeyboardKeys order: HID usages up to KP_PERIOD, then Valve's own codes.
KEYS = (
    ["INVALID", "", "", ""]
    + [chr(c) for c in range(ord("A"), ord("Z") + 1)]
    + list("1234567890")
    + "RETURN ESCAPE BACKSPACE TAB SPACE DASH EQUALS LBRACKET RBRACKET BACKSLASH UNUSED SEMICOLON QUOTE BACKTICK COMMA PERIOD SLASH CAPSLOCK".split()
    + [f"F{i}" for i in range(1, 13)]
    + "PRINT SCROLLLOCK BREAK INSERT HOME PAGEUP DELETE END PAGEDOWN RIGHT LEFT DOWN UP NUMLOCK".split()
    + "KP_SLASH KP_ASTERISK KP_MINUS KP_PLUS KP_ENTER KP1 KP2 KP3 KP4 KP5 KP6 KP7 KP8 KP9 KP0 KP_PERIOD".split()
    + "LALT LSHIFT LWIN LCTRL RALT RSHIFT RWIN RCTRL VOLUP VOLDOWN MUTE PLAY STOP NEXT PREV".split()
)
assert KEYS.index("A") == 0x04 and KEYS.index("F1") == 0x3A
assert KEYS.index("UP") == 0x52 and KEYS.index("KP_PERIOD") == 0x63
assert KEYS.index("PREV") == 114

MOUSE = "LEFT RIGHT MIDDLE BACK FORWARD SCROLL_UP SCROLL_DOWN".split()
DEVICES = {"key": (0, KEYS), "mouse": (1, MOUSE)}

SET_DIGITAL_MAPPINGS = 0x80
CLEAR_DIGITAL_MAPPINGS = 0x81
LOAD_DEFAULT_SETTINGS = 0x8E
# Payload "off!" (as Steam sends it; documented by OpenSteamController and others).
TURN_OFF_CONTROLLER = 0x9F
CONTROLLER_STATE = 0x01
WIRELESS_EVENT = 0x03
CONNECTED = 0x02

# Stick, as a fraction of full deflection: an arrow starts past STICK_ON and
# holds until the stick falls back under STICK_OFF, so it never flickers.
STICK_ON, STICK_OFF = 0.5, 0.3
# Seconds before a held stick repeats, then between repeats.
REPEAT_DELAY, REPEAT_EVERY = 0.4, 0.15
# Seconds after a connect to send the keymap a second time (see main).
REAPPLY_AFTER = 3.0

# (key, axis, sign): axis 0 is x (right +), 1 is y (up +) in the raw packet.
ARROWS = {
    "up": (ecodes.KEY_UP, 1, 1),
    "down": (ecodes.KEY_DOWN, 1, -1),
    "left": (ecodes.KEY_LEFT, 0, -1),
    "right": (ecodes.KEY_RIGHT, 0, 1),
}


# The stick position for the ring menu (hyprland-tv/tv-hud/ring.luau), which
# picks items by angle: "x y", each -1..1, x right and y up. Fixed width, so a
# write in place never leaves a stale tail.
STICK_FILE = "/run/steam-controller/stick"


def stick_xy(data, last):
    """The stick position in a state packet, x right and y up, each -1..1."""
    lpad_touched, lpad_and_stick = data[10] & 0x08, data[10] & 0x80
    if lpad_touched:
        # x/y then hold the left pad's position, not the stick's. With the pad
        # alone the stick is centred; with both it is unknown, so keep the last.
        return last if lpad_and_stick else (0.0, 0.0)
    return tuple(v / 32767 for v in struct.unpack_from("<hh", data, 16))


def stick_direction(xy, current):
    """The arrow the stick points at, or None."""
    if current:
        _, axis, sign = ARROWS[current]
        # Stay on the current arrow while the stick still leans that way, so a
        # diagonal wobble does not hop between arrows.
        if xy[axis] * sign >= STICK_OFF:
            return current
    axis = 0 if abs(xy[0]) > abs(xy[1]) else 1
    if abs(xy[axis]) < STICK_ON:
        return None
    return next(d for d, (_, a, s) in ARROWS.items() if a == axis and s * xy[axis] > 0)


def state_packet(x, y, b10=0):
    out = bytearray(64)
    out[0], out[2], out[10] = 1, CONTROLLER_STATE, b10
    struct.pack_into("<hh", out, 16, int(x * 32767), int(y * 32767))
    return out


assert stick_direction((0.2, 0.1), None) is None
assert stick_direction((0.6, 0.55), None) == "right"
assert stick_direction((0.4, 0.7), "right") == "right"
assert stick_direction((0.2, 0.7), "right") == "up"
assert stick_direction((0.1, -0.2), "up") is None
assert stick_xy(state_packet(0.5, -0.5), None) == (16383 / 32767, -16383 / 32767)
assert stick_xy(state_packet(0.9, 0.0, b10=0x08), (0.7, 0.0)) == (0.0, 0.0)
assert stick_xy(state_packet(0.9, 0.0, b10=0x88), (0.7, 0.0)) == (0.7, 0.0)


def hidiocsfeature(length):
    # _IOC(_IOC_WRITE | _IOC_READ, 'H', 0x06, length)
    return (3 << 30) | (length << 16) | (ord("H") << 8) | 0x06


def parse(args):
    """Turn BUTTON=dev:NAME arguments into the firmware's (io, device, code) triplets."""
    out = b""
    for arg in args:
        button, _, target = arg.partition("=")
        dev, _, name = target.partition(":")
        if button not in BUTTONS or dev not in DEVICES or name not in DEVICES[dev][1]:
            raise ValueError(f"bad mapping: {arg}")
        device, codes = DEVICES[dev]
        out += bytes([BUTTONS.index(button), device, codes.index(name)])
    # One feature report holds 64 bytes minus command and length: 20 triplets.
    # The controller adds each report's mappings to the ones it has.
    return [out[i:i + 60] for i in range(0, len(out), 60)]


assert parse(["X=key:F5", "LGRIP=mouse:SCROLL_UP"]) == [bytes([4, 0, 0x3E, 20, 1, 5])]
assert [len(c) for c in parse(["A=key:RETURN"] * 21)] == [60, 3]


def send(fd, cmd, payload=b""):
    buf = bytearray(65)  # report id 0 + 64 bytes, as hid-steam sends them
    buf[1], buf[2] = cmd, len(payload)
    buf[3:3 + len(payload)] = payload
    # The controller sometimes answers EPIPE and takes it on a retry (hid-steam does the same).
    for attempt in range(10):
        try:
            fcntl.ioctl(fd, hidiocsfeature(len(buf)), buf)
            return
        except OSError as e:
            if e.errno != errno.EPIPE or attempt == 9:
                raise
            time.sleep(0.02)


def apply(fd, name, chunks):
    try:
        # Mappings add up (the stock grips kept their F7/F9 next to a new
        # scroll), so clear the stock map and send the whole keymap.
        send(fd, CLEAR_DIGITAL_MAPPINGS)
        # Stock settings put the right pad back into mouse mode, in case
        # something (an SDL game) turned it off.
        send(fd, LOAD_DEFAULT_SETTINGS)
        # SDL waits for the clear to land before setting new mappings.
        time.sleep(0.2)
        for chunk in chunks:
            send(fd, SET_DIGITAL_MAPPINGS, chunk)
        print(f"{name}: keymap sent", flush=True)
    except OSError as e:
        # An empty dongle slot: nothing to program until a controller connects there.
        print(f"{name}: no controller ({e.strerror})", flush=True)


def controller_hidraws():
    """The dongle's per-controller hidraws: interfaces 1-4. Interface 0 is its keyboard."""
    for path in sorted(glob.glob("/sys/class/hidraw/hidraw*")):
        dev = os.path.realpath(f"{path}/device")
        interface = os.path.basename(os.path.dirname(dev))
        if ":28DE:1142." in dev and not interface.endswith(":1.0"):
            yield os.path.basename(path)


def main(args):
    try:
        mappings = parse(args)
    except ValueError as e:
        print(e, file=sys.stderr)
        return 2

    names = list(controller_hidraws())
    if not names:
        # No dongle (yet). systemd restarts us, which also covers a replug.
        time.sleep(5)
        return 1

    fds = {os.open(f"/dev/{n}", os.O_RDWR): n for n in names}
    for fd, name in fds.items():
        apply(fd, name, mappings)

    def power_off(*_):
        # SIGUSR1, from tv-stack off (power.nix): the TV went off, so does the remote.
        for fd, name in fds.items():
            try:
                send(fd, TURN_OFF_CONTROLLER, b"off!")
                print(f"{name}: turned off", flush=True)
            except OSError:
                pass  # an empty slot

    signal.signal(signal.SIGUSR1, power_off)

    keys = UInput({ecodes.EV_KEY: [k for k, _, _ in ARROWS.values()]}, name="Steam Controller stick")

    def tap(direction):
        key = ARROWS[direction][0]
        keys.write(ecodes.EV_KEY, key, 1)
        keys.syn()
        keys.write(ecodes.EV_KEY, key, 0)
        keys.syn()

    # Per controller: the arrow the stick holds, when it next repeats, and
    # where the stick is.
    stick = {fd: [None, 0.0, (0.0, 0.0)] for fd in fds}
    stick_file = os.open(STICK_FILE, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o644)
    written = None
    # Per controller: when to send the keymap once more after a connect.
    reapply = {}

    while True:
        due = [at for direction, at, _ in stick.values() if direction] + list(reapply.values())
        timeout = max(0.0, min(due) - time.monotonic()) if due else None
        ready, _, _ = select.select(list(fds), [], [], timeout)
        now = time.monotonic()
        for fd in ready:
            # Raises once the dongle is unplugged; systemd restarts us.
            data = os.read(fd, 64)
            if len(data) < 24 or data[0] != 1:
                continue
            if data[2] == WIRELESS_EVENT and data[4] == CONNECTED:
                # Turning the controller on turns the TV on (power.nix; a no-op
                # while the stack is up).
                subprocess.run(["systemctl", "start", "--no-block", "tv-wake.service"], check=False)
                # The controller loads its stock map when it connects.
                time.sleep(0.5)
                apply(fd, fds[fd], mappings)
                # Seen 2026-12-11: after a power-off by TURN_OFF_CONTROLLER the
                # map sent here was gone again moments later (the stock map's
                # keys did not arrive either), so send it again once things
                # have settled.
                reapply[fd] = time.monotonic() + REAPPLY_AFTER
            elif data[2] == CONTROLLER_STATE:
                xy = stick[fd][2] = stick_xy(data, stick[fd][2])
                line = f"{xy[0]:+.2f} {xy[1]:+.2f}\n"
                if line != written:
                    os.pwrite(stick_file, line.encode(), 0)
                    written = line
                direction = stick_direction(xy, stick[fd][0])
                if direction != stick[fd][0]:
                    stick[fd][:2] = [direction, now + REPEAT_DELAY]
                    if direction:
                        tap(direction)
        for held in stick.values():
            if held[0] and now >= held[1]:
                tap(held[0])
                held[1] = now + REPEAT_EVERY
        for fd, at in list(reapply.items()):
            if now >= at:
                del reapply[fd]
                apply(fd, fds[fd], mappings)


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
