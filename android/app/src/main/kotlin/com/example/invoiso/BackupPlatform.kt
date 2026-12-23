package com.example.invoiso

import android.app.Activity
import android.app.job.JobInfo
import android.app.job.JobScheduler
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Environment
import android.os.StatFs
import android.provider.DocumentsContract
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.StandardMethodCodec
import java.io.File
import java.security.MessageDigest
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean

internal class BackupPlatform(
    private val context: Context,
    messenger: BinaryMessenger,
    private val activity: Activity? = null
) {
    companion object {
        const val FOLDER_REQUEST = 4812
        const val EXPORT_REQUEST = 4813
        private const val JOB_ID = 4814
        private val backupLock = AtomicBoolean()
        private val scheduleLock = AtomicBoolean()
    }

    private var ownsBackup = false
    private var ownsSchedule = false
    private val io = messenger.makeBackgroundTaskQueue()
    private val picker = MethodChannel(messenger, "invoiso/backup_picker")
    private val channel = MethodChannel(messenger, "invoiso/backup_storage", StandardMethodCodec.INSTANCE, io)
    private var pickerResult: MethodChannel.Result? = null
    private var exportPath: String? = null
    private val pickerExecutor = java.util.concurrent.Executors.newSingleThreadExecutor()

    init {
        channel.setMethodCallHandler { call, result ->
            try {
                when (call.method) {
                    "acquire" -> {
                        val scheduler = call.argument<Boolean>("schedule") == true
                        val locked = (if (scheduler) scheduleLock else backupLock).compareAndSet(false, true)
                        if (locked) {
                            if (scheduler) ownsSchedule = true else ownsBackup = true
                        }
                        result.success(locked)
                    }
                    "release" -> {
                        if (call.argument<Boolean>("schedule") == true) {
                            if (ownsSchedule) scheduleLock.set(false)
                            ownsSchedule = false
                        } else {
                            if (ownsBackup) backupLock.set(false)
                            ownsBackup = false
                        }
                        result.success(null)
                    }
                    "schedule" -> result.success(schedule(call.argument<Boolean>("enabled") == true,
                        call.argument<Int>("hours") ?: 24, call.argument<Boolean>("ensure") == true))
                    "freeBytes" -> {
                        val folder = Uri.parse(requireNotNull(call.argument<String>("folder")))
                        val tree = DocumentsContract.getTreeDocumentId(folder)
                        result.success(if (folder.authority == "com.android.externalstorage.documents" &&
                            tree.startsWith("primary:")) {
                            StatFs(Environment.getExternalStorageDirectory().path).availableBytes
                        } else null)
                    }
                    "write" -> {
                        val path = requireNotNull(call.argument<String>("path"))
                        val folder = Uri.parse(requireNotNull(call.argument<String>("folder")))
                        writeToFolder(folder, File(path))
                        result.success(null)
                    }
                    "list" -> result.success(documents(Uri.parse(call.argument<String>("folder"))).keys.toList())
                    "deleteAutomatic" -> {
                        val folder = Uri.parse(call.argument<String>("folder"))
                        val name = requireNotNull(call.argument<String>("name"))
                        require(Regex("^auto_[0-9-]+_[0-9T.:-]+[.]invoicedb$").matches(name))
                        documents(folder)[name]?.let {
                            check(DocumentsContract.deleteDocument(context.contentResolver, it))
                        }
                        result.success(null)
                    }
                    else -> result.notImplemented()
                }
            } catch (_: Exception) {
                result.error("backup_storage", "The backup folder is unavailable, access was revoked, or storage is full.", null)
            }
        }
        if (activity != null) picker.setMethodCallHandler { call, result ->
            if (pickerResult != null) {
                result.error("busy", "A backup picker is already open.", null)
                return@setMethodCallHandler
            }
            try {
                when (call.method) {
                    "chooseFolder" -> {
                        pickerResult = result
                        activity.startActivityForResult(Intent(Intent.ACTION_OPEN_DOCUMENT_TREE)
                            .putExtra(Intent.EXTRA_LOCAL_ONLY, true)
                            .addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION or
                                Intent.FLAG_GRANT_WRITE_URI_PERMISSION or
                                Intent.FLAG_GRANT_PERSISTABLE_URI_PERMISSION), FOLDER_REQUEST)
                    }
                    "export" -> {
                        exportPath = requireNotNull(call.argument<String>("path"))
                        pickerResult = result
                        activity.startActivityForResult(Intent(Intent.ACTION_CREATE_DOCUMENT)
                            .addCategory(Intent.CATEGORY_OPENABLE)
                            .setType("application/octet-stream")
                            .putExtra(Intent.EXTRA_TITLE, File(exportPath!!).name), EXPORT_REQUEST)
                    }
                    else -> result.notImplemented()
                }
            } catch (_: Exception) {
                pickerResult = null
                exportPath = null
                result.error("picker", "Android could not open the file picker.", null)
            }
        }
    }

    fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        val result = pickerResult ?: return
        pickerResult = null
        val path = exportPath
        exportPath = null
        val uri = data?.data
        if (resultCode != Activity.RESULT_OK || uri == null) {
            result.success(null)
            return
        }
        if (requestCode == FOLDER_REQUEST) {
            if (uri.authority != "com.android.externalstorage.documents") {
                result.error("folder", "Choose a local folder on this phone or an SD card.", null)
                return
            }
            try {
                val flags = data.flags and (Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_GRANT_WRITE_URI_PERMISSION)
                val required = Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_GRANT_WRITE_URI_PERMISSION
                check(flags == required)
                context.contentResolver.takePersistableUriPermission(uri, flags)
                result.success(uri.toString())
            } catch (_: Exception) {
                result.error("folder", "Choose a folder that grants ongoing read and write access.", null)
            }
        } else if (path != null) {
            pickerExecutor.execute {
                try {
                    copyAndVerify(File(path), uri)
                    result.success(uri.toString())
                } catch (_: Exception) {
                    try { DocumentsContract.deleteDocument(context.contentResolver, uri) } catch (_: Exception) { }
                    result.error("export", "The backup could not be exported or verified.", null)
                }
            }
        }
    }

    private fun treeDocument(uri: Uri): Uri =
        DocumentsContract.buildDocumentUriUsingTree(uri, DocumentsContract.getTreeDocumentId(uri))

    private fun documents(uri: Uri): Map<String, Uri> {
        val children = DocumentsContract.buildChildDocumentsUriUsingTree(uri, DocumentsContract.getTreeDocumentId(uri))
        val resolver = context.contentResolver
        val cursor = resolver.query(children, arrayOf(
            DocumentsContract.Document.COLUMN_DOCUMENT_ID, DocumentsContract.Document.COLUMN_DISPLAY_NAME
        ), null, null, null) ?: error("Backup directory inaccessible")
        return cursor.use {
            buildMap {
                while (it.moveToNext()) {
                    put(it.getString(1), DocumentsContract.buildDocumentUriUsingTree(uri, it.getString(0)))
                }
            }
        }
    }

    private fun writeToFolder(folder: Uri, file: File) {
        check(folder.authority == "com.android.externalstorage.documents")
        val resolver = context.contentResolver
        val partial = Regex("^[.]auto_[0-9-]+_[0-9T.:-]+[.]invoicedb[.]part$")
        for ((name, uri) in documents(folder)) {
            if (partial.matches(name)) {
                try { DocumentsContract.deleteDocument(resolver, uri) } catch (_: Exception) { }
            }
        }
        val temporary = DocumentsContract.createDocument(resolver, treeDocument(folder),
            "application/octet-stream", ".${file.name}.part") ?: error("Cannot create staged backup")
        var complete = false
        try {
            copyAndVerify(file, temporary)
            DocumentsContract.renameDocument(resolver, temporary, file.name)
                ?: error("Folder does not support finalizing backups")
            complete = true
        } finally {
            if (!complete) DocumentsContract.deleteDocument(resolver, temporary)
        }
    }

    private fun copyAndVerify(source: File, target: Uri) {
        val resolver = context.contentResolver
        val digest = MessageDigest.getInstance("SHA-256")
        source.inputStream().use { input ->
            (resolver.openOutputStream(target) ?: error("Cannot open backup output")).use { output ->
                val buffer = ByteArray(65536)
                while (true) {
                    val read = input.read(buffer)
                    if (read < 0) break
                    digest.update(buffer, 0, read)
                    output.write(buffer, 0, read)
                }
                output.flush()
            }
        }
        val expected = digest.digest()
        (resolver.openInputStream(target) ?: error("Cannot read backup output")).use { input ->
            val buffer = ByteArray(65536)
            while (true) {
                val read = input.read(buffer)
                if (read < 0) break
                digest.update(buffer, 0, read)
            }
        }
        check(MessageDigest.isEqual(expected, digest.digest()))
    }

    private fun schedule(enabled: Boolean, hours: Int, ensure: Boolean): Boolean {
        val scheduler = context.getSystemService(Context.JOB_SCHEDULER_SERVICE) as JobScheduler
        if (!enabled) {
            scheduler.cancel(JOB_ID)
            return true
        }
        val interval = TimeUnit.HOURS.toMillis(hours.toLong().coerceIn(6, 24))
        if (ensure && scheduler.allPendingJobs.any { it.id == JOB_ID && it.intervalMillis == interval }) {
            return true
        }
        val job = JobInfo.Builder(JOB_ID, ComponentName(context, BackupJobService::class.java))
            .setPeriodic(interval)
            .setPersisted(true)
            .build()
        return scheduler.schedule(job) == JobScheduler.RESULT_SUCCESS
    }

    fun close() {
        channel.setMethodCallHandler(null)
        picker.setMethodCallHandler(null)
        if (ownsBackup) backupLock.set(false)
        if (ownsSchedule) scheduleLock.set(false)
        pickerExecutor.shutdown()
    }
}
