// MacMonitor Server: a menu bar app that starts and stops server/macmonitor_server.py.
//
// - Menu bar icon: a small gauge, coloured with a green dot while the server runs, plain when stopped.
// - Click it: status, Start/Stop Server, Show Log (window with the live server output), Quit.
// - No Dock icon (LSUIElement).
//
// Build with ./build.sh (no Xcode project needed).

import AppKit
import Combine
import SwiftUI

// MARK: - Server control

@MainActor
final class ServerController: ObservableObject {
    static let shared = ServerController()

    @Published private(set) var running = false
    @Published private(set) var log = ""

    /// True when this app launched the server; false if it was started from a terminal.
    var ownedByApp: Bool { process?.isRunning == true }

    let script: String
    private var process: Process?
    private var timer: Timer?
    /// When our own server exited. Right after exit it can linger in the process table, and
    /// pgrep would wrongly report a server "started outside this app".
    private var ownExitAt = Date.distantPast

    private init() {
        // build.sh copies the server into the bundle: running it from ~/Documents would need
        // macOS's Documents-folder permission, which blocks the child process on a prompt.
        script = Bundle.main.path(forResource: "macmonitor_server", ofType: "py") ?? ""
        // Poll so a server started or killed from a terminal is reflected too.
        timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { _ in
            Task { @MainActor in ServerController.shared.refresh() }
        }
        refresh()
    }

    func refresh() {
        let justExited = Date().timeIntervalSince(ownExitAt) < 4
        let alive = ownedByApp || (!justExited && Self.exec("/usr/bin/pgrep", ["-f", "macmonitor_server.py"]) == 0)
        if alive != running {
            running = alive
        }
    }

    func toggle() { running ? stop() : start() }

    func start() {
        guard !running else { return }
        guard FileManager.default.fileExists(atPath: script) else {
            append("[app] server script not found: \(script)\n"); return
        }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        p.arguments = ["-u", script]
        // Apps launched from Finder get a minimal PATH; macmon and adb live in Homebrew.
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        p.environment = env
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        pipe.fileHandleForReading.readabilityHandler = { h in
            let data = h.availableData
            guard !data.isEmpty, let s = String(data: data, encoding: .utf8) else { return }
            Task { @MainActor in ServerController.shared.append(s) }
        }
        p.terminationHandler = { _ in
            Task { @MainActor in
                let c = ServerController.shared
                c.append("[app] server stopped\n")
                c.process = nil
                c.ownExitAt = Date()
                c.refresh()
            }
        }
        do {
            try p.run()
            process = p
            append("[app] starting server…\n")
        } catch {
            append("[app] failed to start: \(error.localizedDescription)\n")
        }
        refresh()
    }

    func stop() {
        if let p = process, p.isRunning {
            p.interrupt() // SIGINT = same as Ctrl+C, lets the server exit cleanly
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { if p.isRunning { p.terminate() } }
        } else {
            // Started from a terminal: same as the README's stop command.
            _ = Self.exec("/usr/bin/pkill", ["-f", "macmonitor_server.py"])
            append("[app] stopped server started outside the app\n")
            ownExitAt = Date() // same lingering-process grace as for our own server
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { self.refresh() }
    }

    /// Called on quit: only stop a server this app started, never one from a terminal.
    func stopOwned() {
        guard let p = process, p.isRunning else { return }
        p.interrupt()
        p.waitUntilExit()
    }

    private func append(_ s: String) {
        log += s
        if log.count > 40_000 { log = String(log.suffix(30_000)) }
    }

    @discardableResult
    nonisolated static func exec(_ path: String, _ args: [String]) -> Int32 {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return -1 }
        p.waitUntilExit()
        return p.terminationStatus
    }
}

// MARK: - App icon (rendered into the .icns at build time)

