# MacMonitor

<p align="center"><img src="docs/logo.png" alt="MacMonitor logo" width="160"></p>

Turns an old phone into a live hardware monitor for a MacBook Air (Apple M5). It shows CPU and GPU temperatures, load, memory and power draw, in portrait or landscape. There are two phone apps with the same design:

- **Android** (built for a Huawei P30 Lite): connects over USB or Wi-Fi.
- **iPhone**: connects over Wi-Fi only. See [iPhone app](#iphone-app).

```
                                         ┌─ USB (adb reverse) ─────────── Android
MacBook (macmon → macmonitor_server.py) ─┼─ Wi-Fi, UDP beacon ─────────── Android
                                         └─ Wi-Fi, Bonjour ────────────── iPhone
```

## Screenshots

**Android** (Huawei P30 Lite):

<p>
  <img src="docs/screenshots/portrait-idle.png" alt="Portrait, idle" width="260">
  &nbsp;
  <img src="docs/screenshots/portrait-load.png" alt="Portrait, all cores at full load" width="260">
</p>

*Portrait. Left: idle. Right: all 10 cores at full load (gauges turn amber, the status reads HOT).*

<img src="docs/screenshots/landscape.png" alt="Landscape" width="800">

*Landscape, idle.*

**iPhone** (iOS Simulator, live data from the Mac):

<p>
  <img src="docs/screenshots/ios-portrait.png" alt="iPhone, portrait" width="260">
  &nbsp;
  <img src="docs/screenshots/ios-landscape.png" alt="iPhone, landscape" width="560">
</p>

## What's on screen

| Panel | Shows |
|---|---|
| **CPU / GPU TEMP** | Temperature gauge (20–110 °C). Colour moves from cyan to green, amber, then red, and the arc pulses above 75 °C. The triangle marker and `PEAK` show the highest value this session. |
| **CPU LOAD** | Total load, Super (S) and Efficiency (E) cluster load, and clock speed. The 10 bars on the right are live per-core load (cyan = S, blue = E). |
| **GPU LOAD** | GPU load, frequency, power, and the peak over the last 90 s. |
| **MEMORY** | RAM used and total, swap, and a ring for macOS memory pressure. |
| **POWER** | Total system power (W), the CPU/GPU/ANE split, and the peak and average over the last 90 s. |

Each card graphs the last 90 seconds. The top-right corner shows the link: `LIVE · USB` or `LIVE · WI-FI` in green, or a blinking red `OFFLINE` when there's no connection.

## One-time setup

**Mac:**
```bash
brew install macmon android-platform-tools
```
`android-platform-tools` (adb) is only needed for the Android app's USB mode.

**Android phone:**
1. Go to *Settings → About phone* and tap *Build number* 7 times. This unlocks Developer options.
2. In *Settings → System & updates → Developer options*, turn on **USB debugging**.
3. In the same menu, turn on **Stay awake** (the app already keeps the screen on; this is a fallback).
4. The first time you plug the phone in, it asks "Allow USB debugging?". Choose **Always allow**.

**iPhone:** see [iPhone app](#iphone-app) for the one-time Xcode install.

## Daily use

1. Either plug the Android phone into the Mac with a USB cable, **or** make sure the phone and the Mac are on the same Wi-Fi network (the only option for an iPhone).
2. Start the server on the Mac:
   ```bash
   python3 ~/Documents/Projects/MacMonitor/server/macmonitor_server.py
   ```
   You should see:
   ```
   [*] Apple M5 (4P+6E) serving on 0.0.0.0:8787
   [wifi] Bonjour: MacMonitor on <your Mac> (_macmonitor._tcp)
   [wifi] announcing on 192.168.0.104 (UDP 8788)
   [usb] phone linked via adb reverse        ← only when the cable is plugged in
   [+] client connected (1 total)
   ```
3. Open **MacMonitor** on the phone. The panels slide in within a few seconds.
4. Rotate the phone to switch between portrait and landscape (auto-rotate must be on).
5. When you're done, stop the server. In the terminal where it's running, press `Ctrl+C`. If that terminal is closed or you started the server in the background, stop it from any terminal:
   ```bash
   pkill -f macmonitor_server.py
   ```
   The phone's header switches to `OFFLINE`. You can then close the app, or leave it open: it reconnects on its own the next time you start the server.

**Optional shortcut:** add this to `~/.zshrc`, then just type `macmon-phone`:
```bash
alias macmon-phone='python3 ~/Documents/Projects/MacMonitor/server/macmonitor_server.py'
```

### Menu bar app (no terminal needed)

`MacMonitor Server.app` lives in the menu bar (the thin bar at the top of the screen) and starts and stops the server for you, so you can skip steps 2 and 5. It has no Dock icon.

Build it once:
```bash
~/Documents/Projects/MacMonitor/controller/build.sh
```
This creates `controller/build/MacMonitor Server.app`. Drag it to your Applications folder (optional) and open it. A small gauge icon appears in the menu bar. To have it there after every restart, add the app in *System Settings → General → Login Items*.

| Do this | Result |
|---|---|
| Look at the menu bar icon | Coloured gauge with a green dot while the server runs; a plain grey gauge while it's stopped. |
| Click the icon | A menu with the server status, **Start Server** / **Stop Server**, **Show Log…**, **Ports…** and **Quit**. |
| Ports… | The [Ports window](#ports-window): every listening port on this Mac and what started it. |
| Show Log… | A small window with a Start/Stop button and the live server output. Closing it leaves the app running. |
| Quit (⌘Q in the menu) | Removes the icon. Also stops the server, if the app started it. |

The app also notices a server you started from a terminal and can stop it. Quitting the app never stops a server that was started from a terminal.

The app runs its own copy of `macmonitor_server.py`, bundled inside it. Running the script from `~/Documents` would need macOS's Documents-folder permission, and that prompt blocks the server. So after you edit `server/macmonitor_server.py`, run `build.sh` again and, if you keep the app in Applications, quit it and copy the new build over the old one.

### Ports window

*Ports…* in the menu bar app answers "what's on :3000, and who started it?". It lists every TCP port your processes are listening on, refreshes every 3 seconds while open, and traces each one:

| Step | Shows |
|---|---|
| **Process** | Command (e.g. `next dev`), pid, memory, uptime. |
| **Project** | The nearest folder with a `package.json`, `Cargo.toml`, `go.mod`, `pyproject.toml`, `.git` and so on, and the project's name. For Docker ports, the container name. The badge next to the port guesses the framework (Next.js 15, Vite, Django, PostgreSQL…). |
| **Shell** | The shell it runs in, if that shell is still open. |
| **Launcher** | What started it: Terminal, iTerm2, Warp, Ghostty, VS Code, Cursor, Zed, Xcode, Claude Code, Codex, Docker or launchd. **left behind** means that app or session has exited and the server kept running on its own (found from the environment the process was started with). |

Servers listening on all interfaces (`0.0.0.0` / `*`) are flagged in amber: other devices on your Wi-Fi can reach them, and the window says how to bind to `127.0.0.1` instead. macOS's own services (AirPlay receiver, rapportd…) are hidden unless you tick *System services*.

Actions for the selected port: **Open** (in the browser), **Copy URL**, **Reveal folder** (in Finder), **QR for phone** (only for servers reachable from the network) and **Stop** (sends SIGTERM after you confirm). The phone apps don't show ports and can't stop anything.

To open the window straight from a terminal:
```bash
open "/Applications/MacMonitor Server.app" --args --show-ports
```

### USB and Wi-Fi (Android)

You don't have to choose a mode or type an IP address:

- The server announces itself on the local network every 2 seconds (UDP broadcast on port 8788), so the app learns the Mac's address by itself, even if DHCP changes it.
- Each time the app (re)connects it tries USB first, then the Mac it heard on Wi-Fi.
- **Unplugging the cable** drops the USB link. Within a few seconds the app switches to Wi-Fi and the header changes to `LIVE · WI-FI`.
- **Plugging the cable back in** doesn't interrupt a working Wi-Fi link. The app returns to USB the next time it reconnects, for example after you restart the server or reopen the app.

Keep in mind on Wi-Fi (Android and iPhone):
- The phone runs on battery, and with the screen always on it drains fast. Keep it on a charger if you want it to run all day.
- The first time the server runs, macOS may ask whether Python (or your terminal) may accept incoming network connections or access the local network. Choose **Allow**, or Wi-Fi mode won't work.
- Anyone on the same network can read the metrics stream (it's read-only: temperatures, load, memory, power). On a network you don't trust, start the server with `--usb-only`. It then listens only on `127.0.0.1` and doesn't announce itself.

## iPhone app

The iPhone app in `ios/` is a SwiftUI port of the Android app, with the same panels, colours, animations and portrait/landscape layouts. It respects the notch, Dynamic Island and home indicator, keeps the screen on, and shows `LIVE · WI-FI` or `OFFLINE`.

**Wi-Fi only.** iPhones have no equivalent of `adb reverse`, so there's no USB mode. The iPhone must be on the same Wi-Fi network as the Mac. It finds the Mac by itself over **Bonjour**: the server advertises `_macmonitor._tcp` using macOS's built-in `dns-sd`. iOS can't receive the UDP beacon the Android app uses without a special Apple entitlement, which is why the iPhone uses Bonjour instead. You don't need to type an IP address.

**Run it on your iPhone** (one time):
1. Open `ios/MacMonitor.xcodeproj` in Xcode.
2. Select the **MacMonitor** target → *Signing & Capabilities* and choose your **Team** (your Apple ID works; a free account signs apps for 7 days). If the bundle ID `dev.macmonitor.ios` is taken, change it to something unique.
3. Plug in the iPhone, pick it as the run destination, and press ▶. The first time, the iPhone may ask you to trust the developer: *Settings → General → VPN & Device Management*. It may also ask you to turn on *Developer Mode*.
4. When the app first opens, allow **Local Network** access. Without it, the app can't find the Mac.

After that, daily use is the same as on Android: start the server on the Mac (from a terminal or the menu bar app) and open MacMonitor on the iPhone.

The Xcode project is generated from `ios/project.yml` with [XcodeGen](https://github.com/yonaskolb/XcodeGen). If you add or rename source files, run `xcodegen generate` in `ios/`.

## Troubleshooting

| Symptom | Fix |
|---|---|
| App shows `AWAITING TELEMETRY` / `OFFLINE` | Check the server is running. On USB the terminal should show `[usb] phone linked`; on Wi-Fi, the phone and Mac must be on the same network. |
| Works on USB but not on Wi-Fi | Check that macOS allowed incoming connections for Python (*System Settings → Network → Firewall*, and *Privacy & Security → Local Network*). Guest or "client isolation" Wi-Fi networks block devices from reaching each other. Make sure the server wasn't started with `--usb-only`. |
| `[usb] waiting for phone` | Run `adb devices`. If it says `unauthorized`, accept the prompt on the phone. If the phone isn't listed, check that the cable carries data and that USB debugging is on. |
| iPhone stays on `AWAITING TELEMETRY` | Check that the iPhone is on the same Wi-Fi as the Mac and has Local Network access (*Settings → Privacy & Security → Local Network → MacMonitor*). Check that the server log shows `[wifi] Bonjour: …`. A menu bar app built before Bonjour was added has an old server inside: rebuild it with `controller/build.sh` and replace the old copy. |
| `Address already in use` | Another process is using port 8787. Check with `lsof -nP -iTCP:8787`. |
| `macmon not found` | `brew install macmon` |
| Temperatures read 0 | Run `macmon pipe -s 1` and check that the `temp` field has values. |

> Keeping an old phone on the charger all the time can make its battery swell. Check the battery now and then.

## Development

**Android:** needs `openjdk@17` and the Android SDK (`platforms;android-35`, `build-tools;35.0.0`, installed under `~/Library/Android/sdk`). The SDK path is set in `local.properties`, which git ignores.

```bash
JAVA_HOME=/opt/homebrew/opt/openjdk@17 ./gradlew assembleDebug
adb install -r app/build/outputs/apk/debug/app-debug.apk
```

**iPhone:** needs Xcode and XcodeGen (`brew install xcodegen`). To build for the Simulator from the command line:

```bash
cd ios && xcodegen generate
xcodebuild -project MacMonitor.xcodeproj -scheme MacMonitor -sdk iphonesimulator -destination 'platform=iOS Simulator,name=iPhone 17 Pro' -derivedDataPath build build
```

**Menu bar app:** needs Xcode (for `swiftc`). Build with `controller/build.sh`.

| File | Purpose |
|---|---|
| `server/macmonitor_server.py` | Reads `macmon pipe`, adds core counts, and streams one JSON line per second on TCP 8787. It keeps `adb reverse` alive, broadcasts the UDP 8788 discovery beacon (Android) and advertises `_macmonitor._tcp` over Bonjour (iPhone). Uses only the Python standard library. |
| `app/.../MainActivity.kt` | Full-screen activity, the beacon listener, the USB-first connect/reconnect loop, and JSON → `Metrics` parsing. |
| `app/.../DashboardView.kt` | The whole UI, drawn on a single Canvas. It picks the portrait or landscape layout from the screen's aspect ratio. |
| `ios/MacMonitor/Dashboard.swift` | iPhone UI: a SwiftUI `Canvas` port of `DashboardView.kt`, redrawn every frame by a `TimelineView`. |
| `ios/MacMonitor/MetricsLink.swift` | iPhone networking: Bonjour discovery (`NWBrowser`), the TCP stream (`NWConnection`), reconnects, and JSON → `Metrics` parsing. |
| `ios/project.yml` | XcodeGen spec for `ios/MacMonitor.xcodeproj` (Info.plist keys: Local Network usage, `NSBonjourServices`, orientations). |
| `controller/main.swift` | The menu bar app (AppKit and SwiftUI): starts and stops the bundled server, draws the status icon and its menu, and shows the log window. `LSUIElement` in `Info.plist` hides it from the Dock. |
| `controller/Ports.swift` | Port scanner: `lsof` for listening sockets; libproc and `sysctl(KERN_PROCARGS2)` for each process's parent chain, working directory, memory, start time and environment; project, framework and launcher detection; Docker container names via `docker ps`. |
| `controller/PortsView.swift` | The Ports window (SwiftUI): list, process → project → shell → launcher chain, network warning, actions, QR code. |
| `controller/build.sh` | Compiles the controller's Swift files with `swiftc`, renders the app icon, bundles the server script, and ad-hoc signs the app. No Xcode project needed. |
