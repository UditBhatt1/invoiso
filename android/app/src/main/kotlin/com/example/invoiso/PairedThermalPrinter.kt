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
import android.os.SystemClock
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
    private val lifecycle = Any()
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
                            transfer(
                                adapter, address, if (call.method == "send") bytes else null,
                                Transmission(
                                    insecure = call.argument<String>("rfcomm") == "insecure",
                                    chunkBytes = (call.argument<Int>("chunkBytes") ?: 512).coerceIn(64, 4096),
                                    chunkDelayMs = (call.argument<Int>("chunkDelayMs") ?: 8).coerceIn(0, 100),
                                    closeDelayMs = (call.argument<Int>("closeDelayMs") ?: 300).coerceIn(0, 3000)
                                )
                            )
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
        if (closed) {
            result.error("closed", "Printer transport closed.", null)
            return
        }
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
                main.post { busy = false; result.error(e.code, e.message, e.events) }
            } catch (e: SecurityException) {
                main.post {
                    busy = false
                    result.error("permission_denied", "Allow Nearby devices access for Invoiso.", listOf(e.javaClass.simpleName))
                }
            } catch (e: Exception) {
                main.post {
                    busy = false
                    result.error("bluetooth_error", "Could not access Bluetooth. Check Android Bluetooth settings.", listOf(e.javaClass.simpleName))
                }
            }
        }
    }

    private fun supportsClassic(device: BluetoothDevice): Boolean =
        device.type != BluetoothDevice.DEVICE_TYPE_LE

    private data class Transmission(
        val insecure: Boolean,
        val chunkBytes: Int,
        val chunkDelayMs: Int,
        val closeDelayMs: Int
    )

    private fun transfer(
        adapter: BluetoothAdapter,
        address: String,
        bytes: ByteArray?,
        options: Transmission
    ): List<String> {
        val events = mutableListOf("Bluetooth on")
        val device = adapter.bondedDevices.firstOrNull { it.address == address && supportsClassic(it) }
            ?: throw PrinterError("not_paired", "Pair this printer in Android settings, then select it again.", events)
        val start = SystemClock.elapsedRealtime()
        fun elapsed() = SystemClock.elapsedRealtime() - start
        val mode = if (options.insecure) "insecure" else "secure"
        events.add("Opening $mode RFCOMM (SPP)")
        var connected = false
        var writeAttempted = false
        var sent = 0
        var chunks = 0
        var link: BluetoothSocket? = null
        try {
            val active = synchronized(lifecycle) {
                if (closed) throw IOException("Printer transport closed")
                val created = if (options.insecure) device.createInsecureRfcommSocketToServiceRecord(SPP)
                    else device.createRfcommSocketToServiceRecord(SPP)
                socket.set(created)
                created
            }
            link = active
            withTimeout(active, 12_000) { active.connect() }
            connected = true
            events.add("RFCOMM connected at ${elapsed()} ms")
            if (bytes != null) {
                val writeStart = elapsed()
                events.add("Writing ${bytes.size} bytes, chunk ${options.chunkBytes} bytes, " +
                    "gap ${options.chunkDelayMs} ms, close delay ${options.closeDelayMs} ms")
                val gaps = (bytes.size - 1L) / options.chunkBytes
                withTimeout(active, 20_000 + gaps * options.chunkDelayMs) { live ->
                    val output = active.outputStream
                    while (sent < bytes.size) {
                        if (!live() || closed) throw IOException("Printer connection closed")
                        val count = minOf(options.chunkBytes, bytes.size - sent)
                        writeAttempted = true
                        output.write(bytes, sent, count)
                        sent += count
                        chunks++
                        if (sent < bytes.size && options.chunkDelayMs > 0) {
                            Thread.sleep(options.chunkDelayMs.toLong())
                        }
                    }
                    output.flush()
                }
                events.add("Flush returned at ${elapsed()} ms (write duration ${elapsed() - writeStart} ms)")
                if (options.closeDelayMs > 0) {
                    Thread.sleep(options.closeDelayMs.toLong())
                }
                if (closed) throw IOException("Printer transport closed")
            }
        } catch (e: Exception) {
            // Exception messages can contain device addresses. Record the type and
            // phase only. Once write() has been called, an error can mean partial output.
            val timedOut = e is PrinterTimeout
            events.add("${e.javaClass.simpleName} at ${elapsed()} ms")
            if (writeAttempted) {
                throw PrinterError(if (timedOut) "write_timeout" else "write_failed",
                    "Bluetooth transfer interrupted. Check the printer before printing again; it may have printed partially.",
                    events)
            }
            if (e is SecurityException) {
                throw PrinterError("permission_denied", "Allow Nearby devices access for Invoiso.", events)
            }
            if (connected) {
                throw PrinterError("stream_failed", "Connected, but could not open the printer output stream.", events)
            }
            throw PrinterError(if (timedOut) "connect_timeout" else "connect_failed",
                "Could not connect to the printer. Check that it is on, nearby, and free to connect.", events)
        } finally {
            if (bytes != null) {
                events.add("Socket accepted $sent/${bytes.size} bytes in $chunks completed writes")
            }
            if (link != null) {
                socket.compareAndSet(link, null)
                val failure = closeSocket(link)
                events.add(if (failure == null) "RFCOMM closed at ${elapsed()} ms"
                    else "RFCOMM close failed at ${elapsed()} ms (${failure.javaClass.simpleName})")
            }
        }
        return events
    }

    private fun withTimeout(link: BluetoothSocket, millis: Long, operation: (() -> Boolean) -> Unit) {
        val finished = AtomicBoolean(false)
        val timer = synchronized(lifecycle) {
            if (closed) throw IOException("Printer transport closed")
            watchdog.schedule({
                if (finished.compareAndSet(false, true)) closeSocket(link)
            }, millis, TimeUnit.MILLISECONDS)
        }
        try {
            operation { !finished.get() }
        } finally {
            val completed = finished.compareAndSet(false, true)
            timer.cancel(false)
            if (!completed) throw PrinterTimeout()
        }
    }

    private fun closeSocket(link: BluetoothSocket?): Exception? =
        try {
            link?.close()
            null
        } catch (e: Exception) {
            e
        }

    fun close() {
        synchronized(lifecycle) {
            if (closed) return
            closed = true
            watchdog.execute { closeSocket(socket.getAndSet(null)) }
            watchdog.shutdown()
        }
        channel.setMethodCallHandler(null)
        permissionResult?.error("closed", "Printer transport closed.", null)
        permissionResult = null
        pendingAction = null
        worker.shutdownNow()
    }

    private class PrinterError(
        val code: String,
        override val message: String,
        val events: List<String> = emptyList()
    ) : IOException(message)
    private class PrinterTimeout : IOException()
}