enum AppIcon {
    static func render(size: CGFloat, running: Bool) -> NSImage {
        NSImage(size: NSSize(width: size, height: size), flipped: false) { rect in
            let s = rect.width
            let cyan = NSColor(red: 0, green: 0.9, blue: 1, alpha: 1)
            let magenta = NSColor(red: 1, green: 0.18, blue: 0.53, alpha: 1)
            let grey = NSColor(white: 0.38, alpha: 1)

            // macOS-style rounded square
            let inset = s * 0.1
            let tile = rect.insetBy(dx: inset, dy: inset)
            let bg = NSBezierPath(roundedRect: tile, xRadius: tile.width * 0.225, yRadius: tile.width * 0.225)
            NSGradient(starting: NSColor(red: 0.07, green: 0.09, blue: 0.15, alpha: 1),
                       ending: NSColor(red: 0.02, green: 0.02, blue: 0.04, alpha: 1))?.draw(in: bg, angle: -90)
            NSColor(white: 1, alpha: 0.08).setStroke(); bg.lineWidth = s * 0.006; bg.stroke()

            // gauge (same motif as the phone app's icon)
            let c = NSPoint(x: tile.midX, y: tile.midY - s * 0.03)
            let r = tile.width * 0.3
            let track = NSBezierPath()
            track.appendArc(withCenter: c, radius: r, startAngle: 225, endAngle: -45, clockwise: true)
            track.lineWidth = s * 0.045; track.lineCapStyle = .butt
            NSColor(white: 1, alpha: 0.1).setStroke(); track.stroke()
            let value = NSBezierPath()
            value.appendArc(withCenter: c, radius: r, startAngle: 225, endAngle: running ? 20 : 120, clockwise: true)
            value.lineWidth = s * 0.045; value.lineCapStyle = .butt
            (running ? cyan : grey).setStroke(); value.stroke()

            let angle = (running ? 40.0 : 130.0) * .pi / 180
            let needle = NSBezierPath()
            needle.move(to: c)
            needle.line(to: NSPoint(x: c.x + cos(angle) * r * 0.8, y: c.y + sin(angle) * r * 0.8))
            needle.lineWidth = s * 0.035; needle.lineCapStyle = .square
            (running ? magenta : grey).setStroke(); needle.stroke()

            // status dot
            let d = s * 0.13
            let dot = NSBezierPath(ovalIn: NSRect(x: tile.maxX - d * 1.35, y: tile.maxY - d * 1.35, width: d, height: d))
            (running ? NSColor(red: 0.71, green: 1, blue: 0.23, alpha: 1) : NSColor(white: 0.25, alpha: 1)).setFill()
            dot.fill()
            return true
        }
    }

    /// Writes the PNG set iconutil needs into an .iconset folder.
    static func writeIconset(to dir: String) throws {
        for base in [16, 32, 128, 256, 512] {
            for scale in [1, 2] {
                let px = base * scale
                let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px,
                                           bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                           colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
                NSGraphicsContext.saveGraphicsState()
                NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
                render(size: CGFloat(px), running: true).draw(in: NSRect(x: 0, y: 0, width: px, height: px))
                NSGraphicsContext.restoreGraphicsState()
                let name = scale == 1 ? "icon_\(base)x\(base).png" : "icon_\(base)x\(base)@2x.png"
                try rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: dir).appendingPathComponent(name))
            }
        }
    }
}

// MARK: - UI

