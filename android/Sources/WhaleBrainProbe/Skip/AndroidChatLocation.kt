package whale.brain.probe

import android.Manifest
import android.content.Context
import android.content.pm.PackageManager
import android.location.Geocoder
import android.location.Location
import android.location.LocationManager
import android.os.Build
import android.os.CancellationSignal
import androidx.activity.result.ActivityResultCaller
import androidx.activity.result.contract.ActivityResultContracts
import androidx.core.content.ContextCompat
import java.lang.ref.WeakReference
import java.util.Locale
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull
import kotlin.coroutines.resume

object AndroidChatLocation {
    data class Sample(val city: String?, val latitude: Double, val longitude: Double)

    private class Authorization(owner: ActivityResultCaller) {
        val ref = WeakReference(owner)
        val launcher = owner.registerForActivityResult(ActivityResultContracts.RequestPermission()) {}
    }

    private var authorization: Authorization? = null
    private var context: WeakReference<Context>? = null

    fun attach(owner: ActivityResultCaller, ctx: Context) {
        authorization = Authorization(owner)
        context = WeakReference(ctx)
    }

    fun detach(owner: ActivityResultCaller) {
        if (authorization?.ref?.get() !== owner) return
        authorization = null
        context = null
    }

    fun requestPermission() {
        val ctx = context?.get() ?: return
        if (ContextCompat.checkSelfPermission(ctx, Manifest.permission.ACCESS_COARSE_LOCATION)
            == PackageManager.PERMISSION_GRANTED) return
        authorization?.launcher?.launch(Manifest.permission.ACCESS_COARSE_LOCATION)
    }

    suspend fun current(includeCity: Boolean): Sample? {
        val ctx = context?.get() ?: return null
        if (ContextCompat.checkSelfPermission(ctx, Manifest.permission.ACCESS_COARSE_LOCATION)
            != PackageManager.PERMISSION_GRANTED) return null
        val manager = ctx.getSystemService(Context.LOCATION_SERVICE) as? LocationManager ?: return null
        val point = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) withTimeoutOrNull(3000L) {
            suspendCancellableCoroutine<Location?> { continuation ->
                val signal = CancellationSignal()
                continuation.invokeOnCancellation { signal.cancel() }
                val provider = when {
                    manager.isProviderEnabled(LocationManager.NETWORK_PROVIDER) -> LocationManager.NETWORK_PROVIDER
                    manager.isProviderEnabled(LocationManager.GPS_PROVIDER) -> LocationManager.GPS_PROVIDER
                    else -> { continuation.resume(null); return@suspendCancellableCoroutine }
                }
                try {
                    manager.getCurrentLocation(provider, signal, ContextCompat.getMainExecutor(ctx)) { location ->
                        if (continuation.isActive) continuation.resume(location)
                    }
                } catch (_: SecurityException) {
                    if (continuation.isActive) continuation.resume(null)
                }
            }
        } else {
            try { manager.getLastKnownLocation(LocationManager.NETWORK_PROVIDER) } catch (_: Exception) { null }
        }
        if (point == null) return null
        // Preserve iOS privacy behavior: coarse coordinates rounded before geocoding.
        val latitude = Math.round(point.latitude * 10.0) / 10.0
        val longitude = Math.round(point.longitude * 10.0) / 10.0
        val city = if (!includeCity) null else withContext(Dispatchers.IO) {
            try {
                @Suppress("DEPRECATION")
                val place = Geocoder(ctx, Locale.SIMPLIFIED_CHINESE)
                    .getFromLocation(latitude, longitude, 1)?.firstOrNull()
                listOfNotNull(place?.countryName, place?.adminArea, place?.locality)
                    .filter { it.isNotBlank() }.distinct().joinToString(" · ").ifBlank { null }
            } catch (_: Exception) { null }
        }
        return Sample(city, latitude, longitude)
    }
}
