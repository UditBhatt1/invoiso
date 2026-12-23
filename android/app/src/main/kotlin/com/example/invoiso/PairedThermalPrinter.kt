package com.example.invoiso

import android.Manifest
import android.annotation.SuppressLint
import android.bluetooth.BluetoothAdapter
import android.bluetooth.BluetoothDevice
import android.bluetooth.BluetoothManager
import android.bluetooth.BluetoothSocket
import android.content.Context
import android.content.pm.PackageManager
import android.os.Build
import android.os.Handler
import android.os.Looper
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import java.io.IOException
import java.util.UUID
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicReference

/** One RFCOMM session per operation. Closing a socket interrupts blocked I/O. */
@SuppressLint("MissingPermission")
internal class PairedThermalPrinter(
    private val activity: MainActivity,
    messenger: BinaryMessenger
) {
    companion object {
        const val PERMISSION_REQUEST = 4811
        private val SPP = UUID.fromString("00001101-0000-1000-8000-00805f9b34fb")
    }

    private val channel = MethodChannel(messenger, "invoiso/paired_thermal_printer")
    private val main = Handler(Looper.getMainLooper())
    private val worker = Executors.newSingleThreadExecutor()
    private val watchdog = Executors.newSingleThreadScheduledExecutor()
    private val socket = AtomicReference<BluetoothSocket?>()
    private var permissionResult: MethodChannel.Result? = null
    private var pendingAction: ((BluetoothAdapter) -> Any?)? = null
    private var busy = false
    @Volatile private var closed = false

    init {
        channel.setMethodCallHandler { call, result ->
            when (call.method) {
                "pairedPrinters" -> withPermission(result) { adapter ->
                    adapter.bondedDevices.filter(::supportsClassic)
                        .map { mapOf("name" to (it.name ?: it.address), "address" to it.address) }
                        .sortedBy { it["name"] }
                }
                "send", "checkConnection" -> {
                    val address = call.argument<String>("address")
                    val bytes = call.argument<ByteArray>("bytes")
                    if (address == null || !BluetoothAdapter.checkBluetoothAddress(address) ||
                        (call.method == "send" && (bytes == null || bytes.isEmpty()))) {
                        result.error("invalid_job", "Select a paired printer and a valid print job.", null)
                    } else {
                        withPermission(result) { adapter ->
                            transfer(adapter, address, bytes)
                            null
                        }
                    }
                }
                else -> result.notImplemented()
            }
        }
    }

    private fun hasPermission(): Boolean = Build.VERSION.SDK_INT < Build.VERSION_CODES.S ||
        activity.checkSelfPermission(Manifest.permission.BLUETOOTH_CONNECT) ==
        PackageManager.PERMISSION_GRANTED

    private fun withPermission(result: MethodChannel.Result, action: (BluetoothAdapter) -> Any?) {
        if (busy || permissionResult != null) {
            result.error("busy", "A printer operation is already in progress.", null)
            return
        }
        if (!hasPermission()) {
            permissionResult = result
            pendingAction = action
            activity.requestPermissions(
                arrayOf(Manifest.permission.BLUETOOTH_CONNECT), PERMISSION_REQUEST)
            return
        }
        execute(result, action)
    }

    fun onPermissionResult() {
        val result = permissionResult ?: return
        val action = pendingAction
        permissionResult = null
        pendingAction = null
        if (!hasPermission() || action == null) {
            result.error("permission_denied",
                "Allow Nearby devices access for Invoiso in Android settings.", null)
            return
        }
        execute(result, action)
    }

    private fun execute(result: MethodChannel.Result, action: (BluetoothAdapter) -> Any?) {
        busy = true
        worker.execute {
            try {
                val manager = activity.getSystemService(Context.BLUETOOTH_SERVICE) as? BluetoothManager
                val adapter = manager?.adapter
                    ?: throw PrinterError("unsupported", "Bluetooth is unavailable on this device.")
                if (!adapter.isEnabled) throw PrinterError("bluetooth_off", "Turn on Bluetooth and try again.")
                val value = action(adapter)
                main.post { busy = false; result.success(value) }
            } catch (e: PrinterError) {
                main.post { busy = false; result.error(e.code, e.message, null) }
            } catch (_: SecurityException) {
                main.post {
                    busy = false
                    result.error("permission_denied", "Allow Nearby devices access for Invoiso.", null)
                }
            } catch (_: Exception) {
                main.post {
                    busy = false
                    result.error("bluetooth_error", "Could not access Bluetooth. Check Android Bluetooth settings.", null)
                }
            }
        }
    }

    private fun supportsClassic(device: BluetoothDevice): Boolean =
        device.type != BluetoothDevice.DEVICE_TYPE_LE

    private fun transfer(adapter: BluetoothAdapter, address: String, bytes: ByteArray?) {
        val device = adapter.bondedDevices.firstOrNull { it.address == address && supportsClassic(it) }
            ?: throw PrinterError("not_paired", "Pair this printer in Android settings, then select it again.")
        var connected = false
        val link = try {
            device.createRfcommSocketToServiceRecord(SPP)
        } catch (_: IOException) {
            throw PrinterError("connect_failed", "Could not open the printer connection.")
        }
        socket.set(link)
        try {
            if (closed) throw IOException("Printer transport closed")
            withTimeout(link, 12) { link.connect() }
            connected = true
            if (bytes != null) {
                withTimeout(link, 20) {
                    link.outputStream.write(bytes)
                    link.outputStream.flush()
                }
            }
        } catch (e: IOException) {
            val timedOut = e is PrinterTimeout
            if (connected && bytes != null) {
                val outcome = if (timedOut) "timed out" else "failed"
                throw PrinterError(if (timedOut) "write_timeout" else "write_failed",
                    "Sending $outcome. Check the receipt before printing again; it may have printed partially.")
            }
            throw PrinterError(if (timedOut) "connect_timeout" else "connect_failed",
                "Could not connect to the printer. Check that it is on, nearby, and free to connect.")
        } finally {
            socket.compareAndSet(link, null)
            closeSocket(link)
        }
    }

    private fun withTimeout(link: BluetoothSocket, seconds: Long, operation: () -> Unit) {
        val finished = AtomicBoolean(false)
        val timer = watchdog.schedule({
            if (finished.compareAndSet(false, true)) closeSocket(link)
        }, seconds, TimeUnit.SECONDS)
        try {
            operation()
        } finally {
            val completed = finished.compareAndSet(false, true)
            timer.cancel(false)
            if (!completed) throw PrinterTimeout()
        }
    }

    private fun closeSocket(link: BluetoothSocket?) {
        try { link?.close() } catch (_: IOException) { }
    }

    fun close() {
        closed = true
        channel.setMethodCallHandler(null)
        permissionResult?.error("closed", "Printer transport closed.", null)
        permissionResult = null
        pendingAction = null
        watchdog.execute { closeSocket(socket.getAndSet(null)) }
        worker.shutdown()
        watchdog.shutdown()
    }

    private class PrinterError(val code: String, override val message: String) : IOException(message)
    private class PrinterTimeout : IOException()
}
