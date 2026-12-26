import SwiftUI

// Port of the Android DashboardView: the whole dashboard is drawn on one Canvas, redrawn
// every frame, and the layout reflows for portrait / landscape.

// MARK: - Palette

struct RGB {
    var r, g, b: Double
    init(_ hex: UInt32) {
        r = Double((hex >> 16) & 0xFF) / 255; g = Double((hex >> 8) & 0xFF) / 255; b = Double(hex & 0xFF) / 255
    }
    init(r: Double, g: Double, b: Double) { self.r = r; self.g = g; self.b = b }
    func c(_ a: Double = 1) -> Color { Color(.sRGB, red: r, green: g, blue: b, opacity: a) }
    static func mix(_ x: RGB, _ y: RGB, _ t: Double) -> RGB {
        RGB(r: x.r + (y.r - x.r) * t, g: x.g + (y.g - x.g) * t, b: x.b + (y.b - x.b) * t)
    }
}

enum Pal {
    static let bg = RGB(0x04050A), panelTop = RGB(0x0F1424), panelBot = RGB(0x07090F)
    static let line = RGB(0x1C2232), track = RGB(0x161B29)
    static let textHi = RGB(0xEAF0FA), textLo = RGB(0x66708A)
    static let cyan = RGB(0x00E5FF), ice = RGB(0x6F8CFF), magenta = RGB(0xFF2E88)
    static let lime = RGB(0xB6FF3B), amber = RGB(0xFFB020), red = RGB(0xFF3B3B)
}

// MARK: - State

/// Plain reference type: updated by samples, read and animated by the Canvas each frame.
final class DashboardModel {
    static let histLen = 90
    static let tMin = 20.0, tMax = 110.0
    enum K { static let cpuT = 0, gpuT = 1, cpuU = 2, gpuU = 3, ram = 4, pwr = 5 }

    var m: Metrics?
    var online = false
    var target = [Double](repeating: 0, count: 6)
    var shown = [Double](repeating: 0, count: 6)
    var hist = Array(repeating: [Double](repeating: 0, count: histLen), count: 4)
    var histCount = 0
    var peakTemp = [0.0, 0.0]
    var coreTarget: [Double] = []
    var coreShown: [Double] = []
    var introStart: Date?
    private var lastTick: Date?
    var dots = Path()
    var dotsSize = CGSize.zero

    func update(_ x: Metrics) {
        if !online { introStart = Date() } // replay the entrance on every (re)connect
        m = x; online = true
        let ram = x.ramTotal > 0 ? x.ramUsed / x.ramTotal : 0
        target = [x.cpuTemp, x.gpuTemp, x.cpuTotal, x.gpuUsage, ram, x.sysPower]
        peakTemp[0] = max(peakTemp[0], x.cpuTemp)
        peakTemp[1] = max(peakTemp[1], x.gpuTemp)
        if coreTarget.count != x.cores.count {
            coreShown = [Double](repeating: 0, count: x.cores.count)
        }
        coreTarget = x.cores
        let sample = [x.cpuTotal, x.gpuUsage, ram, x.sysPower]
        for i in 0..<4 { hist[i].removeFirst(); hist[i].append(sample[i]) }
        histCount = min(histCount + 1, Self.histLen)
    }

    /// Eases shown values toward targets, frame-rate independent (same feel as 0.12/frame at 60 fps).
    func tick(_ now: Date) {
        let dt = min(0.1, now.timeIntervalSince(lastTick ?? now))
        lastTick = now
        let k = 1 - pow(1 - 0.12, dt * 60), kc = 1 - pow(1 - 0.15, dt * 60)
        for i in 0..<6 { shown[i] += (target[i] - shown[i]) * k }
        for i in coreShown.indices { coreShown[i] += (coreTarget[i] - coreShown[i]) * kc }
    }

    func histMax(_ i: Int) -> Double { hist[i].suffix(histCount).max() ?? 0 }
    func histAvg(_ i: Int) -> Double { histCount == 0 ? 0 : hist[i].suffix(histCount).reduce(0, +) / Double(histCount) }
    /// Sparkline headroom for load graphs: zooms in at idle (floor 25%) but never past 100%.
    func loadScale(_ i: Int) -> Double { min(1, max(0.25, histMax(i) * 1.25)) }
}

// MARK: - Screen

struct DashboardScreen: View {
    let link: MetricsLink
    @State private var model = DashboardModel()

