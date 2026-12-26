// Port scanner for the menu bar app: every listening TCP port on this Mac, traced to its
// process, project folder, shell and whatever launched it (terminal, editor, AI agent,
// Docker, launchd). Process details come straight from libproc / sysctl, not from parsing `ps`.

import Darwin
import Foundation

struct PortEntry: Identifiable, Hashable {
    var id: String { "\(pid):\(port)" }
    let port: Int
    let pid: pid_t
    /// Listen addresses as lsof prints them, e.g. "*", "127.0.0.1", "[::1]".
    let addresses: [String]
    /// Listening on all interfaces or a non-loopback address: other devices on the network can connect.
    let exposed: Bool
    let processName: String
    /// Short human command, e.g. "next dev", "postgres", "python3 -m http.server".
    let command: String
    let memory: UInt64
    let started: Date
    let projectName: String?
    let projectPath: String?
    let framework: String?
    let shellName: String?
    let shellPid: pid_t?
    let launcher: String?
    /// The launcher (terminal, editor, agent) is gone and the process now belongs to launchd.
    let leftBehind: Bool
    /// macOS's own services (AirPlay receiver, rapportd...), hidden by default.
    let isSystem: Bool
}

enum PortScanner {
    static func scan() -> [PortEntry] {
        let listeners = listeningSockets()
        let dockerNames = listeners.contains { isDocker(path: procArgs($0.pid)?.path ?? "") } ? dockerPortNames() : [:]
        var seen = [pid_t: [pid_t]]() // ancestor cache per scan
        var out: [PortEntry] = []
        for l in listeners {
            guard let p = procInfo(l.pid) else { continue }
            let ancestors = seen[l.pid] ?? ancestorChain(of: l.pid)
            seen[l.pid] = ancestors
            let ancestorInfo = ancestors.compactMap(procInfo)
            let shell = ancestorInfo.first { shells.contains($0.name) }
            var launcher = ancestorInfo.lazy.compactMap { classify($0) }.first
            var leftBehind = false
            if launcher == nil && p.ppid == 1 {
                // Orphaned: the launcher exited. Its environment still says who started it.
                if let fromEnv = launcherFromEnvironment(p.env) { launcher = fromEnv; leftBehind = true }
            }
            if launcher == nil, isDocker(path: p.path) { launcher = "Docker" }
            if launcher == nil, p.ppid == 1 { launcher = "launchd" }

            let project = projectInfo(cwd: p.cwd)
            var projectName = project?.name
            if projectName == nil, let container = dockerNames[l.port] { projectName = container }
            out.append(PortEntry(
                port: l.port, pid: l.pid, addresses: l.addresses,
                exposed: l.addresses.contains { !isLoopback($0) },
                processName: p.name, command: shortCommand(p.args, fallback: p.name),
                memory: p.rss, started: p.started,
                projectName: projectName, projectPath: project?.path,
                framework: framework(args: p.args, project: project) ?? (isDocker(path: p.path) ? "Docker" : nil),
                shellName: shell?.name, shellPid: shell?.pid,
                launcher: launcher, leftBehind: leftBehind,
                isSystem: systemPrefixes.contains { p.path.hasPrefix($0) }))
        }
        return out.sorted { ($0.port, $0.pid) < ($1.port, $1.pid) }
    }

    // MARK: listening sockets (lsof)

    struct Listener { let pid: pid_t; let port: Int; var addresses: [String] }

    /// One entry per (pid, port); IPv4 and IPv6 listeners on the same port are merged.
    static func listeningSockets() -> [Listener] {
        guard let out = run("/usr/sbin/lsof", ["-nP", "-iTCP", "-sTCP:LISTEN", "-Fpn"]) else { return [] }
        var byKey = [String: Listener]()
        var order: [String] = []
        var pid: pid_t = 0
        for line in out.split(separator: "\n") {
            guard let tag = line.first else { continue }
            let value = String(line.dropFirst())
            if tag == "p" { pid = pid_t(value) ?? 0 }
            else if tag == "n", let colon = value.lastIndex(of: ":"), let port = Int(value[value.index(after: colon)...]) {
                let host = String(value[..<colon])
                let key = "\(pid):\(port)"
                if byKey[key] == nil { byKey[key] = Listener(pid: pid, port: port, addresses: []); order.append(key) }
                if !byKey[key]!.addresses.contains(host) { byKey[key]!.addresses.append(host) }
            }
        }
        return order.compactMap { byKey[$0] }
    }

