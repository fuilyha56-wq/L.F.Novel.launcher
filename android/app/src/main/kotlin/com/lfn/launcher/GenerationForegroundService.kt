package com.lfn.launcher

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.net.wifi.WifiManager
import android.os.Build
import android.os.IBinder
import android.os.PowerManager
import android.util.Log

/** Lets generation, Agent runs, image processing and cloud backups go on in the background. */
class GenerationForegroundService : Service() {
    companion object {
        private const val logTag = "ForegroundTask"
        private const val channelId = "image_generation"
        private const val notificationId = 4101
        private const val wakeLockTimeoutMs = 6L * 60L * 60L * 1000L
        private const val imageProcessingTask = "imageProcessing"
        private const val cloudBackupTask = "cloudBackup"

        /** What the notification names. Empty once every task has ended. */
        private var tasks = emptySet<String>()

        /** Enhanced mode enables WifiLock and throttled progress notification updates. */
        private var enhanced = false
        private var currentTitle: String? = null
        private var currentText: String? = null
        private var currentProgress: Int? = null
        private var currentMax: Int? = null
        private var currentIndeterminate: Boolean = false

        /** The service while it is in the foreground. */
        private var active: GenerationForegroundService? = null

        /** Called when Android ends the service before its tasks have ended. */
        var onInterrupted: (() -> Unit)? = null

        fun start(
            context: Context,
            tasks: Set<String>,
            enhanced: Boolean = false,
            title: String? = null,
            text: String? = null,
            progress: Int? = null,
            max: Int? = null,
            indeterminate: Boolean? = null,
        ) {
            val intent = Intent(context, GenerationForegroundService::class.java)
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                context.startForegroundService(intent)
            } else {
                context.startService(intent)
            }
            this.tasks = tasks
            this.enhanced = enhanced
            resetNotificationState()
            if (enhanced) {
                applyNotificationValues(
                    title = title,
                    hasTitle = title != null,
                    text = text,
                    hasText = text != null,
                    progress = progress,
                    hasProgress = progress != null,
                    max = max,
                    hasMax = max != null,
                    indeterminate = indeterminate,
                    hasIndeterminate = indeterminate != null,
                )
            }
        }

        fun update(tasks: Set<String>) {
            this.tasks = tasks
            active?.showTasks()
        }

        fun updateActiveNotification(
            title: String?,
            text: String?,
            progress: Int?,
            max: Int?,
            indeterminate: Boolean?,
        ): Boolean {
            if (!enhanced) return false
            val instance = active ?: return false
            applyNotificationValues(
                title = title,
                hasTitle = title != null,
                text = text,
                hasText = text != null,
                progress = progress,
                hasProgress = progress != null,
                max = max,
                hasMax = max != null,
                indeterminate = indeterminate,
                hasIndeterminate = indeterminate != null,
            )
            instance.showTasks()
            return true
        }

        fun stop() {
            tasks = emptySet()
            enhanced = false
            resetNotificationState()
            // Android kills an app that stops a service on its way to the foreground.
            // Such a service finds no tasks when it arrives and stops itself.
            active?.finish()
        }

        private fun resetNotificationState() {
            currentTitle = null
            currentText = null
            currentProgress = null
            currentMax = null
            currentIndeterminate = false
        }

