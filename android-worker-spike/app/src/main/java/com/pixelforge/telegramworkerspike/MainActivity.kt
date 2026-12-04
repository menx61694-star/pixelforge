package com.pixelforge.telegramworkerspike

import android.app.Activity
import android.os.Bundle
import android.widget.TextView
import com.chaquo.python.Python
import com.chaquo.python.android.AndroidPlatform

class MainActivity : Activity() {
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)

        val output = TextView(this).apply {
            text = "Running Python / Telethon smoke test…"
            textSize = 18f
            setPadding(32, 48, 32, 32)
        }
        setContentView(output)

        Thread {
            val result = runCatching {
                if (!Python.isStarted()) {
                    Python.start(AndroidPlatform(applicationContext))
                }
                Python.getInstance()
                    .getModule("telethon_smoke")
                    .callAttr("run", filesDir.absolutePath)
                    .toString()
            }.getOrElse { error ->
                "FAILED: ${error.javaClass.simpleName}: ${error.message}"
            }

            runOnUiThread { output.text = result }
        }.start()
    }
}
