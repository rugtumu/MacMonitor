// "Ports" window of the menu bar app: list of listening ports on the left, the selected
// port's process -> project -> shell -> launcher chain and actions on the right.

import AppKit
import CoreImage.CIFilterBuiltins
import SwiftUI

@MainActor
final class PortsModel: ObservableObject {
    @Published private(set) var all: [PortEntry] = []
    @Published var selection: PortEntry.ID?
    @Published var showSystem = false
    @Published private(set) var lastScan: Date?
    private var timer: Timer?
    private var scanning = false

    var visible: [PortEntry] { showSystem ? all : all.filter { !$0.isSystem } }
    var selected: PortEntry? { visible.first { $0.id == selection } ?? visible.first }

    /// Rescans every 3 s while the window is open.
    func start() {
        refresh()
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
    }

    func stop() { timer?.invalidate(); timer = nil }

    func refresh() {
        guard !scanning else { return }
        scanning = true
        DispatchQueue.global(qos: .userInitiated).async {
            let result = PortScanner.scan() // lsof + libproc: keep it off the main thread
            Task { @MainActor in
                self.all = result
                self.lastScan = Date()
                self.scanning = false
            }
        }
    }

    func kill(_ e: PortEntry) {
        Darwin.kill(e.pid, SIGTERM)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { self.refresh() }
    }
}

struct PortsView: View {
    @StateObject private var model = PortsModel()

    var body: some View {
        HStack(spacing: 14) {
            listPane.frame(width: 360)
            detailPane.frame(maxWidth: .infinity)
        }
        .padding(16)
        .frame(minWidth: 860, minHeight: 520)
        .background(Color(nsColor: .windowBackgroundColor))
        .onAppear { model.start() }
        .onDisappear { model.stop() }
    }

    // MARK: list

    private var listPane: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(verbatim: "\(model.visible.count) listening").font(.headline)
                Spacer()
                Toggle("System services", isOn: $model.showSystem).toggleStyle(.checkbox).font(.caption)
                Button { model.refresh() } label: { Image(systemName: "arrow.clockwise") }
                    .buttonStyle(.borderless).help("Rescan now")
            }
            ScrollView {
                LazyVStack(spacing: 4) {
                    ForEach(model.visible) { e in
                        PortRow(entry: e, selected: e.id == model.selected?.id)
                            .contentShape(Rectangle())
                            .onTapGesture { model.selection = e.id }
                    }
                }
            }
            if model.visible.isEmpty {
                Text(model.lastScan == nil ? "Scanning…" : "No listening ports.")
                    .foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .padding(12)
        .background(card)
    }

    // MARK: detail

    @ViewBuilder private var detailPane: some View {
        if let e = model.selected {
            PortDetail(entry: e, onStop: { model.kill(e) })
                .padding(20)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .background(card)
        } else {
            Text("Select a port").foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity).background(card)
        }
    }

    private var card: some View {
        RoundedRectangle(cornerRadius: 14).fill(Color(nsColor: .controlBackgroundColor))
            .overlay(RoundedRectangle(cornerRadius: 14).stroke(Color.primary.opacity(0.08)))
    }
}

private let accent = Color(red: 0.95, green: 0.62, blue: 0.33)
private let warn = Color(red: 0.95, green: 0.73, blue: 0.25)

struct PortRow: View {
    let entry: PortEntry
    let selected: Bool

    var body: some View {
        HStack(spacing: 14) {
            Text(verbatim: ":\(entry.port)").font(.system(.body, design: .monospaced).weight(.semibold)).foregroundStyle(accent)
                .frame(width: 70, alignment: .leading)
            VStack(alignment: .leading, spacing: 2) {
                Text(entry.command).lineLimit(1)
                Text([entry.projectName, entry.launcher].compactMap { $0 }.joined(separator: " · "))
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 4)
            if entry.exposed {
                Text(entry.addresses.first == "*" ? "0.0.0.0" : entry.addresses.first ?? "")
                    .font(.system(.caption, design: .monospaced).weight(.semibold)).foregroundStyle(warn)
                    .help("Reachable from other devices on your network")
            } else {
                Text(age(entry.started)).font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 10)
        .background(RoundedRectangle(cornerRadius: 10).fill(selected ? Color.primary.opacity(0.08) : .clear))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(selected ? Color.primary.opacity(0.12) : .clear))
    }
}

struct PortDetail: View {
    let entry: PortEntry
    let onStop: () -> Void
    @State private var confirmStop = false
    @State private var showQR = false

