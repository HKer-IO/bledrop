package org.bledrop.app

import android.annotation.SuppressLint
import android.bluetooth.BluetoothDevice
import android.content.pm.PackageManager
import android.os.Build
import android.provider.Settings
import android.util.Log
import androidx.appcompat.app.AlertDialog
import androidx.appcompat.app.AppCompatActivity
import androidx.lifecycle.lifecycleScope
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull
import org.bledrop.V3Pair
import org.bledrop.V3Pairs
import org.bledrop.V3Sender
import org.bledrop.ble.BledropSender
import org.bledrop.share.BleRadio

/**
 * Paired devices (`SPEC.md` §6): the list, with Remove, and pairing with a device
 * nearby. A share to a paired device then goes over v3, faster and with no key to check.
 */
class Pairing(private val activity: AppCompatActivity) {
    private val pairs = V3Pairs(activity)
    private val sender = BledropSender(activity)
    private var job: Job? = null

    fun showList() {
        val all = pairs.all()
        AlertDialog.Builder(activity)
            .setTitle(R.string.pairs_title)
            .apply {
                if (all.isEmpty()) {
                    setMessage(R.string.pairs_none)
                } else {
                    setItems(all.map { it.name }.toTypedArray()) { _, i -> showDevice(all[i]) }
                }
            }
            .setPositiveButton(R.string.pair_device) { _, _ -> pairNearby() }
            .setNegativeButton(R.string.close, null)
            .show()
    }

    /** One paired device: whether its files are saved without asking (§8.5), and Remove. */
    private fun showDevice(pair: V3Pair) {
        AlertDialog.Builder(activity)
            .setTitle(pair.name)
            .setMultiChoiceItems(arrayOf(activity.getString(R.string.pair_auto_files)), booleanArrayOf(pair.autoFiles)) { _, _, on ->
                pairs.setAutoFiles(pair.deviceId, on)
            }
            .setNeutralButton(R.string.pair_remove) { _, _ -> confirmRemove(pair) }
            .setPositiveButton(R.string.close) { _, _ -> showList() }
            .setOnCancelListener { showList() }
            .show()
            .also { dialog ->
                // The note under the switch, as the iPhone's list footer says it.
                dialog.listView.addFooterView(
                    android.widget.TextView(activity).apply {
                        setText(R.string.pair_auto_files_note)
                        val pad = (20 * resources.displayMetrics.density).toInt()
                        setPadding(pad, pad / 2, pad, pad / 2)
                        setTextAppearance(android.R.style.TextAppearance_Material_Body1)
                    },
                    null,
                    false,
                )
            }
    }

    private fun confirmRemove(pair: V3Pair) {
        AlertDialog.Builder(activity)
            .setTitle(activity.getString(R.string.pair_remove_title, pair.name))
            .setMessage(R.string.pair_remove_body)
            .setPositiveButton(R.string.pair_remove) { _, _ ->
                pairs.remove(pair.deviceId)
                showList()
            }
            .setNegativeButton(R.string.cancel) { _, _ -> showList() }
            .show()
    }

    /** Scans briefly, keeps the receivers that take v3, and pairs with the one the user picks. */
    @SuppressLint("MissingPermission")
    private fun pairNearby() {
        if (BleRadio.PERMISSIONS.any { activity.checkSelfPermission(it) != PackageManager.PERMISSION_GRANTED }) {
            activity.requestPermissions(BleRadio.PERMISSIONS.toTypedArray(), REQUEST_PERMISSIONS)
            return
        }
        val looking =
            AlertDialog.Builder(activity)
                .setMessage(R.string.pair_looking)
                .setNegativeButton(R.string.cancel) { _, _ -> job?.cancel() }
                .setCancelable(false)
                .show()
        job =
            activity.lifecycleScope.launch {
                val found = try {
                    nearbyPairable()
                } catch (e: CancellationException) {
                    throw e
                } catch (e: Exception) {
                    Log.i(TAG, "pair scan failed: $e")
                    emptyList()
                } finally {
                    looking.dismiss()
                }
                if (found.isEmpty()) {
                    AlertDialog.Builder(activity).setMessage(R.string.pair_none_found).setPositiveButton(R.string.close, null).show()
                    return@launch
                }
                AlertDialog.Builder(activity)
                    .setTitle(R.string.pair_choose)
                    .setItems(found.map { it.second }.toTypedArray()) { _, i -> pairWith(found[i].first) }
                    .setNegativeButton(R.string.cancel, null)
                    .show()
            }
    }

    /** Receivers seen in 4 s, strongest first, that serve INFO: (device, name). At most four are asked. */
    @SuppressLint("MissingPermission")
    private suspend fun nearbyPairable(): List<Pair<BluetoothDevice, String>> {
        val seen = LinkedHashMap<String, org.bledrop.ble.DiscoveredReceiver>()
        withTimeoutOrNull(4_000) { sender.scan().collect { seen[it.device.address] = it } }
        val out = ArrayList<Pair<BluetoothDevice, String>>()
        for (r in seen.values.sortedByDescending { it.rssi }.take(4)) {
            try {
                withContext(Dispatchers.IO) {
                    sender.connect(r.device).use { conn ->
                        if (conn.has(V3Sender.INFO)) {
                            out += r.device to String(conn.read(org.bledrop.Gatt.NAME), Charsets.UTF_8)
                        }
                    }
                }
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                Log.i(TAG, "pair probe ${r.device.address} failed: $e")
            }
        }
        return out
    }

    @SuppressLint("MissingPermission")
    private fun pairWith(device: BluetoothDevice) {
        job =
            activity.lifecycleScope.launch {
                var name = device.address
                val outcome =
                    try {
                        withContext(Dispatchers.IO) {
                            sender.connect(device).use { conn ->
                                name = String(conn.read(org.bledrop.Gatt.NAME), Charsets.UTF_8)
                                V3Sender.pair(conn, pairs, senderName(), first = null) { askCode(it) }.outcome
                            }
                        }
                    } catch (e: CancellationException) {
                        throw e
                    } catch (e: Exception) {
                        Log.i(TAG, "pairing with $name failed: $e")
                        "failed"
                    }
                Log.i(TAG, "pairing with $name: $outcome")
                if (outcome == "cancelled") return@launch
                val paired = outcome == "paired"
                AlertDialog.Builder(activity)
                    .setTitle(activity.getString(if (paired) R.string.v3_paired_title else R.string.v3_pair_failed_title, name))
                    .setMessage(if (paired) R.string.v3_paired_body else R.string.v3_pair_failed_body)
                    .setPositiveButton(R.string.done, null)
                    .show()
            }
    }

    /** The code the receiver shows, as typed; null when the user cancels. */
    private suspend fun askCode(name: String): String? =
        askPairCode(
            activity,
            CodeQuestion(
                activity.getString(R.string.pair_type_title, name),
                activity.getString(R.string.pair_type_body),
                activity.getString(R.string.pair_action),
            ),
        )

    private fun senderName(): String =
        Settings.Global.getString(activity.contentResolver, "device_name")?.takeIf { it.isNotBlank() } ?: Build.MODEL

    private companion object {
        const val TAG = "bledrop-v3"
        const val REQUEST_PERMISSIONS = 31
    }
}
