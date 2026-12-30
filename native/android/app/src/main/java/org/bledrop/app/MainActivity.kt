package org.bledrop.app

import android.Manifest
import android.annotation.SuppressLint
import android.app.AlertDialog
import android.content.Intent
import android.content.pm.PackageManager
import android.os.Bundle
import android.util.Log
import android.widget.EditText
import android.widget.TextView
import androidx.appcompat.app.AppCompatActivity
import androidx.core.app.ActivityCompat
import androidx.core.content.ContextCompat
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.catch
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull
import org.bledrop.V3Pairs
import org.bledrop.V3Sender
import org.bledrop.ble.BledropSender
import org.bledrop.ble.DiscoveredReceiver

/**
 * The v3 bench screen, started by the bench scripts with adb (`-e v3_send <id>`, `-e v3_pair
 * <id>`, `-e v3_direct x`; `<id>` is a prefix of the receiver's device id, as receivers show
 * it). Each step is a `bledrop-bench` log line.
 */
class MainActivity : AppCompatActivity() {
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)
    private lateinit var sender: BledropSender
    private lateinit var status: TextView
    private val found = LinkedHashMap<String, DiscoveredReceiver>()
    private var scanJob: Job? = null

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        setContentView(R.layout.activity_main)
        sender = BledropSender(this)
        status = findViewById(R.id.status)
        ensurePermissions()
        // The extras send and pair with no user action: only a debug build takes them, whoever
        // started this screen.
        if (!debuggable) return
        val benchPayload = intent?.getStringExtra(EXTRA_BENCH_PAYLOAD)?.takeIf { it.isNotBlank() }
        when {
            intent?.getStringExtra(EXTRA_V3_PAIR)?.isNotBlank() == true ->
                scope.launch { runV3Pair(intent!!.getStringExtra(EXTRA_V3_PAIR)!!, benchPayload) }
            intent?.getStringExtra(EXTRA_V3_DIRECT)?.isNotBlank() == true ->
                scope.launch {
                    runV3Direct(
                        benchPayload ?: "https://example.org/v3-direct",
                        intent!!.getBooleanExtra(EXTRA_V3_SECRET, false),
                        intent!!.getIntExtra(EXTRA_V3_COUNT, 1),
                    )
                }
            intent?.getStringExtra(EXTRA_V3_SEND)?.isNotBlank() == true ->
                scope.launch {
                    runV3Send(
                        intent!!.getStringExtra(EXTRA_V3_SEND)!!,
                        benchPayload ?: "https://example.org/v3",
                        intent!!.getBooleanExtra(EXTRA_V3_SECRET, false),
                        intent!!.getIntExtra(EXTRA_V3_COUNT, 1),
                    )
                }
        }
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        if (debuggable) intent.getStringExtra(EXTRA_V3_CODE)?.let { v3Code?.complete(it) }
    }

    private val debuggable: Boolean
        get() = applicationInfo.flags and android.content.pm.ApplicationInfo.FLAG_DEBUGGABLE != 0

    private val v3Pairs by lazy { V3Pairs(this) }

    /** The code a v3 pairing waits for: typed in the dialog, or given as `-e v3_code`. */
    @Volatile private var v3Code: CompletableDeferred<String?>? = null

    private suspend fun askV3Code(name: String): String? {
        val typed = CompletableDeferred<String?>()
        v3Code = typed
        line("v3_pair: type the code $name shows")
        withContext(Dispatchers.Main) {
            val field = EditText(this@MainActivity).apply { inputType = android.text.InputType.TYPE_CLASS_NUMBER }
            val dialog =
                AlertDialog.Builder(this@MainActivity)
                    .setTitle("Pair with $name")
                    .setMessage("Type the code $name shows.")
                    .setView(field)
                    .setPositiveButton("Pair") { _, _ -> typed.complete(field.text.toString()) }
                    .setNegativeButton("Cancel") { _, _ -> typed.complete(null) }
                    .setOnCancelListener { typed.complete(null) }
                    .show()
            typed.invokeOnCompletion { runOnUiThread { if (dialog.isShowing) dialog.dismiss() } }
        }
        return withTimeoutOrNull(120_000) { typed.await() }.also { v3Code = null }
    }

    /** `-e v3_pair <id>`: pair with that receiver over v3 (`SPEC.md` §6). */
    @SuppressLint("MissingPermission")
    private suspend fun runV3Pair(wantId: String, first: String?) {
        try {
            delay(1_500)
            val hit = findTarget(wantId, tag = "v3_pair") ?: return
            val t0 = System.nanoTime()
            val (result, connectMs) =
                withContext(Dispatchers.IO) {
                    sender.connect(hit.device).use { conn ->
                        val connectMs = (System.nanoTime() - t0) / 1e6
                        V3Sender.pair(conn, v3Pairs, FROM, first) { name -> askV3Code(name) } to connectMs
                    }
                }
            line(result.line("v3-pair", connectMs, (System.nanoTime() - t0) / 1e6))
            line("v3_pair: ${result.outcome}")
        } catch (e: Exception) {
            line("v3_pair FAIL ${e.message}")
        } finally {
            line("v3_pair: done")
        }
    }

    /**
     * `-e v3_direct x`: [count] v3 sends to the newest paired receiver at the address it had
     * last time, with no scan and no GATT. Each total is the whole send.
     */
    @SuppressLint("MissingPermission")
    private suspend fun runV3Direct(body: String, secret: Boolean, count: Int) {
        try {
            val pair = v3Pairs.all().firstOrNull() ?: return line("v3_direct: nothing paired")
            val adapter = (getSystemService(BLUETOOTH_SERVICE) as android.bluetooth.BluetoothManager).adapter
            for (i in 1..count.coerceIn(1, 50)) {
                if (i > 1) delay(2_000)
                try {
                    val t0 = System.nanoTime()
                    val result =
                        withContext(Dispatchers.IO) {
                            V3Sender.sendDirect(adapter, v3Pairs, pair, FROM, if (count > 1) "$body#$i" else body, secret)
                        }
                    val kind = "v3-direct" + if (secret) "-secret" else ""
                    line(result.line(kind, 0.0, (System.nanoTime() - t0) / 1e6))
                } catch (e: Exception) {
                    line("v3_direct $i FAIL ${e.message}")
                }
            }
        } finally {
            line("v3_direct: done")
        }
    }

    /** `-e v3_send <id>`: [count] v3 sends of [body] (PAIRED when paired), timed. */
    @SuppressLint("MissingPermission")
    private suspend fun runV3Send(wantId: String, body: String, secret: Boolean, count: Int) {
        try {
            delay(1_500)
            val hit = findTarget(wantId, tag = "v3_send") ?: return
            for (i in 1..count.coerceIn(1, 50)) {
                if (i > 1) delay(2_000)
                try {
                    val t0 = System.nanoTime()
                    val (result, connectMs) =
                        withContext(Dispatchers.IO) {
                            sender.connect(hit.device).use { conn ->
                                val connectMs = (System.nanoTime() - t0) / 1e6
                                V3Sender.send(conn, v3Pairs, FROM, if (count > 1) "$body#$i" else body, secret) to connectMs
                            }
                        }
                    val kind = (if (result.paired) "v3-paired" else "v3-anon") + if (secret) "-secret" else ""
                    line(result.line(kind, connectMs, (System.nanoTime() - t0) / 1e6))
                } catch (e: Exception) {
                    line("v3_send $i FAIL ${e.message}")
                }
            }
        } finally {
            line("v3_send: done")
        }
    }

    /** Scans, then connects to each receiver in range until one's INFO names a device id starting with [wantId]. */
    @SuppressLint("MissingPermission")
    private suspend fun findTarget(wantId: String, tag: String): DiscoveredReceiver? {
        val want = wantId.lowercase()
        line("$tag: scanning for device id $want")
        startScan()
        delay(8_000)
        line("$tag: seen=${found.values.map { "${label(it)}:${it.rssi}" }}")
        val probed = HashSet<String>()
        var target: DiscoveredReceiver? = null
        val deadline = System.nanoTime() + 60_000_000_000L
        while (System.nanoTime() < deadline && target == null) {
            val candidates = found.values.filter { it.device.address !in probed }.sortedByDescending { it.rssi }
            if (candidates.isEmpty()) {
                delay(500)
                continue
            }
            for (c in candidates) {
                line("$tag: probing ${label(c)} rssi=${c.rssi}")
                probed.add(c.device.address)
                try {
                    val id =
                        withContext(Dispatchers.IO) {
                            sender.connect(c.device).use { conn ->
                                if (!conn.has(V3Sender.INFO)) null
                                else V3Sender.parseInfo(conn.read(V3Sender.INFO).joinToString("") { "%02x".format(it) }).getString("device_id")
                            }
                        }
                    line("$tag: ${label(c)} device_id=${id ?: "(no INFO)"}")
                    if (id != null && id.startsWith(want)) {
                        target = c
                        break
                    }
                } catch (e: Exception) {
                    line("$tag: probe ${label(c)} FAIL ${e.message}")
                }
                delay(400)
            }
        }
        scanJob?.cancel()
        if (target == null) line("$tag: FAIL no receiver with device id $want seen=${found.values.map { label(it) }}")
        return target
    }

    @SuppressLint("MissingPermission")
    private fun startScan() {
        scanJob?.cancel()
        found.clear()
        scanJob =
            scope.launch {
                sender.scan()
                    .catch { e -> line("scan error: ${e.message}") }
                    .collect { r -> found[r.device.address] = r }
            }
    }

    override fun onDestroy() {
        scanJob?.cancel()
        scope.cancel()
        super.onDestroy()
    }

    private fun ensurePermissions() {
        val needed =
            listOf(Manifest.permission.BLUETOOTH_SCAN, Manifest.permission.BLUETOOTH_CONNECT, Manifest.permission.BLUETOOTH_ADVERTISE)
                .takeIf { android.os.Build.VERSION.SDK_INT >= 31 }
                .orEmpty()
                .ifEmpty { listOf(Manifest.permission.ACCESS_FINE_LOCATION) }
                .filter { ContextCompat.checkSelfPermission(this, it) != PackageManager.PERMISSION_GRANTED }
        if (needed.isNotEmpty()) ActivityCompat.requestPermissions(this, needed.toTypedArray(), REQ_BT)
    }

    /** A bench step: the log line the bench scripts read, mirrored to the screen. */
    private fun line(msg: String) {
        Log.i(BENCH_TAG, msg)
        status.text = msg
    }

    private fun label(r: DiscoveredReceiver): String = r.name?.takeIf { it.isNotBlank() } ?: "(no name)"

    companion object {
        private const val FROM = "bench"
        private const val REQ_BT = 1
        const val EXTRA_BENCH_PAYLOAD = "bench_payload"
        const val EXTRA_V3_PAIR = "v3_pair"
        const val EXTRA_V3_SEND = "v3_send"
        const val EXTRA_V3_SECRET = "v3_secret"
        const val EXTRA_V3_COUNT = "v3_count"
        const val EXTRA_V3_CODE = "v3_code"
        const val EXTRA_V3_DIRECT = "v3_direct"
        private const val BENCH_TAG = "bledrop-bench"
    }
}
