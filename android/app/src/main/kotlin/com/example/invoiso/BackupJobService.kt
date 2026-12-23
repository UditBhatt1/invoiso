package com.example.invoiso

import android.app.job.JobParameters
import android.app.job.JobService
import android.os.Handler
import android.os.Looper
import io.flutter.FlutterInjector
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.dart.DartExecutor
import io.flutter.plugin.common.MethodChannel

/** Uses Android's persisted, inexact job scheduler with a headless Dart engine. */
class BackupJobService : JobService() {
    private var engine: FlutterEngine? = null
    private var platform: BackupPlatform? = null
    private var secrets: DeviceSecrets? = null
    private val handler = Handler(Looper.getMainLooper())

    override fun onStartJob(params: JobParameters): Boolean {
        if (engine != null) return false
        try {
            val loader = FlutterInjector.instance().flutterLoader()
            loader.startInitialization(applicationContext)
            loader.ensureInitializationComplete(applicationContext, null)
            val worker = FlutterEngine(applicationContext)
            engine = worker
            val messenger = worker.dartExecutor.binaryMessenger
            platform = BackupPlatform(applicationContext, messenger)
            secrets = DeviceSecrets(applicationContext, messenger)
            MethodChannel(messenger, "invoiso/backup_job").setMethodCallHandler { call, result ->
                if (call.method == "finished") {
                    result.success(null)
                    handler.post {
                        release()
                        jobFinished(params, false)
                    }
                } else result.notImplemented()
            }
            worker.dartExecutor.executeDartEntrypoint(
                DartExecutor.DartEntrypoint(loader.findAppBundlePath(), "invoisoBackupWorker"))
            return true
        } catch (_: Exception) {
            release()
            return false
        }
    }

    override fun onStopJob(params: JobParameters): Boolean {
        release()
        return true
    }

    override fun onDestroy() {
        release()
        super.onDestroy()
    }

    private fun release() {
        platform?.close()
        platform = null
        secrets?.close()
        secrets = null
        engine?.destroy()
        engine = null
    }
}
