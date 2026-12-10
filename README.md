# Ecosystem

**Use your Android phone and Windows PC as one setup.** See and control either device from the other, open several screens at once, and move files at full network speed — over a **USB cable**, the same **Wi-Fi / hotspot**, or **the internet from anywhere**.

Pair two devices once. After that they find each other on their own, and a phone that was plugged into the PC once can be controlled with **no screen-sharing prompt**, even with its screen off.

| | Phone → PC | PC → Phone | Phone ↔ Phone, PC ↔ PC |
|---|---|---|---|
| **See the screen** | hardware H.264 (NVENC / AMF / QSV) | hardware H.264 (MediaCodec) | ✓ |
| **Control** | trackpad or touch, full PC keyboard, shortcuts | mouse = touch, keyboard, Back / Home / Recents | ✓ |
| **Sound** | the PC's sound plays on the phone | the phone's sound plays on the PC (direct access) | ✓ |
| **Files** | browse the whole PC, send, download | browse the whole phone, drag & drop | ✓ |
| **Clipboard** | synced while connected | ✓ | ✓ |
| **Find a lost phone** | — | live location, ring, camera, microphone | phone ↔ phone |
| **Desktop (DeX)** | the phone is the trackpad of its own desktop | a Samsung phone's desktop in a window | — |
| **Webcam & mic** | — | the phone's camera and microphone in the PC's sites and apps | — |
| **QuickDrop** | any browser on the network downloads from the phone (QR / address), no app needed | same, from the PC | ✓ |

