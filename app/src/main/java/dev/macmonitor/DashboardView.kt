package dev.macmonitor

import android.animation.ArgbEvaluator
import android.content.Context
import android.graphics.*
import android.os.SystemClock
import android.view.View
import java.text.SimpleDateFormat
import java.util.*
import kotlin.math.*

/**
 * Whole dashboard drawn on one Canvas so the layout can reflow freely for portrait/landscape.
 * Redraws every frame: the backdrop, radar rings and pulses are always moving.
 */
class DashboardView(ctx: Context) : View(ctx) {
    // ---- palette ----
    private val bg = 0xFF04050A.toInt()
    private val panelTop = 0xFF0F1424.toInt()
    private val panelBot = 0xFF07090F.toInt()
    private val line = 0xFF1C2232.toInt()
    private val track = 0xFF161B29.toInt()
    private val textHi = 0xFFEAF0FA.toInt()
    private val textLo = 0xFF66708A.toInt()
    private val cyan = 0xFF00E5FF.toInt()
    private val ice = 0xFF6F8CFF.toInt()
    private val magenta = 0xFFFF2E88.toInt()
    private val lime = 0xFFB6FF3B.toInt()
    private val amber = 0xFFFFB020.toInt()
    private val red = 0xFFFF3B3B.toInt()

    private val numFace = Typeface.create("sans-serif-condensed", Typeface.BOLD)
    private val labelFace = Typeface.create(Typeface.MONOSPACE, Typeface.BOLD)
    private val p = Paint(Paint.ANTI_ALIAS_FLAG)
    private val tp = Paint(Paint.ANTI_ALIAS_FLAG)
    private val bp = Paint(Paint.ANTI_ALIAS_FLAG)
    private val path = Path()
    private val path2 = Path()
    private val mx = Matrix()
    private val oval = RectF()
    private val argb = ArgbEvaluator()
    private val clock = SimpleDateFormat("HH:mm:ss", Locale.getDefault())

    // ---- state ----
    private var m: Metrics? = null
    private var online = false
    private var link = ""
    private val target = FloatArray(N)
    private val shown = FloatArray(N)
    private val hist = Array(4) { FloatArray(HIST) }
    private var histCount = 0
    private val peakTemp = FloatArray(2)
    private var coreTarget = FloatArray(0)
    private var coreShown = FloatArray(0)
    private var introStart = -1L

    // ---- layout + cached shaders ----
    private var u = 1f
    private val header = RectF()
    private val gauges = arrayOf(RectF(), RectF())
    private val cards = Array(4) { RectF() }
    private val gaugeFill = arrayOfNulls<Shader>(2)
    private val cardFill = arrayOfNulls<Shader>(4)
    private var dots = FloatArray(0)
    private var blobA: Shader? = null
    private var blobB: Shader? = null
    private var scan: Shader? = null
    private var vignette: Shader? = null

    init { setLayerType(LAYER_TYPE_HARDWARE, null) }

    fun update(metrics: Metrics, link: String) {
        val now = SystemClock.uptimeMillis()
        if (!online) introStart = now // replay the entrance on every (re)connect
        m = metrics; online = true; this.link = link
        target[CPU_T] = metrics.cpuTemp; target[GPU_T] = metrics.gpuTemp
        target[CPU_U] = metrics.cpuTotal; target[GPU_U] = metrics.gpuUsage
        target[RAM] = if (metrics.ramTotal > 0) metrics.ramUsed.toFloat() / metrics.ramTotal else 0f
        target[PWR] = metrics.sysPower
        peakTemp[0] = max(peakTemp[0], metrics.cpuTemp)
        peakTemp[1] = max(peakTemp[1], metrics.gpuTemp)
        if (coreTarget.size != metrics.cores.size) {
            coreTarget = FloatArray(metrics.cores.size); coreShown = FloatArray(metrics.cores.size)
        }
        metrics.cores.copyInto(coreTarget)
        val sample = floatArrayOf(metrics.cpuTotal, metrics.gpuUsage, target[RAM], metrics.sysPower)
        for (i in 0 until 4) {
            System.arraycopy(hist[i], 1, hist[i], 0, HIST - 1)
            hist[i][HIST - 1] = sample[i]
        }
        histCount = min(histCount + 1, HIST)
    }

    fun setOffline() { online = false }

