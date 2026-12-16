package com.lfn.launcher

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Intent
import android.net.wifi.WifiManager
import android.os.Build
import android.os.IBinder
import android.os.PowerManager
import android.util.Log

class GenerationForegroundService : Service() {
    companion object {
        private const val tag = "GenerationFgService"
        private const val channelId = "image_generation"
        private const val notificationId = 4101
        private const val wakeLockTimeoutMs = 6L * 60L * 60L * 1000L

        const val ACTION_START = "com.lfn.launcher.action.GENERATION_FG_START"

        const val EXTRA_ENHANCED = "enhanced"
        const val EXTRA_TITLE = "title"
        const val EXTRA_TEXT = "text"
        const val EXTRA_PROGRESS = "progress"
        const val EXTRA_MAX = "max"
        const val EXTRA_INDETERMINATE = "indeterminate"

        @Volatile
        private var activeInstance: GenerationForegroundService? = null

        fun updateActiveNotification(
            title: String?,
            text: String?,
            progress: Int?,
            max: Int?,
            indeterminate: Boolean?,
        ): Boolean {
            val instance = activeInstance ?: return false
            instance.applyNotificationValues(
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
            if (instance.isForegroundStarted) {
                instance.notifyCurrentNotification()
            }
            return true
        }
    }

    private var enhanced = false
    private var wakeLock: PowerManager.WakeLock? = null
    private var wifiLock: WifiManager.WifiLock? = null
    @Volatile
    private var isForegroundStarted = false

    private var currentTitle: String? = null
    private var currentText: String? = null
    private var currentProgress: Int? = null
    private var currentMax: Int? = null
    private var currentIndeterminate: Boolean = false

    override fun onCreate() {
        super.onCreate()
        createNotificationChannel()
        if (!ensureForegroundStarted()) stopSelf()
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (!isForegroundStarted || intent?.action != ACTION_START) {
            stopSelf(startId)
            return START_NOT_STICKY
        }
        val nextEnhanced = intent.getBooleanExtra(EXTRA_ENHANCED, false)
        val modeChanged = enhanced != nextEnhanced
        if (modeChanged) releaseLocks()
        enhanced = nextEnhanced
        // The default notification created by onCreate is static. Only an
        // explicitly enhanced session can receive subsequent progress updates.
        activeInstance = if (enhanced) this else null
        resetNotificationState()
        if (enhanced && hasNotificationExtras(intent)) applyNotificationExtras(intent)
        if (enhanced || modeChanged) notifyCurrentNotification()
        acquireWakeLock()
        if (enhanced) acquireWifiLock()
        return START_NOT_STICKY
    }

    override fun onTimeout(startId: Int, fgsType: Int) {
        Log.w(tag, "Foreground service timeout reached (startId=$startId, fgsType=$fgsType); releasing locks and stopping")
        releaseForeground()
        stopSelf()
    }

    override fun onDestroy() {
        releaseForeground()
        super.onDestroy()
    }

    private fun releaseForeground() {
        if (activeInstance === this) activeInstance = null
        releaseLocks()
        stopForegroundCompat()
        resetNotificationState()
    }

    override fun onBind(intent: Intent?): IBinder? = null

    private fun ensureForegroundStarted(): Boolean {
        if (isForegroundStarted) return true
        return try {
            startForeground(notificationId, buildNotification())
            isForegroundStarted = true
            true
        } catch (error: Exception) {
            Log.e(tag, "Failed to enter foreground state", error)
            false
        }
    }

    private fun stopForegroundCompat() {
        if (!isForegroundStarted) return
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
                stopForeground(STOP_FOREGROUND_REMOVE)
            } else {
                @Suppress("DEPRECATION")
                stopForeground(true)
            }
        } catch (error: Exception) {
            Log.w(tag, "Failed to stop foreground cleanly", error)
        } finally {
            isForegroundStarted = false
        }
    }

    private fun resetNotificationState() {
        currentTitle = null
        currentText = null
        currentProgress = null
        currentMax = null
        currentIndeterminate = false
    }

    private fun hasNotificationExtras(intent: Intent): Boolean {
        return intent.hasExtra(EXTRA_TITLE) ||
            intent.hasExtra(EXTRA_TEXT) ||
            intent.hasExtra(EXTRA_PROGRESS) ||
            intent.hasExtra(EXTRA_MAX) ||
            intent.hasExtra(EXTRA_INDETERMINATE)
    }

    private fun applyNotificationExtras(intent: Intent) {
        val hasTitle = intent.hasExtra(EXTRA_TITLE)
        val hasText = intent.hasExtra(EXTRA_TEXT)
        val hasProgress = intent.hasExtra(EXTRA_PROGRESS)
        val hasMax = intent.hasExtra(EXTRA_MAX)
        val hasIndeterminate = intent.hasExtra(EXTRA_INDETERMINATE)
        applyNotificationValues(
            title = if (hasTitle) intent.getStringExtra(EXTRA_TITLE) else null,
            hasTitle = hasTitle,
            text = if (hasText) intent.getStringExtra(EXTRA_TEXT) else null,
            hasText = hasText,
            progress = if (hasProgress) intent.getIntExtra(EXTRA_PROGRESS, -1) else null,
            hasProgress = hasProgress,
            max = if (hasMax) intent.getIntExtra(EXTRA_MAX, -1) else null,
            hasMax = hasMax,
            indeterminate = if (hasIndeterminate) intent.getBooleanExtra(EXTRA_INDETERMINATE, false) else null,
            hasIndeterminate = hasIndeterminate,
        )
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

    private fun notifyCurrentNotification() {
        try {
            val manager = getSystemService(NotificationManager::class.java)
            manager?.notify(notificationId, buildNotification())
        } catch (error: Exception) {
            Log.w(tag, "Failed to update generation notification", error)
        }
    }

    private fun releaseLocks() {
        try {
            wakeLock?.takeIf { it.isHeld }?.release()
        } catch (error: Exception) {
            Log.w(tag, "Failed to release WakeLock", error)
        } finally {
            wakeLock = null
        }
        try {
            wifiLock?.takeIf { it.isHeld }?.release()
        } catch (error: Exception) {
            Log.w(tag, "Failed to release WifiLock", error)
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
            Log.w(tag, "Failed to acquire WakeLock", error)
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
            Log.w(tag, "Failed to acquire WifiLock", error)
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
        val title = currentTitle?.takeIf { it.isNotBlank() }
            ?: getString(R.string.generation_notification_title)
        val text = currentText?.takeIf { it.isNotBlank() }
            ?: getString(R.string.generation_notification_text)
        builder
            .setSmallIcon(R.drawable.ic_generation_notification)
            .setContentTitle(title)
            .setContentText(text)
            .setContentIntent(contentIntent)
            .setCategory(Notification.CATEGORY_PROGRESS)
            .setOngoing(true)
            .setOnlyAlertOnce(true)
            .setShowWhen(false)

        val progress = currentProgress
        val max = currentMax
        if (currentIndeterminate) {
            builder.setProgress(0, 0, true)
        } else if (progress != null && max != null && max > 0) {
            builder.setProgress(max, progress.coerceIn(0, max), false)
        }

        return builder.build()
    }
}
