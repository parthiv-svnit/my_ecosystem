# Ecosystem

**Use your Android phone and Windows PC as one setup.** See and control either device from the other, open several screens at once, and move files at full network speed — over a **USB cable**, the same **Wi-Fi / hotspot**, or **the internet from anywhere**.

Pair two devices once. After that they find each other on their own, and a phone that was plugged into the PC once can be controlled with **no screen-sharing prompt**, even with its screen off.

| | Phone → PC | PC → Phone | Phone ↔ Phone, PC ↔ PC |
|---|---|---|---|
| **See the screen** | hardware H.264 (NVENC / AMF / QSV) | hardware H.264 (MediaCodec) | ✓ |
| **Control** | trackpad or touch, full PC keyboard, shortcuts | mouse = touch, keyboard, Back / Home / Recents | ✓ |
| **Files** | browse the whole PC, send, download | browse the whole phone, drag & drop | ✓ |
| **Clipboard** | synced while connected | ✓ | ✓ |

## Contents

1. [Features](#features)
2. [Install](#install)
3. [Getting started](#getting-started)
4. [Direct access: control a phone you can't reach](#direct-access-control-a-phone-you-cant-reach)
5. [Using it](#using-it)
6. [Files](#files)
7. [Build from source](#build-from-source)
8. [Project layout](#project-layout)
9. [How it works](#how-it-works)
10. [Troubleshooting](#troubleshooting)

---

## Features

- **Three ways to connect, kept separate:** Local (same Wi-Fi or hotspot), Wired (USB cable) and Remote (internet, peer-to-peer).
- **Screens inside the app window** on the PC, decoded on the GPU. Open several devices as tabs or side by side.
- **Low latency on any link:** every frame is acknowledged. When the network falls behind, the sender skips frames instead of letting them pile up, and lowers the bitrate to what the link carries. The live round-trip time is shown in the viewer.
- **Direct access** for phones: no "Start now" prompt, real multi-touch and keys, and the phone's own screen can stay off.
- **Fast file transfer:** parallel encrypted streams, large files split into pieces, whole folders, and unfinished files kept separate until complete.
- **Multi-device:** tick several devices to send the same files to all of them, or to open all their screens.
- **Secure by default:** TLS everywhere, certificate pinning, a 6-digit code check when pairing, and signed single-use connection requests.

## Install

| Platform | File | Notes |
|---|---|---|
| **Windows 10/11** | `dist\Ecosystem-Windows\Ecosystem.exe` (portable) or `dist\Ecosystem-Windows-x64.zip` | With Inno Setup 6 installed, the build also makes `dist\Ecosystem-Setup.exe`: Start-menu and desktop shortcuts, start with Windows, and **Send to → Ecosystem** in Explorer. |
| **Android 7+** | `dist\Ecosystem-Android.apk` (≈33 MB, 64-bit phones) | `-32bit` and `-x86_64` variants are built too. |

These files come from [building the project](#build-from-source).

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

Pick how to connect with the **Local / Wired / Remote** switch at the top of the **Devices** page (on the PC also in the tray menu). The app remembers the choice:

- **Local:** devices on the same Wi-Fi or hotspot find each other automatically. 5 GHz Wi-Fi is best.
- **Wired:** a USB cable. The PC sets up `adb reverse` / `adb forward` for every phone with USB debugging on. Lowest latency, no Wi-Fi needed. The Windows build bundles adb.
- **Remote:** works anywhere, as long as both devices have internet. Devices find each other through public MQTT brokers, then connect **peer-to-peer** with WebRTC. Some networks block peer-to-peer (strict campus or office firewalls, some mobile carriers); on those, add a free TURN relay in *Settings → Remote* on both devices.

## Direct access: control a phone you can't reach

Plug the paired phone into the PC **once** (USB debugging on, Ecosystem running on both). The PC sets the phone up by itself and shows *"<phone>: direct access is on"*. From then on:

- **No "Start now" prompt.** The PC grants screen capture once, and that lasts across restarts.
- **Real touch and keys:** multi-touch, held keys, fast typing.
- **The phone's own screen can stay off** while you use it (the ⊘ button in the PC viewer). A sleeping phone wakes up for the session and goes back to sleep afterwards.
- **No cable needed afterwards:** it works over Local and Remote too.

The full direct mode lasts until the phone restarts; plug it in once after a restart to turn it back on. Until then, screen sharing still starts without a prompt, and input falls back to the Accessibility service, which the PC also switches on.

Without a PC at hand, give the permissions in *Settings → Phone permissions*:

| Permission | Why |
|---|---|
| **Accessibility → Ecosystem → On** | Input when direct access is off. Greyed out on Android 13+ for sideloaded apps? *App info → ⋮ → Allow restricted settings*. |
| **All files access** | Lets your PC browse the phone and save files anywhere. |
| **Notifications** | Alerts for received files and screen-sharing requests. |
| **Run in background** (battery unrestricted) | Keeps the phone reachable while the app is closed. |

**Xiaomi / Redmi:** also enable *Developer options → USB debugging (Security settings)*, otherwise Android refuses injected touches.

The *"Ecosystem is active"* notification is required by Android for background running. Tap it to hide it; the app keeps working.

## Using it

The app has three pages, **Devices**, **Transfers** and **Settings**: in a side bar on the PC and on tablets, along the bottom on phones.

### Devices page

- **Click a device** (or its **Connect** button) to see and control its screen. On the PC a phone shows up as a phone. **Files** opens its storage.
- Each card shows how the device is reachable on the chosen connection (its address on Local), when it was last seen, and a phone's **battery**.
- The **⋮** menu on a card: **Ring phone** (20 s at full volume, even on silent; the phone's power button stops it), **Send clipboard**, rename, unpair.
- On the PC, the **tray menu** lists the devices you can reach right now (click one to connect) and switches Local / Wired / Remote. Keyboard: **F5** or **Ctrl+R** re-checks the devices, **Ctrl+N** pairs one, **Ctrl+1 / 2 / 3** switch pages.
- Tick several devices to **send files to all of them**, or (on the PC) **Open screens** side by side.
- The **drop box** at the top sends whatever you drop or pick to the ticked devices, or to every reachable one.
- Refresh (⟳ or pull down) re-checks every device. It also re-checks every 20 s.

### Files and transfers

- **Files** on a device card browses its storage: drives and folders, with a breadcrumb to jump back. Sort by name, newest or largest (in a wide window, click the **Name**, **Modified** or **Size** column), and filter the folder as you type (the search button, **Ctrl+F** on the PC). Tick files (or long-press) to download, rename or delete them; on the PC, **Delete**, **F2**, **Ctrl+A**, **Backspace** and **F5** work as in Explorer.
- Send files into the folder you're looking at with **Send files here**, or by dropping them on the window (PC). The listing updates by itself when they've arrived.
- **Transfers** shows speed and time left. A transfer that failed or was cancelled can be started again with ⟳ (**Try again**); finished downloads open their folder.
- Pairing from the other device? The **Pair a device** page shows this device's own address to type there.

### On the PC: viewing phones and PCs

Screens open inside the Ecosystem window. Use **＋** to open more devices as tabs, **⊞** to show them side by side, and **F11** for fullscreen.

- **Phone:**
  - left mouse = touch (tap, long-press, swipe, drag)
  - right click or Esc = Back, middle click = Home, wheel = scroll
  - typing goes into the focused field; Enter, Backspace, arrows and Ctrl+A/C/V/X work, and Ctrl+V pastes the PC's clipboard
  - side bar: Back, Home, Recents, notifications, quick settings, volume, power, phone screen off/on, rotate, screenshot, send clipboard, Files, quality
- **PC:** mouse and the full keyboard pass through as real key-down/up, with the remote PC's own cursor shapes.
- **Drag & drop** files onto a screen to send them to that device.

### On the phone: controlling a PC

| Gesture | Trackpad mode (default) | Touch mode |
|---|---|---|
| 1 finger | move the cursor (drawn on the phone: instant, and never out of step with the PC) | drag there |
| tap | left click | click there |
| long-press (+ drag) | hold the button (drag & drop) | right click |
| 2-finger tap / 3-finger tap | right / middle click | same |
| 2-finger drag | scroll (vertical + horizontal) | same |
| pinch | zoom the view (while you move, it glides to keep the cursor in the middle) | same |

Toolbar (top right):
- **Trackpad / touch:** switch modes.
- **PC keyboard:** a full physical layout — Esc, F1–F12, Tab, Caps, Shift, Ctrl, Win, Alt, arrows — plus an **Fn** page with Ins/Home/PgUp/Del/End/PgDn, numpad and media keys. Keys send real key-down/up, so held keys and games work. Tap a modifier once for the next key, twice to lock it.
- **Aa:** type with the phone keyboard, including autocorrect, voice and emoji.
- **More:** shortcuts (Start, Task view, Alt+Tab, desktop, Task Manager, screenshot, lock, volume, media), Files, send clipboard, and live settings: resolution, fps, bitrate, cursor speed, scrolling, stats.

If the connection drops, screens **reconnect automatically**.

## Files

- **Files** on a device card opens its storage: the whole phone (internal storage, SD card, Camera, Download…) or the whole PC (every drive, Desktop, Downloads…). Open folders, select and **Download**, **Upload** into the current folder, create, rename and delete.
- **Sending:** the drop box, the ⇪ button on a device card, dragging onto a card or a screen, Explorer's **Send to → Ecosystem** on Windows, or **Share → Ecosystem** from any Android app.
- Received files go to `Downloads\Ecosystem` on the PC and `Download/Ecosystem` on the phone (changeable in Settings).
- **Speed:** raw sockets with large buffers, several **parallel encrypted streams** (default 4, configurable 1–8) pulling 8 MiB pieces of big files from a shared queue, and small files pipelined with no per-file round trips. Over Remote, transfers use two streams paced by the receiver's acknowledgements, so they fill the link without flooding it (a screen session alongside stays responsive). Progress counts what has arrived on the other device; transfers show speed and time left, and can be cancelled.

## Build from source

**Requirements**
- Flutter 3.38+, with the Android SDK and Visual Studio Build Tools (Desktop C++)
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
flutter test                        # pairing, auth, replay protection, file transfer, proxy, input
```

Useful launch option on Windows: `Ecosystem.exe --open=<device name> [--mode=wired|wireless|remote]` opens that device's screen directly (for desktop shortcuts).

> Build phone APKs with `flutter build apk --release` or `python build.py android`, not `flutter run --release`: with an emulator attached, `flutter run` builds an x86_64-only APK that won't start on a real phone.

## Project layout

```
ecosystem_ai/
├── my_ecosystem/                  Flutter app (Android + Windows)
│   ├── lib/
│   │   ├── core/                  shared networking core (runs in its own isolate)
│   │   │   ├── node/              TLS server, routing, file service, USB / adb manager
│   │   │   ├── remote.dart        Remote mode: MQTT signaling + WebRTC tunnel
│   │   │   └── auth, identity, peers, discovery, conn, constants
│   │   ├── platform/              bridges to Kotlin, the Python engine and the C++ video texture
│   │   ├── ui/                    screens (home, devices, files, transfers, settings, pairing)
│   │   │   └── viewer/            remote screen viewers (phone and desktop)
│   │   ├── app_state.dart
│   │   └── main.dart
│   ├── android/app/src/main/kotlin/…   service, screen host, H.264 decoder, input,
│   │                                   direct-access helper (ShellMain)
│   ├── windows/runner/            Win32 runner + video_texture.cpp (GPU decode, cursor)
│   └── test/
├── engine/                        PC engine (Python): capture, encode, input, fallback viewer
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

- **One shared Dart core** runs on both platforms in its own isolate, so network work never waits on the UI.
- Every device listens on **TCP 47800** (TLS only); discovery uses **UDP 47801**.
- Native engines listen only on `127.0.0.1`. The node authenticates the other device, then splices the connection to the engine. Viewers connect through the node's local proxy, which uses exactly the route you picked.
- **Security:** each device has its own EC key and self-signed certificate. Pairing uses a commit/reveal code comparison (a man-in-the-middle can't make both screens show the same code) and exchanges a 256-bit pair secret inside TLS. Every later connection pins the certificate and sends a single-use HMAC-signed HELLO (timestamp, nonce, replay cache). Remote signaling is AES-256-GCM encrypted with a key derived from the pair secret, and the tunnel carries TLS end to end.
- **Channels** — one TCP connection each, so streams never block each other:

  | Channel | Carries |
  |---|---|
  | `control` | input lines: `MOVE`, `MOVETO`, `TOUCH`, `KEYDOWN`/`KEYUP`, `TYPE`, `SCROLL`, `ACTION`, `CLIP`, `PING` |
  | `video` | `[u8 type][u32 len][payload]`: CONFIG (incl. live stats), H264, JPEG. The viewer sends `ACK <n>` per frame (for JPEG too when its HELLO says `ack_jpeg`), `KEYFRAME` and `SET {…}` |
  | `cursor` | cursor shape (PNG), position (up to 120 Hz; 20 Hz over Remote), hidden |
  | `files` / `xfer` | browsing and bulk data |

- **Latency:** no B-frames or lookahead (one captured frame = one access unit); a newest-frame mailbox between capture and encode; capture aligned to the display refresh; low-latency decoders that output every frame at once (phone decoders get a rewritten SPS saying "no reordering"); video decoded straight into a texture with no Dart copy; ACK-based flow control with adaptive bitrate: frames in flight may not be older than the link's round trip plus a small budget (never more than 1 s) nor hold more bytes than the link delivers in that time. The real round trip comes from frames sent into an empty pipe; during steady motion, when there are none, the stream drains now and then to measure it, so a backlog can never become the new normal. Encoder frames are capped at 0.15 s of bitrate, so even a keyframe crosses a slow link quickly. Over Remote the PC streams at up to 30 fps with NVENC's slower two-pass preset and no periodic keyframes; the bitrate changes rarely (each change costs NVENC a keyframe) and only when the link has shown it can carry more or has kept frames waiting for a couple of seconds, not at every short stall of a mobile network. When the screen stops changing, the last picture is encoded again for a moment, so text settles sharp. Compatibility (JPEG) streams get the same flow control; as every JPEG frame is a whole picture, each one is sized (resolution and quality) to cross the link in about 0.1 s, and a picture that stops changing is sent again sharper once the link is idle. The size ladder keeps full resolution and lowers the quality first: for the same bytes, text stays far crisper than in a smaller picture stretched back up.
- **Direct access:** the PC reads a token from the app over adb (only Android's `shell` user may read it) and starts `ShellMain` from the app's own APK with `app_process`. Running as `shell`, it may mirror the screen and inject input without asking. It listens on `127.0.0.1:47809`, accepts only the app's token, and exits when the app is updated or removed. On Android versions where it can't mirror by itself, it lets the app's own screen capture start without a prompt instead.

## Troubleshooting

- **A device shows "Not on this network":** both devices need the same network with client isolation off (campus and guest Wi-Fi often isolate clients), and Windows Firewall must allow Ecosystem. Otherwise use a phone hotspot, Wired, or Remote.
- **Wired shows nothing:** turn on USB debugging and accept "Allow USB debugging?" on the phone. `adb devices` should list it.
- **Remote can't connect peer-to-peer:** add a TURN server in *Settings → Remote* on both devices.
- **Remote feels slow:** on the phone open *More → Show connection stats*. *input* and *video* are the app's round trips; the last line is the network path and its own round trip (the PC also writes it to `%APPDATA%\Ecosystem\Ecosystem\remote.log`). If the network round trip is already high, or the path is relayed, the network is the limit. If the PC gets its internet from the same phone's hotspot, use **Local** instead: Remote would loop through the mobile network and back. Over a mobile connection keep *Compatibility mode (JPEG)* off unless the picture stays black without it: H.264 needs several times less data for the same sharpness, so it stays sharper and smoother on a slow link.
- **The phone asks "Start now":** plug it into the PC once with Ecosystem running ([Direct access](#direct-access-control-a-phone-you-cant-reach)).
- **Touches don't work on a Xiaomi phone:** enable *USB debugging (Security settings)* in Developer options.
- **The PC picture stays black on a phone:** when frames arrive but the phone can't show them, the app switches to *Compatibility mode (JPEG)* by itself after a few seconds and keeps it. It's also under *More → Picture*.