    override fun onSizeChanged(w: Int, h: Int, ow: Int, oh: Int) {
        u = min(w, h) / 100f
        val pad = 4 * u; val gap = 2.5f * u
        header.set(pad, pad, w - pad, pad + 9 * u)
        val top = header.bottom + gap
        if (w > h) { // landscape: gauges left, 2x2 cards right
            val split = w * 0.46f
            val gw = (split - pad - gap) / 2
            gauges[0].set(pad, top, pad + gw, h - pad)
            gauges[1].set(pad + gw + gap, top, split, h - pad)
            grid(split + gap, top, w - pad, h - pad, gap)
        } else { // portrait: gauges on top, 2x2 cards below
            val gw = (w - 2 * pad - gap) / 2
            val gh = min(gw * 1.12f, (h - top - pad) * 0.38f) // just tall enough for a round gauge
            gauges[0].set(pad, top, pad + gw, top + gh)
            gauges[1].set(pad + gw + gap, top, w - pad, top + gh)
            grid(pad, top + gh + gap, w - pad, h - pad, gap)
        }
        for (i in 0 until 2) gaugeFill[i] = panelShader(gauges[i])
        for (i in 0 until 4) cardFill[i] = panelShader(cards[i])

        val step = 5 * u
        val pts = ArrayList<Float>()
        var y = step / 2; while (y < h) { var x = step / 2; while (x < w) { pts += x; pts += y; x += step }; y += step }
        dots = pts.toFloatArray()
        val big = max(w, h).toFloat()
        blobA = RadialGradient(0f, 0f, big * 0.6f, withAlpha(cyan, 0x24), 0, Shader.TileMode.CLAMP)
        blobB = RadialGradient(0f, 0f, big * 0.55f, withAlpha(magenta, 0x1C), 0, Shader.TileMode.CLAMP)
        scan = LinearGradient(0f, -12 * u, 0f, 12 * u, intArrayOf(0, 0x0EFFFFFF, 0), null, Shader.TileMode.CLAMP)
        vignette = RadialGradient(w / 2f, h / 2f, hypot(w / 2f, h / 2f),
            intArrayOf(0, 0, 0x90000000.toInt()), floatArrayOf(0f, 0.72f, 1f), Shader.TileMode.CLAMP)
    }

    private fun grid(l: Float, t: Float, r: Float, b: Float, gap: Float) {
        val cw = (r - l - gap) / 2; val ch = (b - t - gap) / 2
        for (i in 0 until 4) {
            val x = l + (i % 2) * (cw + gap); val y = t + (i / 2) * (ch + gap)
            cards[i].set(x, y, x + cw, y + ch)
        }
    }

    private fun panelShader(r: RectF) =
        LinearGradient(0f, r.top, 0f, r.bottom, panelTop, panelBot, Shader.TileMode.CLAMP)

    override fun onDraw(c: Canvas) {
        val now = SystemClock.uptimeMillis()
        val t = now / 1000f
        for (i in 0 until N) shown[i] += (target[i] - shown[i]) * 0.12f
        for (i in coreShown.indices) coreShown[i] += (coreTarget[i] - coreShown[i]) * 0.15f

        drawBackdrop(c, t)
        drawHeader(c, now)
        val mm = m
        if (mm == null) drawWaiting(c, t) else {
            stage(c, 0, now, gauges[0]) { drawGauge(c, gauges[0], gaugeFill[0], "CPU", shown[CPU_T], peakTemp[0], t, 1f) }
            stage(c, 1, now, gauges[1]) { drawGauge(c, gauges[1], gaugeFill[1], "GPU", shown[GPU_T], peakTemp[1], t, -1f) }
            stage(c, 2, now, cards[0]) {
                drawCard(c, cards[0], cardFill[0], "CPU LOAD", pct(shown[CPU_U]), "%",
                    "${mm.pLabel} ${pct(mm.pUsage)}% · E ${pct(mm.eUsage)}% · ${ghz(mm.pFreq)}",
                    shown[CPU_U], hist[0], loadScale(0), cyan, t, bars = coreShown, split = mm.pCores)
            }
            stage(c, 3, now, cards[1]) {
                drawCard(c, cards[1], cardFill[1], "GPU LOAD", pct(shown[GPU_U]), "%",
                    "${ghz(mm.gpuFreq)} · ${f1(mm.gpuPower)} W",
                    shown[GPU_U], hist[1], loadScale(1), magenta, t, aside = "PEAK ${pct(histMax(1))}%")
            }
            stage(c, 4, now, cards[2]) {
                drawCard(c, cards[2], cardFill[2], "MEMORY", f1(gb(mm.ramUsed)), "GB",
                    "of ${"%.0f".format(gb(mm.ramTotal))} GB · swap ${f1(gb(mm.swapUsed))}",
                    shown[RAM], hist[2], 1f, lime, t,
                    aside = "PRESSURE ${mm.pressure.roundToInt()}%", ring = mm.pressure / 100f)
            }
            val pMax = max(10f, histMax(3))
            stage(c, 5, now, cards[3]) {
                drawCard(c, cards[3], cardFill[3], "POWER", f1(shown[PWR]), "W",
                    "CPU ${f1(mm.cpuPower)} · GPU ${f1(mm.gpuPower)} · ANE ${f1(mm.anePower)}",
                    shown[PWR] / pMax, hist[3], pMax, amber, t,
                    aside = "PEAK ${f1(histMax(3))} · AVG ${f1(histAvg(3))}")
            }
        }
        p.shader = vignette; p.style = Paint.Style.FILL
        c.drawRect(0f, 0f, width.toFloat(), height.toFloat(), p)
        p.shader = null
        postInvalidateOnAnimation()
    }

