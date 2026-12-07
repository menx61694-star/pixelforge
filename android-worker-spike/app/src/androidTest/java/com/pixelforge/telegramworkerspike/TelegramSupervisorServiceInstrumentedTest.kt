package com.pixelforge.telegramworkerspike

import android.content.Context
import android.content.Intent
import android.os.SystemClock
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import org.junit.After
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith

@RunWith(AndroidJUnit4::class)
class TelegramSupervisorServiceInstrumentedTest {
    private val context: Context
        get() = InstrumentationRegistry.getInstrumentation().targetContext

    @After
    fun stopServiceAfterTest() {
        context.stopService(Intent(context, TelegramSupervisorService::class.java))
        waitUntilStopped()
    }

    @Test
    fun foregroundSupervisorStartsAndStopsCleanly() {
        val serviceIntent = Intent(context, TelegramSupervisorService::class.java)

        context.startForegroundService(serviceIntent)
        assertTrue(
            "Supervisor should enter its running state after foreground start",
            waitUntilRunning()
        )

        assertTrue(
            "stopService should accept the supervisor stop request",
            context.stopService(serviceIntent)
        )
        assertTrue(
            "Supervisor should clear its running state after destruction",
            waitUntilStopped()
        )
        assertFalse(TelegramSupervisorService.isRunning)
    }

    private fun waitUntilRunning(): Boolean = waitForState { TelegramSupervisorService.isRunning }

    private fun waitUntilStopped(): Boolean = waitForState { !TelegramSupervisorService.isRunning }

    private fun waitForState(condition: () -> Boolean): Boolean {
        val deadline = SystemClock.elapsedRealtime() + STATE_TIMEOUT_MS
        while (SystemClock.elapsedRealtime() < deadline) {
            InstrumentationRegistry.getInstrumentation().waitForIdleSync()
            if (condition()) return true
            SystemClock.sleep(POLL_INTERVAL_MS)
        }
        return condition()
    }

    private companion object {
        const val STATE_TIMEOUT_MS = 10_000L
        const val POLL_INTERVAL_MS = 100L
    }
}
