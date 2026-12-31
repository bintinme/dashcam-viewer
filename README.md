# Dashcam Viewer for Mac

Live view, playback and downloads for Wi-Fi dashcams and action cameras.

| Family | Tested camera | Live view | Files | Settings | Record / photo buttons |
|---|---|---|---|---|---|
| Novatek (HTTP, port 80) | Aoocci R2 | yes | yes | yes | yes |
| iCatch (PTP/IP, port 15740) | FX60C | yes, see below | yes | yes | no |

Other cameras with these chipsets should work but are untested. Cameras with other chipsets aren't supported.

## Install
Needs macOS 14 or later, on Apple silicon or Intel.

1. Download the `.dmg` from [Releases](https://github.com/bintinme/dashcam-viewer/releases/latest) and open it.
2. Drag Dashcam Viewer onto the Applications folder, then eject the disk image. A zip is there too if you prefer.
3. Open it once. macOS will block it, because the app isn't notarized by Apple.
   Go to System Settings > Privacy & Security, scroll down and choose Open Anyway.
   If you'd rather not, build it yourself as described below.

## Use
1. Turn on the camera's Wi-Fi and join its network on the Mac.
2. Open Dashcam Viewer. It finds the camera by itself; if not, type its address.
   The first time, macOS asks to let it find devices on the local network: choose Allow.
3. Downloads go to `Movies/Dashcam Viewer`, in a folder per camera family.

More help is in the app's Help menu.

Settings change on the camera only when you choose Save to Camera. Presets are kept on this Mac, per camera family.

The camera's battery level shows at the top of the window: a percentage on iCatch cameras, a rough level on Novatek ones.
Settings can go back to normal in two ways, depending on what the camera offers:
- **Load Defaults** (iCatch) fills in the camera's own defaults to review and save. File format and microphone aren't included.
- **Factory Reset** (Novatek) resets every setting at once, after a confirmation. It may also reset the Wi-Fi name and password.

Both, and the Novatek battery level, have only been tested on simulated cameras so far.
Save a preset and copy your recordings before using Factory Reset.

In the Memory Card tab, tick several files (or use Select All) to download or delete them together.

You can also clear space there, if the camera offers it. Both ask first, neither can be undone, and recording has to be stopped:
- **Delete** removes the files you selected. Protected files are kept if the camera refuses to delete them.
- **Format Card** erases the whole card, including protected files. It never touches the camera's internal storage.

Deleting and formatting have only been tested on simulated cameras so far. Try Delete on a file you don't need first.

The app never flashes firmware, and never edits Wi-Fi details itself.
`.TS` recordings can't play inside the app; download them and use a player such as VLC.
iCatch cameras can refuse live view until restarted if an earlier stream wasn't closed properly.

## Build and check
- `./scripts/build-app.sh` needs Apple's Command Line Tools, not full Xcode. Add `--zip` to package a release, then run `./scripts/make-dmg.sh` for the disk image.
- `swift build -c release && ./scripts/check.sh` tests both families against simulators; add `--camera` to also read from a connected one.
- `camcheck settings` lists a camera's settings; `camcheck try-setting ID` changes one and puts it back.
- `scripts/make-icon.swift` draws the app icon.
- To support another family, implement the `Camera` protocol in `Sources/CameraKit` and add it to `CameraFinder`.

## About
Developed by bintin, December 2026. Released under the [MIT License](LICENSE).

Not affiliated with or endorsed by any camera or chip maker. Changing camera settings is at your own risk.