**Download:** [the latest release](https://github.com/parthiv-svnit/my_ecosystem/releases/latest) has the Windows installer, a portable Windows zip and the Android APKs.

## Contents

1. [Features](#features)
2. [Install](#install)
3. [Getting started](#getting-started)
4. [Direct access: control a phone you can't reach](#direct-access-control-a-phone-you-cant-reach)
5. [Find a lost phone](#find-a-lost-phone)
6. [Using it](#using-it)
7. [Files](#files)
8. [QuickDrop: share with any browser](#quickdrop-share-with-any-browser)
9. [Build from source](#build-from-source)
10. [Tests](#tests)
11. [Project layout](#project-layout)
12. [How it works](#how-it-works)
13. [Troubleshooting](#troubleshooting)

---

## Features

- **Three ways to connect, kept separate:** Local (same Wi-Fi or hotspot), Wired (USB cable) and Remote (internet, peer-to-peer).
- **Screens inside the app window** on the PC, decoded on the GPU. Open several devices as tabs or side by side.
- **Low latency on any link:** every frame is acknowledged. When the network falls behind, the sender skips frames instead of letting them pile up, and lowers the bitrate to what the link carries. The live round-trip time is shown in the viewer.
- **Direct access** for phones: no "Start now" prompt, real multi-touch and keys, the phone's sound on the PC, and the phone's own screen can stay off.
- **Sound:** the device you're viewing plays on the device you're holding (Opus, kept under 0.2 s behind). Only the screen on show is heard. **Listen** plays a device's sound without its screen.
- **Trackpad only:** control a device without its picture, while you look at its own screen.
- **Desktop (DeX):** a Samsung phone's desktop (One UI 8 or later) in a window on the PC, used with the PC's mouse and keyboard, or with the phone itself as its trackpad.
- **A phone as the PC's webcam and microphone:** sites and apps on the PC can pick the phone's camera (**Ecosystem Camera**) and its microphone.
- **Previews:** photos, videos and music on another device open straight away, without downloading them.
- **Find a lost phone:** its live location, ring it, see through its camera and hear through its microphone, also while it's locked. Off until you turn it on, and the phone always shows it.
- **Part of the system:** the Windows installer adds Start-menu shortcuts, start with Windows, and **Send with Ecosystem** to Explorer's right-click menu and *Send to*; on Android, Ecosystem is in every app's **Share** sheet.
- **Fast file transfer:** parallel encrypted streams, large files split into pieces, whole folders, and unfinished files kept separate until complete.
- **QuickDrop:** share files, or the whole storage, with any phone, tablet or computer on the same network through its web browser: it scans a QR code or types an address, no app needed. Downloads resume, folders come as one zip, and when the sharing device's address changes mid-download the page finds it again and carries on.
- **Multi-device:** tick several devices to send the same files to all of them, or to open all their screens.
- **Secure by default:** TLS everywhere, certificate pinning, a 6-digit code check when pairing, and signed single-use connection requests.

## Install

Get the files from [Releases](https://github.com/parthiv-svnit/my_ecosystem/releases/latest), or [build them yourself](#build-from-source) (they land in `dist\`):

| Platform | File | Notes |
|---|---|---|
| **Windows 10/11 (64-bit)** | `Ecosystem-Setup.exe` (installer) | Start-menu and desktop shortcuts, start with Windows, **Send with Ecosystem** in Explorer's right-click menu and *Send to*. Installs for the current user, no administrator needed. |
| | `Ecosystem-Windows-x64.zip` (portable) | Unzip anywhere and run `Ecosystem.exe`. |
| **Android 7+** | `Ecosystem-Android.apk` | 64-bit phones (almost all phones from the last years). |
| | `Ecosystem-Android-32bit.apk` / `Ecosystem-Android-x86_64.apk` | Older 32-bit phones / emulators and x86 tablets. |

The Android app isn't from the Play Store, so the phone asks once to allow installing apps from your browser or file manager.

- The first time the PC app runs, Windows Firewall asks about `Ecosystem.exe`. Allow it **on Private networks at least**, so your phone can reach the PC.
- To install the APK from the PC on a phone connected with USB debugging:

  ```
  "%LOCALAPPDATA%\Android\Sdk\platform-tools\adb.exe" install -r dist\Ecosystem-Android.apk
  ```

## Getting started

1. Open Ecosystem on both devices.
2. Put them on the same Wi-Fi or hotspot, or plug the phone into the PC with **USB debugging** on.
3. Tap **Pair a new device** and pick the other device. If it isn't listed, type its IP address (shown in Settings on the other device).
4. Both screens show the **same 6-digit code**. Check that it matches, then accept on the other device.

The device now appears under **My devices** on both sides. Pairing works both ways: either device can control the other.

Pick how to connect with the **Local / Wired / Remote** switch at the top of the **Devices** page, or swipe the device list left or right (on the PC also in the tray menu). The app remembers the choice:

- **Local:** devices on the same Wi-Fi or hotspot find each other automatically. 5 GHz Wi-Fi is best.
- **Wired:** a USB cable. The PC sets up `adb reverse` / `adb forward` for every phone with USB debugging on. Lowest latency, no Wi-Fi needed. The Windows build bundles adb.
- **Remote:** works anywhere, as long as both devices have internet. Devices find each other through public MQTT brokers, then connect **peer-to-peer** with WebRTC. Some networks block peer-to-peer (strict campus or office firewalls, some mobile carriers); on those, add a free TURN relay in *Settings → Remote* on both devices.

## Direct access: control a phone you can't reach

Plug the paired phone into the PC **once** (USB debugging on, Ecosystem running on both). The PC sets the phone up by itself and shows *"<phone>: direct access is on"*. From then on:

- **No "Start now" prompt.** The PC grants screen capture once, and that lasts across restarts.
- **Real touch and keys:** multi-touch, held keys, fast typing.
- **Its sound plays on the PC** (Android 11+). The phone's own speaker is silent meanwhile, and plays again when you close the screen.
- **The phone's own screen stays on** by default, so you can watch it too; the ⊘ button in the PC viewer turns it off while you use it. A sleeping phone wakes up for the session and goes back to sleep afterwards.
- **Stop on the phone ends only the sharing.** While a device sees or controls the phone, the phone's **Devices** page says so with a **Stop** button: it ends that session, and leaves control allowed and direct access on. The viewer says the sharing was stopped there instead of reconnecting by itself; connecting again later works as usual.
- **No cable needed afterwards:** it works over Local and Remote too.

The full direct mode lasts until the phone restarts (Android ends it); updating Ecosystem doesn't end it, it restarts itself from the new version. After a restart, plug the phone in once to turn it back on: the app, the viewer and the device card say when that's needed and why. Until then, screen sharing still starts without a prompt, and input falls back to the Accessibility service, which the PC also switches on.

**Unplugging doesn't end it.** Many phones restart their USB debugging service when the cable comes out, and Android then closes what it had started, direct access included. So during the wired setup the PC also turns on USB debugging over the network (`adb tcpip`, until the phone restarts), and the phone asks once: *"Allow USB debugging?"* for Ecosystem's own key. Tick **Always allow** and tap **Allow**. From then on the phone starts direct access again by itself whenever a device connects (*Settings → Direct access* says **On — resting** in between). Any other computer on the network would still need your OK on the phone. Turn it off with *Settings → Direct access → Keep it after unplugging* (USB debugging over the network, once on, stays on until the phone restarts).

Without a PC at hand, give the permissions in *Settings → Phone permissions*:

| Permission | Why |
|---|---|
| **Accessibility → Ecosystem → On** | Input when direct access is off. Greyed out on Android 13+ for sideloaded apps? *App info → ⋮ → Allow restricted settings*. |
| **All files access** | Lets your PC browse the phone and save files anywhere. |
| **Notifications** | Alerts for received files and screen-sharing requests. |
| **Run in background** (battery unrestricted) | Keeps the phone reachable while the app is closed. |

**Xiaomi / Redmi / POCO:** also enable *Developer options → USB debugging (Security settings)*; **OPPO / realme / OnePlus:** *Developer options → Disable permission monitoring*. Otherwise Android refuses touches from direct access, and the viewer says so.

The *"Ecosystem is active"* notification is required by Android for background running. Tap it to hide it; the app keeps working.

### Battery

Running all the time, Ecosystem only answers: connections, screen sharing, control and files. Everything else runs while it's used, or when you turn it on:

- **Asleep on battery,** the phone still answers your devices on the same network, after a moment (Wi-Fi wakes it for each connection). Sessions keep it awake while they last, and transfers while they run.
- *Settings → Battery → Stay reachable with the screen off* (off by default; always on while charging): keeps the processor and Wi-Fi awake, so connections answer at once and **Remote** reaches the phone while it sleeps. It lets go below 10% unless charging.
- **Out of sight,** the app looks around far less: the network scan every minute instead of every 6 s, Remote presence once a minute instead of every 10 s, no device re-checks; it catches up the moment you open it. This goes for the PC's tray too, so it stops waking your phone every few seconds.
- **Find this phone** (location, camera, microphone) is used only while a device is finding it, and only when you turned it on.

## Find a lost phone

Turn it on **before** the phone is lost, on the phone: *Settings → Find this phone → Let my paired devices find this phone*, and allow what it lists (location — *all the time* so it works after a restart too — camera, microphone, notifications).

Then, from any paired device: **⋮ → Find device** on the phone's card. It shows

- its **location** (with accuracy and age; the last one is kept, for when the phone is offline): **Refresh** asks for a fresh fix, **Live updates** follows it as it moves; **Open in Maps** and **Copy**;
- **battery**, screen on/off, locked or not, and its network; **Ring** (20 s at full volume, even on silent);
- its **camera** (back or front) and **microphone**, live;
- **Turn on** location when it's off on the phone (with direct access).

It works while the phone is locked or idle, as long as it's on, online (use **Remote** when it isn't on your network) and Ecosystem was opened once since it last restarted.

Privacy: only paired devices (TLS, pinned certificates, signed requests) can ask, only while the switch is on, and the phone checks its own switch too. While a device finds it, the phone shows a notification naming that device with a **Stop** button, and every use goes into an access log (*Settings → Who found this phone*).

## Using it

The app has three pages, **Devices**, **Transfers** and **Settings**: in a side bar on the PC and on tablets, along the bottom on phones.

### Devices page

- **Click a device** (or its **Connect** button) to see and control its screen. On the PC a phone shows up as a phone. **Files** opens its storage.
- The arrow next to **Connect** has the other ways in: **Trackpad only** (control it while you look at its own screen), and on the PC, for phones, **Desktop (DeX)** and **Webcam & microphone** (see below).
- The headphones button **listens**: the device's sound here, without its screen.
- **Update app** on a phone's card: its Ecosystem is older than the PC's (some features need both new). Click it to install the PC's version there over its USB-debugging link.
- Each card shows how the device is reachable on the chosen connection (its address on Local), when it was last seen, and a phone's **battery**.
- The **⋮** menu on a card: **Ring phone** (20 s at full volume, even on silent; the phone's power button stops it), **Find device** (phones), **Send clipboard**, rename, unpair.
- On the PC, the **tray menu** lists the devices you can reach right now (click one to connect) and switches Local / Wired / Remote. Keyboard: **F5** or **Ctrl+R** re-checks the devices, **Ctrl+N** pairs one, **Ctrl+1 / 2 / 3** switch pages.
- Tick several devices to **send files to all of them**, or (on the PC) **Open screens** side by side.
- The **drop box** at the top sends whatever you drop or pick to the ticked devices, or to every reachable one.
- Refresh (⟳ or pull down) re-checks every device. It also re-checks every 20 s while the app is on screen.

### Files and transfers

- **Files** on a device card browses its storage: drives and folders, with a breadcrumb to jump back. Sort by name, newest or largest (in a wide window, click the **Name**, **Modified** or **Size** column), and filter the folder as you type (the search button, **Ctrl+F** on the PC). Tick files (or long-press) to download, rename or delete them; on the PC, **Delete**, **F2**, **Ctrl+A**, **Backspace** and **F5** work as in Explorer.
- **Click a photo, video or song** to open it straight from the device, without downloading it: swipe (or use ← →) through the folder's others, and **Download** keeps one. Other files are ticked by a click.
- Send files into the folder you're looking at with **Send files here**, or by dropping them on the window (PC). The listing updates by itself when they've arrived.
- **Transfers** shows speed and time left. A transfer that failed or was cancelled can be started again with ⟳ (**Try again**); the folder button on a finished download opens its folder (on a phone, in its own file manager: Samsung *My Files* or Android's *Files*, not whichever app claims folders).
- **Share → Ecosystem** (Android) and **Send with Ecosystem** (Explorer) also offer **QuickDrop**, to hand the files to a device without Ecosystem ([below](#quickdrop-share-with-any-browser)).
- Pairing from the other device? The **Pair a device** page shows this device's own address to type there.

### On the PC: viewing phones and PCs

Screens open inside the Ecosystem window. Use **＋** to open more devices as tabs, **⊞** to show them side by side, and **F11** for full screen (**F11** again leaves it, also while the picture has the keyboard: F11 is never sent to the device). The speaker button in the top bar plays the sound of the screen on show (when it can't, it says why).

- **Phone:**
  - left mouse = touch (tap, long-press, swipe, drag)
  - right click or Esc = Back, middle click = Home, wheel = scroll
  - pinch on the touchpad = pinch on the phone (with direct access): maps, photos and pages zoom as in the hand
  - typing goes into the focused field; Enter, Backspace, arrows and Ctrl+A/C/V/X work, and Ctrl+V pastes the PC's clipboard
  - side bar: Back, Home, Recents, notifications, quick settings, volume, power, phone screen off/on, rotate, screenshot, send clipboard, Files, quality
  - quality **Sharpest** (the default) sends as many pixels as the window shows: the phone scales its own screen, which is sharper than shrinking a bigger picture on the PC, and lighter on both
- **PC:** mouse and the full keyboard pass through as real key-down/up, with the remote PC's own cursor shapes.
- **Drag & drop** files onto a screen to send them to that device.

### On the phone: controlling a PC

| Gesture | Trackpad mode (default) | Touch mode |
|---|---|---|
| 1 finger | move the cursor (drawn on the phone: instant, and never out of step with the PC) | drag there |
| tap | left click | click there |
| tap, then touch again and slide | drag & drop: the button is held until the finger lifts, as on a laptop touchpad | — |
| tap twice | double click | double click there |
| long-press (+ drag) | hold the button (drag & drop) | right click |
| 2-finger tap / 3-finger tap | right / middle click | same |
| 2-finger drag | scroll (vertical + horizontal) | same |
| pinch | zoom the view (while you move, it glides to keep the cursor in the middle) | same |

Toolbar (top right):
- **Trackpad / touch:** switch modes.
- **PC keyboard:** a full physical layout — Esc, F1–F12, Tab, Caps, Shift, Ctrl, Win, Alt, arrows — plus an **Fn** page with Ins/Home/PgUp/Del/End/PgDn, numpad and media keys. Keys send real key-down/up, so held keys and games work. Tap a modifier once for the next key, twice to lock it.
- **Aa:** type with the phone keyboard, including autocorrect, voice and emoji.
- **Speaker:** play the PC's sound on the phone.
- **More:** shortcuts (Start, Task view, Alt+Tab, desktop, Task Manager, screenshot, lock, volume, media), Files, send clipboard, and live settings: resolution, fps, bitrate, cursor speed, scrolling, stats.

In trackpad mode a tap's click comes a quarter second after the finger lifts, the time it has to come back and drag, as on a laptop (the Trackpad only and DeX pads work the same way).

**Controlling a phone from a phone:** every finger is a real finger on the other phone — taps, swipes, long-presses, pinches, two-finger gestures — so it reacts as if you held it.

If the connection drops, screens **reconnect automatically**.

### A phone's desktop (DeX)

On the PC, the arrow next to **Connect** on a phone's card → **Desktop (DeX)** opens the phone's desktop in a window: a second screen of the phone, sized to the window, with a taskbar and app windows (Samsung DeX on One UI 8 or later; other phones show what Android puts on a second screen). The PC's mouse and keyboard work as on a PC: left, right and middle click, the wheel, the side buttons for Back and Forward, and shortcuts. It needs [direct access](#direct-access-control-a-phone-you-cant-reach). The phone's own screen stays as it was, so you can keep using the phone meanwhile.

On the phone, while the PC shows its desktop, the **Devices** page says so with a **Trackpad** button: the phone becomes the trackpad of its own desktop, with the same gestures as when it controls a PC, plus Back, Home, Recents and a keyboard.

### A phone as the PC's webcam and microphone

On the PC, the arrow next to **Connect** on a phone's card → **Webcam & microphone**:

- **Camera:** turn on *Use as this PC's camera*, then pick **Ecosystem Camera** in a site or app (Chrome, Edge, Firefox, Zoom, Discord, OBS…). The phone's camera turns on only while something uses it, and off a few seconds after. The picture turns upright by itself however the phone is held (on its side on a stand too); pick **Front** or **Back**, **Turn** it further, or **Mirror** it. It stays on across restarts; turning it off also takes Ecosystem Camera out of apps' lists. The Windows Camera app doesn't list it (it only takes Media Foundation cameras).
- **Microphone:** Windows can't add a microphone without a driver, so this needs the free [VB-CABLE](https://vb-audio.com/Cable/). With it installed, turn on *Use as this PC's microphone* and pick **CABLE Output** as the microphone in the app. It stays on until you turn it off or close Ecosystem.
- Both use the phone's **Find this phone** switch (turn it on there: *Settings → Find this phone*), and the phone shows a notification while they're in use.

## Files

- **Files** on a device card opens its storage: the whole phone (internal storage, SD card, Camera, Download…) or the whole PC (every drive, Desktop, Downloads…). Open folders, select and **Download**, **Upload** into the current folder, create, rename and delete.
- **Sending:** the drop box, the ⇪ button on a device card, dragging onto a card or a screen, Explorer's **Send to → Ecosystem** on Windows, or **Share → Ecosystem** from any Android app.
- Received files go to `Downloads\Ecosystem` on the PC and `Download/Ecosystem` on the phone (changeable in Settings).
- **Speed:** raw sockets with large buffers, several **parallel encrypted streams** (default 4, configurable 1–8) pulling 8 MiB pieces of big files from a shared queue, and small files pipelined with no per-file round trips. Over Remote, transfers use two streams paced by the receiver's acknowledgements, so they fill the link without flooding it (a screen session alongside stays responsive). Progress counts what has arrived on the other device; transfers show speed and time left, and can be cancelled.

## QuickDrop: share with any browser

QuickDrop hands files to a device that **doesn't have Ecosystem**: another phone, a laptop, a smart TV, a friend's tablet. Anything with a web browser on the same Wi-Fi or hotspot.

**Share some files:** pick them in **Send** (or *Share → Ecosystem* in another Android app, or *Send with Ecosystem* in Explorer) and choose **QuickDrop**.
**Share the whole storage:** the QR button next to **Devices** opens QuickDrop with this device's storage (the phone's internal storage and SD card, or the PC's drives, Desktop, Downloads…).

The page shows a **QR code** and an address such as `http://192.168.1.23:8800`. On the other device, scan the QR code with the camera, or type the address in the browser. It gets a page with:

- the shared files and folders, with folders to open, a breadcrumb, search and sort (name, size, date);
- **Download** per file, tick boxes for **Download selected**, and **Download all**: one file downloads as itself, several or a folder as one `.zip` (built while it downloads, so it starts at once, also for many GB);
- downloads that **resume**: browsers continue a cut-off download where it stopped, and download managers can use several connections.

**When the address changes.** Phones often get a new address while sharing (Wi-Fi roaming, a hotspot reconnecting, switching bands), and a page bound to the old one would stop. QuickDrop handles this on both ends:

- The sharing device checks its addresses every 2 s. A new one is shown at once with its new QR code, and it keeps Wi-Fi out of power-save naps while it shares (Android), which is what often drops the connection.
- The page checks the device every 3 s. When it stops answering, the page tries the other addresses it knows, then looks for the device on its own network, and moves there by itself, staying in the same folder. Downloads that were running continue from where they stopped (the browser resumes them).

**Privacy and safety.** Anyone on the network can open the page while QuickDrop is on, so it only runs while its page is open in the app: leaving the page stops sharing (it asks first if downloads are running). It only shares what you picked, read-only, refuses paths outside the shared items, and answers only requests addressed to an IP address (this protects it against DNS-rebinding pages). Use it on networks you trust; on Android, sharing the storage needs *All files access*.

## Build from source

**Requirements**
- Flutter 3.38+, with the Android SDK and Visual Studio Build Tools (Desktop C++; `build.py` also builds the virtual camera, `third_party/softcam`, with them)
- Python 3.11+
- JDK 21 for Gradle: `flutter config --jdk-dir "%USERPROFILE%\.jdks\jbr-21.0.11"`
- Optional: Inno Setup 6 (for the Windows installer)

**Release builds**

```
python build.py windows     # dist\Ecosystem-Windows\ + zip (+ setup .exe with Inno Setup)
python build.py android     # dist\Ecosystem-Android.apk (+ -32bit, -x86_64)
python build.py all
```

Quit Ecosystem first if it runs from `dist\Ecosystem-Windows` (tray icon > *Quit Ecosystem*; closing the window only hides it): Windows can't replace the files of a running app, so the build stops and asks.

**Development**

```
python install_requirements.py      # PC engine packages (once)
cd my_ecosystem
flutter run -d windows              # the app starts `pythonw -m engine` from the repo by itself
flutter test                        # the whole test suite (see Tests)
```

Useful launch option on Windows: `Ecosystem.exe --open=<device name> [--mode=wired|wireless|remote]` opens that device's screen directly (for desktop shortcuts).

> Build phone APKs with `flutter build apk --release` or `python build.py android`, not `flutter run --release`: with an emulator attached, `flutter run` builds an x86_64-only APK that won't start on a real phone.

**What `build.py` does:** `windows` builds the Flutter app (`flutter build windows --release`), freezes the Python engine with PyInstaller (`engine_main.py`), compiles the virtual camera with MSBuild, copies `adb` from the Android SDK, and packs it all into `dist\Ecosystem-Windows\`, a zip and (with Inno Setup) the installer. `android` runs `flutter build apk --release --split-per-abi` and names the APKs.

## Tests

`cd my_ecosystem && flutter test` runs everything below on the PC, with no phone attached (real sockets on loopback, fake engines, a fake node for the screens):

| File | Covers |
|---|---|
| `node_test.dart` | two real nodes: pairing (same code on both sides, stored both ways), a declined pairing, forged and unauthenticated HELLOs refused, file transfer (parallel lanes, a big file split, downloads), a failed transfer kept to try again, the local proxy to the engine, quick control lines, **Stop** ending a session without touching control and refusing the viewer's retry, reachability and battery |
| `quickdrop_test.dart` | the QuickDrop server: listings, path traversal and non-IP `Host` refused, byte ranges (`206`, `416`, `If-Range`), a folder zip read back and CRC-checked, the CORS ping |
| `media_server_test.dart` | the loopback server previews play from: whole files, closed, open, suffix and out-of-range byte ranges, forgotten files, which types play in the app |
| `ui_screens_test.dart` | every screen rendered on a desktop window, a phone and a phone in landscape (Devices, Transfers, Settings, pairing, Files, QuickDrop, the viewers); the Local / Wired / Remote switch, opening a screen, F11 in and out of full screen, Connect never cut short. `ECO_SHOTS=<folder>` saves each one as a screenshot with the real fonts |
| `widget_test.dart` | the phone's trackpad gestures: tap = click after a moment, tap-and-slide drag & drop, double click, two- and three-finger taps, letting go mid-drag |
| `cursor_test.dart` | the cursor drawn on the phone: moves at once, never pulled back by older PC reports |
| `pointer_catch_test.dart` | Trackpad only on the PC: the caught pointer's motion arrives whole, also when events come late or bunched |
| `hints_test.dart` | what the viewer tells you when a phone can't do something (and why) |
| `send_window_test.dart` | file-transfer flow control: filling a slow internet link without bloating its buffer, socket-limited on a local link, failing when the receiver stops acknowledging |
| `remote_signal_test.dart` | two devices finding each other through the **public** MQTT brokers (needs internet; slow) |

`flutter analyze` is kept at zero issues.

## Project layout

```
ecosystem_ai/
├── my_ecosystem/                  Flutter app (Android + Windows)
│   ├── lib/
│   │   ├── core/                  shared networking core (runs in its own isolate)
│   │   │   ├── node/              node.dart: TLS server, HELLO auth, routing, local proxy, sessions
│   │   │   │                      files.dart: browsing + transfers; usb.dart: adb, Wired, direct-access setup
│   │   │   ├── remote.dart        Remote mode: MQTT signaling + WebRTC tunnel
│   │   │   ├── quickdrop.dart     QuickDrop HTTP server (listing, ranges, streamed zip, address watch)
│   │   │   ├── quickdrop_page.dart  the browser page it serves (HTML + JS, self-contained)
│   │   │   └── auth, identity, peers, discovery, conn, constants
│   │   ├── platform/              bridges: Kotlin (android_bridge), the Python engine, the C++ video
│   │   │                          texture, Explorer's Send to (windows_shell), start with Windows
│   │   ├── ui/                    Devices (home_screen), Files, Transfers, Settings, pairing, Find,
│   │   │   │                      Webcam, QuickDrop, media previews, the send sheet
│   │   │   └── viewer/            screen viewers: desktop_viewer (PC), remote_screen (phone),
│   │   │                          trackpad, DeX pad, sound, keyboard, cursor
│   │   ├── app_state.dart         app-wide state, settings, the node handle
│   │   └── main.dart
│   ├── android/app/src/main/kotlin/…
│   │   ├── NodeService, BootReceiver           foreground service, wake/Wi-Fi locks, start at boot
│   │   ├── EcosystemPlugin, MainActivity       the method channel to Dart
│   │   ├── ScreenHost, VideoStream             screen capture + MediaCodec H.264 encoding
│   │   ├── H264Receiver, AudioReceiver         decoding a PC's picture and sound
│   │   ├── AudioStream, ShellAudio             the phone's sound (playback capture / REMOTE_SUBMIX)
│   │   ├── ShellMain, ShellLink, AdbLocal      direct-access helper, its link, the app's own adb client
│   │   ├── DexDisplay, DexPad, UhidMouse       DeX virtual display, its pad, a virtual USB mouse
│   │   └── FindHost, CameraSource              Find this phone, the camera stream
│   ├── windows/runner/            Win32 runner + video_texture.cpp (Media Foundation decode → GPU texture, cursor)
│   └── test/
├── engine/                        PC engine (Python): capture.py (WGC/DXGI), host.py (encode, input,
│                                  clipboard, cursor), audio.py (WASAPI + Opus), webcam.py, viewer.py
├── third_party/softcam/           DirectShow virtual camera ("Ecosystem Camera"), MIT
├── engine_main.py                 PyInstaller entry for the engine
├── build.py                       release builds (Windows bundle, APKs)
├── installer.iss                  Inno Setup script
├── requirements.txt               engine dependencies
└── install_requirements.py        installs them for development
```

## How it works

```
 Phone (Flutter + Kotlin)                                   PC (Flutter + C++ + Python engine)
 ┌──────────────────────────────┐                          ┌──────────────────────────────┐
 │ UI                           │                          │ UI (tray app)                │
 │ Node isolate ◄──TLS 47800───►│◄── USB (adb) / Wi-Fi ───►│ Node isolate                 │
 │  pairing, auth, discovery,   │   or WebRTC tunnel       │  same Dart code              │
 │  files, local proxy          │   (Remote)               │                              │
 │ Kotlin: H.264 decoder,       │                          │ Python engine (127.0.0.1):   │
 │  screen host, service        │                          │  WGC/DXGI capture → NVENC,   │
 │ Direct-access helper (shell  │                          │  SendInput, cursor, clipboard│
 │  user, started over USB):    │                          │ C++ runner: Media Foundation │
 │  mirror + encode + injection │                          │  decode → GPU texture        │
 └──────────────────────────────┘                          └──────────────────────────────┘
```

**Tech stack**

| Part | Built with |
|---|---|
| App (Android + Windows) | Flutter / Dart 3.10: one code base for the UI and the networking core |
| Networking | `dart:io` TLS sockets (self-signed EC certificates via `basic_utils` / `pointycastle`), UDP discovery, `mqtt_client` + `flutter_webrtc` for Remote |
| Android native | Kotlin: foreground service, MediaProjection + MediaCodec (H.264), AudioPlaybackCapture / REMOTE_SUBMIX + Opus, Camera2 into the hardware encoder, a shell-user helper started with `app_process` |
| Windows native | C++ runner: Media Foundation H.264 decode into a Flutter GPU texture; `window_manager`, `tray_manager`, `desktop_drop` |
| PC engine | Python 3.11 (frozen with PyInstaller): Windows Graphics Capture / DXGI, PyAV (FFmpeg: NVENC, AMF, QSV, x264, Opus), SendInput, WASAPI loopback (`soundcard`), softcam DirectShow camera |
| Maps, media | `flutter_map` (OpenStreetMap) for Find, `video_player` / `video_player_win` for previews, `qr_flutter` for QuickDrop |
| Installer | Inno Setup 6 |

**Ports**

| Port | Where | What |
|---|---|---|
| TCP 47800 | every device | the node: TLS, every channel |
| UDP 47801 | every device | LAN discovery |
| TCP 47810 | phone (`adb reverse`) | reaches the PC over USB |
| TCP 47820+ | PC (`adb forward`) | reaches phone #n over USB |
| TCP 47809 | phone, `127.0.0.1` only | the direct-access helper |
| TCP 5555 | phone | adb over the network, so direct access survives unplugging |
| TCP 8800–8809 | while QuickDrop is on | the QuickDrop web page and downloads (plain HTTP on the local network) |
| `127.0.0.1` (random) | PC | the engine, behind the node |

- **One shared Dart core** runs on both platforms in its own isolate, so network work never waits on the UI.
- Every device listens on **TCP 47800** (TLS only); discovery uses **UDP 47801**.
- Native engines listen only on `127.0.0.1`. The node authenticates the other device, then splices the connection to the engine. Viewers connect through the node's local proxy, which uses exactly the route you picked.
- **Security:** each device has its own EC key and self-signed certificate. Pairing uses a commit/reveal code comparison (a man-in-the-middle can't make both screens show the same code) and exchanges a 256-bit pair secret inside TLS. Every later connection pins the certificate and sends a single-use HMAC-signed HELLO (timestamp, nonce, replay cache). Remote signaling is AES-256-GCM encrypted with a key derived from the pair secret, and the tunnel carries TLS end to end.
- **Channels** — one TCP connection each, so streams never block each other:

  | Channel | Carries |
  |---|---|
  | `control` | input lines: `MOVE`, `MOVETO`, `TOUCH`, `KEYDOWN`/`KEYUP`, `TYPE`, `SCROLL`, `ACTION`, `CLIP`, `PING` |
  | `video` | `[u8 type][u32 len][payload]`: CONFIG (incl. live stats), H264, JPEG. The viewer sends `ACK <n>` per frame (for JPEG too when its HELLO says `ack_jpeg`), `KEYFRAME` and `SET {…}`. `display: dex` is the phone's desktop (direct access); `source: camera` a camera, whose `upright` (clockwise degrees for how the phone is held) comes in `OK` and in CONFIG as it changes |
  | `cursor` | cursor shape (PNG), position (up to 120 Hz; 20 Hz over Remote), hidden |
  | `audio` | packets as on `video`: CONFIG (`codec`, `rate`, `channels`, `source`, or a `status`), then type 7 = one Opus frame (20 ms, 48 kHz). `source: output` is what the device plays (PC: WASAPI loopback; phone: the direct-access helper, else Android's playback capture while its screen is shared); `source: mic` is a phone's microphone, for finding it. The viewer drops packets rather than fall more than 0.2 s behind |
  | `find` | lines: viewer → phone `LOCATE`, `REFRESH`, `STOP`, `RING[:off]`, `LOCATION_ON`, `PING`; phone → viewer `LOC:{lat,lng,acc,…}`, `STATUS:{battery,charging,screen_on,locked,network}`, `INFO:{…}`. The camera is the `video` channel with `source: camera` |
  | `files` / `xfer` | browsing and bulk data; `xfer`'s `get` also reads byte ranges, which previews play from (through a loopback HTTP server in the app, so players can seek) |

  The node, not the device asking, decides what it may do: it forwards each channel to the engine with `allow_input` (control on) and `allow_find` (Find this phone on), and the phone checks its own switch again.

- **Latency:** no B-frames or lookahead (one captured frame = one access unit); a newest-frame mailbox between capture and encode; capture aligned to the display refresh; low-latency decoders that output every frame at once (phone decoders get a rewritten SPS saying "no reordering"); video decoded straight into a texture with no Dart copy; ACK-based flow control with adaptive bitrate: frames in flight may not be older than the link's round trip plus a small budget (never more than 1 s) nor hold more bytes than the link delivers in that time. The real round trip comes from frames sent into an empty pipe; during steady motion, when there are none, the stream drains now and then to measure it, so a backlog can never become the new normal. Encoder frames are capped at 0.15 s of bitrate, so even a keyframe crosses a slow link quickly. Over Remote the PC streams at up to 30 fps with NVENC's slower two-pass preset and no periodic keyframes; the bitrate changes rarely (each change costs NVENC a keyframe) and only when the link has shown it can carry more or has kept frames waiting for a couple of seconds, not at every short stall of a mobile network. When the screen stops changing, the last picture is encoded again for a moment, so text settles sharp. Compatibility (JPEG) streams get the same flow control; as every JPEG frame is a whole picture, each one is sized (resolution and quality) to cross the link in about 0.1 s, and a picture that stops changing is sent again sharper once the link is idle. The size ladder keeps full resolution and lowers the quality first: for the same bytes, text stays far crisper than in a smaller picture stretched back up.
- **Direct access:** the PC reads a token from the app over adb (only Android's `shell` user may read it) and starts `ShellMain` from the app's own APK with `app_process`. Running as `shell`, it may mirror the screen and inject input without asking. It listens on `127.0.0.1:47809` and accepts only the app's token. When the app is updated it starts itself again from the new APK; when the app is removed it exits. It also records the phone's sound (`REMOTE_SUBMIX`, as the shell user, Android 11+). On Android versions where it can't mirror by itself, it lets the app's own screen capture start without a prompt instead. The phone remembers where the helper last ran (boot count, APK), so it can tell a viewer *why* it isn't running (restarted, updated, stopped) instead of a generic "plug it in". An uncaught error in one session's thread is logged instead of ending the helper.
- **Direct access without the cable:** Android ends what adbd started whenever adbd restarts, and many phones restart it when the cable comes out. During the wired setup the PC runs `adb tcpip 5555` (that turns adb over TCP on until the phone restarts) and asks the app (`content call … --method keep`) to get its own adb key allowed: the app is a minimal adb client (`AdbLocal.kt`: CNXN, RSA AUTH with its own key, `shell:`) for `127.0.0.1:5555`. Whenever the helper ought to run but doesn't, the app starts it the way the PC does — before a viewer's session, or when it checks. It tells other devices `standby` meanwhile, which counts as on.
- **Desktop (DeX):** the direct-access helper creates a virtual display the way scrcpy's `--new-display` does (with the desktop flags Samsung DeX looks for), streams it like the screen and injects input onto it: mouse events with real buttons, so right-click menus and hover work. Injected events draw no pointer, so the helper tells the PC where the cursor is (`POS:x,y` on the control channel) and the PC draws it. When the stream skips frames to catch up with its link and the desktop then stands still, it is redrawn through a spare surface and back; it never goes without one, which Android takes for its screen turning off (every app on it would pause).
- **Trackpad only:** on the PC the pad holds the (hidden) pointer in its middle and, at every mouse event, reads where Windows has it and puts it back, sending the difference: this PC's own pointer speed and acceleration carry over. A phone shows the pointer of a virtual USB mouse its direct-access helper plugs in (Linux UHID); while the pad is open the phone keeps its Wi-Fi out of power-save naps, which would deliver the moves in clumps.
- **Webcam:** `engine/webcam.py` keeps a DirectShow virtual camera (softcam, registered for the current Windows user, so no administrator) present while it's on. When an app reads it for more than a moment, the engine asks the app (`wanted`), which readies the route and sends the camera channel's HELLO; frames are decoded with PyAV, turned upright, fitted into 1280×720 and handed to the camera. A few seconds after the last app lets go, the channel closes and the phone's camera with it. The microphone is the `audio` channel with `source: mic`, played into VB-CABLE's input.
- **Battery:** nothing keeps the phone awake by itself. Sessions hold a screen wake lock and a low-latency Wi-Fi lock, transfers a processor lock (renewed while they run). *Stay reachable with the screen off*, or charging, holds a processor and a high-performance Wi-Fi lock. Out of sight (Flutter's lifecycle: Android in the background, Windows hidden in the tray), discovery asks every 60 s instead of 6 s and lists devices for 150 s instead of 45 s, Remote presence goes from 10 s to 60 s (each `ping`/`pong` carries a `ttl`, 25 s or 150 s, that peers honour), the broker check from 10 s to 30 s, the phone's status poll from 4 s to 60 s, and the multicast lock is released (unicast still arrives).
- **QuickDrop:** a plain `HttpServer` on all IPv4 addresses, port 8800 (or the next free one up to 8809), that only lives while its page is open. `GET /` is the page (one self-contained HTML/JS file, no external resources); `/api/info` and `/api/list?p=` describe the shared items; `/dl?p=` sends a file with `Accept-Ranges`, `ETag`, `If-Range`, `206` and `416`, so browsers resume and download managers split; `/zip?p=` streams a folder or a selection as a *stored* zip (no compression: media doesn't shrink, and it starts at once) with CRC-32 computed on the fly and Zip64 records past 4 GB. Paths are resolved against the shared items only (`..`, backslashes and NUL are refused), and a `Host` header that is a name rather than an IP is refused, which defeats DNS rebinding. Every 2 s the app re-reads the network interfaces (cellular ones such as `rmnet` are skipped) and shows the current address; on Android a high-performance Wi-Fi lock keeps the radio awake while sharing, and Ecosystem's transfer wake lock holds while downloads run. The page pings `/api/ping` every 3 s; after two misses it tries every address the device announced, then scans the `/24` networks it knows in batches of 32 (each answer carries a session id, so it never lands on another device), and moves there with `location.replace`, keeping the folder and restarting the downloads that were running.
- **Ending a session from the phone (Stop):** the node keeps each screen session's two connections; Stop destroys them, so the engine and the viewer both see the session end, and changes no setting. For 15 s the node answers that viewer's new HELLOs (not quick control lines, finding, or DeX) with `ERR stopped_by_owner`, which viewers treat as final like `unpaired`: they say so instead of retrying.

## Troubleshooting

- **A device shows "Not on this network":** both devices need the same network with client isolation off (campus and guest Wi-Fi often isolate clients), and Windows Firewall must allow Ecosystem. Otherwise use a phone hotspot, Wired, or Remote.
- **Wired shows nothing:** turn on USB debugging and accept "Allow USB debugging?" on the phone (the Devices page says when a plugged-in phone is waiting for that). `adb devices` should list it.
- **Remote can't connect peer-to-peer:** add a TURN server in *Settings → Remote* on both devices.
- **Remote feels slow:** on the phone open *More → Show connection stats*. *input* and *video* are the app's round trips; the last line is the network path and its own round trip (the PC also writes it to `%APPDATA%\Ecosystem\Ecosystem\remote.log`). If the network round trip is already high, or the path is relayed, the network is the limit. If the PC gets its internet from the same phone's hotspot, use **Local** instead: Remote would loop through the mobile network and back. Over a mobile connection keep *Compatibility mode (JPEG)* off unless the picture stays black without it: H.264 needs several times less data for the same sharpness, so it stays sharper and smoother on a slow link.
- **The phone asks "Start now":** plug it into the PC once with Ecosystem running ([Direct access](#direct-access-control-a-phone-you-cant-reach)).
- **Touches don't work on a Xiaomi phone:** enable *USB debugging (Security settings)* in Developer options (OPPO / realme / OnePlus: *Disable permission monitoring*).
- **No sound from a phone:** it needs direct access on Android 11+ (plug it in once after each restart), or, without it, Android 10+ with the screen shared and the Microphone permission (Android asks for that to record sound; some apps don't allow it). The speaker button's tooltip says which.
- **Find device says it's off:** it can only be turned on on the phone itself (*Settings → Find this phone*).
- **The PC picture stays black on a phone:** when frames arrive but the phone can't show them, the app switches to *Compatibility mode (JPEG)* by itself after a few seconds, for that session. To keep it: *More → Picture*.
- **Ecosystem Camera isn't in an app's list:** turn it on in **Webcam & microphone** first, then reload the site or restart the app (most look for cameras when they start).
- **Desktop (DeX) stays black or says it needs direct access:** plug the phone into the PC once since its last restart. Samsung DeX on a second screen needs One UI 8 or later.
- **QuickDrop's page doesn't open on the other device:** both must be on the same network (guest and campus Wi-Fi often keep devices apart: use a phone hotspot), type the address with `http://` and the port, and on the PC allow Ecosystem through Windows Firewall on that network. A VPN on either device can hide the local network.
- **A QuickDrop download stopped:** keep the QuickDrop page open on the sharing device (leaving it stops sharing). If its address changed, the browser page moves to the new one by itself within a few seconds; a download the browser had already given up on can be resumed from its downloads list.
- **The Windows build stops at "Integrity check for …nuget.exe failed":** the video player plugin downloads `nuget.exe` on the first build, and a cut-off download leaves an empty file that it never fetches again. `python build.py windows` fetches it again and checks it. With `flutter run` / `flutter build`, delete `my_ecosystem\build\windows\x64\nuget.exe` and build again.
