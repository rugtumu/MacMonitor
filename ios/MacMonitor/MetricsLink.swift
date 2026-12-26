import Foundation
import Network

/// One sample from the Mac server (same JSON the Android app reads).
struct Metrics {
    var chip = "Apple Silicon"
    var cpuTemp = 0.0, gpuTemp = 0.0
    var cpuTotal = 0.0, pUsage = 0.0, eUsage = 0.0
    var pFreq = 0, gpuFreq = 0, pCores = 0
    var pLabel = "P"
    var gpuUsage = 0.0
    var ramUsed = 0.0, ramTotal = 0.0, swapUsed = 0.0
    var cpuPower = 0.0, gpuPower = 0.0, anePower = 0.0, sysPower = 0.0
    /// Per-core load, performance (Super) cores first, then efficiency cores.
    var cores: [Double] = []
    /// macOS memory pressure, 0...100.
    var pressure = 0.0

    static func parse(_ data: Data) -> Metrics? {
        guard let o = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        func d(_ v: Any?) -> Double { (v as? NSNumber)?.doubleValue ?? 0 }
        func pair(_ k: String) -> (Int, Double) {
            let a = o[k] as? [Any] ?? []
            return (a.count > 0 ? Int(d(a[0])) : 0, a.count > 1 ? d(a[1]) : 0)
        }
        let temp = o["temp"] as? [String: Any] ?? [:]
        let mem = o["memory"] as? [String: Any] ?? [:]
        let cpu = o["cpu"] as? [String: Any] ?? [:]
        let p = pair("pcpu_usage"), e = pair("ecpu_usage"), g = pair("gpu_usage")
        var m = Metrics()
        m.chip = o["chip"] as? String ?? "Apple Silicon"
        m.cpuTemp = d(temp["cpu_temp_avg"]); m.gpuTemp = d(temp["gpu_temp_avg"])
        m.cpuTotal = d(cpu["total"]); m.pUsage = p.1; m.eUsage = e.1
        m.pFreq = p.0; m.gpuFreq = g.0; m.gpuUsage = g.1
        m.pCores = Int(d(cpu["p_cores"])); m.pLabel = cpu["p_label"] as? String ?? "P"
        m.ramUsed = d(mem["ram_usage"]); m.ramTotal = d(mem["ram_total"]); m.swapUsed = d(mem["swap_usage"])
        m.cpuPower = d(o["cpu_power"]); m.gpuPower = d(o["gpu_power"]); m.anePower = d(o["ane_power"])
        m.sysPower = o["sys_power"] != nil ? d(o["sys_power"]) : d(o["all_power"])
        for key in ["pcpu_cores", "ecpu_cores"] {
            for core in o[key] as? [[String: Any]] ?? [] { m.cores.append(d(core["scaled_ratio"])) }
        }
        m.pressure = d(mem["pressure_percent"])
        return m
    }
}

/// Finds the Mac over Bonjour (_macmonitor._tcp, advertised by the server) and streams its
/// newline-delimited JSON samples. Reconnects forever. iPhones have no adb, so this is Wi-Fi only.
@MainActor
final class MetricsLink {
    var onSample: ((Metrics) -> Void)?
    var onOffline: (() -> Void)?

    private var browser: NWBrowser?
    private var connection: NWConnection?
    private var endpoints: [NWEndpoint] = []
    private var buffer = Data()
    private var lastData = Date.distantPast
    private var watchdog: Timer?
    private let queue = DispatchQueue(label: "metrics")

    func start() {
        guard browser == nil else { return }
        let b = NWBrowser(for: .bonjour(type: "_macmonitor._tcp", domain: nil), using: .tcp)
        b.browseResultsChangedHandler = { [weak self] results, _ in
            Task { @MainActor in
                self?.endpoints = results.map(\.endpoint)
                self?.connect()
            }
        }
        b.start(queue: queue)
        browser = b
        // The server sends every second; 5 s of silence means the link is dead.
        watchdog = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, let c = self.connection, Date().timeIntervalSince(self.lastData) > 5 else { return }
                c.cancel()
            }
        }
    }

    func stop() {
        browser?.cancel(); browser = nil
        connection?.cancel(); connection = nil
        watchdog?.invalidate(); watchdog = nil
        onOffline?()
    }

    private func connect() {
        guard connection == nil, browser != nil, let endpoint = endpoints.first else { return }
        let c = NWConnection(to: endpoint, using: .tcp)
        c.stateUpdateHandler = { [weak self] state in
            Task { @MainActor in
                switch state {
                case .failed, .cancelled: self?.drop(c)
                case .waiting: c.cancel() // e.g. server not running yet: retry instead of hanging
                default: break
                }
            }
        }
        connection = c
        buffer = Data()
        lastData = Date() // grace period for the first sample
        c.start(queue: queue)
        receive(on: c)
    }

    private func receive(on c: NWConnection) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, done, error in
            Task { @MainActor in
                guard let self, c === self.connection else { return }
                if let data, !data.isEmpty { self.consume(data) }
                if done || error != nil { c.cancel(); return }
                self.receive(on: c)
            }
        }
    }

    private func consume(_ data: Data) {
        buffer.append(data)
        while let nl = buffer.firstIndex(of: 0x0A) {
            let line = buffer.subdata(in: buffer.startIndex..<nl)
            buffer.removeSubrange(buffer.startIndex...nl)
            if let m = Metrics.parse(line) {
                lastData = Date()
                onSample?(m)
            }
        }
    }

    private func drop(_ c: NWConnection) {
        guard c === connection else { return }
        connection = nil
        onOffline?()
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in self?.connect() }
    }
}
