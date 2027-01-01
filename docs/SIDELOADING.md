# Installing ParticleMapper Receiver on the projectors

Applies to the XGIMI Go and the JMGO N1S 4K, and to any Android TV / Google TV device (Android 7+).
Installed on both over Wireless debugging (section 2a) on 2026-12-10; the USB stick route has not been
tried. Menu names differ between firmware versions.

You need: the APK (build it: `README.md`, "Build the receiver APK"), the projector and the Mac on the same
network, and either `adb` on the Mac (recommended; part of the Android SDK platform-tools) or a USB stick.

## 1. Turn on developer options and network debugging (projector)

1. Settings → Device Preferences (or System) → About → click **Build** (or "Android TV OS build")
   seven times until it says you are a developer.
2. Settings → Device Preferences → **Developer options** → turn on **USB debugging** and, if
   present, **Network debugging / ADB over network / Wireless debugging**.
3. Note the projector's IP address: Settings → Network & Internet → your Wi-Fi network (or open
   ParticleMapper Receiver later: it shows its IP on its idle screen).

## 2a. Install with adb (recommended)

```
adb connect 192.168.1.50:5555        # the projector's IP; accept the prompt on the projector
adb install -r receiver-android/app/build/outputs/apk/release/app-release.apk
```
`-r` replaces an existing install and keeps its name, identity and pairings. On Google TV with
*Wireless debugging* (Android 11+) the screen shows a pairing code and port: run
`adb pair IP:PORT`, enter the code, then `adb connect IP:PORT` with the port shown on the main
wireless-debugging screen.

## 2b. Install from a USB stick (no computer commands)

1. Copy the APK onto a FAT32/exFAT USB stick and plug it into the projector.
2. Open the projector's file manager (XGIMI: "File Manager"/"Media"; JMGO: "Files"). If there is
   none, install a file manager from the Play Store (for example "File Commander" or "X-plore").
3. Open the APK; when asked, allow **Install unknown apps** for that file manager, then Install.

## 3. First run

1. Open **ParticleMapper Receiver** from the home screen (Apps row; on Google TV: Apps → your apps).
2. It shows its name, its IP address and "Looking for ParticleMapper Studio…".
3. Start ParticleMapper Studio on the Mac (same network). The projector finds it, shows a 6-digit
   **PIN**, and Studio asks for it. Type it in Studio and press Pair. This happens once per projector.
4. Press **OK** on the remote for settings: rename the projector (e.g. "XGIMI left wall"), set a
   manual Studio address if discovery does not work on your network (some routers block mDNS),
   turn "Show info when idle" off for a pure black idle screen, check decoder capabilities.
5. **Back** must be pressed twice to exit, so a stray press can't end a show.

## 4. Projector picture settings (important for latency and accuracy)

Turn these **off** on each projector, because Studio does the geometry and they add delay:
keystone / auto keystone, auto focus on movement, frame interpolation (MEMC, "motion smoothing"),
noise reduction, "AI picture". Use a **Game mode** or low-latency picture mode if offered.

## 5. Start on boot (optional)

In the receiver's settings turn on **Start on boot**. On Android 10 and later the system only lets
an app open itself at boot if it may "display over other apps". If the projector opens a
permission screen, allow it. If it has no such screen, grant it from the Mac:
```
adb shell appops set com.particlemapper.receiver SYSTEM_ALERT_WINDOW allow
```
Some launchers still block it; then open the app by hand after power-on.

## 6. Updating

Install the new APK the same way with `adb install -r`. Every build is signed with the same
(non-secret) key, so updates install over the old version and keep the pairing.

## Uninstall

`adb uninstall com.particlemapper.receiver`, or Settings → Apps → ParticleMapper Receiver → Uninstall.
Uninstalling forgets the projector's identity: it will need to pair again.
