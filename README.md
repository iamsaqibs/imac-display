# iMac as a second display

Use an old iMac as a second screen for a MacBook over a Thunderbolt cable, with nothing to buy.
The MacBook creates a virtual display called "iMac", encodes it as HEVC and sends it down the
cable; the iMac shows it full screen.

[![License: MIT](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE)
![Sends from macOS 12.3+](https://img.shields.io/badge/sends%20from-macOS%2012.3%2B-black)
![Shows on Linux or macOS](https://img.shields.io/badge/shows%20on-Linux%20%7C%20macOS-informational)

![A demo window on the virtual iMac display](docs/screenshot.png)

*A demo window on the MacBook's virtual "iMac" display, as received by `receiver.py` in a Linux
test container.*

## Status

Early (v0.1.0). Tested from a MacBook Air M3 on macOS 27.3 to a Linux container that decodes in
software. **Not yet confirmed on a real iMac:** the Thunderbolt link, automatic discovery,
hardware decoding, and the `nmcli` and `ufw` commands below. Reports and pull requests are welcome.

## Why

Target Display Mode does not exist on the 2014 Retina 5K iMac or anything later, and Apple's
AirPlay to Mac needs a 2019 or later iMac as the receiver. A 2017 iMac gets neither.

## How it works

```mermaid
flowchart LR
  subgraph mac[MacBook]
    A[Virtual display] --> B[ScreenCaptureKit] --> C[HEVC encoder]
  end
  subgraph imac[iMac]
    D[receiver.py] --> E[mpv, full screen]
  end
  C -- Thunderbolt Bridge --> D
```

The iMac reports its panel size, so the virtual display matches it.

## Requirements

| | |
|---|---|
| MacBook | macOS 12.3 or later, with Xcode or the Command Line Tools (`xcode-select --install`) |
| iMac | Linux with `python3` and `mpv` (written for CachyOS / Arch), or macOS 11 or later |
| Cable | Thunderbolt. A charging-only USB-C cable will not work |

## Set up the MacBook

    git clone https://github.com/iamsaqibs/imac-display.git
    cd imac-display
    ./build.sh

## Set up the iMac (CachyOS / Arch)

    sudo pacman -S --needed git mpv avahi libva-utils
    sudo systemctl enable --now avahi-daemon
    git clone https://github.com/iamsaqibs/imac-display.git

Plug in the Thunderbolt cable, then give its network link an address:

    ip link show thunderbolt0                  # missing? sudo modprobe thunderbolt-net
    sudo nmcli connection add type ethernet ifname thunderbolt0 con-name macbook \
        ipv4.method link-local ipv6.method link-local
    sudo nmcli connection up macbook

If `ufw` is on (`sudo ufw status`), let the MacBook in over the cable only:

    sudo ufw allow in on thunderbolt0 to any port 47800 proto tcp
    sudo ufw allow in on thunderbolt0 to any port 5353 proto udp

## Use

1. Connect the two with a Thunderbolt cable, plugged straight into the MacBook. Allow the
   accessory if asked.
2. iMac, from a terminal in the desktop session:

       ./imac-display/receiver.py

3. MacBook, from the `imac-display` folder:

       ./build/iMacDisplay.app/Contents/MacOS/iMacDisplay send

   Allow Screen Recording and Local Network for your terminal if asked.
4. MacBook, System Settings > Displays: drag "iMac" to where the iMac sits.

Stop: Ctrl-C on the MacBook. On the iMac, `q` closes the picture and Ctrl-C stops the receiver.

## If something is off

- **The MacBook does not find the iMac:** the receiver prints a `send fe80::...%bridge0` command
  to use instead. Also check System Settings > Network > Thunderbolt Bridge on the MacBook.
- **`thunderbolt0` never appears:** check the cable, then try booting the iMac with it plugged in.
  If the interface has another name, pass `--interface NAME`. As a last resort, have Linux start
  the controller's firmware (untested here; a reboot undoes it):

      modinfo -p thunderbolt | grep start_icm     # does this kernel have the option?
      sudo modprobe -r thunderbolt_net thunderbolt
      sudo modprobe thunderbolt start_icm=1
      sudo modprobe thunderbolt-net

- **No Thunderbolt link at all:** run an Ethernet cable directly between the two. On the iMac, use
  the Ethernet interface's name (`ip link`) in the `nmcli` and `ufw` commands above, and start
  `./receiver.py --interface NAME`. On the MacBook, run `send` with the `fe80::...` address it
  prints, but replace `%bridge0` with the Mac's Ethernet interface, for example `%en6`
  (`networksetup -listallhardwareports`).
- **Stutter or lag:** add `--width 3840` (then `3072`, `2560`) after `send`.
- **Is the iMac decoding in hardware?** The receiver should print `Using hardware decoding`, and
  `vainfo | grep -i hevc` should list a profile. Without it, use `--width 2560`.
- **Extra mpv options** go straight through, for example `./receiver.py --hwdec=vaapi`.

## iMac running macOS instead

Run `./build.sh` on the MacBook, AirDrop `build/iMacDisplay.zip` to the iMac, unzip it, then
right-click the app, Open, Open (it is not notarized). Allow incoming connections if the firewall
asks. Open it before running `send`. Esc quits. The Intel build has not been run on an Intel Mac.

## Limits

- The stream is not encrypted or authenticated. Both receivers are meant for a direct cable: the
  Linux one listens on `thunderbolt0` only, the macOS one on anything but Wi-Fi.
- The virtual display uses a private Apple API (`private.h`), so a macOS update could break it.
- No audio, and the iMac's keyboard and mouse do not control the MacBook.

## Checks

    ./receiver.py --selftest
    ./build/iMacDisplay.app/Contents/MacOS/iMacDisplay selftest

## License

[MIT](LICENSE)
