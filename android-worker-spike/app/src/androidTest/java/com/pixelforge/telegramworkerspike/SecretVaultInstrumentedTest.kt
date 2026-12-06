package com.pixelforge.telegramworkerspike

import android.security.keystore.KeyProperties
import android.util.Base64
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import java.security.KeyStore
import javax.crypto.Cipher
import javax.crypto.spec.GCMParameterSpec
import org.junit.After
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertThrows
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith

@RunWith(AndroidJUnit4::class)
class SecretVaultInstrumentedTest {
    private val context get() = InstrumentationRegistry.getInstrumentation().targetContext
    private lateinit var vault: SecretVault

    @Before
    fun setUp() {
        vault = SecretVault(context)
        vault.clearAll()
    }

    @After
    fun tearDown() {
        vault.clearAll()
    }

    @Test
    fun encryptsAndDecryptsWithNonExportableKeystoreKey() {
        vault.put("telegram_api_hash", "sensitive-test-value")

        assertEquals("sensitive-test-value", vault.get("telegram_api_hash"))
        val keyStore = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
        val key = keyStore.getKey(KEY_ALIAS, null)
        assertNotNull(key)
        assertNull("Android Keystore key material must not be exportable", key.encoded)

        val persisted = preferences().getString("telegram_api_hash", null)
        assertNotNull(persisted)
        assertFalse(persisted!!.contains("sensitive-test-value"))
    }

    @Test
    fun ciphertextIsBoundToItsPreferenceName() {
        vault.put("first", "first-value")
        val ciphertext = preferences().getString("first", null)!!
        preferences().edit().putString("second", ciphertext).commit()

        assertThrows(VaultDataUnavailableException::class.java) {
            vault.get("second")
        }
        assertEquals("first-value", vault.get("first"))
        assertNull(preferences().getString("second", null))
    }

    @Test
    fun corruptedCiphertextFailsClosedAndIsDiscarded() {
        vault.put("telegram_session", "session-test-value")
        val original = Base64.decode(
            preferences().getString("telegram_session", null),
            Base64.NO_WRAP
        )
        original[original.lastIndex] = (original.last().toInt() xor 0x01).toByte()
        preferences().edit()
            .putString("telegram_session", Base64.encodeToString(original, Base64.NO_WRAP))
            .commit()

        assertThrows(VaultDataUnavailableException::class.java) {
            vault.get("telegram_session")
        }
        assertNull(preferences().getString("telegram_session", null))
    }

    @Test
    fun missingKeystoreKeyDoesNotSilentlyReplaceExistingCiphertext() {
        vault.put("telegram_session", "session-test-value")
        val before = preferences().getString("telegram_session", null)
        KeyStore.getInstance("AndroidKeyStore").apply {
            load(null)
            deleteEntry(KEY_ALIAS)
        }

        assertThrows(VaultDataUnavailableException::class.java) {
            vault.get("telegram_session")
        }
        assertEquals(before, preferences().getString("telegram_session", null))
        assertThrows(VaultDataUnavailableException::class.java) {
            vault.put("another_entry", "must-not-create-replacement-key")
        }
    }

    @Test
    fun legacyCiphertextIsReadAndMigratedToNameBoundV2() {
        // Create a legacy IV || ciphertext entry using the same Keystore key.
        vault.put("seed", "seed-value")
        val key = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
            .getKey(KEY_ALIAS, null)
        val cipher = Cipher.getInstance(TRANSFORMATION)
        cipher.init(Cipher.ENCRYPT_MODE, key)
        val plaintext = "legacy-session-value".toByteArray(Charsets.UTF_8)
        val legacy = cipher.iv + cipher.doFinal(plaintext)
        preferences().edit()
            .putString("legacy_session", Base64.encodeToString(legacy, Base64.NO_WRAP))
            .commit()

        assertEquals("legacy-session-value", vault.get("legacy_session"))
        val migrated = Base64.decode(
            preferences().getString("legacy_session", null),
            Base64.NO_WRAP
        )
        assertArrayEquals(VERSION_V2, migrated.copyOfRange(0, VERSION_V2.size))
        assertEquals("legacy-session-value", vault.get("legacy_session"))
    }

    @Test
    fun clearAllRemovesEncryptedPreferencesAndKeystoreKey() {
        vault.put("telegram_api_id", "12345")
        vault.put("telegram_session", "session-test-value")

        vault.clearAll()

        assertEquals(0, preferences().all.size)
        val keyStore = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
        assertNull(keyStore.getKey(KEY_ALIAS, null))
    }

    private fun preferences() =
        context.getSharedPreferences("telegram_worker_secrets", android.content.Context.MODE_PRIVATE)

    private companion object {
        const val KEY_ALIAS = "pixelforge_telegram_spike_key"
        const val TRANSFORMATION = "AES/GCM/NoPadding"
        val VERSION_V2 = byteArrayOf(0x50, 0x46, 0x56, 0x32)
    }
}
