# iMac Display

Uses an old iMac (or another Mac) as a second 60 Hz display for the MacBook, at its full resolution up to 4096x2304, over Wi-Fi (or a cable, if one is connected).

## Build
On the MacBook (Apple silicon, macOS 14 or later, with Xcode installed), run `./build.sh`. Both apps land in `build/`.

`build.sh` signs the Sender with your Apple Development certificate if you have one. That certificate contains your name, so don't share the built app publicly.

## iMac (once, macOS Catalina or later)
1. AirDrop `build/iMac Display Receiver.app` to the iMac.
2. Right-click the app, choose **Open**, then **Open** again. It isn't notarized by Apple, so a plain double-click is blocked the first time.
3. It fills the screen and shows a pairing code. If macOS asks about incoming connections, click **Allow**.

## MacBook
1. Open `build/iMac Display Sender.app`. Allow local network access if asked.
2. Pick the iMac, type the pairing code, press **Start**.
3. The first time, turn on Screen Recording for the app in System Settings > Privacy & Security, then quit and reopen it.
4. Arrange the screens in System Settings > Displays. The new one is called "iMac Display".

On the iMac: **S** shows speed and lag, **Esc** quits.

## Resolution
- **Automatic** asks the other Mac for its screen size and matches it. A 27-inch 2009-2014 iMac gets its full 2560x1440.
- **Presets** cover iMacs, Apple displays, and MacBooks. You can switch while connected; the picture drops out for a moment.
- Larger screens, such as 5K iMacs and the Studio Display, get 4096x2304 scaled to fit. That is the limit of hardware H.264.
- Automatic needs version 1.1 on both Macs. With a 1.0 receiver it uses 2560x1440.

## Best results on Wi-Fi
- Put both Macs on the same 5 GHz network, close to the router.
- If the iMac is near the router, plugging the iMac into it with Ethernet helps a lot.
- Use "Weak Wi-Fi" if it stutters. Use "Sharpest" for photos and mostly still work.

## Good to know
- "Play sound on the iMac" mutes the MacBook and unmutes it when you stop. If the app crashes, unmute it yourself.
- The virtual display uses an undocumented Apple API, so a macOS update could break it.
- The picture and sound are encrypted. Only a Mac with the pairing code can connect.
