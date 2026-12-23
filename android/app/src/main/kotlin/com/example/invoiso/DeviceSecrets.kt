package com.example.invoiso

import android.content.Context
import android.os.Build
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import android.util.AtomicFile
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.StandardMethodCodec
import java.io.File
import java.security.KeyStore
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec

internal class DeviceSecrets(context: Context, messenger: BinaryMessenger) {
    private companion object {
        val accessLock = Any()
    }

    private val directory = context.noBackupFilesDir
    private val alias = "invoiso.device.secrets.v1"
    private val channel = MethodChannel(
        messenger, "invoiso/device_secrets", StandardMethodCodec.INSTANCE,
        messenger.makeBackgroundTaskQueue()
    )

    init {
        channel.setMethodCallHandler { call, result ->
            val name = call.argument<String>("name")
            if (name != "session" && name != "backup-passphrase") {
                result.error("invalid_secret", "Unknown device secret.", null)
            } else if (Build.VERSION.SDK_INT < Build.VERSION_CODES.M) {
                result.error("unavailable", "Secure storage requires Android 6 or later.", null)
            } else {
                val file = AtomicFile(File(directory, "invoiso.$name"))
                try {
                    synchronized(accessLock) {
                        when (call.method) {
                            "read" -> result.success(if (file.baseFile.exists()) decrypt(name, file.readFully()) else null)
                            "write" -> {
                                val value = requireNotNull(call.argument<String>("value"))
                                val encoded = encrypt(name, value)
                                val stream = file.startWrite()
                                try {
                                    stream.write(encoded)
                                    file.finishWrite(stream)
                                } catch (e: Exception) {
                                    file.failWrite(stream)
                                    throw e
                                }
                                result.success(null)
                            }
                            "delete" -> { file.delete(); result.success(null) }
                            else -> result.notImplemented()
                        }
                    }
                } catch (_: Exception) {
                    result.error("secret_storage", "Android secure storage could not be accessed.", null)
                }
            }
        }
    }

    @android.annotation.TargetApi(Build.VERSION_CODES.M)
    private fun key(create: Boolean): SecretKey {
        val store = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
        (store.getKey(alias, null) as? SecretKey)?.let { return it }
        check(create)
        return KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, "AndroidKeyStore").run {
            init(KeyGenParameterSpec.Builder(alias,
                KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT)
                .setKeySize(256)
                .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
                .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
                .build())
            generateKey()
        }
    }

    private fun encrypt(name: String, value: String): ByteArray {
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.ENCRYPT_MODE, key(true))
        check(cipher.iv.size == 12)
        cipher.updateAAD(name.toByteArray(Charsets.UTF_8))
        return cipher.iv + cipher.doFinal(value.toByteArray(Charsets.UTF_8))
    }

    private fun decrypt(name: String, value: ByteArray): String {
        check(value.size >= 28)
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.DECRYPT_MODE, key(false), GCMParameterSpec(128, value.copyOfRange(0, 12)))
        cipher.updateAAD(name.toByteArray(Charsets.UTF_8))
        return cipher.doFinal(value, 12, value.size - 12).toString(Charsets.UTF_8)
    }

    fun close() { channel.setMethodCallHandler(null) }
}