    /** Staggered entrance: each panel fades and slides up, one after another. */
    private inline fun stage(c: Canvas, i: Int, now: Long, r: RectF, block: () -> Unit) {
        val e = if (introStart < 0) 1f else ((now - introStart - i * 110L) / 550f).coerceIn(0f, 1f)
        if (e <= 0f) return
        if (e >= 1f) { block(); return }
        val k = ease(e)
        c.saveLayerAlpha(r.left - 3 * u, r.top - 3 * u, r.right + 3 * u, r.bottom + 3 * u, (k * 255).toInt())
        c.translate(0f, (1 - k) * 6 * u)
        block()
        c.restore()
    }

    // ---------- backdrop ----------

    private fun drawBackdrop(c: Canvas, t: Float) {
        val w = width.toFloat(); val h = height.toFloat()
        c.drawColor(bg)
        bp.style = Paint.Style.FILL
        drawBlob(c, blobA, w * (0.25f + 0.18f * sin(t * 0.13f)), h * (0.3f + 0.15f * cos(t * 0.10f)), max(w, h) * 0.6f)
        drawBlob(c, blobB, w * (0.75f + 0.18f * cos(t * 0.09f)), h * (0.72f + 0.15f * sin(t * 0.12f)), max(w, h) * 0.55f)
        bp.shader = null; bp.color = 0x18FFFFFF; bp.strokeWidth = 0.32f * u; bp.strokeCap = Paint.Cap.ROUND
        c.drawPoints(dots, bp)
        scan?.let {
            val y = ((t * 0.07f) % 1f) * (h + 24 * u) - 12 * u
            mx.setTranslate(0f, y); it.setLocalMatrix(mx); bp.shader = it
            c.drawRect(0f, y - 12 * u, w, y + 12 * u, bp); bp.shader = null
        }
    }

    private fun drawBlob(c: Canvas, s: Shader?, x: Float, y: Float, r: Float) {
        s ?: return
        mx.setTranslate(x, y); s.setLocalMatrix(mx); bp.shader = s
        c.drawCircle(x, y, r, bp)
    }

    // ---------- header ----------

