package com.pixelforge.telegramworkerspike

import android.app.Activity
import android.Manifest
import android.content.Intent
import android.content.pm.PackageManager
import android.os.Build
import android.os.Bundle
import android.os.PowerManager
import android.provider.Settings
import android.view.WindowManager
import android.view.ViewGroup
import android.widget.Button
import android.widget.EditText
import android.widget.LinearLayout
import android.widget.ScrollView
import android.widget.TextView
import com.chaquo.python.Python
import com.chaquo.python.android.AndroidPlatform
import org.json.JSONObject
import java.util.concurrent.Executors

class MainActivity : Activity() {
    private val executor = Executors.newSingleThreadExecutor()
    private var isBusy = false
    private lateinit var vault: SecretVault
    private lateinit var status: TextView
    private lateinit var apiId: EditText
    private lateinit var apiHash: EditText
    private lateinit var phone: EditText
    private lateinit var loginCode: EditText
    private lateinit var twoFactor: EditText
    private lateinit var twoFactorLabel: TextView

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        window.setFlags(WindowManager.LayoutParams.FLAG_SECURE, WindowManager.LayoutParams.FLAG_SECURE)
        vault = SecretVault(this)
        buildScreen()
        restoreSavedConnection()
    }

    private fun buildScreen() {
        val content = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setPadding(28, 32, 28, 32)
        }
        fun field(hintText: String, secret: Boolean = false): EditText =
            EditText(this).apply {
                hint = hintText
                textSize = 16f
                if (secret) {
                    inputType = android.text.InputType.TYPE_CLASS_TEXT or
                        android.text.InputType.TYPE_TEXT_VARIATION_PASSWORD
                    transformationMethod = android.text.method.PasswordTransformationMethod.getInstance()
                    importantForAutofill = android.view.View.IMPORTANT_FOR_AUTOFILL_NO
                }
                content.addView(this, ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT)
            }
        fun action(label: String, task: () -> Unit) {
            content.addView(Button(this).apply {
                text = label
                setOnClickListener { task() }
            }, ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT)
        }

        content.addView(TextView(this).apply {
            text = "PixelForge Telegram MTProto Test"
            textSize = 22f
        })
        content.addView(TextView(this).apply {
            text = "Credentials and login stay on this device. Never share OTP, API Hash, or session."
            textSize = 13f
        })
        apiId = field("Telegram API ID")
        apiHash = field("Telegram API Hash", secret = true)
        phone = field("Phone number with country code, e.g. +91…")
        loginCode = field("Telegram login code", secret = true)
        twoFactorLabel = TextView(this).apply {
            text = "Telegram 2-step verification password (only if requested)"
            textSize = 13f
            visibility = android.view.View.GONE
        }
        content.addView(twoFactorLabel)
        twoFactor = field("2-step verification password", secret = true).apply {
            visibility = android.view.View.GONE
        }

        action("1. Save credentials securely & connect") { connectAndSave() }
        action("2. Send Telegram login code") { requestCode() }
        action("3. Verify login code") { verifyCode() }
        action("4. Verify 2-step password") { verifyTwoFactor() }
        action("5. Test authenticated MTProto connection") { testMtproto() }
        action("6. Upload + download 32 KiB test file (Saved Messages)") { testFileTransfer() }
        action("Start Server Ready (foreground lifecycle test)") { requestPermissionAndStartSupervisor() }
        action("Stop Server Ready supervisor") { stopSupervisor() }
        action("Allow uninterrupted background run (battery settings)") { openBatteryOptimizationSettings() }
        action("Disconnect & clear saved secrets") { disconnectAndClear() }

        status = TextView(this).apply {
            text = "Waiting. No Telegram connection has been made yet."
            textSize = 15f
            setPadding(0, 24, 0, 24)
        }
        content.addView(status)

        val scroll = ScrollView(this).apply { addView(content) }
        setContentView(scroll)
    }

    private fun restoreSavedConnection() {
        try {
            val savedId = vault.get(KEY_API_ID) ?: return
            val savedHash = vault.get(KEY_API_HASH) ?: return
            apiId.setText(savedId)
            val savedSession = vault.get(KEY_SESSION).orEmpty()
            setStatus("Checking encrypted Telegram connection…")
            runPython("connection_status") { statusResult ->
                val current = JSONObject(statusResult)
                if (current.optBoolean("ok") && current.optBoolean("connected")) {
                    val authorized = current.optBoolean("authorized")
                    updateSupervisorNotification(authorized)
                    setStatus(
                        "Connected: true\nAuthorized: $authorized\nReused existing live session. No chats or messages were accessed."
                    )
                    return@runPython
                }
                setStatus("Reconnecting with encrypted on-device credentials…")
                runPython("connect", savedId, savedHash, savedSession) { result ->
                    val json = JSONObject(result)
                    val authorized = json.optBoolean("authorized")
                    if (json.optBoolean("ok")) updateSupervisorNotification(authorized)
                    setStatus(if (json.optBoolean("ok")) {
                        "Connected: ${json.optBoolean("connected")}\nAuthorized: $authorized\nNo chats or messages were accessed."
                    } else "Connection failed: ${json.optString("code")}")
                }
            }
        } catch (_: Exception) {
            apiHash.text.clear()
            setStatus("Saved Telegram credentials are unavailable or failed integrity checks. Clear the local vault and sign in again.")
        }
    }

    private fun connectAndSave() {
        val id = apiId.text.toString().trim()
        val hash = apiHash.text.toString().trim()
        apiHash.text.clear()
        if (id.isBlank() || hash.length != 32) {
            setStatus("Enter a valid API ID and 32-character API Hash.")
            return
        }
        val savedSession = try {
            vault.get(KEY_SESSION).orEmpty()
        } catch (_: Exception) {
            setStatus("Saved session is unavailable. Clear the local vault and sign in again.")
            return
        }
        setStatus("Connecting to Telegram…")
        runPython("connect", id, hash, savedSession) { result ->
            val json = JSONObject(result)
            if (json.optBoolean("ok")) {
                try {
                    vault.put(KEY_API_ID, id)
                    vault.put(KEY_API_HASH, hash)
                } catch (_: Exception) {
                    setStatus("Encrypted credential storage failed. Disconnect and clear the local vault before retrying.")
                    return@runPython
                }
                setStatus("MTProto transport connected. Account authorized: ${json.optBoolean("authorized")}.\nNext: send login code if not authorized.")
            } else setStatus("Connection failed: ${json.optString("code")}")
        }
    }

    private fun requestCode() {
        val number = phone.text.toString().trim()
        if (number.isBlank()) {
            setStatus("Enter your phone number with country code.")
            return
        }
        setStatus("Requesting Telegram login code…")
        runPython("request_code", number) { result ->
            val json = JSONObject(result)
            setStatus(if (json.optBoolean("ok")) {
                "Code request accepted by Telegram. Check your Telegram app/SMS as directed by Telegram, then enter the code here."
            } else "Code request failed: ${json.optString("code")}")
        }
    }

    private fun verifyCode() {
        val code = loginCode.text.toString().trim()
        if (code.isBlank()) {
            setStatus("Enter the login code inside this app.")
            return
        }
        setStatus("Verifying login code…")
        runPython("verify_code", code) { result ->
            loginCode.text.clear()
            handleAuthResult(result)
        }
    }

    private fun verifyTwoFactor() {
        val password = twoFactor.text.toString()
        if (password.isBlank()) {
            setStatus("Enter the 2-step verification password inside this app.")
            return
        }
        setStatus("Verifying 2-step password…")
        runPython("verify_2fa", password) { result ->
            twoFactor.text.clear()
            handleAuthResult(result)
        }
    }

    private fun handleAuthResult(result: String) {
        val json = JSONObject(result)
        when {
            json.optBoolean("requires_2fa") -> {
                twoFactorLabel.visibility = android.view.View.VISIBLE
                twoFactor.visibility = android.view.View.VISIBLE
                setStatus("Telegram requires 2-step verification. Enter the password in the field above.")
            }
            json.optBoolean("ok") && json.optBoolean("authorized") -> {
                val session = json.optString("session")
                if (session.isNotBlank()) {
                    try {
                        vault.put(KEY_SESSION, session)
                    } catch (_: Exception) {
                        setStatus("Telegram authorized, but encrypted session storage failed. Disconnect and clear local data; do not use this device as a worker yet.")
                        return
                    }
                }
                twoFactorLabel.visibility = android.view.View.GONE
                twoFactor.visibility = android.view.View.GONE
                loginCode.text.clear()
                setStatus("Telegram account authorization PASS. Session encrypted and saved on this device.")
            }
            else -> setStatus("Authentication failed: ${json.optString("code")}")
        }
    }

    private fun testMtproto() {
        setStatus("Testing authenticated Telegram MTProto access…")
        runPython("test_authorized_connection") { result ->
            val json = JSONObject(result)
            setStatus(if (json.optBoolean("ok") && json.optString("mtproto") == "PASS") {
                "MTProto: PASS\nConnected and authorized. No chats or messages were enumerated."
            } else "MTProto test failed: ${json.optString("code")}")
        }
    }

    private fun testFileTransfer() {
        setStatus(
            "This sends a temporary 32 KiB test file to your own Telegram Saved Messages, " +
                "downloads it, checks SHA-256, then attempts to delete the Telegram test message. " +
                "No existing chats or files are accessed."
        )
        runPython("test_file_transfer", applicationContext.filesDir.absolutePath) { result ->
            val json = JSONObject(result)
            setStatus(if (json.optBoolean("ok")) {
                "File transfer: PASS\nUpload: ${json.optString("upload")}\n" +
                    "Download: ${json.optString("download")}\nIntegrity: ${json.optString("integrity")}\n" +
                    "Bytes: ${json.optInt("bytes")}\nSHA-256: ${json.optString("sha256")}\n" +
                    "Temporary Telegram test message was deleted where Telegram accepted the delete request."
            } else {
                "File transfer failed: ${json.optString("code")}\n" +
                    "If upload completed before failure, check Saved Messages for a temporary test file."
            })
        }
    }

    private fun openBatteryOptimizationSettings() {
        val powerManager = getSystemService(PowerManager::class.java)
        if (powerManager != null && powerManager.isIgnoringBatteryOptimizations(packageName)) {
            setStatus("Battery optimization is already disabled for this app.")
            return
        }
        try {
            startActivity(Intent(Settings.ACTION_IGNORE_BATTERY_OPTIMIZATION_SETTINGS))
            setStatus("Find PixelForge Worker Spike and set battery usage to Unrestricted to avoid Doze interruptions.")
        } catch (error: Exception) {
            setStatus("Could not open battery settings: ${error.javaClass.simpleName}")
        }
    }

    private fun updateSupervisorNotification(authorized: Boolean) {
        if (!TelegramSupervisorService.isRunning) return
        runCatching {
            val statusText = if (authorized) {
                "Server Ready · Telegram authorized · lifecycle test only"
            } else {
                "Server Ready · Telegram sign-in needed · lifecycle test only"
            }
            val intent = Intent(this, TelegramSupervisorService::class.java).apply {
                action = TelegramSupervisorService.ACTION_UPDATE_STATUS
                putExtra(TelegramSupervisorService.EXTRA_STATUS_TEXT, statusText)
            }
            startService(intent)
        }
    }

    private fun requestPermissionAndStartSupervisor() {
        if (Build.VERSION.SDK_INT >= 33 &&
            checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED
        ) {
            requestPermissions(
                arrayOf(Manifest.permission.POST_NOTIFICATIONS),
                REQUEST_POST_NOTIFICATIONS
            )
            return
        }
        startSupervisor()
    }

    override fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray
    ) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        if (requestCode == REQUEST_POST_NOTIFICATIONS) {
            if (grantResults.firstOrNull() == PackageManager.PERMISSION_GRANTED) {
                startSupervisor()
            } else {
                setStatus("Notification permission denied. Server Ready was not started; enable notifications to run the visible foreground-service test.")
            }
        }
    }

    private fun startSupervisor() {
        try {
            val intent = Intent(this, TelegramSupervisorService::class.java)
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                startForegroundService(intent)
            } else {
                startService(intent)
            }
            setStatus("Server Ready supervisor requested. It keeps the foreground service alive; queue polling is the next milestone.")
        } catch (error: Exception) {
            setStatus("Could not start foreground supervisor: ${error.javaClass.simpleName}")
        }
    }

    private fun stopSupervisor() {
        val stopped = stopService(Intent(this, TelegramSupervisorService::class.java))
        setStatus(if (stopped) {
            "Server Ready supervisor stop requested."
        } else {
            "Supervisor is not running."
        })
    }

    private fun disconnectAndClear() {
        setStatus("Disconnecting and clearing encrypted credentials/session…")
        runPython("disconnect") {
            try {
                vault.clearAll()
            } catch (_: Exception) {
                setStatus("Disconnected, but local vault cleanup could not be confirmed. Do not share this device; retry clearing app data from Android Settings.")
                return@runPython
            }
            apiId.text.clear()
            apiHash.text.clear()
            phone.text.clear()
            loginCode.text.clear()
            twoFactor.text.clear()
            setStatus("Disconnected. Saved API credentials and session cleared from this app.")
        }
    }

    private fun runPython(method: String, vararg args: String, callback: (String) -> Unit) {
        if (isBusy) {
            setStatus("Another Telegram operation is already running. Please wait a moment.")
            return
        }
        isBusy = true
        setControlsEnabled(false)
        executor.execute {
            val result = runCatching {
                if (!Python.isStarted()) Python.start(AndroidPlatform(applicationContext))
                val module = Python.getInstance().getModule("telethon_auth")
                module.callAttr(method, *args).toString()
            }.getOrElse { error ->
                JSONObject().put("ok", false)
                    .put("code", error.javaClass.simpleName).toString()
            }
            runOnUiThread {
                isBusy = false
                if (isFinishing || isDestroyed) return@runOnUiThread
                setControlsEnabled(true)
                callback(result)
            }
        }
    }

    private fun setControlsEnabled(enabled: Boolean) {
        status.alpha = if (enabled) 1f else 0.55f
    }

    private fun setStatus(message: String) {
        status.text = message
    }

    override fun onDestroy() {
        executor.shutdown()
        super.onDestroy()
    }

    private companion object {
        const val REQUEST_POST_NOTIFICATIONS = 4108
        const val KEY_API_ID = "telegram_api_id"
        const val KEY_API_HASH = "telegram_api_hash"
        const val KEY_SESSION = "telegram_session"
    }
}
