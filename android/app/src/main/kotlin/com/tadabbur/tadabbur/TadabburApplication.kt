package com.tadabbur.tadabbur

import android.app.Application
import android.content.Context
import android.util.Log
import java.io.File
import java.security.KeyStore

class TadabburApplication : Application() {
    // Runs before content providers, so before Firebase starts.
    override fun attachBaseContext(base: Context) {
        super.attachBaseContext(base)
        try {
            FirebaseSessionRepair.runOnce(this)
        } catch (e: Exception) {
            // Never block startup. Tried again on the next launch.
            Log.w("SessionRepair", "skipped: ${e.javaClass.simpleName}")
        }
    }
}

/**
 * Clears a Firebase session that was restored from another install.
 *
 * Firebase Auth encrypts its saved session with an Android Keystore key.
 * Earlier versions let Android back up the encrypted files, but the key
 * can't be backed up. After a restore Firebase can neither read the old
 * session nor save a new one, so every launch created another account.
 *
 * Only files whose key is missing are removed; they are unreadable
 * anyway. Runs once per install, since backup_rules.xml stops it from
 * happening again.
 */
private object FirebaseSessionRepair {
    private const val CRYPTO_PREFS = "com.google.firebase.auth.api.crypto."
    private const val SESSION_PREFS = "com.google.firebase.auth.api.Store."
    private const val KEY_ALIAS = "firebear_main_key_id_for_storage_crypto."

    fun runOnce(context: Context) {
        // noBackupFilesDir, so a restored install still gets checked.
        val done = File(context.noBackupFilesDir, "firebase_session_checked")
        if (done.exists()) return

        val sessions = File(context.applicationInfo.dataDir, "shared_prefs")
            .list().orEmpty()
            .filter { it.startsWith(CRYPTO_PREFS) && it.endsWith(".xml") }
            .map { it.removePrefix(CRYPTO_PREFS).removeSuffix(".xml") }

        if (sessions.isNotEmpty()) {
            val keys = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
            for (id in sessions) {
                if (keys.containsAlias(KEY_ALIAS + id)) continue
                context.deleteSharedPreferences(CRYPTO_PREFS + id)
                context.deleteSharedPreferences(SESSION_PREFS + id)
                Log.i("SessionRepair", "removed an unreadable session")
            }
        }
        done.createNewFile()
    }
}