    private fun drawHeader(c: Canvas, now: Long) {
        val r = header
        tp.shader = null
        tp.typeface = labelFace; tp.textAlign = Paint.Align.LEFT
        tp.textSize = 2.6f * u; tp.letterSpacing = 0.25f; tp.color = textLo
        c.drawText("MACBOOK AIR", r.left, r.top + 3 * u, tp)
        tp.typeface = numFace; tp.textSize = 5.5f * u; tp.letterSpacing = 0.04f; tp.color = textHi
        val chip = (m?.chip ?: "Apple Silicon").uppercase()
        c.drawText(chip, r.left, r.bottom - 0.5f * u, tp)
        val cw = tp.measureText(chip)
        p.style = Paint.Style.FILL; p.shader = null; p.color = cyan
        p.setShadowLayer(1.5f * u, 0f, 0f, cyan)
        c.drawRect(r.left + cw + 1.5f * u, r.bottom - 2.2f * u, r.left + cw + 5f * u, r.bottom - 1.2f * u, p)
        p.clearShadowLayer()

        val blink = (now / 600) % 2 == 0L
        tp.textAlign = Paint.Align.RIGHT
        c.drawText(clock.format(Date()), r.right, r.bottom - 0.5f * u, tp)
        tp.typeface = labelFace; tp.textSize = 2.6f * u; tp.letterSpacing = 0.25f
        val status = if (online) "LIVE · $link" else "OFFLINE"
        tp.color = if (online) lime else red
        c.drawText(status, r.right, r.top + 3 * u, tp)
        val sw = tp.measureText(status)
        if (online || blink) {
            p.color = tp.color; p.setShadowLayer(1.5f * u, 0f, 0f, tp.color)
            c.drawCircle(r.right - sw - 2.2f * u, r.top + 2.1f * u, 0.9f * u, p)
            p.clearShadowLayer()
        }

        val by = r.bottom + 1.2f * u
        p.style = Paint.Style.STROKE; p.strokeWidth = 1f; p.color = line
        c.drawLine(r.left, by, r.right, by, p)
    }

    // ---------- panels ----------

    /** Chamfered HUD panel: cut top-right corner, accent edge, corner brackets. */
    private fun drawPanel(c: Canvas, r: RectF, accent: Int, fill: Shader?) {
        val cut = 3.5f * u
        path.reset()
        path.moveTo(r.left, r.top); path.lineTo(r.right - cut, r.top); path.lineTo(r.right, r.top + cut)
        path.lineTo(r.right, r.bottom); path.lineTo(r.left, r.bottom); path.close()
        p.style = Paint.Style.FILL; p.shader = fill
        c.drawPath(path, p); p.shader = null
        p.style = Paint.Style.STROKE; p.strokeWidth = max(1f, 0.25f * u); p.color = line
        c.drawPath(path, p)
        p.strokeWidth = 0.45f * u; p.color = accent
        c.drawLine(r.right - cut, r.top, r.right, r.top + cut, p)
        p.style = Paint.Style.FILL
        p.setShadowLayer(1.2f * u, 0f, 0f, accent)
        c.drawRect(r.left, r.top, r.left + 7 * u, r.top + 0.5f * u, p)
        p.clearShadowLayer()
        val b = 2.2f * u
        path2.reset()
        path2.moveTo(r.left, r.bottom - b); path2.lineTo(r.left, r.bottom); path2.lineTo(r.left + b, r.bottom)
        path2.moveTo(r.right - b, r.bottom); path2.lineTo(r.right, r.bottom); path2.lineTo(r.right, r.bottom - b)
        p.style = Paint.Style.STROKE; p.strokeWidth = 0.4f * u; p.color = withAlpha(accent, 0x90)
        c.drawPath(path2, p)
    }

    // ---------- gauges ----------

