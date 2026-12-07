# Melt

A macOS screensaver that melts your screen.

![Melt on a made-up desktop: waterfalls of paint pour down over the windows, with a rainbow showing through the tears](docs/melt.gif)

*30 seconds of melt at 3× speed, rendered by Melt's own code. The desktop is a made-up picture,
not a real screen.*

When it starts, Melt takes a still of each display and slowly melts it. Bright parts drip
down in waterfalls, and where the paint tears open, a slowly shifting rainbow "behind the
screen" shows through and gets pulled down with the flow. Each frame builds on the last, and
every start places the waterfalls differently.

- One melt per display, on every connected display.
- Drawn with Metal on the GPU that already drives each display. 30 frames per second, then
  20 after 10 minutes (the melt slows down to match), so it can run all night.
- No network access. The screenshot stays in memory and is never saved or sent anywhere. The
  only file it writes is a small text log.

## Requirements

- macOS 14 (Sonoma) or later.
- Screen Recording permission for macOS's screensaver helper (see
  [below](#screen-recording-permission)). Without it, Melt only sees your desktop picture and the
  menu bar, so that is what melts.

Melt has been tested only on macOS 26 (Tahoe) on an Intel Mac. It is built for Apple Silicon too
and should work there and on macOS 14–15, but that is untested. Reports are welcome in Issues.

## Install

### Download

1. Download `Melt.saver.zip` from the [latest release](../../releases/latest) and unzip it.
2. Double-click `Melt.saver`. System Settings offers to install it; choose to install it for
   this user only.
3. If macOS says it can't check the screensaver for malicious software: Melt is not notarized
   by Apple (that needs a paid developer account). Open **System Settings → Privacy & Security**,
   scroll down and click **Open Anyway**. Or remove the download mark in Terminal and double-click
   it again:
   ```
   xattr -dr com.apple.quarantine ~/Downloads/Melt.saver
   ```
4. In **System Settings → Screen Saver**, pick **Melt**.
5. Give the screensaver helper Screen Recording permission (next section).

### Build from source

You need Apple's Command Line Tools (`xcode-select --install`); Xcode itself is not needed.

```
git clone https://github.com/alyssa-adams/melt-screensaver.git
cd melt-screensaver
./build.sh install
```

This builds `build/Melt.saver` for both Apple Silicon and Intel and copies it to
`~/Library/Screen Savers/`. Building can take several minutes, especially on Intel Macs. Then pick Melt in
System Settings and give the permission below. `./build.sh uninstall` removes it again.

## Screen Recording permission

Since macOS 10.15, every screensaver that doesn't come from Apple runs inside an Apple helper
called `legacyScreenSaver`. To see what is on the screen, that helper needs Screen Recording
permission, and macOS does not ask for it on its own:

1. Open **System Settings → Privacy & Security → Screen & System Audio Recording**.
2. Click **+**, press **Cmd+Shift+G**, paste
   `/System/Library/Frameworks/ScreenSaver.framework/PlugIns/legacyScreenSaver.appex`,
   press Return and click **Open**.
3. Make sure the new `legacyScreenSaver` entry is turned on.

This permission covers every third-party screensaver you have installed, not only Melt, so
only keep screensavers you trust.

To try it right away: `open -a ScreenSaverEngine` in Terminal (move the mouse to stop it).

## Uninstall

1. Pick another screensaver in System Settings.
2. Delete `~/Library/Screen Savers/Melt.saver` (or run `./build.sh uninstall`).
3. Run `killall legacyScreenSaver`, so the helper lets go of the old copy.
4. If no other screensaver needs it, remove `legacyScreenSaver` from Screen & System Audio
   Recording.

## Changing the look

Open `playground/melt.html` in a browser (Safari, Chrome or Firefox). It runs the same melt in
WebGL. Drop a screenshot of your own screen onto it, move the sliders, then click **Copy
settings** and copy the values into `melt/MeltSettings.swift` (the names are the same). Rebuild
with `./build.sh install`.

Test with a screenshot of what is really on your screen: "Only bright drips" decides how much
dark areas melt, and a mostly dark screen hardly moves at high values.

## How it works

- **The still.** Melt captures each display with ScreenCaptureKit, leaving out the windows macOS
  uses to show the screensaver. On macOS 26 the windows shrink away for a moment as a
  screensaver starts. So Melt watches the idle time and captures every display about 1.6 s before
  the screensaver is due, then shows that still the moment macOS opens the screensaver.
- **The melt.** Each pixel has a speed. Inside the waterfalls, bright paint gains speed and dim
  paint is held back by drag. Where moving paint tears away from slower paint above it, the
  colour screen behind shows through and flows on with it. The simulation runs at one pixel per
  point (half resolution on Retina displays); parts that haven't moved yet are drawn from the
  full-resolution still.
- **macOS 26's screensaver quirks.** macOS keeps the screensaver helper running between runs and
  starts old screensaver views again next to new ones. It also calls the System Settings preview
  as if it were full screen, and reports the screensaver's window as hidden even when it is shown.
  Melt draws one melt per display into every view macOS gives it. A tiny screenshot of a
  corner then tells which view is really on screen, and only that one is drawn from then on.
  Melt never relies on the window's visibility.
- **The log** is at
  `~/Library/Containers/com.apple.ScreenSaver.Engine.legacyScreenSaver/Data/Library/Caches/MeltSaver/melt.log`.
  It starts over past 256 KB.

## Known issues

- If you start the screensaver by hand or with a hot corner, macOS's brief "shrink" animation can
  show before the melt, because that start can't be foreseen.
- macOS 26 has its own bugs with third-party screensavers on several displays (Apple feedback
  FB19204084 and FB19206021). Melt works around the ones it can.

## License

MIT. See [LICENSE](LICENSE).
