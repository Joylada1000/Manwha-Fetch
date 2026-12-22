package com.joylada.panelist

import android.Manifest
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.content.pm.ServiceInfo
import android.os.Build
import androidx.work.ForegroundInfo
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.launch

object DownloadNotifications {
    private const val CHANNEL_ID = "downloads"
    /** Each queue slot has its own notification. */
    fun id(slot: Int): Int = 0x4D80 + slot

    fun permitted(context: Context): Boolean = Build.VERSION.SDK_INT < 33 ||
        context.checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) == PackageManager.PERMISSION_GRANTED

    fun update(context: Context, slot: Int, batchId: String, progress: String): Any? {
        context.getSystemService(NotificationManager::class.java)
            .notify(id(slot), notification(context, batchId, progress))
        return null
    }

    fun notification(context: Context, batchId: String, progress: String = "Batch is running"): Notification {
        context.getSystemService(NotificationManager::class.java)
            .createNotificationChannel(NotificationChannel(CHANNEL_ID, "Downloads", NotificationManager.IMPORTANCE_LOW))
        val cancel = PendingIntent.getBroadcast(
            context,
            batchId.hashCode(),
            Intent(context, BatchCancelReceiver::class.java)
                .setAction(BatchCancelReceiver.ACTION_CANCEL_BATCH)
                .putExtra(BatchWorker.EXTRA_BATCH_ID, batchId),
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
        return Notification.Builder(context, CHANNEL_ID)
            .setSmallIcon(android.R.drawable.stat_sys_download)
            .setContentTitle("Panelist")
            .setContentText(progress)
            .setOngoing(true)
            .addAction(android.R.drawable.ic_menu_close_clear_cancel, "Cancel", cancel)
            .build()
    }

    fun foregroundInfo(context: Context, slot: Int, batchId: String): ForegroundInfo {
        val notification = notification(context, batchId)
        return if (Build.VERSION.SDK_INT >= 29) {
            ForegroundInfo(id(slot), notification, ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC)
        } else {
            ForegroundInfo(id(slot), notification)
        }
    }
}

class BatchCancelReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        val batchId = intent.getStringExtra(BatchWorker.EXTRA_BATCH_ID) ?: return
        val pending = goAsync()
        val engine = AppEngine.get(context)
        engine.cancelledBatches += batchId
        CoroutineScope(SupervisorJob() + Dispatchers.Main).launch {
            try {
                engine.call("cancel", mapOf("batchId" to batchId))
            } finally {
                pending.finish()
            }
        }
    }

    companion object {
        const val ACTION_CANCEL_BATCH = "com.joylada.panelist.CANCEL_BATCH"
    }
}
