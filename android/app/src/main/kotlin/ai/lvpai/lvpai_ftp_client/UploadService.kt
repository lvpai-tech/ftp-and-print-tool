package ai.lvpai.lvpai_ftp_client

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.os.PowerManager

class UploadService : Service() {
    private var wakeLock: PowerManager.WakeLock? = null

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        try {
            val notification = notification()
            if (Build.VERSION.SDK_INT >= 29) {
                startForeground(NOTIFICATION_ID, notification, ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC)
            } else {
                startForeground(NOTIFICATION_ID, notification)
            }
            if (wakeLock == null) {
                wakeLock = getSystemService(PowerManager::class.java)
                    .newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "$packageName:upload").apply {
                        setReferenceCounted(false)
                        acquire()
                    }
            }
            running = true
            if (intent == null) {
                // A restarted process must reopen an authorized workstation.
                restartCheck = Runnable { stopSelf() }.also {
                    main.postDelayed(it, 120_000)
                }
            }
            val engine = UploadEngine.get(this)
            if (UploadEngine.activity == null) {
                // Allow rebuilding the restored workstation without an Activity.
                // Inactive does not let Dart start a new foreground service.
                engine.lifecycleChannel.appIsInactive()
            }
            UploadEngine.serviceChanged(true)
            return START_STICKY
        } catch (error: RuntimeException) {
            stopSelf(startId)
            return START_NOT_STICKY
        }
    }

    override fun onTimeout(startId: Int, fgsType: Int) {
        stopSelf()
    }

    override fun onDestroy() {
        confirmRestart()
        wakeLock?.let { if (it.isHeld) it.release() }
        wakeLock = null
        running = false
        UploadEngine.serviceChanged(false)
        super.onDestroy()
    }

    @Suppress("DEPRECATION")
    private fun notification(): Notification {
        val channelId = "workstation_upload"
        val builder = if (Build.VERSION.SDK_INT >= 26) {
            getSystemService(NotificationManager::class.java).createNotificationChannel(
                NotificationChannel(channelId, "后台收图与上传", NotificationManager.IMPORTANCE_LOW),
            )
            Notification.Builder(this, channelId)
        } else {
            Notification.Builder(this).setPriority(Notification.PRIORITY_LOW)
        }
        val open = Intent(this, MainActivity::class.java)
            .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TOP)
        return builder
            .setContentTitle("帧集快拍正在收图或上传")
            .setContentText("点按返回工作台查看进度或暂停监听")
            .setSmallIcon(android.R.drawable.stat_sys_upload)
            .setContentIntent(PendingIntent.getActivity(this, 0, open, PendingIntent.FLAG_IMMUTABLE))
            .setOngoing(true)
            .build()
    }

    internal companion object {
        const val NOTIFICATION_ID = 7421
        var running = false
            private set
        private val main = Handler(Looper.getMainLooper())
        private var restartCheck: Runnable? = null

        fun confirmRestart() {
            restartCheck?.let { main.removeCallbacks(it) }
            restartCheck = null
        }
    }
}
