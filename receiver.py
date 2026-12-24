#!/usr/bin/env python3
"""The iMac side on Linux: receives `iMacDisplay send` from the MacBook and shows it with mpv.

Needs python3 and mpv. With avahi-publish the MacBook finds it by itself.
Options this script does not know are passed to mpv. Press q in the picture to disconnect.
"""
import argparse
import atexit
import ipaddress
import shutil
import socket
import struct
import subprocess
import sys
import threading
import time
from pathlib import Path

PORT = 47800
MAX_MESSAGE = 32 << 20
START = b"\x00\x00\x00\x01"
# An "access unit delimiter" tells mpv the frame is complete. Without it mpv holds the frame until
# the next one starts, which may not happen for minutes while the MacBook's screen is still.
END_OF_FRAME = START + b"\x46\x01\x50"
# --demuxer=lavf skips mpv's other format probes, which wait for more data than a still screen sends.
PLAYER = ["mpv", "--profile=low-latency", "--untimed", "--no-cache", "--demuxer=lavf", "--demuxer-lavf-format=hevc",
          "--hwdec=auto-safe", "--fullscreen", "--no-osc", "--osd-level=0", "--no-audio",
          "--cursor-autohide=always", "--stop-screensaver=always", "--input-terminal=no",
          "--title=iMacDisplay", "--quiet"]


def to_annexb(body):
    """One frame message -> HEVC byte stream. Raises ValueError on anything malformed.

    A message is the number of parameter sets (1 byte), then the sets and the frame's NAL units,
    every one of them as a 4-byte length followed by its bytes.
    """
    out, position, units = bytearray(), 1, 0
    while position < len(body):
        size = int.from_bytes(body[position:position + 4], "big")
        end = position + 4 + size
        if size == 0 or end > len(body):
            raise ValueError("bad length in a frame")
        out += START + body[position + 4:end]
        position, units = end, units + 1
    if not body or units <= body[0]:
        raise ValueError("frame without picture data")
    return bytes(out + END_OF_FRAME)


def panel_size():
    """Native resolution of the built-in screen, whatever the desktop's scaling is."""
    found = []
    for connector in Path("/sys/class/drm").glob("card*-*"):
        try:
            if (connector / "status").read_text().strip() == "connected":
                width, height = map(int, (connector / "modes").read_text().split()[0].split("x"))
                found.append(("eDP" in connector.name, width * height, width, height))
        except (OSError, IndexError, ValueError):
            pass
    if not found:
        sys.exit("Cannot tell the screen size. Pass it: --size 4096x2304")
    return max(found)[2:]


def interface_index(name):
    """0 for "any interface", None while the interface does not exist."""
    try:
        return socket.if_nametoindex(name) if name else 0
    except OSError:
        return None


def link_local(interface):
    try:
        for line in Path("/proc/net/if_inet6").read_text().splitlines():
            address, _, _, scope, _, name = line.split()
            if name == interface and scope == "20":
                return str(ipaddress.IPv6Address(int(address, 16)))
    except OSError:
        pass
    return None


def listen(interface):
    server = socket.socket(socket.AF_INET6, socket.SOCK_STREAM)
    server.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 0)
    server.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    if interface:  # accept the MacBook over the cable only, never over Wi-Fi
        server.setsockopt(socket.SOL_SOCKET, socket.SO_BINDTODEVICE, interface.encode())
    server.bind(("::", PORT))
    server.listen(1)
    server.settimeout(2)
    return server


def hang_up_when_closed(player, connection):
    player.wait()
    try:
        connection.shutdown(socket.SHUT_RDWR)
    except OSError:
        pass


def serve(connection, size, command):
    """Show one MacBook's picture until it leaves or the player is closed."""
    # Notice a pulled cable within seconds, even while the screen is static.
    connection.setsockopt(socket.SOL_SOCKET, socket.SO_KEEPALIVE, 1)
    for option, value in (("TCP_KEEPIDLE", 2), ("TCP_KEEPINTVL", 1), ("TCP_KEEPCNT", 3)):
        if hasattr(socket, option):
            connection.setsockopt(socket.IPPROTO_TCP, getattr(socket, option), value)
    player = None
    try:
        width, height = size
        connection.sendall(struct.pack(">III", width, height, 2 if width >= 3000 else 1))
        stream = connection.makefile("rb")
        while True:
            header = stream.read(4)
            length = int.from_bytes(header, "big")
            if len(header) < 4 or not 0 < length <= MAX_MESSAGE:
                break
            body = stream.read(length)
            if len(body) < length:
                break
            frame = to_annexb(body)
            if player is None:
                player = subprocess.Popen(command, stdin=subprocess.PIPE)
                threading.Thread(target=hang_up_when_closed, args=(player, connection), daemon=True).start()
            player.stdin.write(frame)
            player.stdin.flush()
    except (OSError, ValueError) as error:
        print("Connection ended:", error)
    finally:
        if player:
            player.kill()
            try:
                player.communicate()
            except OSError:
                pass
        connection.close()


def selftest():
    def item(data):
        return struct.pack(">I", len(data)) + data

    assert to_annexb(b"\x01" + item(b"set") + item(b"nal")) == START + b"set" + START + b"nal" + END_OF_FRAME
    for bad in (b"", b"\x00", b"\x00\x00\x00", b"\x00" + item(b""), b"\x00\x00\x00\x00\x09nal", b"\x01" + item(b"set")):
        try:
            to_annexb(bad)
        except ValueError:
            continue
        raise AssertionError(f"accepted {bad!r}")
    print("ok")


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter,
                                     allow_abbrev=False)
    parser.add_argument("--size", help="screen size as WIDTHxHEIGHT (default: the panel's own)")
    parser.add_argument("--interface", default="thunderbolt0",
                        help="accept connections from this interface only; empty for any (default: %(default)s)")
    parser.add_argument("--selftest", action="store_true")
    args, player_options = parser.parse_known_args()
    if args.selftest:
        return selftest()
    if not shutil.which("mpv"):
        sys.exit("mpv is not installed: sudo pacman -S --needed mpv")
    size = tuple(map(int, args.size.split("x"))) if args.size else panel_size()
    command = PLAYER + player_options + ["-"]
    print(f"Screen {size[0]}x{size[1]}")

    if shutil.which("avahi-publish"):
        publisher = subprocess.Popen(["avahi-publish", "-s", "iMac", "_imacdisplay._tcp", str(PORT)])
        atexit.register(publisher.terminate)
    else:
        print("avahi-publish is missing, so the MacBook cannot find this iMac by itself.")

    while True:
        index = interface_index(args.interface)
        if index is None:
            print(f"Waiting for {args.interface}: plug in the Thunderbolt cable.")
            while index is None:
                time.sleep(1)
                index = interface_index(args.interface)
        # The interface gets a new index when the cable is replugged, so listen again then.
        with listen(args.interface) as server:
            time.sleep(1)  # a new interface takes a moment to get its address
            address = link_local(args.interface)
            print("Waiting for the MacBook." + (f" If it does not find this iMac: send {address}%bridge0" if address else ""))
            while interface_index(args.interface) == index:
                try:
                    connection, _ = server.accept()
                except socket.timeout:
                    continue
                print("MacBook connected")
                serve(connection, size, command)
                print("Disconnected")


if __name__ == "__main__":
    try:
        main()
    except KeyboardInterrupt:
        pass
