package com.github.lingyan000.fluxdo

import android.content.Context
import android.net.Uri
import android.os.Handler
import android.os.Looper
import android.provider.OpenableColumns
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import java.io.BufferedInputStream
import java.io.ByteArrayOutputStream
import java.io.File
import java.io.OutputStream

/** 使用文件管理器授予的临时读取权限，将文件交给 Dart 安装器校验。 */
object PluginFileChannel {
    private const val SCRIPT_LIMIT_MIB = 2
    private const val ARCHIVE_LIMIT_MIB = 96
    private val ZIP_HEADER = intArrayOf(0x50, 0x4B, 0x03, 0x04)

    fun register(context: Context, messenger: BinaryMessenger) {
        val app = context.applicationContext
        val resolver = app.contentResolver
        val main = Handler(Looper.getMainLooper())
        MethodChannel(messenger, "com.fluxdo/plugin_files").setMethodCallHandler { call, result ->
            val toCache = when (call.method) {
                "copyFileToCache" -> true
                "readFile" -> false
                else -> {
                    result.notImplemented()
                    return@setMethodCallHandler
                }
            }
            val uri = (call.arguments as? String)?.let(Uri::parse)
            if (uri == null || uri.scheme != "content") {
                result.error("invalid_uri", "Invalid plugin file URI", null)
                return@setMethodCallHandler
            }
            Thread {
                var temporary: File? = null
                try {
                    val name = resolver.query(
                        uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null,
                    )?.use { cursor ->
                        if (cursor.moveToFirst()) cursor.getString(0) else null
                    } ?: uri.lastPathSegment
                    require(name?.endsWith(".fluxplugin", ignoreCase = true) == true) {
                        "Expected a .fluxplugin file"
                    }
                    val payload: Any = resolver.openInputStream(uri)?.buffered()?.use { input ->
                        if (toCache) {
                            val file = File.createTempFile("fluxdo-plugin-", ".fluxplugin", app.cacheDir)
                            temporary = file
                            file.outputStream().use { copyPlugin(input, it, allowArchive = true) }
                            file.absolutePath
                        } else {
                            val output = ByteArrayOutputStream()
                            copyPlugin(input, output, allowArchive = false)
                            output.toByteArray()
                        }
                    } ?: error("Cannot open plugin file")
                    if (!main.post { result.success(payload) }) temporary?.delete()
                } catch (error: Exception) {
                    temporary?.delete()
                    main.post { result.error("plugin_file_read", error.message, null) }
                }
            }.start()
        }
    }

    private fun copyPlugin(input: BufferedInputStream, output: OutputStream, allowArchive: Boolean) {
        var limitMiB = SCRIPT_LIMIT_MIB
        if (allowArchive) {
            input.mark(ZIP_HEADER.size)
            if (ZIP_HEADER.all { input.read() == it }) limitMiB = ARCHIVE_LIMIT_MIB
            input.reset()
        }
        val limit = limitMiB * 1024 * 1024
        val buffer = ByteArray(8192)
        var total = 0
        while (true) {
            val count = input.read(buffer, 0, minOf(buffer.size, limit - total + 1))
            if (count < 0) return
            require(count <= limit - total) { "Plugin file exceeds $limitMiB MiB" }
            output.write(buffer, 0, count)
            total += count
        }
    }
}
