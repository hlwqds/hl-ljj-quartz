package com.s31.thread

import android.Manifest
import android.content.pm.PackageManager
import android.net.ConnectivityManager
import android.net.Network
import android.net.NetworkCapabilities
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.util.Log
import android.widget.Button
import android.widget.EditText
import android.widget.TextView
import androidx.appcompat.app.AppCompatActivity
import androidx.core.app.ActivityCompat
import androidx.core.content.ContextCompat
import androidx.recyclerview.widget.LinearLayoutManager
import androidx.recyclerview.widget.RecyclerView
import okhttp3.Call
import okhttp3.Callback
import okhttp3.HttpUrl.Companion.toHttpUrlOrNull
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.Response
import java.io.IOException
import java.net.DatagramPacket
import java.net.DatagramSocket
import java.net.Inet4Address
import java.net.InetAddress
import java.net.InetSocketAddress
import java.net.SocketTimeoutException
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit

class MainActivity : AppCompatActivity() {

    companion object {
        private const val TAG = "S31Thread"
        private const val POLL_INTERVAL_MS = 2000L
        private const val PERMISSION_REQUEST_CODE = 1
        private const val DISCOVERY_PORT = 49199
        private const val DISCOVERY_TIMEOUT_MS = 1000
    }

    private lateinit var urlField: EditText
    private lateinit var statusView: TextView
    private lateinit var headerView: TextView
    private lateinit var nodeAdapter: NodeAdapter
    private lateinit var connectivity: ConnectivityManager

    private val mainHandler = Handler(Looper.getMainLooper())

    /** UDP discovery only; OkHttp runs its own dispatcher. */
    private val discoveryExecutor: ExecutorService = Executors.newSingleThreadExecutor()
    private val httpClient = OkHttpClient.Builder()
        .connectTimeout(3, TimeUnit.SECONDS)
        .readTimeout(3, TimeUnit.SECONDS)
        .callTimeout(5, TimeUnit.SECONDS)
        .build()
    private val timeFormat = SimpleDateFormat("HH:mm:ss", Locale.US)

    @Volatile
    private var pendingCall: Call? = null

    /** True while a /devices request is awaiting its response (bounded by callTimeout).
     * Written from OkHttp dispatcher threads and read on main — must be volatile. */
    @Volatile
    private var requestInFlight = false

    /** True while a discovery probe is waiting for an answer; written on discoveryExecutor. */
    @Volatile
    private var discoveryInFlight = false

    /** `http://<ip>[:port]` announced by the border router's UDP discovery (PROTOCOL.md).
     * The hotspot DHCP address changes between hotspot sessions, so it is never stored:
     * any failed poll clears it and the next tick discovers again. */
    @Volatile
    private var discoveredBase: String? = null

    @Volatile
    private var destroyed = false

    private val pollRunnable = Runnable { pollDevices() }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        setContentView(R.layout.activity_main)
        connectivity = getSystemService(ConnectivityManager::class.java)

        urlField = findViewById(R.id.urlField)
        statusView = findViewById(R.id.statusView)
        headerView = findViewById(R.id.headerView)
        nodeAdapter = NodeAdapter()
        findViewById<RecyclerView>(R.id.nodeList).apply {
            layoutManager = LinearLayoutManager(this@MainActivity)
            adapter = nodeAdapter
        }

        findViewById<Button>(R.id.refreshButton).setOnClickListener {
            mainHandler.removeCallbacks(pollRunnable)
            pendingCall?.cancel()
            // A cancelled request never reports back, so clear its in-flight mark here.
            requestInFlight = false
            pollDevices()
        }

