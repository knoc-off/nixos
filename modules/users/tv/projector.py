"""Power link between the TV stack and the projector.

The projector (Google TV) speaks the Android TV Remote v2 protocol on the LAN.
The DP->HDMI adapter carries no CEC and hotplug stays asserted in standby, so
this is the only way to see or change its power state.

  watch  follow the projector's power state into the TV stack
  on     wake it (Wake-on-LAN: its network is down in standby)
  off    put it into standby if it is on
  pair   one-time pairing, asks for the code shown on screen
"""

import asyncio
import socket
import subprocess
import sys

from androidtvremote2 import AndroidTVRemote, CannotConnect, ConnectionClosed

HOST = "192.168.178.52"
BROADCAST = "192.168.178.255"
MAC = "7c:8a:3c:59:b7:b8"  # Wi-Fi; the protocol reports ...b7, which does not wake it
STATE = "/var/lib/tv-projector"  # cert.pem/key.pem are the pairing


def start(unit):
    subprocess.run(["systemctl", "start", "--no-block", unit], check=False)


def wake():
    packet = b"\xff" * 6 + bytes.fromhex(MAC.replace(":", "")) * 16
    assert len(packet) == 102
    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as s:
        s.setsockopt(socket.SOL_SOCKET, socket.SO_BROADCAST, 1)
        s.sendto(packet, (BROADCAST, 9))


async def main(cmd):
    remote = AndroidTVRemote("optiplex", f"{STATE}/cert.pem", f"{STATE}/key.pem", HOST)
    await remote.async_generate_cert_if_missing()

    if cmd == "on":
        # One packet is not enough: it can get lost on Wi-Fi, and the first
        # to arrive may only bring the network up while is_on stays False.
        for _ in range(10):
            wake()
            await asyncio.sleep(2)
            try:
                await asyncio.wait_for(remote.async_connect(), 2)
            except (CannotConnect, ConnectionClosed, TimeoutError):
                continue
            if remote.is_on:
                break
        remote.disconnect()
    elif cmd == "pair":
        await remote.async_start_pairing()
        code = await asyncio.to_thread(input, "code shown on the projector: ")
        await remote.async_finish_pairing(code.strip())
    elif cmd == "off":
        try:
            await asyncio.wait_for(remote.async_connect(), 5)
        except (CannotConnect, ConnectionClosed, TimeoutError):
            return  # unreachable: already in standby
        # POWER is a toggle, and "off" also runs right after the projector
        # went to standby by itself, while its network is still up. The
        # projector drops the key for 2-4 s after its input lost the signal
        # (the session just stopped), so repeat until it reports standby,
        # which takes well under a second once a press is accepted.
        for _ in range(4):
            if not remote.is_on:
                break
            remote.send_key_command("POWER")
            await asyncio.sleep(2)
        remote.disconnect()
    elif cmd == "watch":
        # Every (re)connect reports the state again, also the networked
        # standby a wake passes through (off, then on 0.3 s later). Acting on
        # that "off" would stop the stack the Ins key just started.
        last = None

        def follow(on):
            nonlocal last
            if on != last:
                last = on
                start("greetd.service" if on else "tv-off.service")

        remote.add_is_on_updated_callback(follow)
        while True:
            try:
                await remote.async_connect()
                break
            except (CannotConnect, ConnectionClosed):
                await asyncio.sleep(10)
        remote.keep_reconnecting()
        await asyncio.Event().wait()
    else:
        sys.exit("usage: tv-projector watch|on|off|pair")


asyncio.run(main(sys.argv[1] if len(sys.argv) > 1 else ""))