    private var localURL: String { "http://localhost:\(entry.port)" }
    private var lanURL: String? { PortScanner.lanAddress().map { "http://\($0):\(entry.port)" } }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 10) {
                Text(verbatim: ":\(entry.port)").font(.system(size: 26, weight: .bold, design: .monospaced)).foregroundStyle(accent)
                if let fw = entry.framework {
                    Text(fw).font(.callout).padding(.horizontal, 10).padding(.vertical, 4)
                        .overlay(Capsule().stroke(Color.primary.opacity(0.2)))
                }
            }

            VStack(alignment: .leading, spacing: 0) {
                step("Process", "\(entry.processName) · \(entry.command)",
                     "pid \(entry.pid) · \(mb(entry.memory)) · up \(age(entry.started))", filled: true)
                step("Project", entry.projectName ?? "—",
                     entry.projectPath.map { ($0 as NSString).abbreviatingWithTildeInPath + (entry.framework.map { " · \($0)" } ?? "") }
                     ?? "No project folder found")
                step("Shell", entry.shellName ?? "—", entry.shellPid.map { "pid \($0)" } ?? "Not started from a running shell")
                step("Launcher", entry.launcher ?? "Unknown",
                     entry.leftBehind ? "The app or session that started it is gone; it now runs under launchd"
                                      : launcherNote, last: true, badge: entry.leftBehind ? "left behind" : nil)
            }

            if entry.exposed { exposureBox }

            Spacer(minLength: 0)
            Divider()
            HStack(spacing: 8) {
                Button("Open") { NSWorkspace.shared.open(URL(string: localURL)!) }
                Button("Copy URL") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(localURL, forType: .string)
                }
                Button("Reveal folder") {
                    if let p = entry.projectPath { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: p)]) }
                }.disabled(entry.projectPath == nil)
                Button("QR for phone") { showQR = true }
                    .disabled(!entry.exposed || lanURL == nil)
                    .help(entry.exposed ? "Scan to open it on a phone on the same Wi-Fi"
                                        : "Only reachable from this Mac (bound to localhost), so a phone can't open it")
                    .popover(isPresented: $showQR) { qrPopover }
                Spacer()
                Button("Stop", role: .destructive) { confirmStop = true }.foregroundStyle(.red)
            }
            .controlSize(.large)
        }
        .confirmationDialog("Stop \(entry.command)?", isPresented: $confirmStop) {
            Button("Stop process " + String(entry.pid), role: .destructive, action: onStop)
        } message: {
            Text(verbatim: "Sends SIGTERM to pid \(entry.pid) (\(entry.processName)), the same as Ctrl+C. Unsaved work in that process may be lost.")
        }
    }

    private var launcherNote: String {
        switch entry.launcher {
        case "launchd": return "Started by macOS (a login item or background service)"
        case "Docker": return "Published by a Docker container"
        case nil: return "Couldn't tell what started it"
        default: return "Still running"
        }
    }

    private var exposureBox: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("Reachable from your network", systemImage: "wifi.exclamationmark").font(.headline).foregroundStyle(warn)
            Text("It listens on \(entry.addresses.map { $0 == "*" ? "all interfaces" : $0 }.joined(separator: ", ")), so other devices on your Wi-Fi can open \(lanURL ?? "it"). If you don't need that, start it bound to 127.0.0.1 (for example `--host 127.0.0.1`).")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10).fill(warn.opacity(0.10)))
    }

    private var qrPopover: some View {
        VStack(spacing: 10) {
            if let url = lanURL, let img = qrImage(url) {
                Image(nsImage: img).interpolation(.none).resizable().frame(width: 200, height: 200)
                Text(url).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
            }
        }
        .padding(16)
    }

    private func step(_ label: String, _ value: String, _ sub: String, filled: Bool = false, last: Bool = false, badge: String? = nil) -> some View {
        HStack(alignment: .top, spacing: 14) {
            VStack(spacing: 0) {
                Circle().fill(filled ? accent : Color.clear)
                    .overlay(Circle().stroke(badge != nil ? warn : (filled ? accent : Color.secondary), lineWidth: 1.5))
                    .frame(width: 10, height: 10).padding(.top, 4)
                if !last { Rectangle().fill(Color.secondary.opacity(0.35)).frame(width: 1).frame(maxHeight: .infinity) }
            }
            .frame(width: 10)
            Text(label).font(.callout).foregroundStyle(.secondary).frame(width: 80, alignment: .leading)
            VStack(alignment: .leading, spacing: 2) {
                Text(value).font(.body.weight(.medium)).lineLimit(1)
                Text(sub).font(.caption).foregroundStyle(.secondary).lineLimit(2)
            }
            Spacer(minLength: 0)
            if let badge {
                Text(badge).font(.caption).foregroundStyle(warn)
                    .padding(.horizontal, 8).padding(.vertical, 3).background(Capsule().fill(warn.opacity(0.15)))
            }
        }
        .padding(.bottom, last ? 0 : 14)
        .fixedSize(horizontal: false, vertical: true)
    }
}

private func qrImage(_ text: String) -> NSImage? {
    let f = CIFilter.qrCodeGenerator()
    f.message = Data(text.utf8)
    guard let out = f.outputImage else { return nil }
    let rep = NSCIImageRep(ciImage: out)
    let img = NSImage(size: rep.size)
    img.addRepresentation(rep)
    return img
}

private func mb(_ bytes: UInt64) -> String {
    bytes >= 1_073_741_824 ? String(format: "%.1f GB", Double(bytes) / 1_073_741_824) : "\(bytes / 1_048_576) MB"
}

/// "41m", "2h", "3d".
private func age(_ since: Date) -> String {
    let s = max(0, Int(Date().timeIntervalSince(since)))
    if s < 60 { return "\(s)s" }
    if s < 3600 { return "\(s / 60)m" }
    if s < 86_400 { return "\(s / 3600)h" }
    return "\(s / 86_400)d"
}
