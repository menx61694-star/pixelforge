package com.pixelforge.telegramworkerspike

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.Service
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.IBinder
import android.os.PowerManager
import java.util.concurrent.Executors
import java.util.concurrent.ScheduledExecutorService
import java.util.concurrent.TimeUnit

/**
 * Foreground supervisor service for the Telegram worker mediator.
 *
 * Keeps the service alive with an immediate persistent "Server Ready" notification
 * and a bounded six-hour partial wake lock. When the device is paired with the
 * PixelForge backend (stored in Android Keystore-backed SecretVault), sends a
 * 60-second heartbeat to report online availability without touching job leases.
 */
class TelegramSupervisorService : Service() {
    private var wakeLock: PowerManager.WakeLock? = null
    private var heartbeatScheduler: ScheduledExecutorService? = null
    private lateinit var workerClient: WorkerApiClient

    override fun onCreate() {
        super.onCreate()
        isRunning = true
        workerClient = WorkerApiClient(SecretVault(this))
        createNotificationChannel()
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (intent?.action == ACTION_STOP) {
            stopHeartbeatLoop()
            releaseWakeLock()
            stopForeground(STOP_FOREGROUND_REMOVE)
            stopSelf(startId)
            return START_NOT_STICKY
        }

        val statusText = intent?.getStringExtra(EXTRA_STATUS_TEXT)
            ?.takeIf { it.isNotBlank() }
            ?: DEFAULT_STATUS_TEXT
        val notification = buildNotification(statusText)

        if (intent?.action == ACTION_UPDATE_STATUS && isRunning) {
            getSystemService(NotificationManager::class.java)
                .notify(NOTIFICATION_ID, notification)
            return START_NOT_STICKY
        }

        acquireWakeLock()

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            startForeground(
                NOTIFICATION_ID,
                notification,
                ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC
            )
        } else {
            startForeground(NOTIFICATION_ID, notification)
        }
        startHeartbeatLoopIfPaired()
        return START_NOT_STICKY
    }

    override fun onTimeout(startId: Int, fgsType: Int) {
        // Android 15+ dataSync services have a shared six-hour/24-hour budget.
        // Stop cleanly on timeout; never attempt an automatic restart.
        stopHeartbeatLoop()
        releaseWakeLock()
        stopForeground(STOP_FOREGROUND_REMOVE)
        stopSelf(startId)
    }

    override fun onDestroy() {
        stopHeartbeatLoop()
        releaseWakeLock()
        isRunning = false
        super.onDestroy()
    }

    override fun onBind(intent: Intent?): IBinder? = null

    private fun startHeartbeatLoopIfPaired() {
        if (heartbeatScheduler != null) return
        if (!workerClient.isPaired()) return
        val appVersion = runCatching {
            packageManager.getPackageInfo(packageName, 0).versionName.orEmpty()
        }.getOrDefault("")
        val scheduler = Executors.newSingleThreadScheduledExecutor { runnable ->
            Thread(runnable, "pf-telegram-heartbeat").apply { isDaemon = true }
        }
        heartbeatScheduler = scheduler
        scheduler.scheduleWithFixedDelay(
            {
                if (!isRunning || !workerClient.isPaired()) return@scheduleWithFixedDelay
                val result = workerClient.sendHeartbeat(appVersion)
                if (!isRunning) return@scheduleWithFixedDelay
                val statusText = if (result.isSuccess) {
                    "Server Ready · backend online"
                } else {
                    "Server Ready · retrying backend heartbeat"
                }
                runCatching {
                    getSystemService(NotificationManager::class.java)
                        .notify(NOTIFICATION_ID, buildNotification(statusText))
                }
            },
            0L,
            HEARTBEAT_INTERVAL_SECONDS,
            TimeUnit.SECONDS
        )
    }

    private fun stopHeartbeatLoop() {
        heartbeatScheduler?.shutdownNow()
        heartbeatScheduler = null
    }

    private fun buildNotification(statusText: String): Notification {
        val builder = Notification.Builder(this, CHANNEL_ID)
            .setSmallIcon(android.R.drawable.stat_notify_sync)
            .setContentTitle("PixelForge Telegram Supervisor")
            .setContentText(statusText)
            .setCategory(Notification.CATEGORY_SERVICE)
            .setOngoing(true)
            .setOnlyAlertOnce(true)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            builder.setForegroundServiceBehavior(Notification.FOREGROUND_SERVICE_IMMEDIATE)
        }
        return builder.build()
    }

    private fun acquireWakeLock() {
        runCatching {
            val existing = wakeLock
            if (existing?.isHeld == true) return
            val powerManager = getSystemService(PowerManager::class.java) ?: return
            wakeLock = powerManager.newWakeLock(
                PowerManager.PARTIAL_WAKE_LOCK,
                "PixelForge:TelegramSupervisor"
            ).apply {
                setReferenceCounted(false)
                // Bounded to Android 15's six-hour dataSync budget.
                acquire(MAX_WAKE_LOCK_MS)
            }
        }
    }

    private fun releaseWakeLock() {
        runCatching {
            if (wakeLock?.isHeld == true) {
                wakeLock?.release()
            }
        }
        wakeLock = null
    }

    private fun createNotificationChannel() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val channel = NotificationChannel(
                CHANNEL_ID,
                "Telegram worker status",
                NotificationManager.IMPORTANCE_LOW
            ).apply {
                description = "Visible status while the user-started worker supervisor is active"
                setShowBadge(false)
            }
            getSystemService(NotificationManager::class.java)
                .createNotificationChannel(channel)
        }
    }

    companion object {
        const val ACTION_STOP = "com.pixelforge.telegramworkerspike.STOP_SUPERVISOR"
        const val ACTION_UPDATE_STATUS = "com.pixelforge.telegramworkerspike.UPDATE_SUPERVISOR_STATUS"
        const val EXTRA_STATUS_TEXT = "status_text"
        private const val DEFAULT_STATUS_TEXT = "Server Ready · lifecycle test only · no queue activity"
        private const val CHANNEL_ID = "telegram_worker_supervisor"
        private const val NOTIFICATION_ID = 4107
        private const val HEARTBEAT_INTERVAL_SECONDS = 60L
        private const val MAX_WAKE_LOCK_MS = 6L * 60L * 60L * 1000L

        @Volatile
        var isRunning: Boolean = false
            private set
    }
}
