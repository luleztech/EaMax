package com.eamax

import android.content.Intent
import android.os.Bundle
import com.eamax.player.EamaxRadioPlayer
import com.eamax.player.EamaxStreamPlayer
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors

class MainActivity : FlutterActivity() {
    private var streamPlayer: EamaxStreamPlayer? = null
    private var radioPlayer: EamaxRadioPlayer? = null

    /** Disk / SQLite / PackageManager / KeyStore work must never run on the UI thread (ANR). */
    private val ioExecutor: ExecutorService = Executors.newSingleThreadExecutor()

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        enableScreenshotBlocking()
        // Pre-load the CA-store check off the UI thread so later checks hit the cache.
        ioExecutor.execute { runCatching { CaptureProtection.warmUp() } }
    }

    override fun onDestroy() {
        ioExecutor.shutdown()
        super.onDestroy()
    }

    /** Runs [block] on the IO thread and delivers the result on the main thread. */
    private fun <T> runOffMain(
        result: MethodChannel.Result,
        errorCode: String? = null,
        block: () -> T?,
    ) {
        try {
            ioExecutor.execute {
                val outcome = runCatching(block)
                runOnUiThread {
                    try {
                        outcome.fold(
                            onSuccess = { result.success(it) },
                            onFailure = {
                                if (errorCode != null) result.error(errorCode, it.message, null)
                                else result.success(null)
                            },
                        )
                    } catch (_: Exception) {
                        // Flutter engine may already be detached.
                    }
                }
            }
        } catch (_: java.util.concurrent.RejectedExecutionException) {
            try {
                result.success(null)
            } catch (_: Exception) {
            }
        }
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        streamPlayer?.detach()
        streamPlayer = EamaxStreamPlayer(this, flutterEngine).also { it.attach() }
        radioPlayer?.detach()
        radioPlayer = EamaxRadioPlayer(this, flutterEngine).also { it.attach() }

        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "com.eamax/security_guard",
        ).setMethodCallHandler { call, result ->
            when (call.method) {
                "findCaptureApps" -> runOffMain(result) {
                    CaptureProtection.findEnabledCaptureApps(this).map {
                        mapOf("packageName" to it.packageName, "label" to it.label)
                    }
                }
                "openCaptureAppSettings" -> {
                    val id = call.argument<String>("packageName")
                    try {
                        ioExecutor.execute {
                            val known = id != null && CaptureProtection.findEnabledCaptureApps(this)
                                .any { it.packageName == id }
                            runOnUiThread {
                                try {
                                    if (!known || id == null) {
                                        result.error("invalid_package", "No active capture threat found", null)
                                        return@runOnUiThread
                                    }
                                    val intent = when (id) {
                                        CaptureProtection.ID_SYSTEM_PROXY ->
                                            Intent(android.provider.Settings.ACTION_WIRELESS_SETTINGS)
                                        CaptureProtection.ID_USER_CA ->
                                            Intent(android.provider.Settings.ACTION_SECURITY_SETTINGS)
                                        else -> Intent(
                                            android.provider.Settings.ACTION_APPLICATION_DETAILS_SETTINGS,
                                            android.net.Uri.parse("package:$id"),
                                        )
                                    }
                                    runCatching { startActivity(intent) }
                                        .onSuccess { result.success(null) }
                                        .onFailure { result.error("settings_failed", it.message, null) }
                                } catch (_: Exception) {
                                }
                            }
                        }
                    } catch (_: java.util.concurrent.RejectedExecutionException) {
                        result.success(null)
                    }
                }
                else -> result.notImplemented()
            }
        }

        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "com.eamax/app_data",
        ).setMethodCallHandler { call, result ->
            when (call.method) {
                "readLegacyRnUserId" -> runOffMain(result) {
                    RnAsyncStorageUserId.readUserId(this)
                }
                "readStableUserId" -> runOffMain(result) {
                    StableUserIdentity.read(this)
                }
                "persistStableUserId" -> {
                    val id = call.argument<String>("userId")?.trim().orEmpty()
                    runOffMain<Any?>(result, errorCode = "persist_failed") {
                        if (id.isNotEmpty()) StableUserIdentity.persist(this, id)
                        null
                    }
                }
                else -> result.notImplemented()
            }
        }
    }

    override fun cleanUpFlutterEngine(flutterEngine: FlutterEngine) {
        streamPlayer?.detach()
        streamPlayer = null
        radioPlayer?.detach()
        radioPlayer = null
        super.cleanUpFlutterEngine(flutterEngine)
    }
}