    private fun drawGauge(c: Canvas, r: RectF, fill: Shader?, label: String, temp: Float, peak: Float, t: Float, dir: Float) {
        val col = tempColor(temp)
        drawPanel(c, r, col, fill)
        val inset = 3 * u
        val size = min(r.width(), r.height() - 10 * u) - 2 * inset
        val cx = r.centerX(); val cy = r.centerY() + 2 * u
        val rad = size / 2 / 1.26f
        val stroke = rad * 0.12f
        val frac = norm(temp)

        // core glow
        p.style = Paint.Style.FILL
        p.shader = RadialGradient(cx, cy, rad * 1.05f, intArrayOf(withAlpha(col, 0x3A), withAlpha(col, 0x10), 0),
            floatArrayOf(0f, 0.6f, 1f), Shader.TileMode.CLAMP)
        c.drawCircle(cx, cy, rad * 1.05f, p); p.shader = null

        // rotating radar ring
        val ro = rad + stroke * 2.3f
        c.save(); c.rotate(t * 14f * dir, cx, cy)
        p.style = Paint.Style.STROKE; p.strokeCap = Paint.Cap.BUTT
        p.strokeWidth = 0.22f * u; p.color = withAlpha(textHi, 0x26)
        for (k in 0 until 72) {
            val a = Math.toRadians(k * 5.0)
            val len = if (k % 6 == 0) 1.2f * u else 0.5f * u
            val ca = cos(a).toFloat(); val sa = sin(a).toFloat()
            c.drawLine(cx + ro * ca, cy + ro * sa, cx + (ro + len) * ca, cy + (ro + len) * sa, p)
        }
        p.shader = SweepGradient(cx, cy, intArrayOf(0, 0, withAlpha(col, 0xD0)), floatArrayOf(0f, 0.8f, 1f))
        p.strokeWidth = 0.6f * u
        c.drawCircle(cx, cy, ro, p); p.shader = null
        c.restore()

        // temperature scale
        for (tt in T_MIN.toInt()..T_MAX.toInt() step 5) {
            val f = norm(tt.toFloat())
            val a = Math.toRadians((135 + 270 * f).toDouble())
            val major = tt % 20 == 0
            val r1 = rad + stroke * 0.9f; val r2 = r1 + if (major) stroke * 0.9f else stroke * 0.45f
            p.strokeWidth = if (major) 0.45f * u else 0.25f * u
            p.color = if (f <= frac) tempColor(tt.toFloat()) else line
            c.drawLine(cx + r1 * cos(a).toFloat(), cy + r1 * sin(a).toFloat(),
                cx + r2 * cos(a).toFloat(), cy + r2 * sin(a).toFloat(), p)
        }

        // segmented (LED) track + value arc
        oval.set(cx - rad, cy - rad, cx + rad, cy + rad)
        val segA = Math.toRadians(270.0 / 54).toFloat() * rad
        p.pathEffect = DashPathEffect(floatArrayOf(segA * 0.78f, segA * 0.22f), 0f)
        p.strokeWidth = stroke; p.color = track
        c.drawArc(oval, 135f, 270f, false, p)
        if (frac > 0.002f) {
            val sweep = SweepGradient(cx, cy, intArrayOf(cyan, cyan, lime, amber, red, red),
                floatArrayOf(0f, 0.25f, 0.45f, 0.6f, 0.75f, 1f))
            mx.setRotate(135f, cx, cy); sweep.setLocalMatrix(mx)
            p.shader = sweep
            val hot = if (temp > 75) 0.7f * (0.5f + 0.5f * sin(t * 6f)) else 0f // heartbeat when hot
            p.setShadowLayer(stroke * (0.8f + hot), 0f, 0f, withAlpha(col, 0xB0))
            c.drawArc(oval, 135f, 270f * frac, false, p)
            p.clearShadowLayer(); p.shader = null
        }
        p.pathEffect = null

        // inner precision arc
        val ri = rad - stroke * 1.1f
        oval.set(cx - ri, cy - ri, cx + ri, cy + ri)
        p.strokeWidth = 0.25f * u; p.color = withAlpha(textHi, 0x1E)
        c.drawArc(oval, 135f, 270f, false, p)
        p.color = withAlpha(textHi, 0xA0)
        c.drawArc(oval, 135f, 270f * frac, false, p)

        // peak marker (session max) on the inner arc
        val pa = Math.toRadians((135 + 270 * norm(peak)).toDouble())
        val pc = cos(pa).toFloat(); val ps = sin(pa).toFloat()
        path2.reset()
        path2.moveTo(cx + (ri - 0.3f * u) * pc, cy + (ri - 0.3f * u) * ps)
        path2.lineTo(cx + (ri - 1.9f * u) * pc - 0.9f * u * ps, cy + (ri - 1.9f * u) * ps + 0.9f * u * pc)
        path2.lineTo(cx + (ri - 1.9f * u) * pc + 0.9f * u * ps, cy + (ri - 1.9f * u) * ps - 0.9f * u * pc)
        path2.close()
        p.style = Paint.Style.FILL; p.color = tempColor(peak)
        c.drawPath(path2, p)

        // tip
        val ta = Math.toRadians((135 + 270 * frac).toDouble())
        p.color = textHi; p.setShadowLayer(1.6f * u, 0f, 0f, col)
        c.drawCircle(cx + rad * cos(ta).toFloat(), cy + rad * sin(ta).toFloat(), stroke * 0.34f, p)
        p.clearShadowLayer()

        // readout
        tp.textAlign = Paint.Align.CENTER; tp.typeface = numFace; tp.letterSpacing = 0f
        tp.textSize = rad * 0.6f
        tp.shader = LinearGradient(0f, cy - rad * 0.3f, 0f, cy + rad * 0.2f,
            intArrayOf(textHi, textHi, col), floatArrayOf(0f, 0.45f, 1f), Shader.TileMode.CLAMP)
        tp.setShadowLayer(2f * u, 0f, 0f, withAlpha(col, 0x66))
        c.drawText(temp.roundToInt().toString(), cx, cy + rad * 0.18f, tp)
        tp.shader = null; tp.clearShadowLayer()
        tp.typeface = labelFace; tp.textSize = rad * 0.13f; tp.letterSpacing = 0.3f; tp.color = col
        c.drawText("°C", cx, cy + rad * 0.42f, tp)
        tp.textSize = rad * 0.095f; tp.letterSpacing = 0.15f; tp.color = textLo
        c.drawText("PEAK ${peak.roundToInt()}°", cx, cy + rad * 0.64f, tp)
        tp.textSize = 2.8f * u; tp.color = textHi; tp.letterSpacing = 0.3f
        c.drawText("$label TEMP", cx, cy + rad + stroke * 0.6f, tp)

        // top row: label + status pill
        tp.textAlign = Paint.Align.LEFT; tp.textSize = 2.2f * u; tp.color = textLo
        val ty = r.top + inset + 1.5f * u
        c.drawText(label, r.left + inset, ty, tp)
        val word = tempWord(temp)
        tp.textAlign = Paint.Align.RIGHT; tp.color = col
        val wx = r.right - inset - 3 * u
        c.drawText(word, wx, ty, tp)
        val ww = tp.measureText(word)
        p.style = Paint.Style.STROKE; p.strokeWidth = 0.25f * u; p.color = withAlpha(col, 0x80)
        c.drawRect(wx - ww - 1.2f * u, ty - tp.textSize - 0.4f * u, wx + 0.6f * u, ty + 0.8f * u, p)
    }

