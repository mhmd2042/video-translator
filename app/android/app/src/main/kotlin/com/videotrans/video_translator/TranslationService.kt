package com.videotrans.video_translator

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.os.Build
import android.os.IBinder
import androidx.core.app.NotificationCompat
import androidx.core.content.ContextCompat

/**
 * Foreground service that keeps the app process alive while a video is
 * being processed, so Android (and MIUI on Redmi in particular) does not
 * kill transcription/translation/burn when the user leaves the app or
 * turns the screen off.
 *
 * Honest limits (also told to the user in the app):
 *  * A foreground service strongly reduces kills, but MIUI can still kill
 *    the process in extreme cases (aggressive battery saver, "swipe away"
 *    with MIUI's lock-task behaviour, or a device restart).
 *  * "Autostart" is a separate MIUI setting the user must enable by hand:
 *    Settings > Apps > Video Translator > Autostart.
 *  * The service only runs while a job is actually processing; it stops
 *    as soon as the queue is empty or every job is paused/cancelled.
 */
class TranslationService : Service() {

    companion object {
        const val CHANNEL_ID = "translation_progress"
        const val NOTIFICATION_ID = 1001
        const val EXTRA_TITLE = "title"
        const val EXTRA_TEXT = "text"
        const val EXTRA_PROGRESS = "progress"

        fun start(context: Context, title: String, text: String, progress: Int) {
            val intent = Intent(context, TranslationService::class.java).apply {
                putExtra(EXTRA_TITLE, title)
                putExtra(EXTRA_TEXT, text)
                putExtra(EXTRA_PROGRESS, progress)
            }
            ContextCompat.startForegroundService(context, intent)
        }

        /** Updates the already-shown notification without touching the service lifecycle. */
        fun updateProgress(context: Context, title: String, text: String, progress: Int) {
            createChannel(context)
            val nm = context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
            nm.notify(NOTIFICATION_ID, buildNotification(context, title, text, progress))
        }

        fun stop(context: Context) {
            context.stopService(Intent(context, TranslationService::class.java))
        }

        fun createChannel(context: Context) {
            if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return
            val nm = context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
            if (nm.getNotificationChannel(CHANNEL_ID) != null) return
            val channel = NotificationChannel(
                CHANNEL_ID,
                "تقدم الترجمة",
                NotificationManager.IMPORTANCE_LOW,
            ).apply {
                description = "إشعار ثابت يظهر تقدم ترجمة الفيديو أثناء العمل في الخلفية"
            }
            nm.createNotificationChannel(channel)
        }

        fun buildNotification(
            context: Context,
            title: String,
            text: String,
            progress: Int,
        ): Notification {
            val openApp = Intent(context, MainActivity::class.java).apply {
                flags = Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP
            }
            val pending = PendingIntent.getActivity(
                context,
                0,
                openApp,
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
            )
            val contentText = if (progress >= 0) "$text • $progress%" else text
            return NotificationCompat.Builder(context, CHANNEL_ID)
                .setContentTitle(title)
                .setContentText(contentText)
                .setSmallIcon(android.R.drawable.stat_sys_download)
                .setContentIntent(pending)
                .setOngoing(true)
                .setOnlyAlertOnce(true)
                .setProgress(100, progress.coerceIn(0, 100), progress < 0)
                .build()
        }
    }

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        createChannel(this)
        val title = intent?.getStringExtra(EXTRA_TITLE) ?: "مترجم الفيديو"
        val text = intent?.getStringExtra(EXTRA_TEXT) ?: "جارٍ ترجمة الفيديو..."
        val progress = intent?.getIntExtra(EXTRA_PROGRESS, 0) ?: 0
        startForeground(NOTIFICATION_ID, buildNotification(this, title, text, progress))
        return START_NOT_STICKY
    }

    override fun onDestroy() {
        stopForeground(STOP_FOREGROUND_REMOVE)
        super.onDestroy()
    }
}