    var body: some View {
        GeometryReader { geo in
            TimelineView(.animation) { timeline in
                Canvas { ctx, size in
                    model.tick(timeline.date)
                    var painter = Painter(ctx: ctx, size: size, insets: geo.safeAreaInsets, model: model, now: timeline.date)
                    painter.draw()
                }
            }
            .ignoresSafeArea()
        }
        .background(Pal.bg.c().ignoresSafeArea())
        .statusBarHidden(true)
        .persistentSystemOverlays(.hidden)
        .onAppear {
            UIApplication.shared.isIdleTimerDisabled = true // keep the screen on, like the Android app
            link.onSample = { model.update($0) }
            link.onOffline = { model.online = false }
        }
    }
}

// MARK: - Drawing

struct Painter {
    var ctx: GraphicsContext
    let size: CGSize
    let model: DashboardModel
    let now: Date
    let t: Double
    let u: CGFloat
    private(set) var header = CGRect.zero
    private(set) var gauges = [CGRect](repeating: .zero, count: 2)
    private(set) var cards = [CGRect](repeating: .zero, count: 4)

    private static let clock: DateFormatter = { let f = DateFormatter(); f.dateFormat = "HH:mm:ss"; return f }()

    init(ctx: GraphicsContext, size: CGSize, insets: EdgeInsets, model: DashboardModel, now: Date) {
        self.ctx = ctx; self.size = size; self.model = model; self.now = now
        t = now.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 100_000)
        // Lay out inside the safe area (notch / Dynamic Island / home indicator).
        let area = CGRect(x: insets.leading, y: insets.top,
                          width: size.width - insets.leading - insets.trailing,
                          height: size.height - insets.top - insets.bottom)
        u = min(area.width, area.height) / 100
        let pad = 4 * u, gap = 2.5 * u
        header = CGRect(x: area.minX + pad, y: area.minY + pad, width: area.width - 2 * pad, height: 9 * u)
        let top = header.maxY + gap
        let left = area.minX + pad, right = area.maxX - pad, bottom = area.maxY - pad
        if area.width > area.height { // landscape: gauges left, 2x2 cards right
            let split = area.minX + area.width * 0.46
            let gw = (split - left - gap) / 2
            gauges[0] = CGRect(x: left, y: top, width: gw, height: bottom - top)
            gauges[1] = CGRect(x: left + gw + gap, y: top, width: gw, height: bottom - top)
            grid(split + gap, top, right, bottom, gap)
        } else { // portrait: gauges on top, 2x2 cards below
            let gw = (right - left - gap) / 2
            let gh = min(gw * 1.12, (bottom - top) * 0.38) // just tall enough for a round gauge
            gauges[0] = CGRect(x: left, y: top, width: gw, height: gh)
            gauges[1] = CGRect(x: left + gw + gap, y: top, width: gw, height: gh)
            grid(left, top + gh + gap, right, bottom, gap)
        }
    }

    private mutating func grid(_ l: CGFloat, _ t: CGFloat, _ r: CGFloat, _ b: CGFloat, _ gap: CGFloat) {
        let cw = (r - l - gap) / 2, ch = (b - t - gap) / 2
        for i in 0..<4 {
            cards[i] = CGRect(x: l + CGFloat(i % 2) * (cw + gap), y: t + CGFloat(i / 2) * (ch + gap), width: cw, height: ch)
        }
    }

    mutating func draw() {
        typealias K = DashboardModel.K
        let model = self.model // local copy: the stage closures below get `self` inout
        backdrop()
        drawHeader()
        if let m = model.m {
            let s = model.shown
            stage(0) { $0.gauge($0.gauges[0], "CPU", s[K.cpuT], model.peakTemp[0], dir: 1) }
            stage(1) { $0.gauge($0.gauges[1], "GPU", s[K.gpuT], model.peakTemp[1], dir: -1) }
            stage(2) {
                $0.card($0.cards[0], "CPU LOAD", pct(s[K.cpuU]), "%",
                        "\(m.pLabel) \(pct(m.pUsage))% · E \(pct(m.eUsage))% · \(ghz(m.pFreq))",
                        frac: s[K.cpuU], hist: model.hist[0], scale: model.loadScale(0), col: Pal.cyan,
                        bars: model.coreShown, split: m.pCores)
            }
            stage(3) {
                $0.card($0.cards[1], "GPU LOAD", pct(s[K.gpuU]), "%", "\(ghz(m.gpuFreq)) · \(f1(m.gpuPower)) W",
                        frac: s[K.gpuU], hist: model.hist[1], scale: model.loadScale(1), col: Pal.magenta,
                        aside: "PEAK \(pct(model.histMax(1)))%")
            }
            stage(4) {
                $0.card($0.cards[2], "MEMORY", f1(m.ramUsed / 1_073_741_824), "GB",
                        "of \(String(format: "%.0f", m.ramTotal / 1_073_741_824)) GB · swap \(f1(m.swapUsed / 1_073_741_824))",
                        frac: s[K.ram], hist: model.hist[2], scale: 1, col: Pal.lime,
                        aside: "PRESSURE \(Int(m.pressure.rounded()))%", ring: m.pressure / 100)
            }
            let pMax = max(10, model.histMax(3))
            stage(5) {
                $0.card($0.cards[3], "POWER", f1(s[K.pwr]), "W",
                        "CPU \(f1(m.cpuPower)) · GPU \(f1(m.gpuPower)) · ANE \(f1(m.anePower))",
                        frac: s[K.pwr] / pMax, hist: model.hist[3], scale: pMax, col: Pal.amber,
                        aside: "PEAK \(f1(model.histMax(3))) · AVG \(f1(model.histAvg(3)))")
            }
        } else {
            waiting()
        }
        // vignette
        let c = CGPoint(x: size.width / 2, y: size.height / 2)
        ctx.fill(Path(CGRect(origin: .zero, size: size)), with: .radialGradient(
            Gradient(stops: [.init(color: .clear, location: 0), .init(color: .clear, location: 0.72),
                             .init(color: .black.opacity(0.56), location: 1)]),
            center: c, startRadius: 0, endRadius: hypot(c.x, c.y)))
    }

    /// Staggered entrance: each panel fades and slides up, one after another.
    private mutating func stage(_ i: Int, _ body: (inout Painter) -> Void) {
        let e = model.introStart.map { min(1, max(0, (now.timeIntervalSince($0) - Double(i) * 0.11) / 0.55)) } ?? 1
        if e <= 0 { return }
        let saved = ctx
        if e < 1 {
            let k = ease(e)
            ctx.opacity = k
            ctx.translateBy(x: 0, y: (1 - k) * 6 * u)
        }
        body(&self)
        ctx = saved
    }

    // MARK: backdrop

    private mutating func backdrop() {
        let w = size.width, h = size.height, big = max(w, h)
        ctx.fill(Path(CGRect(origin: .zero, size: size)), with: .color(Pal.bg.c()))
        blob(CGPoint(x: w * (0.25 + 0.18 * sin(t * 0.13)), y: h * (0.3 + 0.15 * cos(t * 0.10))), big * 0.6, Pal.cyan, 0x24)
        blob(CGPoint(x: w * (0.75 + 0.18 * cos(t * 0.09)), y: h * (0.72 + 0.15 * sin(t * 0.12))), big * 0.55, Pal.magenta, 0x1C)
        if model.dotsSize != size { // dot grid is static: build once per size
            var p = Path()
            let step = 5 * u, d = 0.32 * u
            var y = step / 2
            while y < h { var x = step / 2; while x < w { p.addEllipse(in: CGRect(x: x - d / 2, y: y - d / 2, width: d, height: d)); x += step }; y += step }
            model.dots = p; model.dotsSize = size
        }
        ctx.fill(model.dots, with: .color(.white.opacity(0x18 / 255)))
        let sy = (t * 0.07).truncatingRemainder(dividingBy: 1) * (h + 24 * u) - 12 * u
        ctx.fill(Path(CGRect(x: 0, y: sy - 12 * u, width: w, height: 24 * u)), with: .linearGradient(
            Gradient(colors: [.white.opacity(0), .white.opacity(0x0E / 255), .white.opacity(0)]),
            startPoint: CGPoint(x: 0, y: sy - 12 * u), endPoint: CGPoint(x: 0, y: sy + 12 * u)))
    }

    private func blob(_ c: CGPoint, _ r: CGFloat, _ col: RGB, _ alpha: Double) {
        ctx.fill(Path(ellipseIn: CGRect(x: c.x - r, y: c.y - r, width: 2 * r, height: 2 * r)), with: .radialGradient(
            Gradient(colors: [col.c(alpha / 255), col.c(0)]), center: c, startRadius: 0, endRadius: r))
    }

    // MARK: header

    private mutating func drawHeader() {
        let r = header
        text("MACBOOK AIR", r.minX, r.minY + 3 * u, 2.6 * u, mono: true, Pal.textLo.c(), tracking: 0.25)
        let chip = (model.m?.chip ?? "Apple Silicon").uppercased()
        let cw = text(chip, r.minX, r.maxY - 0.5 * u, 5.5 * u, Pal.textHi.c(), tracking: 0.04)
        glow(Pal.cyan, 1.5 * u) { $0.fill(Path(CGRect(x: r.minX + cw + 1.5 * u, y: r.maxY - 2.2 * u, width: 3.5 * u, height: u)), with: .color(Pal.cyan.c())) }

        text(Self.clock.string(from: now), r.maxX, r.maxY - 0.5 * u, 5.5 * u, Pal.textHi.c(), align: .trailing, tracking: 0.04)
        let online = model.online
        let col = online ? Pal.lime : Pal.red
        let sw = text(online ? "LIVE · WI-FI" : "OFFLINE", r.maxX, r.minY + 3 * u, 2.6 * u, mono: true, col.c(), align: .trailing, tracking: 0.25)
        let blink = Int(t / 0.6) % 2 == 0
        if online || blink {
            let dc = CGPoint(x: r.maxX - sw - 2.2 * u, y: r.minY + 2.1 * u)
            glow(col, 1.5 * u) { $0.fill(circle(dc, 0.9 * u), with: .color(col.c())) }
        }
        let by = r.maxY + 1.2 * u
        ctx.stroke(line(CGPoint(x: r.minX, y: by), CGPoint(x: r.maxX, y: by)), with: .color(Pal.line.c()), lineWidth: 0.5)
    }

    // MARK: panel

    /// Chamfered HUD panel: cut top-right corner, accent edge, corner brackets.
    private func panel(_ r: CGRect, _ accent: RGB) {
        let cut = 3.5 * u
        var p = Path()
        p.move(to: CGPoint(x: r.minX, y: r.minY)); p.addLine(to: CGPoint(x: r.maxX - cut, y: r.minY))
        p.addLine(to: CGPoint(x: r.maxX, y: r.minY + cut)); p.addLine(to: CGPoint(x: r.maxX, y: r.maxY))
        p.addLine(to: CGPoint(x: r.minX, y: r.maxY)); p.closeSubpath()
        ctx.fill(p, with: .linearGradient(Gradient(colors: [Pal.panelTop.c(), Pal.panelBot.c()]),
                                          startPoint: CGPoint(x: 0, y: r.minY), endPoint: CGPoint(x: 0, y: r.maxY)))
        ctx.stroke(p, with: .color(Pal.line.c()), lineWidth: max(0.5, 0.25 * u))
        ctx.stroke(line(CGPoint(x: r.maxX - cut, y: r.minY), CGPoint(x: r.maxX, y: r.minY + cut)), with: .color(accent.c()), lineWidth: 0.45 * u)
        glow(accent, 1.2 * u) { $0.fill(Path(CGRect(x: r.minX, y: r.minY, width: 7 * u, height: 0.5 * u)), with: .color(accent.c())) }
        let b = 2.2 * u
        var br = Path()
        br.move(to: CGPoint(x: r.minX, y: r.maxY - b)); br.addLine(to: CGPoint(x: r.minX, y: r.maxY)); br.addLine(to: CGPoint(x: r.minX + b, y: r.maxY))
        br.move(to: CGPoint(x: r.maxX - b, y: r.maxY)); br.addLine(to: CGPoint(x: r.maxX, y: r.maxY)); br.addLine(to: CGPoint(x: r.maxX, y: r.maxY - b))
        ctx.stroke(br, with: .color(accent.c(0x90 / 255)), lineWidth: 0.4 * u)
    }

    // MARK: gauge

    private func gauge(_ r: CGRect, _ label: String, _ temp: Double, _ peak: Double, dir: Double) {
        let col = tempColor(temp)
        panel(r, col)
        let inset = 3 * u
        let side = min(r.width, r.height - 10 * u) - 2 * inset
        let c = CGPoint(x: r.midX, y: r.midY + 2 * u)
        let rad = side / 2 / 1.26
        let stroke = rad * 0.12
        let frac = norm(temp)

        // core glow
        ctx.fill(circle(c, rad * 1.05), with: .radialGradient(
            Gradient(stops: [.init(color: col.c(0x3A / 255), location: 0), .init(color: col.c(0x10 / 255), location: 0.6), .init(color: col.c(0), location: 1)]),
            center: c, startRadius: 0, endRadius: rad * 1.05))

        // rotating radar ring
        let ro = rad + stroke * 2.3
        var rg = ctx
        rg.translateBy(x: c.x, y: c.y)
        rg.rotate(by: .degrees(t * 14 * dir))
        var ticks = Path()
        for k in 0..<72 {
            let a = Double(k) * 5 * .pi / 180
            let len = k % 6 == 0 ? 1.2 * u : 0.5 * u
            ticks.move(to: CGPoint(x: ro * cos(a), y: ro * sin(a)))
            ticks.addLine(to: CGPoint(x: (ro + len) * cos(a), y: (ro + len) * sin(a)))
        }
        rg.stroke(ticks, with: .color(Pal.textHi.c(0x26 / 255)), lineWidth: 0.22 * u)
        rg.stroke(circle(.zero, ro), with: .conicGradient(
            Gradient(stops: [.init(color: .clear, location: 0), .init(color: .clear, location: 0.8), .init(color: col.c(0xD0 / 255), location: 1)]),
            center: .zero), lineWidth: 0.6 * u)

        // temperature scale
        for tt in stride(from: Int(DashboardModel.tMin), through: Int(DashboardModel.tMax), by: 5) {
            let f = norm(Double(tt))
            let a = (135 + 270 * f) * .pi / 180
            let major = tt % 20 == 0
            let r1 = rad + stroke * 0.9, r2 = r1 + (major ? stroke * 0.9 : stroke * 0.45)
            ctx.stroke(line(CGPoint(x: c.x + r1 * cos(a), y: c.y + r1 * sin(a)), CGPoint(x: c.x + r2 * cos(a), y: c.y + r2 * sin(a))),
                       with: .color(f <= frac ? tempColor(Double(tt)).c() : Pal.line.c()), lineWidth: major ? 0.45 * u : 0.25 * u)
        }

        // segmented (LED) track + value arc
        let seg = (270.0 / 54) * .pi / 180 * rad
        let dash = StrokeStyle(lineWidth: stroke, lineCap: .butt, dash: [seg * 0.78, seg * 0.22])
        ctx.stroke(arc(c, rad, 135, 270), with: .color(Pal.track.c()), style: dash)
        if frac > 0.002 {
            let hot = temp > 75 ? 0.7 * (0.5 + 0.5 * sin(t * 6)) : 0 // heartbeat when hot
            var g = ctx
            g.addFilter(.shadow(color: col.c(0xB0 / 255), radius: stroke * (0.8 + hot)))
            g.stroke(arc(c, rad, 135, 270 * frac), with: .conicGradient(
                Gradient(stops: [.init(color: Pal.cyan.c(), location: 0), .init(color: Pal.cyan.c(), location: 0.25),
                                 .init(color: Pal.lime.c(), location: 0.45), .init(color: Pal.amber.c(), location: 0.6),
                                 .init(color: Pal.red.c(), location: 0.75), .init(color: Pal.red.c(), location: 1)]),
                center: c, angle: .degrees(135)), style: dash)
        }

        // inner precision arc
        let ri = rad - stroke * 1.1
        ctx.stroke(arc(c, ri, 135, 270), with: .color(Pal.textHi.c(0x1E / 255)), lineWidth: 0.25 * u)
        if frac > 0.002 { ctx.stroke(arc(c, ri, 135, 270 * frac), with: .color(Pal.textHi.c(0xA0 / 255)), lineWidth: 0.25 * u) }

        // peak marker (session max) on the inner arc
        let pa = (135 + 270 * norm(peak)) * .pi / 180
        let pc = cos(pa), ps = sin(pa)
        var tri = Path()
        tri.move(to: CGPoint(x: c.x + (ri - 0.3 * u) * pc, y: c.y + (ri - 0.3 * u) * ps))
        tri.addLine(to: CGPoint(x: c.x + (ri - 1.9 * u) * pc - 0.9 * u * ps, y: c.y + (ri - 1.9 * u) * ps + 0.9 * u * pc))
        tri.addLine(to: CGPoint(x: c.x + (ri - 1.9 * u) * pc + 0.9 * u * ps, y: c.y + (ri - 1.9 * u) * ps - 0.9 * u * pc))
        tri.closeSubpath()
        ctx.fill(tri, with: .color(tempColor(peak).c()))

        // tip
        let ta = (135 + 270 * frac) * .pi / 180
        glow(col, 1.6 * u) { $0.fill(circle(CGPoint(x: c.x + rad * cos(ta), y: c.y + rad * sin(ta)), stroke * 0.34), with: .color(Pal.textHi.c())) }

        // readout
        var tg = ctx
        tg.addFilter(.shadow(color: col.c(0x66 / 255), radius: 2 * u))
        let num = Text("\(Int(temp.rounded()))").font(.system(size: rad * 0.6, weight: .bold).width(.condensed))
            .foregroundStyle(LinearGradient(stops: [.init(color: Pal.textHi.c(), location: 0), .init(color: Pal.textHi.c(), location: 0.45),
                                                    .init(color: col.c(), location: 1)], startPoint: .top, endPoint: .bottom))
        tg.draw(num, at: CGPoint(x: c.x, y: c.y + rad * 0.18 - rad * 0.6 * 0.36), anchor: .center)
        text("°C", c.x, c.y + rad * 0.42, rad * 0.13, mono: true, col.c(), align: .center, tracking: 0.3)
        text("PEAK \(Int(peak.rounded()))°", c.x, c.y + rad * 0.64, rad * 0.095, mono: true, Pal.textLo.c(), align: .center, tracking: 0.15)
        text("\(label) TEMP", c.x, c.y + rad + stroke * 0.6, 2.8 * u, mono: true, Pal.textHi.c(), align: .center, tracking: 0.3)

        // top row: label + status pill
        let ty = r.minY + inset + 1.5 * u
        text(label, r.minX + inset, ty, 2.2 * u, mono: true, Pal.textLo.c(), tracking: 0.3)
        let wx = r.maxX - inset - 3 * u
        let ww = text(tempWord(temp), wx, ty, 2.2 * u, mono: true, col.c(), align: .trailing, tracking: 0.3)
        ctx.stroke(Path(CGRect(x: wx - ww - 1.2 * u, y: ty - 2.2 * u - 0.4 * u, width: ww + 1.8 * u, height: 2.2 * u + 1.2 * u)),
                   with: .color(col.c(0x80 / 255)), lineWidth: 0.25 * u)
    }

    // MARK: card

    private func card(_ r: CGRect, _ title: String, _ value: String, _ unit: String, _ sub: String,
                      frac: Double, hist: [Double], scale: Double, col: RGB,
                      aside: String? = nil, ring: Double = -1, bars: [Double]? = nil, split: Int = 0) {
        panel(r, col)
        let ip = 3 * u
        let l = r.minX + ip, rr = r.maxX - ip, w = rr - l
        let hgt = r.height

        // graph region: dashed grid + smooth sparkline + pulsing head
        let gTop = r.minY + hgt * 0.56, gBot = r.maxY - ip - 2.4 * u
        var grid = Path()
        for q in 1...3 { let gy = gBot - (gBot - gTop) * CGFloat(q) / 4; grid.move(to: CGPoint(x: l, y: gy)); grid.addLine(to: CGPoint(x: rr, y: gy)) }
        ctx.stroke(grid, with: .color(.white.opacity(0x14 / 255)), style: StrokeStyle(lineWidth: 0.5, dash: [0.6 * u, 0.8 * u]))
        let n = model.histCount
        if n > 1 {
            let start = DashboardModel.histLen - n
            let step = w / CGFloat(DashboardModel.histLen - 1)
            var path = Path()
            var prev = CGPoint.zero
            for i in 0..<n {
                let pt = CGPoint(x: l + CGFloat(start + i) * step,
                                 y: gBot - (gBot - gTop) * CGFloat(min(1, max(0, hist[start + i] / scale))))
                if i == 0 { path.move(to: pt) } else { path.addQuadCurve(to: CGPoint(x: (prev.x + pt.x) / 2, y: (prev.y + pt.y) / 2), control: prev) }
                prev = pt
            }
            path.addLine(to: prev)
            var area = path
            area.addLine(to: CGPoint(x: prev.x, y: gBot)); area.addLine(to: CGPoint(x: l + CGFloat(start) * step, y: gBot)); area.closeSubpath()
            ctx.fill(area, with: .linearGradient(Gradient(colors: [col.c(0x60 / 255), col.c(0)]),
                                                 startPoint: CGPoint(x: 0, y: gTop), endPoint: CGPoint(x: 0, y: gBot)))
            glow(col, 1.3 * u) { $0.stroke(path, with: .color(col.c()), style: StrokeStyle(lineWidth: 0.38 * u, lineJoin: .round)) }
            let pulse = t.truncatingRemainder(dividingBy: 1.2) / 1.2
            ctx.stroke(circle(prev, 0.8 * u + 2.6 * u * pulse), with: .color(col.c((1 - pulse) * 0.75)), lineWidth: 0.3 * u)
            glow(col, 1.4 * u) { $0.fill(circle(prev, 0.7 * u), with: .color(Pal.textHi.c())) }
        }

        // LED bar
        let segs = 32, sg = 0.35 * u
        let sw = (w - sg * CGFloat(segs - 1)) / CGFloat(segs)
        let lit = min(1, max(0, frac)) * Double(segs), full = Int(lit)
        let by = r.maxY - ip
        var on = Path(), off = Path()
        for k in 0..<segs {
            let rect = CGRect(x: l + CGFloat(k) * (sw + sg), y: by, width: sw, height: 0.9 * u)
            if k < full { on.addRect(rect) } else if k > full { off.addRect(rect) }
            else { ctx.fill(Path(rect), with: .color(col.c(lit - Double(full)))); if lit - Double(full) < 1 { off.addRect(rect) } }
        }
        ctx.fill(off, with: .color(Pal.track.c()))
        ctx.fill(on, with: .color(col.c()))

        // title row
        let tsz = min(2.4 * u, hgt * 0.075)
        let ty = r.minY + ip + tsz
        ctx.fill(Path(CGRect(x: l, y: ty - tsz * 0.72, width: tsz * 0.5, height: tsz * 0.5)), with: .color(col.c()))
        let titleW = text(title, l + tsz * 0.9, ty, tsz, mono: true, Pal.textLo.c(), tracking: 0.25)
        if let aside {
            let titleEnd = l + tsz * 0.9 + titleW + 2 * u
            var asz = tsz * 0.85
            let room = rr - 2.5 * u - titleEnd - (ring >= 0 ? tsz * 1.1 + 1.2 * u : 0)
            let need = measure(aside, asz, mono: true, tracking: 0.1)
            if need > room { asz *= room / need } // shrink rather than collide with the title
            let aw = text(aside, rr - 2.5 * u, ty, asz, mono: true, Pal.textHi.c(0xB0 / 255), align: .trailing, tracking: 0.1)
            if ring >= 0 {
                let rc = tsz * 0.55
                let rcp = CGPoint(x: rr - 2.5 * u - aw - rc - 1.2 * u, y: ty - tsz * 0.35)
                ctx.stroke(circle(rcp, rc), with: .color(Pal.track.c()), lineWidth: 0.4 * u)
                ctx.stroke(arc(rcp, rc, -90, 360 * min(1, max(0, ring))), with: .color(col.c()), lineWidth: 0.4 * u)
            }
        }

        // value (fitted so it never collides with the core bars)
        let vs0 = min(hgt * 0.26, w * 0.38)
        let vw0 = measure(value, vs0) + 0.8 * u + measure(unit, vs0 * 0.38)
        let maxW = bars != nil ? w * 0.64 : w
        let vs = vw0 > maxW ? vs0 * maxW / vw0 : vs0
        let vy = r.minY + ip + 2.6 * u + vs0 * 0.9
        let vw = text(value, l, vy, vs, Pal.textHi.c())
        text(unit, l + vw + 0.8 * u, vy, vs * 0.38, col.c())

        // per-core equalizer
        if let bars, !bars.isEmpty {
            let ax = rr - w * 0.32, aTop = ty + 1.6 * u, aBot = vy
            let bw = (rr - ax) / CGFloat(bars.count)
            var trackP = Path(), sP = Path(), eP = Path()
            for (k, v) in bars.enumerated() {
                let x = ax + CGFloat(k) * bw
                trackP.addRect(CGRect(x: x + 0.15 * bw, y: aTop, width: 0.7 * bw, height: aBot - aTop))
                let hgtB = (aBot - aTop) * CGFloat(min(1, max(0, v)))
                let rect = CGRect(x: x + 0.15 * bw, y: aBot - hgtB, width: 0.7 * bw, height: hgtB)
                if k < split { sP.addRect(rect) } else { eP.addRect(rect) }
            }
            ctx.fill(trackP, with: .color(Pal.track.c()))
            ctx.fill(sP, with: .color(col.c()))
            ctx.fill(eP, with: .color(Pal.ice.c()))
        }

        // sub line
        let ssz = min(2.1 * u, hgt * 0.065)
        var s = sub
        while s.count > 4 && measure(s, ssz, mono: true, tracking: 0.05) > w { s = String(s.dropLast(2)) + "…" }
        text(s, l, vy + ssz * 1.7, ssz, mono: true, Pal.textLo.c(), tracking: 0.05)
    }

    // MARK: waiting

    private func waiting() {
        let c = CGPoint(x: size.width / 2, y: size.height / 2 - 4 * u)
        let R = min(size.width, size.height) * 0.2
        let rings: [(CGFloat, Double, Double, CGFloat, RGB, Bool)] = [
            (1, 70, 100, 0.6, Pal.cyan, true), (0.8, -45, 220, 1, Pal.magenta, true), (0.6, 30, 300, 0.3, Pal.textLo, false)]
        for (k, speed, sweep, sw, col, lit) in rings {
            let path = arc(c, R * k, t * speed, sweep)
            if lit { glow(col, 1.5 * u) { $0.stroke(path, with: .color(col.c()), lineWidth: sw * u) } }
            else { ctx.stroke(path, with: .color(col.c()), lineWidth: sw * u) }
        }
        text("BONJOUR", c.x, c.y + 0.8 * u, 2.2 * u, mono: true, Pal.textLo.c(), align: .center, tracking: 0.3)
        text("AWAITING TELEMETRY", c.x, c.y + R + 8 * u, 5 * u, Pal.textHi.c(), align: .center, tracking: 0.08)
        text("Same Wi-Fi as the Mac · run macmonitor_server.py", c.x, c.y + R + 13 * u, 2.3 * u, mono: true, Pal.textLo.c(), align: .center, tracking: 0.05)
    }

    // MARK: helpers

    /// Draws text with its baseline at `baseline` (like Android's drawText). Returns its width.
    @discardableResult
    private func text(_ s: String, _ x: CGFloat, _ baseline: CGFloat, _ size: CGFloat, mono: Bool = false,
                      _ color: Color, align: HorizontalAlignment = .leading, tracking: CGFloat = 0) -> CGFloat {
        let resolved = ctx.resolve(styled(s, size, mono: mono, tracking: tracking).foregroundStyle(color))
        let w = resolved.measure(in: CGSize(width: 10_000, height: 10_000)).width
        let anchor: UnitPoint = align == .leading ? .leading : align == .center ? .center : .trailing
        ctx.draw(resolved, at: CGPoint(x: x, y: baseline - size * 0.36), anchor: anchor)
        return w
    }

    private func measure(_ s: String, _ size: CGFloat, mono: Bool = false, tracking: CGFloat = 0) -> CGFloat {
        ctx.resolve(styled(s, size, mono: mono, tracking: tracking)).measure(in: CGSize(width: 10_000, height: 10_000)).width
    }

    private func styled(_ s: String, _ size: CGFloat, mono: Bool, tracking: CGFloat) -> Text {
        Text(s).font(mono ? .system(size: size, weight: .bold, design: .monospaced) : .system(size: size, weight: .bold).width(.condensed))
            .tracking(tracking * size)
    }

    private func glow(_ col: RGB, _ radius: CGFloat, _ body: (inout GraphicsContext) -> Void) {
        var g = ctx
        g.addFilter(.shadow(color: col.c(0.65), radius: radius))
        body(&g)
    }

    /// Arc in screen angles (0° = right, clockwise), like Android's drawArc.
    private func arc(_ c: CGPoint, _ r: CGFloat, _ startDeg: Double, _ sweepDeg: Double) -> Path {
        var p = Path()
        let steps = max(8, Int(abs(sweepDeg) / 1.5))
        for i in 0...steps {
            let a = (startDeg + sweepDeg * Double(i) / Double(steps)) * .pi / 180
            let pt = CGPoint(x: c.x + r * cos(a), y: c.y + r * sin(a))
            if i == 0 { p.move(to: pt) } else { p.addLine(to: pt) }
        }
        return p
    }

    private func circle(_ c: CGPoint, _ r: CGFloat) -> Path { Path(ellipseIn: CGRect(x: c.x - r, y: c.y - r, width: 2 * r, height: 2 * r)) }
    private func line(_ a: CGPoint, _ b: CGPoint) -> Path { var p = Path(); p.move(to: a); p.addLine(to: b); return p }
    private func norm(_ temp: Double) -> Double { min(1, max(0, (temp - DashboardModel.tMin) / (DashboardModel.tMax - DashboardModel.tMin))) }
    private func ease(_ x: Double) -> Double { 1 - pow(1 - x, 3) }

    private func tempColor(_ t: Double) -> RGB {
        switch t {
        case ..<50: return Pal.cyan
        case ..<65: return RGB.mix(Pal.cyan, Pal.lime, (t - 50) / 15)
        case ..<80: return RGB.mix(Pal.lime, Pal.amber, (t - 65) / 15)
        case ..<95: return RGB.mix(Pal.amber, Pal.red, (t - 80) / 15)
        default: return Pal.red
        }
    }
    private func tempWord(_ t: Double) -> String { t < 50 ? "COOL" : t < 70 ? "WARM" : t < 85 ? "HOT" : "CRITICAL" }
}

private func pct(_ f: Double) -> String { "\(Int((f * 100).rounded()))" }
private func f1(_ v: Double) -> String { String(format: "%.1f", v) }
private func ghz(_ mhz: Int) -> String { mhz >= 1000 ? String(format: "%.2f GHz", Double(mhz) / 1000) : "\(mhz) MHz" }
