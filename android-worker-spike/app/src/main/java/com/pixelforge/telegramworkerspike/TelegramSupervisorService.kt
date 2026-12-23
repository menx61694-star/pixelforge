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

/**
 * Lifecycle-only supervisor spike.
 *
 * This service intentionally does not poll Supabase, start Telethon transfers,
 * or claim jobs. It exists to validate explicit user-started foreground-service
 * behavior before adding the production queue protocol.
 */
class TelegramSupervisorService : Service() {
    private var wakeLock: PowerManager.WakeLock? = null

    override fun onCreate() {
        super.onCreate()
        isRunning = true
        createNotificationChannel()
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (intent?.action == ACTION_STOP) {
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
        return START_NOT_STICKY
    }

    override fun onTimeout(startId: Int, fgsType: Int) {
        // Android 15+ dataSync services have a shared six-hour/24-hour budget.
        // This spike stops immediately on timeout; it never tries to restart itself.
        releaseWakeLock()
        stopForeground(STOP_FOREGROUND_REMOVE)
        stopSelf(startId)
    }

    override fun onDestroy() {
        releaseWakeLock()
        isRunning = false
        super.onDestroy()
    }

    override fun onBind(intent: Intent?): IBinder? = null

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
        private const val MAX_WAKE_LOCK_MS = 6L * 60L * 60L * 1000L

        @Volatile
        var isRunning: Boolean = false
            private set
    }
}
