<p align="center">
  <img src="docs/icon.png" width="128" alt="Rokaconnect icon">
</p>

<h1 align="center">Rokaconnect</h1>

<p align="center">
  A Dynamic Island for the MacBook notch, and a companion Android app that connects your phone and your Mac —
  files and clipboard, all over your own Wi-Fi.
</p>

<p align="center">
  <img src="docs/mac-edge-glow.png" width="460" alt="A file held at the Mac's screen edge">
</p>

---

## What it does

### Mac app (menu bar + notch island)
- **Dynamic Island in the notch.** Hover or click to open; it bounces when something happens.
- **Edge send.** Drag files to the Mac's right screen edge: they go straight to the phone, no device to pick.
- **Arrival effects.** Portal, Rainbow, Paper plane, Volcano, Classic or Off — pick one on either device and the other follows.
- **Pause, resume and cancel** a file going to or coming from the phone, right at the top of the open island (and in Settings → Recent transfers).
- **USB cable mode.** Plug in your Android phone and transfers go through the cable automatically.
  It is about 2× faster than Wi-Fi even on a USB 2.0 cable, and faster still on a USB 3 cable.
- **Clipboard sync.** Copy on the Mac, paste on the phone, and the other way round.
- **Quick Share compatible.** Android phones can send to the Mac with the built-in Share → Quick Share.
- **Devices widget.** Battery rings for the Mac, your phone and your earbuds, Galaxy Buds noise control on the Mac
  (Off · Noise cancelling · Ambient), and Lock Mac, Ring phone, Send files and Keep awake.
- **Lock & unlock popup.** A Face ID-style popup drops from the notch when you unlock, and before Rokaconnect locks the Mac.
  Three styles (Face ID, Lock bounce, Glow ring) and your pick of lock and unlock sounds. The Mac itself still unlocks
  with Touch ID, Apple Watch or your password — a MacBook has no Face ID camera, and no app can unlock the Mac.
- **Extras.** Battery and AirPods alerts, Touch ID lock for Settings.
- **No music in the notch.** macOS now shows what's playing in the notch by itself, so Rokaconnect leaves that to macOS.

### Android app
- **Send photos and files** to the Mac in one tap, or with Share → Rokaconnect from any app. They are saved in
  the `RokaConnect` folder on the Mac's Desktop.
- **Pause, resume and cancel** a file while it moves either way, from the phone island, the app's Activity list or the
  Mac's island. If a transfer is cut off (Wi-Fi lost, app closed), sending the same file again continues where it stopped.
- **The same arrival effects as the Mac**, kept in sync with it.
- **Receive automatically.** Files the Mac sends are saved to `Downloads/Rokaconnect`, even with the app closed.
- **Phone island.** A small island around the camera hole that shows transfers over any app.
  It finds the camera position by itself, with optional fine-tuning.
