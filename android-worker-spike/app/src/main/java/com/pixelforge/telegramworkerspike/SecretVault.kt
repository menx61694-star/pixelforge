package com.pixelforge.telegramworkerspike

import android.content.Context
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyPermanentlyInvalidatedException
import android.security.keystore.KeyProperties
import android.util.Base64
import java.io.ByteArrayOutputStream
import java.nio.ByteBuffer
import java.security.GeneralSecurityException
import java.security.KeyStore
import javax.crypto.AEADBadTagException
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec

/**
 * Encrypted local vault for the isolated Android spike.
 *
 * AES-256-GCM keys are non-exportable and held by Android Keystore. Values are stored
 * only in app-private preferences. V2 ciphertext authenticates the preference name as
 * AAD, preventing encrypted values from being swapped between keys.
 *
 * Legacy ciphertext (the original IV || ciphertext format) is read once and migrated
 * to V2 so existing on-device Telegram sessions are not needlessly invalidated.
 */
class SecretVault(context: Context) {
    private val prefs = context.applicationContext.getSharedPreferences(
        "telegram_worker_secrets",
        Context.MODE_PRIVATE
    )

    @Synchronized
    fun put(name: String, value: String) {
        require(name.isNotBlank() && name.length <= MAX_NAME_LENGTH) { "Invalid vault key" }
        require(value.toByteArray(Charsets.UTF_8).size <= MAX_VALUE_BYTES) { "Vault value is too large" }

        val cipher = Cipher.getInstance(TRANSFORMATION)
        cipher.init(Cipher.ENCRYPT_MODE, getOrCreateKey())
        cipher.updateAAD(name.toByteArray(Charsets.UTF_8))
        val ciphertext = cipher.doFinal(value.toByteArray(Charsets.UTF_8))
        val packed = VERSION_V2 + cipher.iv + ciphertext
        check(
            prefs.edit()
                .putString(name, Base64.encodeToString(packed, Base64.NO_WRAP))
                .commit()
        ) { "Unable to persist encrypted value" }
    }

    @Synchronized
    fun get(name: String): String? {
        require(name.isNotBlank() && name.length <= MAX_NAME_LENGTH) { "Invalid vault key" }
        val encoded = prefs.getString(name, null) ?: return null

        try {
            val packed = Base64.decode(encoded, Base64.NO_WRAP)
            val isV2 = packed.size > VERSION_V2.size &&
                VERSION_V2.indices.all { packed[it] == VERSION_V2[it] }
            val offset = if (isV2) VERSION_V2.size else 0
            require(packed.size > offset + IV_LENGTH + TAG_LENGTH_BYTES) {
                "Encrypted value is invalid"
            }

            val iv = packed.copyOfRange(offset, offset + IV_LENGTH)
            val ciphertext = packed.copyOfRange(offset + IV_LENGTH, packed.size)
            val cipher = Cipher.getInstance(TRANSFORMATION)
            cipher.init(
                Cipher.DECRYPT_MODE,
                getExistingKey(),
                GCMParameterSpec(TAG_BITS, iv)
            )
            if (isV2) cipher.updateAAD(name.toByteArray(Charsets.UTF_8))
            val plaintext = cipher.doFinal(ciphertext)
            val value = String(plaintext, Charsets.UTF_8)

            // Migrate old IV || ciphertext entries to name-bound V2 format.
            if (!isV2) put(name, value)
            return value
        } catch (error: KeyPermanentlyInvalidatedException) {
            invalidateVault()
            throw VaultDataUnavailableException(
                "Device Keystore key was invalidated; Telegram sign-in is required again.",
                error
            )
        } catch (error: AEADBadTagException) {
            removeCorruptEntry(name)
            throw VaultDataUnavailableException(
                "Encrypted vault entry failed authentication and was discarded.",
                error
            )
        } catch (error: GeneralSecurityException) {
            throw VaultDataUnavailableException("Unable to decrypt vault entry.", error)
        } catch (error: IllegalArgumentException) {
            removeCorruptEntry(name)
            throw VaultDataUnavailableException(
                "Encrypted vault entry is malformed and was discarded.",
                error
            )
        }
    }

    @Synchronized
    fun remove(name: String) {
        prefs.edit().remove(name).commit()
    }

    @Synchronized
    fun clearAll() {
        check(prefs.edit().clear().commit()) { "Unable to clear encrypted preferences" }
        val keyStore = KeyStore.getInstance(ANDROID_KEYSTORE).apply { load(null) }
        keyStore.deleteEntry(KEY_ALIAS)
    }

    private fun getExistingKey(): SecretKey {
        val keyStore = KeyStore.getInstance(ANDROID_KEYSTORE).apply { load(null) }
        return keyStore.getKey(KEY_ALIAS, null) as? SecretKey
            ?: throw VaultDataUnavailableException(
                "Keystore key is missing; encrypted values cannot be recovered."
            )
    }

    private fun getOrCreateKey(): SecretKey {
        val keyStore = KeyStore.getInstance(ANDROID_KEYSTORE).apply { load(null) }
        (keyStore.getKey(KEY_ALIAS, null) as? SecretKey)?.let { return it }

        // Never silently replace a missing key while ciphertext still exists.
        if (prefs.all.isNotEmpty()) {
            throw VaultDataUnavailableException(
                "Keystore key is missing; clear the vault and sign in again."
            )
        }

        val generator = KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, ANDROID_KEYSTORE)
        generator.init(
            KeyGenParameterSpec.Builder(
                KEY_ALIAS,
                KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT
            )
                .setKeySize(256)
                .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
                .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
                .setRandomizedEncryptionRequired(true)
                .build()
        )
        return generator.generateKey()
    }

    private fun removeCorruptEntry(name: String) {
        prefs.edit().remove(name).commit()
    }

    private fun invalidateVault() {
        prefs.edit().clear().commit()
        val keyStore = KeyStore.getInstance(ANDROID_KEYSTORE).apply { load(null) }
        keyStore.deleteEntry(KEY_ALIAS)
    }

    private companion object {
        const val ANDROID_KEYSTORE = "AndroidKeyStore"
        const val KEY_ALIAS = "pixelforge_telegram_spike_key"
        const val TRANSFORMATION = "AES/GCM/NoPadding"
        const val IV_LENGTH = 12
        const val TAG_BITS = 128
        const val TAG_LENGTH_BYTES = 16
        const val MAX_NAME_LENGTH = 64
        const val MAX_VALUE_BYTES = 64 * 1024
        val VERSION_V2 = byteArrayOf(0x50, 0x46, 0x56, 0x32) // "PFV2"
    }
}

class VaultDataUnavailableException(
    message: String,
    cause: Throwable? = null
) : GeneralSecurityException(message, cause)
