package com.videotrans.video_translator

import android.Manifest
import android.content.ContentValues
import android.content.Intent
import android.content.pm.PackageManager
import android.media.MediaCodec
import android.media.MediaExtractor
import android.media.MediaFormat
import android.net.Uri
import android.os.Build
import android.os.PowerManager
import android.provider.MediaStore
import android.provider.Settings
import androidx.core.app.ActivityCompat
import androidx.core.content.ContextCompat
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.BufferedOutputStream
import java.io.DataOutputStream
import java.io.File
import java.io.FileInputStream
import java.io.FileOutputStream

class MainActivity : FlutterActivity() {

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "com.videotrans.video_translator/media"
        ).setMethodCallHandler { call, result ->
            when (call.method) {
                "saveVideo" -> {
                    val path = call.argument<String>("path")
                    val displayName = call.argument<String>("displayName")
                    if (path == null) {
                        result.error("NO_PATH", "missing path", null)
                        return@setMethodCallHandler
                    }
                    val saved = saveVideoToGallery(File(path), displayName ?: File(path).name)
                    if (saved != null) {
                        result.success(saved)
                    } else {
                        result.error("SAVE_FAILED", "could not save video to gallery", null)
                    }
                }
                "saveFile" -> {
                    val path = call.argument<String>("path")
                    val displayName = call.argument<String>("displayName")
                    val mime = call.argument<String>("mime")
                    if (path == null) {
                        result.error("NO_PATH", "missing path", null)
                        return@setMethodCallHandler
                    }
                    val saved = saveFileToDownloads(
                        File(path),
                        displayName ?: File(path).name,
                        mime ?: "application/octet-stream"
                    )
                    if (saved != null) {
                        result.success(saved)
                    } else {
                        result.error("SAVE_FAILED", "could not save file to downloads", null)
                    }
                }
                "extractAudio" -> {
                    val videoPath = call.argument<String>("videoPath")
                    val outPath = call.argument<String>("outPath")
                    if (videoPath == null || outPath == null) {
                        result.error("NO_PATH", "missing paths", null)
                        return@setMethodCallHandler
                    }
                    val ok = extractAudioWav(videoPath, outPath)
                    if (ok) result.success(outPath)
                    else result.error("EXTRACT_FAILED", "could not extract audio", null)
                }
                else -> result.notImplemented()
            }
        }
        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "com.videotrans.video_translator/foreground"
        ).setMethodCallHandler { call, result ->
            try {
                when (call.method) {
                    "start" -> {
                        val title = call.argument<String>("title") ?: "مترجم الفيديو"
                        val text = call.argument<String>("text") ?: "جارٍ ترجمة الفيديو..."
                        val progress = call.argument<Int>("progress") ?: 0
                        requestNotificationPermissionIfNeeded()
                        TranslationService.start(this, title, text, progress)
                        result.success(null)
                    }
                    "update" -> {
                        val title = call.argument<String>("title") ?: "مترجم الفيديو"
                        val text = call.argument<String>("text") ?: ""
                        val progress = call.argument<Int>("progress") ?: -1
                        TranslationService.updateProgress(this, title, text, progress)
                        result.success(null)
                    }
                    "stop" -> {
                        TranslationService.stop(this)
                        result.success(null)
                    }
                    "isIgnoringBatteryOptimizations" -> {
                        val pm = getSystemService(POWER_SERVICE) as PowerManager
                        result.success(pm.isIgnoringBatteryOptimizations(packageName))
                    }
                    "requestIgnoreBatteryOptimizations" -> {
                        val intent = Intent(
                            Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS
                        ).apply {
                            data = Uri.parse("package:$packageName")
                        }
                        try {
                            startActivity(intent)
                            result.success(true)
                        } catch (e: Exception) {
                            result.success(false)
                        }
                    }
                    else -> result.notImplemented()
                }
            } catch (e: Exception) {
                // Starting a foreground service from the background is
                // restricted on Android 12+ (e.g. an auto-resume while the
                // app is backgrounded). Never let that crash the app: the
                // job simply continues without the service.
                result.success(null)
            }
        }
    }

    /** Android 13+ needs the runtime POST_NOTIFICATIONS permission before
     * a foreground-service notification can be shown. Fire-and-forget:
     * the service still starts even if the user declines. */
    private fun requestNotificationPermissionIfNeeded() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            if (ContextCompat.checkSelfPermission(
                    this,
                    Manifest.permission.POST_NOTIFICATIONS
                ) != PackageManager.PERMISSION_GRANTED
            ) {
                ActivityCompat.requestPermissions(
                    this,
                    arrayOf(Manifest.permission.POST_NOTIFICATIONS),
                    1001
                )
            }
        }
    }

    private fun saveFileToDownloads(source: File, displayName: String, mime: String): String? {
        if (!source.exists()) return null
        return try {
            val resolver = contentResolver
            val values = ContentValues().apply {
                put(MediaStore.Downloads.DISPLAY_NAME, displayName)
                put(MediaStore.Downloads.MIME_TYPE, mime)
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                    put(MediaStore.Downloads.RELATIVE_PATH, "Download/VideoTranslator")
                    put(MediaStore.Downloads.IS_PENDING, 1)
                } else {
                    put(MediaStore.Downloads.DATA, "${source.parent}/$displayName")
                }
            }

            val collection: Uri =
                MediaStore.Downloads.EXTERNAL_CONTENT_URI

            val uri = resolver.insert(collection, values) ?: return null
            resolver.openOutputStream(uri)?.use { output ->
                FileInputStream(source).use { input ->
                    input.copyTo(output)
                }
            }

            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                values.clear()
                values.put(MediaStore.Downloads.IS_PENDING, 0)
                resolver.update(uri, values, null, null)
            }

            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                "/storage/emulated/0/Download/VideoTranslator/$displayName"
            } else {
                "${source.parent}/$displayName"
            }
        } catch (e: Exception) {
            e.printStackTrace()
            null
        }
    }

    private fun saveVideoToGallery(source: File, displayName: String): String? {
        if (!source.exists()) return null
        return try {
            val resolver = contentResolver
            val values = ContentValues().apply {
                put(MediaStore.Video.Media.DISPLAY_NAME, displayName)
                put(MediaStore.Video.Media.MIME_TYPE, "video/mp4")
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                    put(MediaStore.Video.Media.RELATIVE_PATH, "Movies/VideoTranslator")
                    put(MediaStore.Video.Media.IS_PENDING, 1)
                } else {
                    put(MediaStore.Video.Media.DATA, "${source.parent}/$displayName")
                }
            }

            val collection: Uri = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                MediaStore.Video.Media.getContentUri(MediaStore.VOLUME_EXTERNAL_PRIMARY)
            } else {
                MediaStore.Video.Media.EXTERNAL_CONTENT_URI
            }

            val uri = resolver.insert(collection, values) ?: return null
            resolver.openOutputStream(uri)?.use { output ->
                FileInputStream(source).use { input ->
                    input.copyTo(output)
                }
            }

            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                values.clear()
                values.put(MediaStore.Video.Media.IS_PENDING, 0)
                resolver.update(uri, values, null, null)
            }

            // return a human-friendly path
            val publicPath = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                "/storage/emulated/0/Movies/VideoTranslator/$displayName"
            } else {
                "${source.parent}/$displayName"
            }
            publicPath
        } catch (e: Exception) {
            e.printStackTrace()
            null
        }
    }

    private fun extractAudioWav(videoPath: String, wavPath: String): Boolean {
        val extractor = MediaExtractor()
        var audioTrack = -1
        val decoder = try {
            extractor.setDataSource(videoPath)
            for (i in 0 until extractor.trackCount) {
                val fmt = extractor.getTrackFormat(i)
                val mime = fmt.getString(MediaFormat.KEY_MIME) ?: continue
                if (mime.startsWith("audio/")) {
                    audioTrack = i
                    break
                }
            }
            if (audioTrack == -1) {
                extractor.release()
                return false
            }
            extractor.selectTrack(audioTrack)
            val inputFormat = extractor.getTrackFormat(audioTrack)
            val mime = inputFormat.getString(MediaFormat.KEY_MIME) ?: "audio/mp4"
            MediaCodec.createDecoderByType(mime)
        } catch (e: Exception) {
            e.printStackTrace()
            extractor.release()
            return false
        }

        return try {
            val inputFormat = extractor.getTrackFormat(audioTrack)
            val sampleRate =
                if (inputFormat.containsKey(MediaFormat.KEY_SAMPLE_RATE))
                    inputFormat.getInteger(MediaFormat.KEY_SAMPLE_RATE) else 44100
            val channels =
                if (inputFormat.containsKey(MediaFormat.KEY_CHANNEL_COUNT))
                    inputFormat.getInteger(MediaFormat.KEY_CHANNEL_COUNT) else 2

            decoder.configure(inputFormat, null, null, 0)
            decoder.start()

            val targetRate = 16000
            val bufferInfo = MediaCodec.BufferInfo()
            val mono = ArrayList<Short>(1 shl 16)
            var sawInputEos = false
            var sawOutputEos = false

            while (!sawOutputEos) {
                if (!sawInputEos) {
                    val inIndex = decoder.dequeueInputBuffer(10000)
                    if (inIndex >= 0) {
                        val inBuf = decoder.getInputBuffer(inIndex)!!
                        val size = extractor.readSampleData(inBuf, 0)
                        if (size < 0) {
                            decoder.queueInputBuffer(
                                inIndex, 0, 0, 0, MediaCodec.BUFFER_FLAG_END_OF_STREAM
                            )
                            sawInputEos = true
                        } else {
                            decoder.queueInputBuffer(
                                inIndex, 0, size, extractor.sampleTime, 0
                            )
                            extractor.advance()
                        }
                    }
                }
                val outIndex = decoder.dequeueOutputBuffer(bufferInfo, 10000)
                if (outIndex >= 0) {
                    if (bufferInfo.size > 0) {
                        val outBuf = decoder.getOutputBuffer(outIndex)!!
                        outBuf.position(bufferInfo.offset)
                        outBuf.limit(bufferInfo.offset + bufferInfo.size)
                        val shorts = ShortArray(bufferInfo.size / 2)
                        outBuf.asShortBuffer().get(shorts)
                        val step = channels.coerceAtLeast(1)
                        var c = 0
                        while (c + step <= shorts.size) {
                            var sum = 0
                            for (ch in 0 until step) sum += shorts[c + ch].toInt()
                            mono.add((sum / step).toShort())
                            c += step
                        }
                    }
                    decoder.releaseOutputBuffer(outIndex, false)
                    if (bufferInfo.flags and MediaCodec.BUFFER_FLAG_END_OF_STREAM != 0) {
                        sawOutputEos = true
                    }
                }
            }
            decoder.stop()
            decoder.release()
            extractor.release()

            val resampled = resample(mono.toShortArray(), sampleRate, targetRate)
            writeWav(File(wavPath), normalizeLoudness(resampled), targetRate)
            true
        } catch (e: Exception) {
            e.printStackTrace()
            try {
                decoder.stop()
            } catch (_: Exception) {}
            decoder.release()
            extractor.release()
            false
        }
    }

    private fun resample(input: ShortArray, inRate: Int, outRate: Int): ShortArray {
        if (inRate == outRate) return input
        if (input.isEmpty()) return input
        val outLen = (input.size.toLong() * outRate / inRate).toInt().coerceAtLeast(1)
        val out = ShortArray(outLen)
        val ratio = inRate.toDouble() / outRate
        for (i in out.indices) {
            val srcPos = i * ratio
            val idx = srcPos.toInt()
            val frac = srcPos - idx
            val a = input[idx.coerceAtMost(input.size - 1)].toDouble()
            val b = input[(idx + 1).coerceAtMost(input.size - 1)].toDouble()
            out[i] = (a + (b - a) * frac).toInt().toShort()
        }
        return out
    }

    /** Normalizes RMS loudness toward [target] (cap at [maxGain]) with peak limiting. */
    private fun normalizeLoudness(
        samples: ShortArray,
        target: Double = 0.2,
        maxGain: Double = 3.0,
        peakLimit: Double = 0.89,
    ): ShortArray {
        if (samples.isEmpty()) return samples
        var sumSq = 0.0
        var peak = 0.0
        for (s in samples) {
            val v = s.toDouble() / 32768.0
            sumSq += v * v
            if (Math.abs(v) > peak) peak = Math.abs(v)
        }
        val rms = Math.sqrt(sumSq / samples.size)
        if (rms < 1e-6) return samples
        var gain = target / rms
        if (peak * gain > peakLimit) gain = peakLimit / peak
        if (gain > maxGain) gain = maxGain
        val out = ShortArray(samples.size)
        for (i in samples.indices) {
            val v = samples[i].toDouble() * gain
            out[i] = v.coerceIn(-32768.0, 32767.0).toInt().toShort()
        }
        return out
    }

    private fun writeWav(file: File, samples: ShortArray, sampleRate: Int) {
        file.parentFile?.mkdirs()
        val dataSize = samples.size * 2
        DataOutputStream(BufferedOutputStream(FileOutputStream(file))).use { dos ->
            dos.writeBytes("RIFF")
            dos.writeInt(Integer.reverseBytes(36 + dataSize))
            dos.writeBytes("WAVE")
            dos.writeBytes("fmt ")
            dos.writeInt(Integer.reverseBytes(16))
            dos.writeShort(java.lang.Short.reverseBytes(1).toInt()) // PCM
            dos.writeShort(java.lang.Short.reverseBytes(1).toInt()) // mono
            dos.writeInt(Integer.reverseBytes(sampleRate))
            dos.writeInt(Integer.reverseBytes(sampleRate * 2))
            dos.writeShort(java.lang.Short.reverseBytes(2).toInt())
            dos.writeShort(java.lang.Short.reverseBytes(16).toInt())
            dos.writeBytes("data")
            dos.writeInt(Integer.reverseBytes(dataSize))
            val bytes = ByteArray(dataSize)
            for (i in samples.indices) {
                val s = samples[i].toInt()
                bytes[i * 2] = (s and 0xFF).toByte()
                bytes[i * 2 + 1] = ((s shr 8) and 0xFF).toByte()
            }
            dos.write(bytes)
        }
    }
}
