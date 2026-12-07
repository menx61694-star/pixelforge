package com.pixelforge.telegramworkerspike

import android.app.NotificationManager
import android.content.Context
import android.content.Intent
import android.os.SystemClock
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith

@RunWith(AndroidJUnit4::class)
class TelegramSupervisorNotificationInstrumentedTest {
    private val context: Context
        get() = InstrumentationRegistry.getInstrumentation().targetContext

    private val notificationManager: NotificationManager
        get() = context.getSystemService(NotificationManager::class.java)

    @After
    fun cleanup() {
        context.stopService(Intent(context, TelegramSupervisorService::class.java))
        waitForNotification(false)
    }

    @Test
    fun foregroundStartPublishesPersistentServerReadyNotification() {
        context.startForegroundService(Intent(context, TelegramSupervisorService::class.java))

        val notification = waitForNotification(true)
        assertNotNull("Foreground start must publish its status notification", notification)
        assertEquals(
            "PixelForge Telegram Supervisor",
            notification!!.notification.extras.getCharSequence("android.title").toString()
        )
        assertTrue(
            notification.notification.extras
                .getCharSequence("android.text")
                .toString()
                .contains("Server Ready")
        )
        assertTrue("Supervisor notification must be ongoing", notification.notification.flags and
            android.app.Notification.FLAG_ONGOING_EVENT != 0)
    }

    private fun waitForNotification(present: Boolean): android.service.notification.StatusBarNotification? {
        val deadline = SystemClock.elapsedRealtime() + 10_000L
        while (SystemClock.elapsedRealtime() < deadline) {
            InstrumentationRegistry.getInstrumentation().waitForIdleSync()
            val current = notificationManager.activeNotifications
                .firstOrNull { it.id == NOTIFICATION_ID }
            if ((current != null) == present) return current
            SystemClock.sleep(100L)
        }
        return notificationManager.activeNotifications.firstOrNull { it.id == NOTIFICATION_ID }
    }

    private companion object {
        const val NOTIFICATION_ID = 4107
    }
}
