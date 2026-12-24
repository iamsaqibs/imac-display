# iMac as a second display

For an iMac that has no Target Display Mode (2014 Retina 5K and later). The MacBook creates a
virtual display called "iMac", encodes it as HEVC and sends it over Thunderbolt to a full-screen app.

## Set up (once)
1. `./build.sh`
2. AirDrop `build/iMacDisplay.zip` to the iMac, unzip, move the app to Applications.
3. First launch on the iMac: right-click the app, Open, Open (it is not notarized).
   If the firewall asks about incoming connections, click Allow.

## Use
1. Connect the two Macs with a Thunderbolt cable (a charging-only USB-C cable will not work).
   Plug it straight into the MacBook. Allow the accessory if asked.
2. iMac: open iMacDisplay. It shows "Waiting for the MacBook".
3. MacBook:

       ~/Documents/projects/imac-display/build/iMacDisplay.app/Contents/MacOS/iMacDisplay send

   Allow Screen Recording and Local Network for your terminal if asked.
4. System Settings > Displays: drag "iMac" to where the iMac sits.

Stop: Ctrl-C on the MacBook. Quit on the iMac: Esc.

## If something is off
- "not over Thunderbolt", or it keeps looking: check System Settings > Network > Thunderbolt Bridge
  on both Macs, and that the iMac app is open.
- Stutter or lag: add `--width 3840` (then `3072`) after `send`.
- Ethernet instead of Thunderbolt: `send <iMac IP address>`. Wi-Fi is deliberately not accepted.
- The stream is not encrypted or authenticated. Fine on a direct cable; do not use it on a shared network.

`iMacDisplay selftest` checks the encode, packet and decode path.
The virtual display uses a private Apple API (`private.h`), so a macOS update could break it.
