package com.example.invoiso

import android.content.Intent
import android.provider.Settings
import io.flutter.plugin.common.MethodChannel
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine

class MainActivity : FlutterActivity() {
    private var backups: BackupPlatform? = null
    private var secrets: DeviceSecrets? = null
    private var settingsChannel: MethodChannel? = null
    private var printer: PairedThermalPrinter? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        backups = BackupPlatform(this, flutterEngine.dartExecutor.binaryMessenger, this)
        secrets = DeviceSecrets(this, flutterEngine.dartExecutor.binaryMessenger)
        printer = PairedThermalPrinter(this, flutterEngine.dartExecutor.binaryMessenger)
        settingsChannel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "invoiso/android_settings")
        settingsChannel?.setMethodCallHandler { call, result ->
            if (call.method == "bluetooth") {
                try {
                    startActivity(Intent(Settings.ACTION_BLUETOOTH_SETTINGS))
                    result.success(null)
                } catch (_: RuntimeException) {
                    result.error("settings_unavailable", null, null)
                }
            } else {
                result.notImplemented()
            }
        }
    }

    override fun cleanUpFlutterEngine(flutterEngine: FlutterEngine) {
        backups?.close()
        backups = null
        secrets?.close()
        secrets = null
        settingsChannel?.setMethodCallHandler(null)
        settingsChannel = null
        printer?.close()
        printer = null
        super.cleanUpFlutterEngine(flutterEngine)
    }

    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode == BackupPlatform.FOLDER_REQUEST ||
            requestCode == BackupPlatform.EXPORT_REQUEST) {
            backups?.onActivityResult(requestCode, resultCode, data)
        }
    }

    override fun onRequestPermissionsResult(
        requestCode: Int, permissions: Array<out String>, grantResults: IntArray
    ) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        if (requestCode == PairedThermalPrinter.PERMISSION_REQUEST) printer?.onPermissionResult()
    }
}