- **Clipboard sync** both ways, and a live speed readout while transferring.
- **Same island design as the Mac:** the Devices page with the Mac's and the phone's battery, and Lock Mac / Keep Mac awake.
  (No music on the phone island: Samsung phones already show what's playing in their own pop-up.)
- **Light on battery.** With the screen off the app doesn't touch the network at all; files and clipboard from the
  Mac arrive as soon as you turn the screen on. The app is about 3 MB.
- **Uses the USB cable by itself** when the phone is plugged into the Mac (USB debugging on).

## Edge send

Drag files from Finder to the Mac's right screen edge and hold: the edge glows (or the Portal ring opens). Let go
and they go to the phone, where they fly in with your arrival effect.

<p align="center">
  <img src="docs/mac-settings-portal.png" width="520" alt="Portal settings on the Mac">
</p>

<p align="center">
  <img src="docs/mac-portal-arrival.png" width="640" alt="Portal animation on the Mac">
</p>

## Pause, resume and cancel

While a file moves between the phone and the Mac — either way — open either island (or the app's Activity list) to
pause ⏸, resume ▶ or cancel ✕ it. A button on one device works on both. If the transfer is cut off — Wi-Fi lost,
app closed, phone asleep — only the missing part travels next time: send the same file again from the phone, or let
the phone continue a file from the Mac by itself once the Mac answers again. Cancel deletes what had arrived.

<p align="center">
  <img src="docs/mac-island-pause.png" width="430" alt="A paused file at the top of the Mac's open island">
  &nbsp;
  <img src="docs/android-island-pause.png" width="210" alt="The same file paused on the phone island">
</p>

## Privacy

- Everything stays on your local network. There is no server and no account.
- Pairing uses a code from the Mac (scan the QR code). Every transfer is encrypted with AES-256-GCM using a key derived from that code, and each message is accepted only once.
- Quick Share asks before accepting anything from a nearby device, never opens received links by itself, and marks received files so Gatekeeper checks them.
- Pairing links ask before replacing a pairing, and passwords copied from password managers are never synced.
- The Android app does not read your notifications.

## Requirements

| | Minimum |
|---|---|
| Mac | macOS 14.2 or later. A notch is recommended. The Liquid Glass look needs macOS 26. |
| Android | Android 10 (API 29) or later |
| Network | Mac and phone on the same Wi-Fi |

## Build from source

### Mac
```bash
./build.sh
```
This builds `build/Rokaconnect.app`. Copy the app to `/Applications`.

Needs Xcode (or the Xcode command-line tools) with Swift 5.9 or later.

### Android
```bash
cd android
./gradlew assembleRelease
```
The APK is written to `android/app/build/outputs/apk/release/`. Needs JDK 17 or later and the Android SDK (compileSdk 36).

## First run

1. Open Rokaconnect on the Mac, then go to **Settings → Portal**. It shows a QR code.
2. Install the Android app and tap **Scan QR code on Mac**.
3. On the phone, finish the short **Setup** list, which turns on only the permissions the island needs.

The Mac app is not notarized, so the first time, right-click it and choose **Open**. On Android, allow the
install when asked (if Play Protect warns, choose *More details → Install anyway*).

## Project layout

```
Sources/Rokaconnect/   Mac app (SwiftUI)
  Island.swift           the notch island
  PortalReceiver.swift   receiving files from the phone + arrival animation
  PortalProtocol.swift   the encrypted Portal wire protocol
  Share/                 edge send, Quick Share, USB cable mode
android/               Android app (Kotlin, Jetpack Compose)
tools/                 small helper scripts (icon generation, test client)
docs/                  screenshots
```

## USB cable mode (fastest)

Plug the phone into the Mac. The first time, the phone asks to open Rokaconnect for the USB accessory:
tick **Always** and tap **OK**. **No USB debugging needed** — the Mac uses Google's Android Open Accessory mode.

If USB debugging is on and Google's [platform-tools](https://developer.android.com/tools/releases/platform-tools) (`adb`)
are installed, Rokaconnect uses `adb reverse` instead, which is faster. Either way it is the same encrypted protocol.
Measured on a Galaxy S24 Ultra with the USB 2.0 cable that comes in the box (300 MB file):

| | Speed |
|---|---|
| Wi-Fi, phone → Mac | 13.2 MB/s (200 MB file, 4 connections at once — depends on the Wi-Fi signal) |
| USB cable, phone → Mac | 34.6 MB/s |
| USB cable, Mac → phone | 33.4 MB/s (adb) · 22.9 MB/s (no USB debugging) |

That cable is the limit (USB 2.0, 480 Mb/s): Rokaconnect reaches about 90 % of what the link itself carries
(raw Wi-Fi 17.5 MB/s, raw USB Turbo 37.4 MB/s), and the Mac side handles over 1 GB/s. A USB 3 data cable lets the
phone's USB 3.2 port go much faster. The Connection card shows which cable you have (USB 2 or USB 3) and how many
times faster than Wi-Fi it is; for a USB 3 cable it measures this on your first big transfer.

## Good to know

- **Quick Share** support uses message formats from Google's open-source
  [nearby](https://github.com/google/nearby) and [ukey2](https://github.com/google/ukey2) projects (Apache-2.0).
- macOS does not let apps draw on the lock screen, so the animation plays right after you unlock.

## Author

**Lok Bahadur Roka Magar** — creator, from Nepal 🇳🇵

Facebook [iamlokeshmagar](https://facebook.com/iamlokeshmagar) ·
Instagram [@iamlokeshmagar](https://instagram.com/iamlokeshmagar) ·
TikTok [@lokeshmagar000](https://www.tiktok.com/@lokeshmagar000)

## License

[MIT](LICENSE)
