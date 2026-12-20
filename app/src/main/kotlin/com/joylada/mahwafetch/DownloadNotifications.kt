package com.joylada.mahwafetch

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Build
import androidx.work.ForegroundInfo
import kotlinx.coroutines.launch

internal object DownloadNotifications {
    const val CHANNEL_ID = "downloads"
    const val NOTIFICATION_ID = 0x4D47

    fun ensureChannel(context: Context) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val channel = NotificationChannel(CHANNEL_ID, "Downloads", NotificationManager.IMPORTANCE_LOW)
            context.getSystemService(NotificationManager::class.java).createNotificationChannel(channel)
        }
    }

    fun update(context: Context, batchId: String, progress: String) {
        context.getSystemService(NotificationManager::class.java)
            .notify(NOTIFICATION_ID, notification(context, batchId, progress))
    }

    fun notification(context: Context, batchId: String, progress: String = "Batch is running"): Notification {
        ensureChannel(context)
        val cancelIntent = Intent(context, BatchCancelReceiver::class.java)
            .setAction(BatchCancelReceiver.ACTION_CANCEL_BATCH)
            .putExtra(BatchWorker.EXTRA_BATCH_ID, batchId)
        val cancelPendingIntent = PendingIntent.getBroadcast(
            context,
            batchId.hashCode(),
            cancelIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
        return Notification.Builder(context, CHANNEL_ID)
            .setSmallIcon(android.R.drawable.stat_sys_download)
            .setContentTitle("CodexFetch")
            .setContentText(progress)
            .setOngoing(true)
            .addAction(android.R.drawable.ic_menu_close_clear_cancel, "Cancel", cancelPendingIntent)
            .build()
    }

    fun foregroundInfo(context: Context, batchId: String): ForegroundInfo {
        val notification = notification(context, batchId)
        return if (Build.VERSION.SDK_INT >= 29) {
            ForegroundInfo(NOTIFICATION_ID, notification, ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC)
        } else {
            ForegroundInfo(NOTIFICATION_ID, notification)
        }
    }
}

class BatchCancelReceiver : android.content.BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        val batchId = intent.getStringExtra(BatchWorker.EXTRA_BATCH_ID) ?: return
        val pending = goAsync()
        val coordinator = SchedulingCoordinatorHolder.get(context.applicationContext)
        coordinator.requestExplicitCancel(batchId)
        kotlinx.coroutines.CoroutineScope(kotlinx.coroutines.SupervisorJob() + kotlinx.coroutines.Dispatchers.IO).launch {
            try {
                coordinator.cancelBatch(batchId)
            } finally {
                pending.finish()
            }
        }
    }

    companion object {
        const val ACTION_CANCEL_BATCH = "com.joylada.mahwafetch.CANCEL_BATCH"
    }
}