        private fun applyNotificationValues(
            title: String?,
            hasTitle: Boolean,
            text: String?,
            hasText: Boolean,
            progress: Int?,
            hasProgress: Boolean,
            max: Int?,
            hasMax: Boolean,
            indeterminate: Boolean?,
            hasIndeterminate: Boolean,
        ) {
            if (hasTitle) {
                currentTitle = title
            }
            if (hasText) {
                currentText = text
            }
            if (hasProgress) {
                currentProgress = if (progress != null && progress >= 0) progress else null
            }
            if (hasMax) {
                currentMax = if (max != null && max > 0) max else null
            }
            if (hasIndeterminate) {
                currentIndeterminate = indeterminate == true
            }
            if ((hasProgress || hasMax) && !hasIndeterminate && currentProgress != null && currentMax != null) {
                currentIndeterminate = false
            }
        }
    }

    private var wakeLock: PowerManager.WakeLock? = null
    private var wifiLock: WifiManager.WifiLock? = null

    override fun onCreate() {
        super.onCreate()
        createNotificationChannel()
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        try {
            startForeground(notificationId, buildNotification())
        } catch (error: IllegalStateException) {
            // Android 12 refuses this in the background, Android 15 also after the
            // daily limit.
            Log.w(logTag, "The service may not enter the foreground", error)
            interrupt()
            return START_NOT_STICKY
        }
        active = this
        if (tasks.isEmpty()) {
            finish()
        } else {
            acquireWakeLock()
            if (enhanced) acquireWifiLock() else releaseWifiLock()
        }
        return START_NOT_STICKY
    }

    /** Android 15 kills the app unless the service stops at its daily limit. */
    override fun onTimeout(startId: Int, fgsType: Int) {
        Log.w(logTag, "The service has reached its daily limit")
        interrupt()
    }

    private fun interrupt() {
        finish()
        onInterrupted?.invoke()
    }

    private fun finish() {
        active = null
        stopSelf()
    }

    override fun onDestroy() {
        if (active === this) active = null
        releaseLocks()
        super.onDestroy()
    }

    override fun onBind(intent: Intent?): IBinder? = null

    private fun releaseLocks() {
        try {
            wakeLock?.takeIf { it.isHeld }?.release()
        } catch (error: Exception) {
            Log.w(logTag, "Failed to release WakeLock", error)
        } finally {
            wakeLock = null
        }
        releaseWifiLock()
    }

    private fun releaseWifiLock() {
        try {
            wifiLock?.takeIf { it.isHeld }?.release()
        } catch (error: Exception) {
            Log.w(logTag, "Failed to release WifiLock", error)
        } finally {
            wifiLock = null
        }
    }

    private fun acquireWakeLock() {
        try {
            if (wakeLock?.isHeld == true) return
            val powerManager = getSystemService(POWER_SERVICE) as? PowerManager ?: return
            wakeLock = powerManager.newWakeLock(
                PowerManager.PARTIAL_WAKE_LOCK,
                "$packageName:image_generation",
            ).apply {
                setReferenceCounted(false)
                if (enhanced) acquire(wakeLockTimeoutMs) else acquire()
            }
        } catch (error: Exception) {
            Log.w(logTag, "Failed to acquire WakeLock", error)
        }
    }

    private fun acquireWifiLock() {
        try {
            if (wifiLock?.isHeld == true) return
            val wifiManager = applicationContext.getSystemService(WIFI_SERVICE) as? WifiManager
                ?: return
            val mode = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                WifiManager.WIFI_MODE_FULL_LOW_LATENCY
            } else {
                @Suppress("DEPRECATION")
                WifiManager.WIFI_MODE_FULL_HIGH_PERF
            }
            wifiLock = wifiManager.createWifiLock(mode, "$packageName:image_generation_wifi").apply {
                setReferenceCounted(false)
                acquire()
            }
        } catch (error: Exception) {
            Log.w(logTag, "Failed to acquire WifiLock", error)
        }
    }

    private fun createNotificationChannel() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return
        val manager = getSystemService(NotificationManager::class.java) ?: return
        val channel = NotificationChannel(
            channelId,
            getString(R.string.generation_notification_channel),
            NotificationManager.IMPORTANCE_LOW,
        ).apply {
            description = getString(R.string.generation_notification_channel_description)
            setShowBadge(false)
        }
        manager.createNotificationChannel(channel)
    }

    private fun showTasks() {
        try {
            val manager = getSystemService(NotificationManager::class.java)
            manager?.notify(notificationId, buildNotification())
        } catch (error: Exception) {
            Log.w(logTag, "Failed to update foreground notification", error)
        }
    }

    private fun buildNotification(): Notification {
        val launchIntent = packageManager.getLaunchIntentForPackage(packageName)
        val contentIntent = launchIntent?.let {
            PendingIntent.getActivity(
                this,
                0,
                it.addFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP),
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
            )
        }
        val builder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            Notification.Builder(this, channelId)
        } else {
            @Suppress("DEPRECATION")
            Notification.Builder(this)
        }
        val (defaultTitle, defaultText) = when {
            tasks.size > 1 ->
                R.string.combined_notification_title to
                    R.string.combined_notification_text
            cloudBackupTask in tasks ->
                R.string.cloud_backup_notification_title to
                    R.string.cloud_backup_notification_text
            imageProcessingTask in tasks ->
                R.string.image_processing_notification_title to
                    R.string.image_processing_notification_text
            else ->
                R.string.generation_notification_title to
                    R.string.generation_notification_text
        }
        val title = if (enhanced) {
            currentTitle?.takeIf { it.isNotBlank() } ?: getString(defaultTitle)
        } else {
            getString(defaultTitle)
        }
        val text = if (enhanced) {
            currentText?.takeIf { it.isNotBlank() } ?: getString(defaultText)
        } else {
            getString(defaultText)
        }
        builder
            .setSmallIcon(R.drawable.ic_generation_notification)
            .setContentTitle(title)
            .setContentText(text)
            .setContentIntent(contentIntent)
            .setCategory(Notification.CATEGORY_PROGRESS)
            .setOngoing(true)
            .setOnlyAlertOnce(true)
            .setShowWhen(false)

        if (enhanced) {
            val progress = currentProgress
            val max = currentMax
            if (currentIndeterminate) {
                builder.setProgress(0, 0, true)
            } else if (progress != null && max != null && max > 0) {
                builder.setProgress(max, progress.coerceIn(0, max), false)
            }
        }

        return builder.build()
    }
}
