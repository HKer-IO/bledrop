package org.bledrop.app

import android.app.Application
import android.content.Context
import android.util.Log
import java.io.File
import java.security.KeyStore

/** Runs once per process, whatever started it (the home screen, a share, the receive service). */
class SidepassApp : Application() {
    override fun onCreate() {
        super.onCreate()
        OldKeys.drop(this)
    }
}

/**
 * What builds before v3 kept and v3 reads no more: the sender's ML-DSA key and pins, the
 * receiver's P-256 and ML-KEM keys (each an EncryptedFile, and two plain files older still),
 * the EncryptedFile keyset and the Keystore key under it. Deleted, so no private key is left
 * unused on the phone. Only these names; one that is not there is no error.
 */
object OldKeys {
    val files = listOf(
        "mldsa.key.enc", "pins.json.enc", "recv-p256.pub.enc", "recv-p256.sk.enc", "recv-mlkem.key.enc",
        "mldsa.key", "pins.json",
    )
    private const val KEYSET_PREFS = "__androidx_security_crypto_encrypted_file_pref__"
    private const val MASTER_KEY = "_androidx_security_master_key_"

    /** Deletes [files] from [dir]: the names deleted. */
    fun dropFiles(dir: File): List<String> = files.filter { File(dir, it).let { f -> f.isFile && f.delete() } }

    fun drop(context: Context) {
        val gone = dropFiles(context.filesDir).toMutableList()
        if (File(context.applicationInfo.dataDir, "shared_prefs/$KEYSET_PREFS.xml").exists() &&
            context.deleteSharedPreferences(KEYSET_PREFS)
        ) {
            gone += KEYSET_PREFS
        }
        try {
            val store = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
            if (store.containsAlias(MASTER_KEY)) {
                store.deleteEntry(MASTER_KEY)
                gone += MASTER_KEY
            }
        } catch (e: Exception) {
            Log.w("bledrop", "old Keystore key not removed: $e")
        }
        if (gone.isNotEmpty()) Log.i("bledrop", "removed what came before v3: $gone")
    }
}
