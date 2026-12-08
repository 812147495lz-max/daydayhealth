package whale.brain.probe

import android.content.ContentResolver
import android.graphics.Bitmap
import android.graphics.ImageDecoder
import android.net.Uri
import androidx.activity.result.ActivityResultCaller
import androidx.activity.result.PickVisualMediaRequest
import androidx.activity.result.contract.ActivityResultContracts
import java.io.ByteArrayOutputStream
import java.nio.ByteBuffer
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import skip.foundation.Data
import skip.foundation.ProcessInfo
import skip.lib.Array
import kotlin.math.roundToInt

object AndroidPhotoImport {
    private class Pickers(val owner: ActivityResultCaller) {
        var pending: CompletableDeferred<List<Uri>>? = null
        val photos = owner.registerForActivityResult(ActivityResultContracts.PickMultipleVisualMedia()) {
            finish(it)
        }
        val documents = owner.registerForActivityResult(ActivityResultContracts.OpenMultipleDocuments()) {
            finish(it)
        }

        private fun finish(uris: List<Uri>) {
            val request = pending
            pending = null
            request?.complete(uris)
        }
    }

    private var pickers: Pickers? = null

    fun attach(activity: ActivityResultCaller) {
        pickers?.pending?.cancel()
        pickers = Pickers(activity)
    }

    fun detach(activity: ActivityResultCaller) {
        val current = pickers ?: return
        if (current.owner !== activity) return
        current.pending?.cancel()
        pickers = null
    }

    suspend fun select(limit: Int, files: Boolean): Array<String>? = withContext(Dispatchers.Main.immediate) {
        val current = checkNotNull(pickers) { "请在应用前台重新选择图片。" }
        if (current.pending != null) return@withContext null
        val request = CompletableDeferred<List<Uri>>()
        current.pending = request
        try {
            if (files) {
                current.documents.launch(kotlin.arrayOf("image/*"))
            } else {
                current.photos.launch(PickVisualMediaRequest.Builder()
                    .setMediaType(ActivityResultContracts.PickVisualMedia.ImageOnly)
                    .setMaxItems(limit)
                    .setOrderedSelection(true)
                    .build())
            }
        } catch (error: Exception) {
            current.pending = null
            throw error
        }
        // An active system picker owns its result until the callback or Activity destruction.
        val uris = request.await()
        if (uris.isEmpty()) return@withContext null
        require(uris.size <= limit) { "一次最多上传 ${limit} 张图片。" }
        Array(uris.map(Uri::toString))
    }

    suspend fun load(item: String, maxPixelSize: Int, quality: Double): Data? =
        withContext(Dispatchers.IO) {
            val resolver: ContentResolver = ProcessInfo.processInfo.androidContext.contentResolver
            encodeJPEG(ImageDecoder.createSource(resolver, Uri.parse(item)), maxPixelSize, quality)
        }

    fun jpeg(data: Data, maxPixelSize: Int, quality: Double): Data? =
        encodeJPEG(ImageDecoder.createSource(ByteBuffer.wrap(data.platformValue)), maxPixelSize, quality)

    private fun encodeJPEG(source: ImageDecoder.Source, maximum: Int, quality: Double): Data? {
        val bitmap = try {
            ImageDecoder.decodeBitmap(source) { decoder, info, _ ->
                decoder.allocator = ImageDecoder.ALLOCATOR_SOFTWARE
                val longest = maxOf(info.size.width, info.size.height)
                if (longest > maximum) {
                    val scale = maximum.toDouble() / longest
                    decoder.setTargetSize(
                        (info.size.width * scale).roundToInt().coerceAtLeast(1),
                        (info.size.height * scale).roundToInt().coerceAtLeast(1)
                    )
                }
            }
        } catch (_: java.io.IOException) {
            return null
        } catch (_: SecurityException) {
            return null
        }
        return try {
            ByteArrayOutputStream().use { output ->
                if (bitmap.compress(Bitmap.CompressFormat.JPEG, (quality * 100).roundToInt(), output)) {
                    Data(platformValue = output.toByteArray())
                } else null
            }
        } finally {
            bitmap.recycle()
        }
    }
}
