package ai.lvpai.lvpai_ftp_client

import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.provider.DocumentsContract
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.dart.DartExecutor
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.IOException
import java.util.concurrent.Executors

internal object UploadEngine {
    private var engine: FlutterEngine? = null
    private lateinit var channel: MethodChannel
    private val io = Executors.newSingleThreadExecutor()
    private val main = Handler(Looper.getMainLooper())
    var activity: MainActivity? = null

    fun get(context: Context): FlutterEngine {
        engine?.let { return it }
        val app = context.applicationContext
        return FlutterEngine(app).also {
            engine = it
            channel = MethodChannel(it.dartExecutor.binaryMessenger, "lvpai/android_upload")
            channel.setMethodCallHandler { call, result -> handle(app, call, result) }
            it.dartExecutor.executeDartEntrypoint(DartExecutor.DartEntrypoint.createDefault())
        }
    }

    fun serviceChanged(running: Boolean) {
        if (::channel.isInitialized) channel.invokeMethod("uploadServiceChanged", running)
    }

    private fun handle(context: Context, call: MethodCall, result: MethodChannel.Result) {
        try {
            when (call.method) {
                "pickFolder" -> requireNotNull(activity).pickUploadFolder(result)
                "listPhotos", "copyPhoto", "releaseFolder" -> io.execute {
                    try {
                        val folders = UploadDocuments(context)
                        val tree = Uri.parse(requireNotNull(call.argument<String>("tree")))
                        val value = when (call.method) {
                            "listPhotos" -> folders.list(tree)
                            "copyPhoto" -> folders.copy(
                                tree,
                                requireNotNull(call.argument<String>("id")),
                                requireNotNull(call.argument<Number>("size")).toLong(),
                                requireNotNull(call.argument<Number>("modified")).toLong(),
                                requireNotNull(call.argument<String>("destination")),
                            )
                            else -> folders.release(tree)
                        }
                        main.post { result.success(value) }
                    } catch (error: SecurityException) {
                        main.post { result.error("FOLDER_ACCESS", "目录授权已失效，请重新选择收图文件夹", null) }
                    } catch (error: Exception) {
                        main.post { result.error("FOLDER_IO", "无法读取或复制照片，请检查目录和手机存储", null) }
                    }
                }
                "uploadServiceRunning" -> result.success(UploadService.running)
                "confirmUploadService" -> {
                    UploadService.confirmRestart()
                    result.success(null)
                }
                "startUploadService" -> {
                    val intent = Intent(context, UploadService::class.java)
                    if (Build.VERSION.SDK_INT >= 26) context.startForegroundService(intent)
                    else context.startService(intent)
                    result.success(null)
                }
                "stopUploadService" -> {
                    context.stopService(Intent(context, UploadService::class.java))
                    result.success(null)
                }
                "requestNotifications" -> {
                    activity?.requestUploadNotifications()
                    result.success(null)
                }
                else -> result.notImplemented()
            }
        } catch (error: RuntimeException) {
            result.error("UPLOAD_PLATFORM", "无法完成安卓收图操作，请返回工作台后重试", null)
        }
    }
}

private class UploadDocuments(private val context: Context) {
    private val resolver = context.contentResolver
    private val metadata = arrayOf(
        DocumentsContract.Document.COLUMN_SIZE,
        DocumentsContract.Document.COLUMN_LAST_MODIFIED,
    )

    fun list(tree: Uri): Map<String, Any> {
        val rootId = DocumentsContract.getTreeDocumentId(tree)
        val folder = DocumentsContract.buildDocumentUriUsingTree(tree, rootId)
        val name = resolver.query(
            folder, arrayOf(DocumentsContract.Document.COLUMN_DISPLAY_NAME), null, null, null,
        )?.use {
            if (it.moveToFirst()) it.getString(0) else null
        } ?: throw IOException("Directory not found")
        val photos = mutableListOf<Map<String, Any>>()
        val children = DocumentsContract.buildChildDocumentsUriUsingTree(tree, rootId)
        val columns = arrayOf(
            DocumentsContract.Document.COLUMN_DOCUMENT_ID,
            DocumentsContract.Document.COLUMN_DISPLAY_NAME,
            DocumentsContract.Document.COLUMN_MIME_TYPE,
        ) + metadata
        resolver.query(children, columns, null, null, null)?.use { cursor ->
            while (cursor.moveToNext()) {
                val photo = cursor.getString(1) ?: continue
                if (cursor.getString(2) == DocumentsContract.Document.MIME_TYPE_DIR ||
                    photo.substringAfterLast('.', "").lowercase() !in photoExtensions
                ) continue
                if (cursor.isNull(3) || cursor.isNull(4)) {
                    throw IOException("Missing photo metadata")
                }
                photos.add(
                    mapOf(
                        "id" to cursor.getString(0),
                        "name" to photo,
                        "size" to cursor.getLong(3),
                        "modified" to cursor.getLong(4),
                    ),
                )
            }
        } ?: throw IOException("Directory unavailable")
        return mapOf("name" to name, "photos" to photos)
    }

    fun release(tree: Uri) {
        if (resolver.persistedUriPermissions.any { it.uri == tree && it.isReadPermission }) {
            resolver.releasePersistableUriPermission(tree, Intent.FLAG_GRANT_READ_URI_PERMISSION)
        }
    }

    fun copy(tree: Uri, id: String, size: Long, modified: Long, destination: String): Boolean {
        val uri = DocumentsContract.buildDocumentUriUsingTree(tree, id)
        val expected = size to modified
        if (stat(uri) != expected) return false
        val target = File(destination).canonicalFile
        val appFiles = context.filesDir.canonicalPath + File.separator
        require(target.path.startsWith(appFiles))
        check(target.createNewFile())
        val copied = resolver.openInputStream(uri)?.use { input ->
            target.outputStream().use { output ->
                input.copyTo(output).also { output.fd.sync() }
            }
        } ?: throw IOException("Photo unavailable")
        return copied == size && stat(uri) == expected
    }

    private fun stat(uri: Uri): Pair<Long, Long>? =
        resolver.query(uri, metadata, null, null, null)?.use {
            if (it.moveToFirst() && !it.isNull(0) && !it.isNull(1)) {
                it.getLong(0) to it.getLong(1)
            } else null
        }

    private companion object {
        val photoExtensions = setOf("jpg", "jpeg", "png")
    }
}
