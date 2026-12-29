package com.lfn.launcher

import android.app.ActivityManager
import android.content.Intent
import android.os.Build
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.StandardMethodCodec

class MainActivity : FlutterActivity() {
    private var questionNotifications: AgentQuestionNotifications? = null
    private var appInstaller: AndroidAppInstaller? = null
    private var assetCopyChannel: AndroidAssetCopyChannel? = null
    private var fileExportChannel: AndroidFileExportChannel? = null
    private var generationServiceChannel: MethodChannel? = null
    private var diagnosticChannel: MethodChannel? = null
    private val generationOwner = Any()
    private var imageShareChannel: AndroidImageShareChannel? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        val messenger = flutterEngine.dartExecutor.binaryMessenger
        diagnosticChannel = MethodChannel(
            messenger,
            "com.lfn.launcher/diagnostics",
            StandardMethodCodec.INSTANCE,
            messenger.makeBackgroundTaskQueue(),
        ).apply {
            setMethodCallHandler { call, result ->
                if (call.method != "recentExits") {
                    result.notImplemented()
                } else if (Build.VERSION.SDK_INT < Build.VERSION_CODES.R) {
                    result.success(emptyList<Any>())
                } else {
                    // Query only on explicit diagnostics export. Never collect trace
                    // streams, process descriptions or application state payloads.
                    try {
                        val manager = getSystemService(ACTIVITY_SERVICE) as ActivityManager
                        val exits = manager.getHistoricalProcessExitReasons(packageName, 0, 12)
                            .filter { it.processName == packageName }
                            .map {
                                mapOf(
                                    "timestampMs" to it.timestamp,
                                    "reason" to it.reason,
                                    "status" to it.status,
                                    "pssKb" to it.pss,
                                    "rssKb" to it.rss,
                                    "importance" to it.importance,
                                )
                            }
                        result.success(exits)
                    } catch (_: RuntimeException) {
                        result.error("unavailable", null, null)
                    }
                }
            }
        }
        imageShareChannel = AndroidImageShareChannel(this, flutterEngine.dartExecutor.binaryMessenger)
        questionNotifications = AgentQuestionNotifications(this, flutterEngine.dartExecutor.binaryMessenger)
        fileExportChannel = AndroidFileExportChannel(
            this,
            flutterEngine.dartExecutor.binaryMessenger,
        )
        assetCopyChannel = AndroidAssetCopyChannel(
            this,
            flutterEngine.dartExecutor.binaryMessenger,
        )
        appInstaller = AndroidAppInstaller(
            this,
            flutterEngine.dartExecutor.binaryMessenger,
        )
        generationServiceChannel = MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            GENERATION_SERVICE_CHANNEL,
        ).apply {
            setMethodCallHandler { call, result ->
                try {
                    val serviceIntent = Intent(
                        this@MainActivity,
                        GenerationForegroundService::class.java,
                    )
                    when (call.method) {
                        "start" -> {
                            serviceIntent.action = GenerationForegroundService.ACTION_START
                            val enhanced = call.argument<Boolean>(GenerationForegroundService.EXTRA_ENHANCED) == true
                            if (enhanced) {
                                serviceIntent.putExtra(GenerationForegroundService.EXTRA_ENHANCED, true)
                                populateForegroundExtras(serviceIntent, call)
                            }
                            dispatchForegroundService(serviceIntent)
                            enhancedGenerationOwner = if (enhanced) generationOwner else null
                            result.success(null)
                        }
                        "update" -> {
                            GenerationForegroundService.updateActiveNotification(
                                title = call.argument<String>("title"),
                                text = call.argument<String>("text"),
                                progress = call.argument<Number>("progress")?.toInt(),
                                max = call.argument<Number>("max")?.toInt(),
                                indeterminate = call.argument<Boolean>("indeterminate"),
                            )
                            result.success(null)
                        }
                        "stop" -> {
                            // stopService goes straight to onDestroy, not onStartCommand.
                            stopService(serviceIntent)
                            enhancedGenerationOwner = null
                            result.success(null)
                        }
                        else -> result.notImplemented()
                    }
                } catch (error: Exception) {
                    result.error(
                        "generation_service_failed",
                        error.message ?: "Unable to update generation service",
                        null,
                    )
                }
            }
        }
        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            MEDIA_CHANNEL,
        ).setMethodCallHandler { call, result ->
            when (call.method) {
                "saveImageFromPath" -> {
                    val sourcePath = call.argument<String>("sourcePath")
                    val fileName = call.argument<String>("fileName")
                    val mimeType = call.argument<String>("mimeType") ?: "image/png"
                    if (sourcePath.isNullOrBlank() || fileName.isNullOrBlank()) {
                        result.error(
                            "invalid_arguments",
                            "sourcePath and fileName are required",
                            null,
                        )
                        return@setMethodCallHandler
                    }
                    fileExportChannel?.saveImageToPictures(
                        sourcePath = sourcePath,
                        displayName = fileName,
                        mimeType = mimeType,
                        result = result,
                    ) ?: result.error(
                        "export_unavailable",
                        "Android file exporter is unavailable",
                        null,
                    )
                }
                else -> result.notImplemented()
            }
        }
    }

    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (appInstaller?.onActivityResult(requestCode) == true) return
        fileExportChannel?.onActivityResult(requestCode, resultCode, data)
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        imageShareChannel?.accept(intent)
        questionNotifications?.onNewIntent(intent)
    }

    override fun onDestroy() {
        diagnosticChannel?.setMethodCallHandler(null)
        diagnosticChannel = null
        imageShareChannel?.dispose()
        imageShareChannel = null
        questionNotifications?.dispose()
        questionNotifications = null
        appInstaller?.dispose()
        appInstaller = null
        assetCopyChannel?.dispose()
        assetCopyChannel = null
        fileExportChannel?.dispose()
        fileExportChannel = null
        generationServiceChannel?.setMethodCallHandler(null)
        if (enhancedGenerationOwner === generationOwner && shouldDestroyEngineWithHost()) {
            // The original mode is stopped by its owners, not by this Activity.
            enhancedGenerationOwner = null
            runCatching {
                stopService(Intent(this, GenerationForegroundService::class.java))
            }.onFailure { android.util.Log.w("GenerationFgService", "Failed to stop service", it) }
        }
        generationServiceChannel = null
        super.onDestroy()
    }

    private fun dispatchForegroundService(serviceIntent: Intent) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            startForegroundService(serviceIntent)
        } else {
            startService(serviceIntent)
        }
    }

    private fun populateForegroundExtras(serviceIntent: Intent, call: MethodCall) {
        call.argument<String>("title")?.let {
            serviceIntent.putExtra(GenerationForegroundService.EXTRA_TITLE, it)
        }
        call.argument<String>("text")?.let {
            serviceIntent.putExtra(GenerationForegroundService.EXTRA_TEXT, it)
        }
        call.argument<Number>("progress")?.toInt()?.let {
            serviceIntent.putExtra(GenerationForegroundService.EXTRA_PROGRESS, it)
        }
        call.argument<Number>("max")?.toInt()?.let {
            serviceIntent.putExtra(GenerationForegroundService.EXTRA_MAX, it)
        }
        call.argument<Boolean>("indeterminate")?.let {
            serviceIntent.putExtra(GenerationForegroundService.EXTRA_INDETERMINATE, it)
        }
    }

    private companion object {
        // Only keep an identity token, never an Activity reference. A later
        // start supersedes any previous host's right to stop on destruction.
        var enhancedGenerationOwner: Any? = null
        const val MEDIA_CHANNEL = "com.lfn.launcher/media_store"
        const val GENERATION_SERVICE_CHANNEL =
            "com.lfn.launcher/generation_service"
    }
}
