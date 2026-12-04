package com.example.generador_qr_app

import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import android.os.Build
import android.os.SystemClock
import android.provider.Settings
import java.util.TimeZone

class MainActivity : FlutterActivity() {
    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        val officeZone = TimeZone.getTimeZone("America/Mexico_City")
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "generador_qr_app/clock")
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "sample" -> {
                        val boot = Settings.Global.getInt(contentResolver, "boot_count", -1)
                        result.success(listOf(boot, SystemClock.elapsedRealtime()))
                    }
                    "networkEpoch" -> {
                        val epoch = if (Build.VERSION.SDK_INT >= 33) {
                            try {
                                SystemClock.currentNetworkTimeClock().millis()
                            } catch (_: java.time.DateTimeException) {
                                null
                            }
                        } else null
                        result.success(epoch)
                    }
                    "officeOffset" -> {
                        val epochMs = (call.arguments as Number).toLong()
                        result.success(officeZone.getOffset(epochMs))
                    }
                    else -> result.notImplemented()
                }
            }
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "generador_qr_app/device")
            .setMethodCallHandler { call, result ->
                if (call.method == "info") {
                    result.success(mapOf("modelo" to "${Build.MANUFACTURER} ${Build.MODEL}"))
                } else {
                    result.notImplemented()
                }
            }
    }
}
