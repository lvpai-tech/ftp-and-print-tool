package ai.lvpai.lvpai_ftp_client

import android.Manifest
import android.app.Activity
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.os.Build
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    private var folderResult: MethodChannel.Result? = null

    override fun provideFlutterEngine(context: Context): FlutterEngine =
        UploadEngine.get(context)

    override fun shouldDestroyEngineWithHost() = false

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        UploadEngine.activity = this
    }

    override fun cleanUpFlutterEngine(flutterEngine: FlutterEngine) {
        folderResult?.success(null)
        folderResult = null
        if (UploadEngine.activity === this) UploadEngine.activity = null
        super.cleanUpFlutterEngine(flutterEngine)
    }

    fun pickUploadFolder(result: MethodChannel.Result) {
        check(folderResult == null)
        startActivityForResult(
            Intent(Intent.ACTION_OPEN_DOCUMENT_TREE).addFlags(
                Intent.FLAG_GRANT_READ_URI_PERMISSION or
                    Intent.FLAG_GRANT_PERSISTABLE_URI_PERMISSION,
            ),
            FOLDER_REQUEST,
        )
        folderResult = result
    }

    fun requestUploadNotifications() {
        if (Build.VERSION.SDK_INT >= 33 &&
            checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) !=
                PackageManager.PERMISSION_GRANTED
        ) {
            val preferences = getPreferences(Context.MODE_PRIVATE)
            if (!preferences.getBoolean("upload_notification_requested", false)) {
                preferences.edit().putBoolean("upload_notification_requested", true).apply()
                requestPermissions(arrayOf(Manifest.permission.POST_NOTIFICATIONS), 742)
            }
        }
    }

    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode != FOLDER_REQUEST) return
        val result = folderResult ?: return
        folderResult = null
        val uri = data?.data
        if (resultCode != Activity.RESULT_OK || uri == null) {
            result.success(null)
            return
        }
        try {
            contentResolver.takePersistableUriPermission(uri, Intent.FLAG_GRANT_READ_URI_PERMISSION)
            result.success(uri.toString())
        } catch (error: RuntimeException) {
            result.error("FOLDER_ACCESS", "无法保存目录授权，请重新选择收图文件夹", null)
        }
    }

    private companion object {
        const val FOLDER_REQUEST = 741
    }
}