    // ---------- cards ----------

    private fun drawCard(
        c: Canvas, r: RectF, fill: Shader?, title: String, value: String, unit: String, sub: String,
        frac: Float, h: FloatArray, scale: Float, col: Int, t: Float,
        aside: String? = null, ring: Float = -1f, bars: FloatArray? = null, split: Int = 0,
    ) {
        drawPanel(c, r, col, fill)
        val ip = 3 * u
        val l = r.left + ip; val rr = r.right - ip; val w = rr - l
        val hgt = r.height()

        // graph region: dashed grid + smooth sparkline + pulsing head
        val gTop = r.top + hgt * 0.56f; val gBot = r.bottom - ip - 2.4f * u
        p.style = Paint.Style.STROKE; p.strokeWidth = 1f; p.color = 0x14FFFFFF
        p.pathEffect = DashPathEffect(floatArrayOf(0.6f * u, 0.8f * u), 0f)
        for (q in 1..3) { val gy = gBot - (gBot - gTop) * q / 4f; c.drawLine(l, gy, rr, gy, p) }
        p.pathEffect = null
        if (histCount > 1) {
            val n = histCount; val start = HIST - n
            val step = w / (HIST - 1f)
            path.reset()
            var px = 0f; var py = 0f
            for (i in 0 until n) {
                val x = l + (start + i) * step
                val y = gBot - (gBot - gTop) * (h[start + i] / scale).coerceIn(0f, 1f)
                if (i == 0) path.moveTo(x, y) else path.quadTo(px, py, (px + x) / 2, (py + y) / 2)
                px = x; py = y
            }
            path.lineTo(px, py)
            val area = Path(path)
            area.lineTo(px, gBot); area.lineTo(l + start * step, gBot); area.close()
            p.style = Paint.Style.FILL
            p.shader = LinearGradient(0f, gTop, 0f, gBot, withAlpha(col, 0x60), withAlpha(col, 0x00), Shader.TileMode.CLAMP)
            c.drawPath(area, p); p.shader = null
            p.style = Paint.Style.STROKE; p.strokeWidth = 0.38f * u; p.color = col; p.strokeJoin = Paint.Join.ROUND
            p.setShadowLayer(1.3f * u, 0f, 0f, withAlpha(col, 0xA0))
            c.drawPath(path, p); p.clearShadowLayer()
            val pulse = (t % 1.2f) / 1.2f
            p.strokeWidth = 0.3f * u; p.color = withAlpha(col, ((1 - pulse) * 0xC0).toInt())
            c.drawCircle(px, py, 0.8f * u + 2.6f * u * pulse, p)
            p.style = Paint.Style.FILL; p.color = textHi; p.setShadowLayer(1.4f * u, 0f, 0f, col)
            c.drawCircle(px, py, 0.7f * u, p); p.clearShadowLayer()
        }

        // LED bar
        val segs = 32; val sg = 0.35f * u; val sw = (w - sg * (segs - 1)) / segs
        val lit = frac.coerceIn(0f, 1f) * segs; val full = lit.toInt()
        val by = r.bottom - ip
        p.style = Paint.Style.FILL
        for (k in 0 until segs) {
            p.color = when {
                k < full -> col
                k == full -> withAlpha(col, ((lit - full) * 255).toInt())
                else -> track
            }
            val x = l + k * (sw + sg)
            c.drawRect(x, by, x + sw, by + 0.9f * u, p)
        }

        // title row
        val tsz = min(2.4f * u, hgt * 0.075f)
        val ty = r.top + ip + tsz
        p.color = col
        c.drawRect(l, ty - tsz * 0.72f, l + tsz * 0.5f, ty - tsz * 0.22f, p)
        tp.shader = null; tp.textAlign = Paint.Align.LEFT; tp.typeface = labelFace; tp.letterSpacing = 0.25f
        tp.textSize = tsz; tp.color = textLo
        c.drawText(title, l + tsz * 0.9f, ty, tp)
        if (aside != null) {
            val titleEnd = l + tsz * 0.9f + tp.measureText(title) + 2 * u
            tp.textAlign = Paint.Align.RIGHT; tp.letterSpacing = 0.1f; tp.textSize = tsz * 0.85f
            val room = rr - 2.5f * u - titleEnd - (if (ring >= 0f) tsz * 1.1f + 1.2f * u else 0f)
            val need = tp.measureText(aside)
            if (need > room) tp.textSize *= room / need // shrink rather than collide with the title
            tp.color = withAlpha(textHi, 0xB0)
            c.drawText(aside, rr - 2.5f * u, ty, tp)
            if (ring >= 0f) {
                val aw = tp.measureText(aside)
                val rc = tsz * 0.55f
                val rx = rr - 2.5f * u - aw - rc - 1.2f * u; val ry = ty - tsz * 0.35f
                oval.set(rx - rc, ry - rc, rx + rc, ry + rc)
                p.style = Paint.Style.STROKE; p.strokeWidth = 0.4f * u; p.color = track
                c.drawCircle(rx, ry, rc, p)
                p.color = col; c.drawArc(oval, -90f, 360f * ring.coerceIn(0f, 1f), false, p)
            }
        }

        // value (fitted so it never collides with the core bars)
        val vs0 = min(hgt * 0.26f, w * 0.38f)
        tp.textAlign = Paint.Align.LEFT; tp.typeface = numFace; tp.letterSpacing = 0f
        tp.textSize = vs0
        val vw0 = tp.measureText(value) + 0.8f * u + tp.measureText(unit) * 0.38f
        val maxW = if (bars != null) w * 0.64f else w
        val vs = if (vw0 > maxW) vs0 * maxW / vw0 else vs0
        tp.textSize = vs; tp.color = textHi
        val vy = r.top + ip + 2.6f * u + vs0 * 0.9f
        c.drawText(value, l, vy, tp)
        val vw = tp.measureText(value)
        tp.textSize = vs * 0.38f; tp.color = col
        c.drawText(unit, l + vw + 0.8f * u, vy, tp)

        // per-core equalizer
        if (bars != null && bars.isNotEmpty()) {
            val ax = rr - w * 0.32f; val aTop = ty + 1.6f * u; val aBot = vy
            val bw = (rr - ax) / bars.size
            for (k in bars.indices) {
                val x = ax + k * bw
                p.style = Paint.Style.FILL; p.color = track
                c.drawRect(x + 0.15f * bw, aTop, x + 0.85f * bw, aBot, p)
                val bc = if (k < split) col else ice
                p.color = bc
                c.drawRect(x + 0.15f * bw, aBot - (aBot - aTop) * bars[k].coerceIn(0f, 1f), x + 0.85f * bw, aBot, p)
            }
        }

        // sub line
        tp.typeface = labelFace; tp.letterSpacing = 0.05f; tp.color = textLo
        tp.textSize = min(2.1f * u, hgt * 0.065f)
        var s = sub
        while (s.length > 4 && tp.measureText(s) > w) s = s.dropLast(2) + "…"
        c.drawText(s, l, vy + tp.textSize * 1.7f, tp)
    }