struct ContentView: View {
    @ObservedObject var server = ServerController.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Circle()
                    .fill(server.running ? Color(red: 0.71, green: 1, blue: 0.23) : .gray)
                    .frame(width: 10, height: 10)
                VStack(alignment: .leading, spacing: 2) {
                    Text(server.running ? "Server running" : "Server stopped").font(.headline)
                    if server.running && !server.ownedByApp {
                        Text("Started outside this app. Stop will end it too.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                Spacer()
                Button(server.running ? "Stop" : "Start") { server.toggle() }
                    .controlSize(.large)
                    .keyboardShortcut(.defaultAction)
            }
            ScrollViewReader { proxy in
                ScrollView {
                    Text(server.log.isEmpty ? "Server output appears here." : server.log)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(server.log.isEmpty ? .secondary : .primary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                        .padding(8)
                    Color.clear.frame(height: 1).id("end")
                }
                .background(Color(nsColor: .textBackgroundColor))
                .clipShape(RoundedRectangle(cornerRadius: 6))
                .onChange(of: server.log) { proxy.scrollTo("end", anchor: .bottom) }
            }
        }
        .padding(16)
        .frame(minWidth: 460, minHeight: 280)
    }
}

// MARK: - Menu bar item

enum MenuBarIcon {
    /// Small gauge glyph. Stopped: a template image, so it follows the menu bar's colours like
    /// system icons do. Running: coloured, with a green status dot.
    static func image(running: Bool) -> NSImage {
        let cyan = NSColor(red: 0, green: 0.9, blue: 1, alpha: 1)
        let magenta = NSColor(red: 1, green: 0.18, blue: 0.53, alpha: 1)
        let img = NSImage(size: NSSize(width: 21, height: 18), flipped: false) { rect in
            let c = NSPoint(x: 9, y: 8)
            let r: CGFloat = 6.5
            let track = NSBezierPath()
            track.appendArc(withCenter: c, radius: r, startAngle: 225, endAngle: -45, clockwise: true)
            track.lineWidth = 2
            NSColor(white: running ? 0.55 : 0, alpha: running ? 0.6 : 0.35).setStroke()
            track.stroke()
            let value = NSBezierPath()
            value.appendArc(withCenter: c, radius: r, startAngle: 225, endAngle: running ? 20 : 120, clockwise: true)
            value.lineWidth = 2
            (running ? cyan : NSColor.black).setStroke()
            value.stroke()
            let a = (running ? 40.0 : 130.0) * .pi / 180
            let needle = NSBezierPath()
            needle.move(to: c)
            needle.line(to: NSPoint(x: c.x + cos(a) * r * 0.75, y: c.y + sin(a) * r * 0.75))
            needle.lineWidth = 1.6
            (running ? magenta : NSColor.black).setStroke()
            needle.stroke()
            if running {
                NSColor(red: 0.71, green: 1, blue: 0.23, alpha: 1).setFill()
                NSBezierPath(ovalIn: NSRect(x: rect.maxX - 5.5, y: rect.maxY - 5.5, width: 5, height: 5)).fill()
            }
            return true
        }
        img.isTemplate = !running
        return img
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate, NSWindowDelegate {
    private var statusItem: NSStatusItem!
    private var window: NSWindow?
    private var iconSub: AnyCancellable?

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.toolTip = "MacMonitor Server"
        let menu = NSMenu()
        menu.delegate = self // rebuilt each time it opens, so it always shows the current state
        statusItem.menu = menu
        // `open "MacMonitor Server.app" --args --show-ports` opens the Ports window right away.
        if CommandLine.arguments.contains("--show-ports") { showPorts() }
        iconSub = ServerController.shared.$running.sink { [weak self] running in
            MainActor.assumeIsolated { self?.statusItem.button?.image = MenuBarIcon.image(running: running) }
        }
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        let s = ServerController.shared
        menu.removeAllItems()
        let status = NSMenuItem(title: s.running ? "● Server running" : "○ Server stopped", action: nil, keyEquivalent: "")
        status.isEnabled = false
        menu.addItem(status)
        add(menu, s.running ? "Stop Server" : "Start Server", #selector(toggleServer))
        menu.addItem(.separator())
        add(menu, "Show Log…", #selector(showLog))
        add(menu, "Ports…", #selector(showPorts))
        menu.addItem(.separator())
        let quit = NSMenuItem(title: "Quit MacMonitor Server", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        quit.target = NSApp
        menu.addItem(quit)
    }

    private func add(_ menu: NSMenu, _ title: String, _ action: Selector) {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        menu.addItem(item)
    }

    @objc func toggleServer() { ServerController.shared.toggle() }

    @objc func showLog() {
        if window == nil {
            let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 520, height: 320),
                             styleMask: [.titled, .closable, .miniaturizable, .resizable],
                             backing: .buffered, defer: false)
            w.title = "MacMonitor Server"
            w.contentView = NSHostingView(rootView: ContentView())
            w.isReleasedWhenClosed = false
            w.center()
            window = w
        }
        NSApp.activate() // menu bar apps aren't frontmost by default
        window?.makeKeyAndOrderFront(nil)
    }

    private var portsWindow: NSWindow?

    /// Listening ports window. Built fresh each time and torn down on close, so its
    /// 3-second rescans only run while it's open.
    @objc func showPorts() {
        if portsWindow == nil {
            let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 560),
                             styleMask: [.titled, .closable, .miniaturizable, .resizable],
                             backing: .buffered, defer: false)
            w.title = "Ports"
            w.contentView = NSHostingView(rootView: PortsView())
            w.isReleasedWhenClosed = false
            w.delegate = self
            w.center()
            portsWindow = w
        }
        NSApp.activate()
        portsWindow?.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) {
        guard let w = notification.object as? NSWindow, w === portsWindow else { return }
        w.contentView = nil // removes PortsView -> onDisappear stops its timer
        portsWindow = nil
    }

    // Closing the log window must not quit: the menu bar item is the control.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationWillTerminate(_ notification: Notification) {
        ServerController.shared.stopOwned()
    }
}

struct MacMonitorServerApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate

    // No windows at launch; the log window is opened from the menu bar item.
    var body: some Scene { Settings { EmptyView() } }
}

@main
enum Entry {
    static func main() {
        let args = CommandLine.arguments
        if let i = args.firstIndex(of: "--render-icon"), i + 1 < args.count {
            do { try AppIcon.writeIconset(to: args[i + 1]); exit(0) } catch { print(error); exit(1) }
        }
        MacMonitorServerApp.main()
    }
}
