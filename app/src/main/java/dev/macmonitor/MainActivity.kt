package dev.macmonitor

import android.app.Activity
import android.net.wifi.WifiManager
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.view.View
import android.view.WindowManager
import org.json.JSONObject
import java.io.BufferedReader
import java.io.InputStreamReader
import java.net.DatagramPacket
import java.net.DatagramSocket
import java.net.InetSocketAddress
import java.net.Socket
import java.net.SocketTimeoutException

class MainActivity : Activity() {
    private lateinit var dashboard: DashboardView
    private val main = Handler(Looper.getMainLooper())
    @Volatile private var generation = 0
    @Volatile private var lanHost: String? = null
    @Volatile private var lanPort = PORT
    private var multicastLock: WifiManager.MulticastLock? = null

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        dashboard = DashboardView(this)
        setContentView(dashboard)
    }

    override fun onResume() {
        super.onResume()
        hideSystemBars()
        val g = ++generation // stale threads from a previous resume see a different number and exit
        // Some Wi-Fi drivers drop broadcast packets unless a multicast lock is held.
        multicastLock = (applicationContext.getSystemService(WIFI_SERVICE) as WifiManager)
            .createMulticastLock("macmonitor").apply { setReferenceCounted(false); acquire() }
        Thread({ beaconLoop(g) }, "beacon").start()
        Thread({ connectLoop(g) }, "metrics").start()
    }

    override fun onPause() {
        generation++
        multicastLock?.release(); multicastLock = null
        super.onPause()
    }

    override fun onWindowFocusChanged(hasFocus: Boolean) {
        super.onWindowFocusChanged(hasFocus)
        if (hasFocus) hideSystemBars()
    }

    @Suppress("DEPRECATION")
    private fun hideSystemBars() {
        window.decorView.systemUiVisibility = (View.SYSTEM_UI_FLAG_IMMERSIVE_STICKY
            or View.SYSTEM_UI_FLAG_FULLSCREEN or View.SYSTEM_UI_FLAG_HIDE_NAVIGATION
            or View.SYSTEM_UI_FLAG_LAYOUT_STABLE or View.SYSTEM_UI_FLAG_LAYOUT_FULLSCREEN
            or View.SYSTEM_UI_FLAG_LAYOUT_HIDE_NAVIGATION)
    }

    /**
     * USB first (`adb reverse` maps localhost:8787 to the Mac), then the Mac last heard on
     * the LAN beacon. Reconnects forever.
     */
    private fun connectLoop(g: Int) {
        while (generation == g) {
            val usb = stream(g, "127.0.0.1", PORT, "USB", 800)
            val host = lanHost
            if (!usb && host != null && generation == g) stream(g, host, lanPort, "WI-FI", 2000)
            main.post { dashboard.setOffline() }
            if (generation == g) Thread.sleep(1000)
        }
    }

    /** Streams samples until the link drops. Returns true only if data actually arrived. */
    private fun stream(g: Int, host: String, port: Int, link: String, timeoutMs: Int): Boolean {
        var got = false
        try {
            Socket().use { s ->
                s.connect(InetSocketAddress(host, port), timeoutMs)
                s.soTimeout = 5000 // server sends every second; silence means it's gone
                val reader = BufferedReader(InputStreamReader(s.getInputStream()))
                while (generation == g) {
                    val line = reader.readLine() ?: break
                    val m = Metrics.parse(JSONObject(line))
                    got = true
                    main.post { dashboard.update(m, link) }
                }
            }
        } catch (_: Exception) {
        }
        return got
    }

    /** Listens for the server's UDP announcement and remembers where the Mac is. */
    private fun beaconLoop(g: Int) {
        try {
            DatagramSocket(null).use { s ->
                s.reuseAddress = true; s.broadcast = true; s.soTimeout = 1000
                s.bind(InetSocketAddress(BEACON_PORT))
                val buf = ByteArray(1024)
                while (generation == g) {
                    val pkt = DatagramPacket(buf, buf.size)
                    try { s.receive(pkt) } catch (_: SocketTimeoutException) { continue }
                    try {
                        val o = JSONObject(String(pkt.data, 0, pkt.length))
                        if (o.optInt("macmonitor") == 1) {
                            lanPort = o.optInt("port", PORT)
                            lanHost = pkt.address.hostAddress
                        }
                    } catch (_: Exception) {
                    }
                }
            }
        } catch (_: Exception) {
        }
    }

    companion object {
        const val PORT = 8787
        const val BEACON_PORT = 8788
    }
}

data class Metrics(
    val chip: String,
    val cpuTemp: Float, val gpuTemp: Float,
    val cpuTotal: Float, val pUsage: Float, val eUsage: Float,
    val pFreq: Int, val eFreq: Int, val pCores: Int, val eCores: Int, val pLabel: String,
    val gpuUsage: Float, val gpuFreq: Int,
    val ramUsed: Long, val ramTotal: Long, val swapUsed: Long, val swapTotal: Long,
    val cpuPower: Float, val gpuPower: Float, val anePower: Float, val sysPower: Float,
    /** Per-core load, performance (Super) cores first, then efficiency cores. */
    val cores: FloatArray,
    /** macOS memory pressure, 0..100. */
    val pressure: Float,
) {
    companion object {
        fun parse(o: JSONObject): Metrics {
            val temp = o.optJSONObject("temp") ?: JSONObject()
            val mem = o.optJSONObject("memory") ?: JSONObject()
            val cpu = o.optJSONObject("cpu") ?: JSONObject()
            val p = o.optJSONArray("pcpu_usage")
            val e = o.optJSONArray("ecpu_usage")
            val g = o.optJSONArray("gpu_usage")
            val cores = ArrayList<Float>()
            for (key in arrayOf("pcpu_cores", "ecpu_cores")) {
                val a = o.optJSONArray(key) ?: continue
                for (i in 0 until a.length()) cores += (a.optJSONObject(i)?.optDouble("scaled_ratio", 0.0) ?: 0.0).toFloat()
            }
            return Metrics(
                chip = o.optString("chip", "Apple Silicon"),
                cpuTemp = temp.optDouble("cpu_temp_avg", 0.0).toFloat(),
                gpuTemp = temp.optDouble("gpu_temp_avg", 0.0).toFloat(),
                cpuTotal = cpu.optDouble("total", 0.0).toFloat(),
                pUsage = p?.optDouble(1, 0.0)?.toFloat() ?: 0f,
                eUsage = e?.optDouble(1, 0.0)?.toFloat() ?: 0f,
                pFreq = p?.optInt(0, 0) ?: 0, eFreq = e?.optInt(0, 0) ?: 0,
                pCores = cpu.optInt("p_cores", 0), eCores = cpu.optInt("e_cores", 0),
                pLabel = cpu.optString("p_label", "P"),
                gpuUsage = g?.optDouble(1, 0.0)?.toFloat() ?: 0f,
                gpuFreq = g?.optInt(0, 0) ?: 0,
                ramUsed = mem.optLong("ram_usage"), ramTotal = mem.optLong("ram_total"),
                swapUsed = mem.optLong("swap_usage"), swapTotal = mem.optLong("swap_total"),
                cpuPower = o.optDouble("cpu_power", 0.0).toFloat(),
                gpuPower = o.optDouble("gpu_power", 0.0).toFloat(),
                anePower = o.optDouble("ane_power", 0.0).toFloat(),
                sysPower = o.optDouble("sys_power", o.optDouble("all_power", 0.0)).toFloat(),
                cores = cores.toFloatArray(),
                pressure = mem.optDouble("pressure_percent", 0.0).toFloat(),
            )
        }
    }
}
