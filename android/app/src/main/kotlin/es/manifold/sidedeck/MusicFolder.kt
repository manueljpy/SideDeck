package es.manifold.sidedeck

import android.app.Activity
import android.content.ActivityNotFoundException
import android.content.Intent
import android.net.Uri
import android.os.Environment
import android.os.Handler
import android.os.Looper
import android.provider.DocumentsContract
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.FileNotFoundException
import java.io.InputStream
import java.util.concurrent.Executors

/**
 * The music folder the user picks. Android lists only music by path, so other
 * files in it, like a rekordbox library, are read through the address the
 * folder picker returns. Only ever reads.
 */
class MusicFolder(private val activity: Activity) {
    private val mainHandler = Handler(Looper.getMainLooper())
    private val executor = Executors.newSingleThreadExecutor { r -> Thread(r, "sidedeck-folder") }
    private var pending: MethodChannel.Result? = null

    /** False if the call is not for this class. */
    fun handle(call: MethodCall, result: MethodChannel.Result): Boolean {
        when (call.method) {
            "pickFolder" -> pick(result)
            "readFolderFile" -> inBackground(result) {
                open(call).use { it.readBytes() }
            }
            "copyFolderFile" -> inBackground(result) {
                open(call).use { from ->
                    File(call.argument<String>("to")!!).outputStream().use { from.copyTo(it, 1 shl 20) }
                }
                null
            }
            else -> return false
        }
        return true
    }

    private fun pick(result: MethodChannel.Result) {
        if (pending != null) {
            result.success(null)
            return
        }
        pending = result
        try {
            @Suppress("DEPRECATION")
            activity.startActivityForResult(Intent(Intent.ACTION_OPEN_DOCUMENT_TREE), PICK)
        } catch (e: ActivityNotFoundException) {
            pending = null
            result.error("folder", "This phone has no folder picker.", null)
        }
    }

    fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?): Boolean {
        if (requestCode != PICK) return false
        val result = pending
        pending = null
        val folder = data?.data?.takeIf { resultCode == Activity.RESULT_OK }
        if (folder == null) {
            result?.success(null)
            return true
        }
        val path = pathOf(folder)
        if (path == null) {
            result?.error("folder", "Choose a folder on the phone, an SD card or a USB drive.", null)
            return true
        }
        val resolver = activity.contentResolver
        val read = Intent.FLAG_GRANT_READ_URI_PERMISSION
        resolver.takePersistableUriPermission(folder, read)
        // Only this class keeps folder permissions, so older ones can go.
        for (old in resolver.persistedUriPermissions) {
            if (old.uri != folder) resolver.releasePersistableUriPermission(old.uri, read)
        }
        result?.success(mapOf("uri" to folder.toString(), "path" to path))
        return true
    }

    /** Null if the folder is not a plain one, like a cloud drive. */
    private fun pathOf(folder: Uri): String? {
        val id = DocumentsContract.getTreeDocumentId(folder)
        val documents = Environment.getExternalStoragePublicDirectory(Environment.DIRECTORY_DOCUMENTS)
        val downloads = Environment.getExternalStoragePublicDirectory(Environment.DIRECTORY_DOWNLOADS)
        return when (folder.authority) {
            "com.android.externalstorage.documents" -> {
                val top = when (val volume = id.substringBefore(':')) {
                    "primary" -> Environment.getExternalStorageDirectory().path
                    "home" -> documents.path
                    else -> "/storage/$volume"
                }
                val inside = id.substringAfter(':', "")
                if (inside.isEmpty()) top else "$top/$inside"
            }
            // Up to Android 10 the picker also offers Downloads this way.
            "com.android.providers.downloads.documents" -> when {
                id == "downloads" -> downloads.path
                id.startsWith("raw:") -> id.removePrefix("raw:")
                else -> null
            }
            else -> null
        }
    }

    private fun open(call: MethodCall): InputStream {
        val folder = Uri.parse(call.argument<String>("folder")!!)
        val path = call.argument<String>("path")!!
        // Ids of files on phone storage and drives are "volume:path".
        val top = DocumentsContract.getTreeDocumentId(folder)
        val id = if (top.endsWith(":")) top + path else "$top/$path"
        val file = DocumentsContract.buildDocumentUriUsingTree(folder, id)
        return activity.contentResolver.openInputStream(file) ?: throw FileNotFoundException(path)
    }

    private fun inBackground(result: MethodChannel.Result, work: () -> Any?) {
        executor.execute {
            try {
                val value = work()
                mainHandler.post { result.success(value) }
            } catch (e: Exception) {
                mainHandler.post { result.error("folder", e.message ?: e.toString(), null) }
            }
        }
    }

    fun stop() {
        executor.shutdown()
    }

    private companion object {
        const val PICK = 7301
    }
}