    static func isLoopback(_ host: String) -> Bool {
        host.hasPrefix("127.") || host == "[::1]" || host == "localhost"
    }

    // MARK: process info (libproc + sysctl)

    struct ProcInfo {
        let pid: pid_t, ppid: pid_t
        let name: String, path: String
        let args: [String], env: [String: String]
        let cwd: String?
        let started: Date
        let rss: UInt64
    }

    static func procInfo(_ pid: pid_t) -> ProcInfo? {
        var bsd = proc_bsdinfo()
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &bsd, Int32(MemoryLayout<proc_bsdinfo>.size)) > 0 else { return nil }
        var task = proc_taskinfo()
        let rss = proc_pidinfo(pid, PROC_PIDTASKINFO, 0, &task, Int32(MemoryLayout<proc_taskinfo>.size)) > 0 ? task.pti_resident_size : 0
        var vnode = proc_vnodepathinfo()
        var cwd: String?
        if proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &vnode, Int32(MemoryLayout<proc_vnodepathinfo>.size)) > 0 {
            cwd = withUnsafePointer(to: vnode.pvi_cdir.vip_path) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) }
            }
        }
        let a = procArgs(pid)
        let comm = withUnsafePointer(to: bsd.pbi_comm) { $0.withMemoryRebound(to: CChar.self, capacity: 17) { String(cString: $0) } }
        let path = a?.path ?? ""
        return ProcInfo(pid: pid, ppid: pid_t(bsd.pbi_ppid),
                        name: path.isEmpty ? comm : (path as NSString).lastPathComponent,
                        path: path, args: a?.args ?? [comm], env: a?.env ?? [:], cwd: cwd,
                        started: Date(timeIntervalSince1970: TimeInterval(bsd.pbi_start_tvsec)), rss: rss)
    }

    /// Executable path, argv and environment via KERN_PROCARGS2 (works for this user's processes).
    static func procArgs(_ pid: pid_t) -> (path: String, args: [String], env: [String: String])? {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 4 else { return nil }
        var buf = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buf, &size, nil, 0) == 0, size > 4 else { return nil }
        let argc = Int(buf.withUnsafeBytes { $0.load(as: Int32.self) })
        let strings = Array(buf[4..<size]).split(separator: 0).map { String(decoding: $0, as: UTF8.self) }
        guard let path = strings.first else { return nil }
        let args = Array(strings.dropFirst().prefix(argc))
        var env = [String: String]()
        for kv in strings.dropFirst(1 + argc) {
            if let eq = kv.firstIndex(of: "=") { env[String(kv[..<eq])] = String(kv[kv.index(after: eq)...]) }
        }
        return (path, args, env)
    }

    static func ancestorChain(of pid: pid_t) -> [pid_t] {
        var chain: [pid_t] = []
        var current = pid
        for _ in 0..<64 {
            var bsd = proc_bsdinfo()
            guard proc_pidinfo(current, PROC_PIDTBSDINFO, 0, &bsd, Int32(MemoryLayout<proc_bsdinfo>.size)) > 0 else { break }
            let parent = pid_t(bsd.pbi_ppid)
            if parent <= 1 { break }
            chain.append(parent)
            current = parent
        }
        return chain
    }

    // MARK: launcher detection

    static let shells: Set<String> = ["zsh", "bash", "fish", "sh", "dash", "nu", "-zsh", "-bash"]
    static let systemPrefixes = ["/System/", "/usr/libexec/", "/usr/sbin/"]

    /// Names an ancestor process if it is something people launch servers from.
    static func classify(_ p: ProcInfo) -> String? {
        let path = p.path, name = p.name.lowercased()
        let joined = p.args.joined(separator: " ")
        if name == "claude" || joined.contains("claude-code") || joined.contains("@anthropic-ai/claude") { return "Claude Code" }
        if name == "codex" || joined.contains("@openai/codex") { return "Codex" }
        if name == "gemini" || joined.contains("@google/gemini-cli") { return "Gemini CLI" }
        for (marker, label) in appMarkers where path.contains(marker) { return label }
        if isDocker(path: path) { return "Docker" }
        return nil
    }

    static let appMarkers: [(String, String)] = [
        ("Visual Studio Code.app", "VS Code"), ("Cursor.app", "Cursor"), ("Windsurf.app", "Windsurf"),
        ("Zed.app", "Zed"), ("Antigravity.app", "Antigravity"), ("Xcode.app/Contents/MacOS", "Xcode"),
        ("IntelliJ IDEA", "IntelliJ IDEA"), ("WebStorm.app", "WebStorm"), ("PyCharm", "PyCharm"),
        ("Android Studio.app", "Android Studio"),
        ("Terminal.app", "Terminal"), ("iTerm.app", "iTerm2"), ("Warp.app", "Warp"), ("Ghostty.app", "Ghostty"),
        ("kitty.app", "kitty"), ("Alacritty.app", "Alacritty"), ("WezTerm.app", "WezTerm"),
        ("MacMonitor Server.app", "MacMonitor Server"),
    ]

    static func launcherFromEnvironment(_ env: [String: String]) -> String? {
        if env["CLAUDECODE"] == "1" { return "Claude Code" }
        let bundle = env["__CFBundleIdentifier"] ?? ""
        switch env["TERM_PROGRAM"] ?? "" {
        case "vscode": return bundle.contains("todesktop") ? "Cursor" : bundle.contains("windsurf") ? "Windsurf" : "VS Code"
        case "Apple_Terminal": return "Terminal"
        case "iTerm.app": return "iTerm2"
        case "WarpTerminal": return "Warp"
        case "ghostty": return "Ghostty"
        case "zed": return "Zed"
        default: break
        }
        let bundles = ["com.microsoft.VSCode": "VS Code", "com.apple.Terminal": "Terminal", "com.googlecode.iterm2": "iTerm2",
                       "dev.warp.Warp-Stable": "Warp", "com.mitchellh.ghostty": "Ghostty", "com.apple.dt.Xcode": "Xcode",
                       "dev.zed.Zed": "Zed"]
        return bundles[bundle]
    }

    static func isDocker(path: String) -> Bool {
        path.contains("Docker.app") || (path as NSString).lastPathComponent.hasPrefix("com.docker") || path.hasSuffix("/vpnkit")
    }

    /// Host port -> container name, so Docker-published ports show which container they belong to.
    static func dockerPortNames() -> [Int: String] {
        let docker = ["/opt/homebrew/bin/docker", "/usr/local/bin/docker"].first { FileManager.default.isExecutableFile(atPath: $0) }
        guard let docker, let out = run(docker, ["ps", "--format", "{{.Names}}\t{{.Ports}}"], timeout: 2) else { return [:] }
        var map = [Int: String]()
        for line in out.split(separator: "\n") {
            let parts = line.split(separator: "\t", maxSplits: 1)
            guard parts.count == 2 else { continue }
            // e.g. "0.0.0.0:5432->5432/tcp, [::]:5432->5432/tcp"
            for mapping in parts[1].split(separator: ",") {
                guard let arrow = mapping.range(of: "->"), let colon = mapping[..<arrow.lowerBound].lastIndex(of: ":"),
                      let port = Int(mapping[mapping.index(after: colon)..<arrow.lowerBound]) else { continue }
                map[port] = String(parts[0])
            }
        }
        return map
    }

    // MARK: project + framework

    struct Project { let name: String; let path: String; let packageJSON: [String: Any]? }

    static let markers = ["package.json", "Cargo.toml", "go.mod", "pyproject.toml", "requirements.txt", "Gemfile",
                          "composer.json", "Package.swift", "pom.xml", "build.gradle", "build.gradle.kts", ".git"]

    /// Walks up from the working directory to the nearest folder that looks like a project root.
    static func projectInfo(cwd: String?) -> Project? {
        guard let cwd, cwd != "/" else { return nil }
        let home = NSHomeDirectory()
        var dir = URL(fileURLWithPath: cwd)
        let fm = FileManager.default
        for _ in 0..<12 {
            let path = dir.path
            if path == home || path == "/" { break }
            if markers.contains(where: { fm.fileExists(atPath: dir.appendingPathComponent($0).path) }) {
                var pkg: [String: Any]?
                if let data = fm.contents(atPath: dir.appendingPathComponent("package.json").path) {
                    pkg = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
                }
                let name = (pkg?["name"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? dir.lastPathComponent
                return Project(name: name, path: path, packageJSON: pkg)
            }
            dir.deleteLastPathComponent()
        }
        return nil
    }

    static func framework(args: [String], project: Project?) -> String? {
        let cmd = args.map { ($0 as NSString).lastPathComponent }.joined(separator: " ").lowercased()
        let byCommand: [(String, String)] = [
            ("macmonitor_server.py", "MacMonitor server"), ("next", "Next.js"), ("vite", "Vite"), ("nuxt", "Nuxt"),
            ("astro", "Astro"), ("remix", "Remix"), ("svelte-kit", "SvelteKit"), ("storybook", "Storybook"),
            ("webpack", "webpack"), ("expo", "Expo"), ("prisma studio", "Prisma Studio"), ("prisma", "Prisma"),
            ("jupyter", "Jupyter"), ("uvicorn", "Uvicorn"), ("gunicorn", "Gunicorn"), ("flask", "Flask"),
            ("manage.py runserver", "Django"), ("rails", "Rails"), ("http.server", "Python http.server"),
            ("http-server", "http-server"), ("postgres", "PostgreSQL"), ("redis-server", "Redis"),
            ("mysqld", "MySQL"), ("mongod", "MongoDB"), ("ollama", "Ollama"),
        ]
        for (needle, label) in byCommand where cmd.split(separator: " ").contains(where: { $0 == needle || $0.hasPrefix(needle + ".") }) || (needle.contains(" ") && cmd.contains(needle)) {
            return label == "Next.js" ? withMajor("Next.js", dep: "next", project) : label
        }
        // Fall back to the project's dependencies.
        let deps = ((project?.packageJSON?["dependencies"] as? [String: Any]) ?? [:])
            .merging((project?.packageJSON?["devDependencies"] as? [String: Any]) ?? [:]) { a, _ in a }
        for (dep, label) in [("next", "Next.js"), ("nuxt", "Nuxt"), ("astro", "Astro"), ("vite", "Vite"),
                             ("@remix-run/dev", "Remix"), ("express", "Express"), ("fastify", "Fastify")] where deps[dep] != nil {
            return dep == "next" ? withMajor("Next.js", dep: "next", project) : label
        }
        return nil
    }

    /// "Next.js 15" from a dependency spec like "^15.0.3".
    static func withMajor(_ label: String, dep: String, _ project: Project?) -> String {
        let pkg = project?.packageJSON
        let spec = ((pkg?["dependencies"] as? [String: Any])?[dep] ?? (pkg?["devDependencies"] as? [String: Any])?[dep]) as? String
        guard let major = spec?.drop(while: { !$0.isNumber }).prefix(while: { $0.isNumber }), !major.isEmpty else { return label }
        return "\(label) \(major)"
    }

    /// "node /x/node_modules/.bin/next dev" -> "next dev".
    static func shortCommand(_ args: [String], fallback: String) -> String {
        let interpreters: Set<String> = ["node", "python", "python3", "ruby", "bun", "deno", "java", "php"]
        var parts = args.map { $0.hasPrefix("/") ? ($0 as NSString).lastPathComponent : $0 }
        // Xcode's Python binary is named "Python"
        if let first = parts.first?.lowercased(), interpreters.contains(first) || first.hasPrefix("python3.") { parts[0] = first }
        if parts.count > 1, let first = parts.first, interpreters.contains(first) || first.hasPrefix("python3.") {
            // keep "python3 -m http.server" readable, drop the interpreter before a script path
            if !(parts[1].hasPrefix("-")) { parts.removeFirst() }
        }
        let text = parts.prefix(4).joined(separator: " ")
        return text.isEmpty ? fallback : (text.count > 60 ? String(text.prefix(59)) + "…" : text)
    }

    // MARK: helpers

    /// This Mac's LAN IPv4 address (for "open on your phone" URLs).
    static func lanAddress() -> String? {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return nil }
        defer { freeifaddrs(ifaddr) }
        for ptr in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let ifa = ptr.pointee
            guard let addr = ifa.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET),
                  (Int32(ifa.ifa_flags) & IFF_LOOPBACK) == 0, (Int32(ifa.ifa_flags) & IFF_UP) != 0,
                  String(cString: ifa.ifa_name).hasPrefix("en") else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(addr, socklen_t(addr.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
                return String(cString: host)
            }
        }
        return nil
    }

    static func run(_ path: String, _ args: [String], timeout: TimeInterval = 5) -> String? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return nil }
        let deadline = DispatchTime.now() + timeout
        DispatchQueue.global().asyncAfter(deadline: deadline) { if p.isRunning { p.terminate() } }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
    }
}