    // ---------- waiting ----------

    private fun drawWaiting(c: Canvas, t: Float) {
        val cx = width / 2f; val cy = height / 2f - 4 * u
        val R = min(width, height) * 0.2f
        p.style = Paint.Style.STROKE; p.strokeCap = Paint.Cap.BUTT; p.shader = null
        val rings = arrayOf(
            floatArrayOf(1f, 70f, 100f, 0.6f), floatArrayOf(0.8f, -45f, 220f, 1f), floatArrayOf(0.6f, 30f, 300f, 0.3f))
        val cols = intArrayOf(cyan, magenta, textLo)
        for (i in rings.indices) {
            val (k, speed, sweep, sw) = rings[i].toList()
            val rr = R * k
            oval.set(cx - rr, cy - rr, cx + rr, cy + rr)
            p.strokeWidth = sw * u; p.color = cols[i]
            if (i < 2) p.setShadowLayer(1.5f * u, 0f, 0f, cols[i])
            c.drawArc(oval, t * speed, sweep, false, p)
            p.clearShadowLayer()
        }
        tp.shader = null; tp.textAlign = Paint.Align.CENTER
        tp.typeface = labelFace; tp.textSize = 2.2f * u; tp.letterSpacing = 0.3f; tp.color = textLo
        c.drawText("PORT 8787", cx, cy + 0.8f * u, tp)
        tp.typeface = numFace; tp.letterSpacing = 0.08f; tp.textSize = 5 * u; tp.color = textHi
        c.drawText("AWAITING TELEMETRY", cx, cy + R + 8 * u, tp)
        tp.typeface = labelFace; tp.textSize = 2.3f * u; tp.color = textLo; tp.letterSpacing = 0.1f
        c.drawText("USB or same Wi-Fi · run macmonitor_server.py", cx, cy + R + 13 * u, tp)
    }

