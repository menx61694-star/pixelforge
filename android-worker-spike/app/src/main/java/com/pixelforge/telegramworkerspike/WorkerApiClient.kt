package com.pixelforge.telegramworkerspike

import org.json.JSONObject
import java.io.BufferedReader
import java.io.InputStreamReader
import java.net.HttpURLConnection
import java.net.URL

/**
 * Minimal HTTPS client for the PixelForge telegram-worker Edge Function.
 *
 * Security invariants:
 * - Accepts HTTPS URLs only (TLS certificate verification enabled).
 * - Never embeds or accepts a Supabase service-role key.
 * - Worker bearer token is stored only in Android Keystore-backed SecretVault.
 * - Authorization headers, raw tokens, and lease secrets are never logged.
 */
class WorkerApiClient(private val vault: SecretVault) {
    fun isPaired(): Boolean {
        return runCatching {
            val url = vault.get(KEY_WORKER_BASE_URL)
            val token = vault.get(KEY_WORKER_TOKEN)
            !url.isNullOrBlank() && url.startsWith("https://") && !token.isNullOrBlank()
        }.getOrDefault(false)
    }

    fun sendHeartbeat(appVersion: String): Result<String> {
        return runCatching {
            val baseUrl = validatedBaseUrl()
            val token = vault.get(KEY_WORKER_TOKEN)
                ?: throw IllegalStateException("Worker device is not paired")
            val payload = JSONObject().put("app_version", appVersion.take(40))
            val response = postJson("$baseUrl?action=heartbeat", payload, token)
            if (response.code !in 200..299) {
                throw IllegalStateException("HTTP ${response.code}")
            }
            response.body
        }
    }

    fun claimNextJob(): Result<JSONObject?> {
        return runCatching {
            val baseUrl = validatedBaseUrl()
            val token = vault.get(KEY_WORKER_TOKEN)
                ?: throw IllegalStateException("Worker device is not paired")
            val response = postJson("$baseUrl?action=claim", JSONObject(), token)
            if (response.code !in 200..299) {
                throw IllegalStateException("HTTP ${response.code}")
            }
            val parsed = JSONObject(response.body)
            if (parsed.isNull("job")) null else parsed.optJSONObject("job")
        }
    }

    fun pairDevice(baseUrl: String, challenge: String, deviceLabel: String, appVersion: String): Result<String> {
        return runCatching {
            val normalized = normalizeHttpsBaseUrl(baseUrl)
            val payload = JSONObject()
                .put("challenge", challenge.trim())
                .put("device_label", deviceLabel.trim())
                .put("app_version", appVersion.take(40))
            val response = postJson("$normalized?action=pair", payload, bearerToken = null)
            if (response.code !in 200..299) {
                throw IllegalStateException("HTTP ${response.code}")
            }
            val parsed = JSONObject(response.body)
            val deviceId = parsed.getString("device_id")
            val workerToken = parsed.getString("worker_token")
            vault.put(KEY_WORKER_BASE_URL, normalized)
            vault.put(KEY_WORKER_DEVICE_ID, deviceId)
            vault.put(KEY_WORKER_TOKEN, workerToken)
            deviceId
        }
    }

    fun clearPairing() {
        vault.remove(KEY_WORKER_BASE_URL)
        vault.remove(KEY_WORKER_DEVICE_ID)
        vault.remove(KEY_WORKER_TOKEN)
    }

    private fun validatedBaseUrl(): String {
        val raw = vault.get(KEY_WORKER_BASE_URL)
            ?: throw IllegalStateException("Worker URL is not configured")
        return normalizeHttpsBaseUrl(raw)
    }

    private fun normalizeHttpsBaseUrl(raw: String): String {
        val trimmed = raw.trim().trimEnd('/')
        require(trimmed.startsWith("https://")) { "Worker endpoint must use HTTPS" }
        val parsed = URL(trimmed)
        require(parsed.protocol == "https" && parsed.host.isNotBlank()) {
            "Invalid HTTPS worker endpoint"
        }
        require(parsed.userInfo.isNullOrEmpty() && parsed.query.isNullOrEmpty()) {
            "Worker endpoint must not contain credentials or query parameters"
        }
        return trimmed
    }

    private data class HttpResult(val code: Int, val body: String)

    private fun postJson(urlString: String, body: JSONObject, bearerToken: String?): HttpResult {
        val connection = (URL(urlString).openConnection() as HttpURLConnection).apply {
            requestMethod = "POST"
            connectTimeout = CONNECT_TIMEOUT_MS
            readTimeout = READ_TIMEOUT_MS
            doOutput = true
            useCaches = false
            setRequestProperty("Content-Type", "application/json")
            setRequestProperty("Accept", "application/json")
            if (!bearerToken.isNullOrBlank()) {
                setRequestProperty("Authorization", "Bearer $bearerToken")
            }
        }
        try {
            val bytes = body.toString().toByteArray(Charsets.UTF_8)
            connection.setFixedLengthStreamingMode(bytes.size)
            connection.outputStream.use { it.write(bytes) }
            val statusCode = connection.responseCode
            val stream = if (statusCode in 200..299) connection.inputStream else connection.errorStream
            val responseText = if (stream != null) {
                BufferedReader(InputStreamReader(stream, Charsets.UTF_8)).use { it.readText() }
            } else {
                ""
            }
            return HttpResult(statusCode, responseText)
        } finally {
            connection.disconnect()
        }
    }

    companion object {
        const val KEY_WORKER_BASE_URL = "worker_base_url"
        const val KEY_WORKER_DEVICE_ID = "worker_device_id"
        const val KEY_WORKER_TOKEN = "worker_token"
        private const val CONNECT_TIMEOUT_MS = 30_000
        private const val READ_TIMEOUT_MS = 120_000
    }
}
