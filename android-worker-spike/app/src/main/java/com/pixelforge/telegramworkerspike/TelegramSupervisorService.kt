package com.pixelforge.telegramworkerspike

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.Service
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.IBinder

/**
 * Lifecycle-only supervisor spike.
 *
 * This service intentionally does not poll Supabase, start Telethon transfers,
 * or claim jobs. It exists to validate explicit user-started foreground-service
 * behavior before adding the production queue protocol.
 */
class TelegramSupervisorService : Service() {
    override fun onCreate() {
        super.onCreate()
        isRunning = true
        createNotificationChannel()
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (intent?.action == ACTION_STOP) {
            stopForeground(STOP_FOREGROUND_REMOVE)
            stopSelf(startId)
            return START_NOT_STICKY
        }

        val notification = Notification.Builder(this, CHANNEL_ID)
            .setSmallIcon(android.R.drawable.stat_notify_sync)
            .setContentTitle("PixelForge Telegram Supervisor")
            .setContentText("Server Ready · lifecycle test only · no queue activity")
            .setCategory(Notification.CATEGORY_SERVICE)
            .setOngoing(true)
            .setOnlyAlertOnce(true)
            .build()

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
        stopForeground(STOP_FOREGROUND_REMOVE)
        stopSelf(startId)
    }

    override fun onDestroy() {
        isRunning = false
        super.onDestroy()
    }

    override fun onBind(intent: Intent?): IBinder? = null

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
        private const val CHANNEL_ID = "telegram_worker_supervisor"
        private const val NOTIFICATION_ID = 4107

        @Volatile
        var isRunning: Boolean = false
            private set
    }
}