    // ---------- helpers ----------
    private fun norm(temp: Float) = ((temp - T_MIN) / (T_MAX - T_MIN)).coerceIn(0f, 1f)
    private fun tempColor(t: Float): Int = when {
        t < 50 -> cyan
        t < 65 -> argb.evaluate((t - 50) / 15, cyan, lime) as Int
        t < 80 -> argb.evaluate((t - 65) / 15, lime, amber) as Int
        t < 95 -> argb.evaluate((t - 80) / 15, amber, red) as Int
        else -> red
    }
    private fun tempWord(t: Float) = when { t < 50 -> "COOL"; t < 70 -> "WARM"; t < 85 -> "HOT"; else -> "CRITICAL" }
    private fun histMax(i: Int): Float { var v = 0f; for (k in HIST - histCount until HIST) v = max(v, hist[i][k]); return v }
    private fun histAvg(i: Int): Float {
        if (histCount == 0) return 0f
        var s = 0f; for (k in HIST - histCount until HIST) s += hist[i][k]; return s / histCount
    }
    /** Sparkline headroom for load graphs: zooms in at idle (floor 25%) but never past 100%. */
    private fun loadScale(i: Int) = (histMax(i) * 1.25f).coerceIn(0.25f, 1f)
    private fun ease(x: Float) = 1 - (1 - x).pow(3)
    private fun withAlpha(c: Int, a: Int) = (c and 0x00FFFFFF) or (a.coerceIn(0, 255) shl 24)
    private fun pct(f: Float) = (f * 100).roundToInt().toString()
    private fun f1(v: Float) = "%.1f".format(v)
    private fun f1(v: Double) = "%.1f".format(v)
    private fun ghz(mhz: Int) = if (mhz >= 1000) "%.2f GHz".format(mhz / 1000f) else "$mhz MHz"
    private fun gb(b: Long) = b / 1073741824.0

    companion object {
        const val HIST = 90
        const val T_MIN = 20f; const val T_MAX = 110f
        const val CPU_T = 0; const val GPU_T = 1; const val CPU_U = 2; const val GPU_U = 3; const val RAM = 4; const val PWR = 5
        const val N = 6
    }
}