        showNotConnected(getString(R.string.waiting_status))
        requestLocalNetworkPermissions()
        mainHandler.post(pollRunnable)
        Log.i(TAG, "MainActivity created, polling every ${POLL_INTERVAL_MS}ms")
    }

    /** Manual base URL; empty means "discover the border router on the phone hotspot". */
    private fun manualBaseUrl(): String =
        urlField.text.toString().trim().removeSuffix("/")

    private fun requestLocalNetworkPermissions() {
        if (ContextCompat.checkSelfPermission(this, Manifest.permission.ACCESS_LOCAL_NETWORK)
            != PackageManager.PERMISSION_GRANTED
        ) {
            ActivityCompat.requestPermissions(
                this,
                arrayOf(Manifest.permission.ACCESS_LOCAL_NETWORK),
                PERMISSION_REQUEST_CODE,
            )
        }
    }

    private fun pollDevices() {
        if (destroyed) return
        // Fixed-rate cadence: the next tick is scheduled at issue time. A request still
        // in flight (callTimeout bounds it) makes this tick a no-op instead of cancelling
        // a slow but live exchange with the border router.
        scheduleNext()
        if (requestInFlight || discoveryInFlight) return

        val base = manualBaseUrl().ifEmpty { discoveredBase }
        if (base == null) {
            discoverBorderRouter()
            return
        }
        val url = "$base/devices".toHttpUrlOrNull()
        if (url == null) {
            showNotConnected("Invalid base URL \"$base\" — expected http://<ip>[:port]")
            return
        }
        statusView.text = "Requesting $base/devices …"
        val call = httpClient.newCall(Request.Builder().url(url).get().build())
        pendingCall = call
        requestInFlight = true
        call.enqueue(object : Callback {
            override fun onFailure(call: Call, e: IOException) {
                if (destroyed || call.isCanceled()) return
                requestInFlight = false
                val reason = e.message ?: e.javaClass.simpleName
                mainHandler.post {
                    if (destroyed) return@post
                    showUnreachable("Not connected: cannot reach $base ($reason)")
                }
            }

            override fun onResponse(call: Call, response: Response) {
                if (destroyed || call.isCanceled()) return
                response.use { resp ->
                    val body = runCatching { resp.body?.string() }.getOrNull()
                    requestInFlight = false
                    val info = body?.let { DevicesParser.parse(it) }
                    mainHandler.post {
                        if (destroyed) return@post
                        when {
                            !resp.isSuccessful ->
                                showUnreachable("HTTP ${resp.code} from $base/devices")
                            body == null ->
                                showUnreachable("Empty response body from $base/devices")
                            info == null ->
                                showUnreachable("Invalid JSON from $base/devices")
                            else -> renderDevices(info, base)
                        }
                    }
                }
            }
        })
    }

    private fun renderDevices(info: DevicesInfo, base: String) {
        val pan = if (info.panid == DevicesParser.UNAVAILABLE) "----"
        else String.format(Locale.US, "0x%04X", info.panid)
        val channel = if (info.channel == DevicesParser.UNAVAILABLE) "--" else info.channel.toString()
        headerView.text = getString(R.string.header_format, info.network, pan, channel, info.role)
        nodeAdapter.submit(info.nodes)
        statusView.text = "Updated ${timeFormat.format(Date())} · ${info.nodes.size} node(s) · $base/devices OK"
    }

    private fun showNotConnected(message: String) {
        headerView.text = getString(R.string.header_disconnected)
        nodeAdapter.submit(emptyList())
        statusView.text = message
        Log.w(TAG, message)
    }

    /** A discovered address is only trusted while it keeps answering. */
    private fun showUnreachable(message: String) {
        discoveredBase = null
        showNotConnected(message)
    }

    /** Broadcasts one discovery probe on the hotspot; on success polls immediately. */
    private fun discoverBorderRouter() {
        if (ContextCompat.checkSelfPermission(this, Manifest.permission.ACCESS_LOCAL_NETWORK)
            != PackageManager.PERMISSION_GRANTED
        ) {
            showNotConnected("Searching: waiting for the local network permission " +
                "(needed to reach the hotspot).")
            return
        }
        val network = hotspotNetwork()
        if (network == null) {
            showNotConnected("Searching: no phone hotspot network found. Turn the hotspot on " +
                "(the S31 must have joined it), or type the S31 address above.")
            return
        }
        discoveryInFlight = true
        statusView.text = "Searching for the border router on the hotspot…"
        discoveryExecutor.execute {
            val found = try {
                probeBorderRouter(network)
            } catch (e: SocketTimeoutException) {
                null // nobody answered within DISCOVERY_TIMEOUT_MS: normal while the S31 is off
            } catch (e: Exception) {
                Log.w(TAG, "discovery probe failed", e)
                null
            }
            discoveredBase = found
            discoveryInFlight = false
            if (found != null) {
                Log.i(TAG, "Border router discovered at $found")
                mainHandler.post { if (!destroyed) pollDevices() }
            }
        }
    }

    /**
     * One subnet-directed broadcast on [network]; returns the announced `http://<ip>[:port]`.
     * Throws SocketTimeoutException when no border router answers. The socket is bound to
     * the hotspot Network and addressed to that subnet's broadcast address: with the same
     * socket, a limited broadcast (255.255.255.255) was never received by the border router.
     */
    private fun probeBorderRouter(network: Network): String {
        val broadcast = hotspotBroadcast(network)
        DatagramSocket(null).use { socket ->
            socket.broadcast = true
            socket.soTimeout = DISCOVERY_TIMEOUT_MS
            socket.bind(InetSocketAddress(0))
            network.bindSocket(socket)

            socket.send(DatagramPacket(byteArrayOf(0x3f), 1, broadcast, DISCOVERY_PORT))

            val buf = ByteArray(256)
            while (true) {
                val reply = DatagramPacket(buf, buf.size)
                socket.receive(reply)
                val port = DevicesParser.parseDiscovery(String(buf, reply.offset, reply.length))
                if (port != null) {
                    return "http://${reply.address.hostAddress}:$port"
                }
            }
        }
    }

    /** The phone's own hotspot as seen by ConnectivityService: Wi-Fi, local-only. */
    @Suppress("DEPRECATION") // allNetworks is polled only while the border router is unknown
    private fun hotspotNetwork(): Network? =
        connectivity.allNetworks.firstOrNull { network ->
            connectivity.getNetworkCapabilities(network)?.let {
                it.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) &&
                    it.hasCapability(NetworkCapabilities.NET_CAPABILITY_LOCAL_NETWORK)
            } == true
        }

    /** Subnet-directed broadcast of the hotspot's first IPv4 address (10.64.93.255 for 10.64.93.4/24). */
    private fun hotspotBroadcast(network: Network): InetAddress {
        val linkAddress = connectivity.getLinkProperties(network)
            ?.linkAddresses?.firstOrNull { it.address is Inet4Address }
            ?: throw IOException("hotspot network has no IPv4 address")
        return Subnet.broadcast(linkAddress.address, linkAddress.prefixLength)
            ?: throw IOException(
                "bad hotspot prefix ${linkAddress.address}/${linkAddress.prefixLength}")
    }

    private fun scheduleNext() {
        if (destroyed) return
        mainHandler.removeCallbacks(pollRunnable)
        mainHandler.postDelayed(pollRunnable, POLL_INTERVAL_MS)
    }

    override fun onDestroy() {
        destroyed = true
        mainHandler.removeCallbacksAndMessages(null)
        pendingCall?.cancel()
        httpClient.dispatcher.cancelAll()
        httpClient.connectionPool.evictAll()
        discoveryExecutor.shutdownNow()
        Log.i(TAG, "MainActivity destroyed, polling stopped")
        super.onDestroy()
    }
}
