package whale.brain.probe

import android.app.Activity
import android.app.AlertDialog
import android.content.Context
import android.os.Bundle
import androidx.activity.result.ActivityResultCaller
import androidx.health.connect.client.HealthConnectClient
import androidx.health.connect.client.HealthConnectFeatures
import androidx.health.connect.client.PermissionController
import androidx.health.connect.client.permission.HealthPermission
import androidx.health.connect.client.records.BloodPressureRecord
import androidx.health.connect.client.records.HeartRateRecord
import androidx.health.connect.client.records.NutritionRecord
import androidx.health.connect.client.records.OxygenSaturationRecord
import androidx.health.connect.client.records.Record
import androidx.health.connect.client.records.RestingHeartRateRecord
import androidx.health.connect.client.records.SleepSessionRecord
import androidx.health.connect.client.records.WeightRecord
import androidx.health.connect.client.records.metadata.Metadata
import androidx.health.connect.client.units.Energy
import androidx.health.connect.client.units.Mass
import androidx.health.connect.client.request.ReadRecordsRequest
import androidx.health.connect.client.time.TimeRangeFilter
import java.lang.ref.WeakReference
import java.time.Instant
import java.time.ZoneId
import java.time.temporal.ChronoUnit
import java.util.UUID
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext

object AndroidHealthConnect {
    private const val mealPrefix = "daydayhealth-meal-"
    private const val foodIdentifier = "HKCorrelationTypeIdentifierFood"
    private const val pressureIdentifier = "HKCorrelationTypeIdentifierBloodPressure"
    data class Sample(
        val id: UUID,
        val start: Double,
        val end: Double,
        val source: String,
        val value: Double?,
        val category: Int?,
        val secondaryValue: Double? = null,
        val name: String? = null,
        val mealClientID: String? = null,
    )

    private val recordTypes = mapOf(
        "HKQuantityTypeIdentifierHeartRate" to HeartRateRecord::class,
        "HKQuantityTypeIdentifierRestingHeartRate" to RestingHeartRateRecord::class,
        "HKQuantityTypeIdentifierOxygenSaturation" to OxygenSaturationRecord::class,
        "HKQuantityTypeIdentifierBodyMass" to WeightRecord::class,
        "HKCategoryTypeIdentifierSleepAnalysis" to SleepSessionRecord::class,
        foodIdentifier to NutritionRecord::class,
        pressureIdentifier to BloodPressureRecord::class,
        "HKQuantityTypeIdentifierBloodPressureSystolic" to BloodPressureRecord::class,
        "HKQuantityTypeIdentifierBloodPressureDiastolic" to BloodPressureRecord::class,
        "HKQuantityTypeIdentifierDietaryEnergyConsumed" to NutritionRecord::class,
        "HKQuantityTypeIdentifierDietaryProtein" to NutritionRecord::class,
        "HKQuantityTypeIdentifierDietaryFatTotal" to NutritionRecord::class,
        "HKQuantityTypeIdentifierDietaryCarbohydrates" to NutritionRecord::class,
    )
    private val permissions = recordTypes.values.map(HealthPermission::getReadPermission).toSet()
    private val nutritionWrite = HealthPermission.getWritePermission(NutritionRecord::class)

    private class Authorization(activity: ActivityResultCaller) {
        val owner = WeakReference(activity)
        var pending: CompletableDeferred<Unit>? = null
        val launcher = activity.registerForActivityResult(
            PermissionController.createRequestPermissionResultContract()
        ) {
            val request = pending
            pending = null
            request?.complete(Unit)
        }
    }

    private var authorization: Authorization? = null

    fun attach(activity: ActivityResultCaller) {
        authorization?.pending?.cancel()
        authorization = Authorization(activity)
    }

    fun detach(activity: ActivityResultCaller) {
        val current = authorization ?: return
        if (current.owner.get() !== activity) return
        current.pending?.cancel()
        authorization = null
    }

    // Granted permissions change rarely; cache them briefly so a directory scan
    // of ~200 metrics does not pay one permission IPC per metric.
    // Invalidated whenever authorize() runs.
    private var cachedGrantedPermissions: Set<String>? = null
    private var cachedGrantedPermissionsAt: Long = 0L
    private const val GRANTED_PERMISSIONS_TTL_MS = 60_000L

    @Synchronized
    private fun readCachedGrantedPermissions(): Set<String>? {
        val cached = cachedGrantedPermissions
        if (cached == null || System.currentTimeMillis() - cachedGrantedPermissionsAt >= GRANTED_PERMISSIONS_TTL_MS) return null
        return cached
    }

    private suspend fun grantedPermissions(client: HealthConnectClient): Set<String> {
        readCachedGrantedPermissions()?.let { return it }
        val fresh = client.permissionController.getGrantedPermissions()
        synchronized(this) {
            cachedGrantedPermissions = fresh
            cachedGrantedPermissionsAt = System.currentTimeMillis()
        }
        return fresh
    }

    private fun invalidateGrantedPermissionsCache() {
        synchronized(this) {
            cachedGrantedPermissions = null
            cachedGrantedPermissionsAt = 0L
        }
    }

    suspend fun authorize(context: Context): Int {
        val client = checkNotNull(client(context)) { "此设备的 Health Connect 未安装、需要更新或不可用。" }
        val requestable = if (client.features.getFeatureStatus(
                HealthConnectFeatures.FEATURE_READ_HEALTH_DATA_HISTORY
            ) == HealthConnectFeatures.FEATURE_STATUS_AVAILABLE
        ) permissions + HealthPermission.PERMISSION_READ_HEALTH_DATA_HISTORY else permissions
        requestPermissions(client, requestable)
        val count = client.permissionController.getGrantedPermissions().count { it in permissions }
        if (count > 0) firstObservedGrant(context)
        invalidateGrantedPermissionsCache()
        return count
    }

    /** Number of our permissions already granted, without showing any UI. 0 when Health Connect is unavailable. */
    suspend fun grantedPermissionCount(context: Context): Int {
        val client = client(context) ?: return 0
        return grantedPermissions(client).count { it in permissions }
    }

    private suspend fun requestPermissions(client: HealthConnectClient, permissions: Set<String>) =
        withContext(Dispatchers.Main.immediate) {
            val missing = permissions - client.permissionController.getGrantedPermissions()
            if (missing.isNotEmpty()) {
                val current = checkNotNull(authorization) { "请在健康管家前台重试授权。" }
                val request = current.pending ?: CompletableDeferred<Unit>().also { pending ->
                    current.pending = pending
                    try {
                        current.launcher.launch(missing)
                    } catch (error: Exception) {
                        current.pending = null
                        throw error
                    }
                }
                request.await()
            }
    }

    suspend fun saveMeal(context: Context, id: UUID, time: Double, name: String,
                         kcal: Double, protein: Double, fat: Double, carbohydrate: Double,
                         prompt: Boolean) {
        val client = checkNotNull(client(context)) { "此设备的 Health Connect 不可用。" }
        if (prompt) requestPermissions(client, setOf(nutritionWrite))
        check(nutritionWrite in client.permissionController.getGrantedPermissions()) {
            "请在 Health Connect 中允许写入营养数据。"
        }
        val start = Instant.ofEpochMilli((time * 1000).toLong())
        val end = start.plusSeconds(1)
        val zone = ZoneId.systemDefault().rules
        client.insertRecords(listOf(NutritionRecord(
            startTime = start, startZoneOffset = zone.getOffset(start),
            endTime = end, endZoneOffset = zone.getOffset(end),
            metadata = Metadata.manualEntry(clientRecordId = mealPrefix + id.toString().uppercase(java.util.Locale.ROOT)),
            name = name, energy = Energy.kilocalories(kcal), protein = Mass.grams(protein),
            totalFat = Mass.grams(fat), totalCarbohydrate = Mass.grams(carbohydrate)
        )))
    }

    suspend fun removeMeal(context: Context, id: UUID) {
        val client = checkNotNull(client(context)) { "此设备的 Health Connect 不可用。" }
        check(nutritionWrite in client.permissionController.getGrantedPermissions()) {
            "请在 Health Connect 中允许写入营养数据后重试删除。"
        }
        client.deleteRecords(NutritionRecord::class, emptyList(),
            listOf(mealPrefix + id.toString().uppercase(java.util.Locale.ROOT)))
    }

    suspend fun hasAnyRecords(context: Context): Boolean {
        for (identifier in recordTypes.keys) {
            if (bounds(context, identifier).isNotEmpty()) return true
        }
        return false
    }

    suspend fun canRead(context: Context, identifier: String): Boolean {
        val type = recordTypes[identifier] ?: return false
        val client = client(context) ?: return false
        return HealthPermission.getReadPermission(type) in grantedPermissions(client)
    }

    suspend fun samples(context: Context, identifier: String, start: Double, end: Double, limit: Int = 0): List<Sample> {
        val query = query(context, identifier, start, end) ?: return emptyList()
        val result = mutableListOf<Sample>()
        var token: String? = null
        // With a limit, read newest-first and stop early instead of paging the
        // whole range; callers sort ascending. Without a limit, keep the old order.
        val newestFirst = limit > 0
        do {
            val page = query.client.readRecords(ReadRecordsRequest(query.type, query.range,
                ascendingOrder = !newestFirst, pageToken = token))
            for (record in page.records) {
                appendSamples(result, record, identifier, context.packageName)
                if (newestFirst && result.size >= limit) break
            }
            token = page.pageToken?.takeIf { it.isNotEmpty() }
        } while (token != null && !(newestFirst && result.size >= limit))
        return result
    }

    suspend fun bounds(context: Context, identifier: String): List<Sample> {
        val query = query(context, identifier, 0.0, Instant.now().toEpochMilli() / 1000.0) ?: return emptyList()
        val result = mutableListOf<Sample>()
        for (ascending in listOf(true, false)) {
            var token: String? = null
            val edge = mutableListOf<Sample>()
            do {
                val page = query.client.readRecords(ReadRecordsRequest(query.type, query.range,
                    ascendingOrder = ascending, pageSize = if (query.type == NutritionRecord::class) 100 else 1,
                    pageToken = token))
                for (record in page.records) {
                    appendSamples(edge, record, identifier, context.packageName)
                    if (edge.isNotEmpty()) break
                }
                token = page.pageToken?.takeIf { it.isNotEmpty() }
            } while (edge.isEmpty() && token != null)
            if (edge.isEmpty()) return emptyList()
            result.addAll(edge)
        }
        return result
    }

    private class Query(
        val client: HealthConnectClient,
        val type: kotlin.reflect.KClass<out Record>,
        val range: TimeRangeFilter,
    )

    private suspend fun query(context: Context, identifier: String, start: Double, end: Double): Query? {
        val type = recordTypes[identifier] ?: return null
        val client = client(context) ?: return null
        val granted = grantedPermissions(client)
        if (HealthPermission.getReadPermission(type) !in granted) return null
        val requestedStart = Instant.ofEpochMilli((start * 1000).toLong())
        val requestedEnd = Instant.ofEpochMilli((end * 1000).toLong())
        val firstGrant = firstObservedGrant(context)
        val earliest = if (HealthPermission.PERMISSION_READ_HEALTH_DATA_HISTORY in granted) requestedStart
            else maxOf(requestedStart, firstGrant.minus(30, ChronoUnit.DAYS))
        if (earliest >= requestedEnd) return null
        return Query(client, type, TimeRangeFilter.between(earliest, requestedEnd))
    }

    @Synchronized
    private fun firstObservedGrant(context: Context): Instant {
        val preferences = context.getSharedPreferences("health_connect_access", Context.MODE_PRIVATE)
        val saved = preferences.getLong("first_grant", 0)
        if (saved != 0L) return Instant.ofEpochMilli(saved)
        val observed = Instant.now()
        preferences.edit().putLong("first_grant", observed.toEpochMilli()).apply()
        return observed
    }

    private fun client(context: Context): HealthConnectClient? =
        if (HealthConnectClient.getSdkStatus(context) == HealthConnectClient.SDK_AVAILABLE)
            HealthConnectClient.getOrCreate(context)
        else null

    private fun appendSamples(result: MutableList<Sample>, record: Record, identifier: String, ownPackage: String) {
        val origin = record.metadata.dataOrigin.packageName
        fun add(start: Instant, end: Instant, key: String, value: Double? = null, category: Int? = null,
                secondaryValue: Double? = null, name: String? = null, mealClientID: String? = null) {
            val id = UUID.nameUUIDFromBytes("$origin:${record.metadata.id}:$key".toByteArray(Charsets.UTF_8))
            result.add(Sample(
                id, start.toEpochMilli() / 1000.0, end.toEpochMilli() / 1000.0,
                origin, value, category, secondaryValue, name, mealClientID
            ))
        }
        when (record) {
            is HeartRateRecord -> record.samples.forEachIndexed { index, sample ->
                add(sample.time, sample.time, index.toString(), sample.beatsPerMinute.toDouble())
            }
            is RestingHeartRateRecord -> add(record.time, record.time, "", record.beatsPerMinute.toDouble())
            is OxygenSaturationRecord -> add(record.time, record.time, "", record.percentage.value)
            is WeightRecord -> add(record.time, record.time, "", record.weight.inKilograms)
            is BloodPressureRecord -> {
                val systolic = record.systolic.inMillimetersOfMercury
                val diastolic = record.diastolic.inMillimetersOfMercury
                if (identifier == pressureIdentifier) {
                    add(record.time, record.time, "", systolic, secondaryValue = diastolic)
                } else {
                    val value = if (identifier == "HKQuantityTypeIdentifierBloodPressureSystolic") systolic else diastolic
                    add(record.time, record.time, identifier, value)
                }
            }
            is NutritionRecord -> {
                val mealClientID = record.metadata.clientRecordId?.takeIf {
                    origin == ownPackage && it.startsWith(mealPrefix)
                }
                val value = when (identifier) {
                    foodIdentifier, "HKQuantityTypeIdentifierDietaryEnergyConsumed" -> record.energy?.inKilocalories
                    "HKQuantityTypeIdentifierDietaryProtein" -> record.protein?.inGrams
                    "HKQuantityTypeIdentifierDietaryFatTotal" -> record.totalFat?.inGrams
                    "HKQuantityTypeIdentifierDietaryCarbohydrates" -> record.totalCarbohydrate?.inGrams
                    else -> null
                }
                if (value != null || identifier == foodIdentifier) {
                    add(record.startTime, record.endTime, identifier, value, name = record.name, mealClientID = mealClientID)
                }
            }
            is SleepSessionRecord -> {
                if (record.stages.isEmpty()) {
                    add(record.startTime, record.endTime, "", category = 1)
                }
                record.stages.forEachIndexed { index, stage ->
                    val category = when (stage.stage) {
                        SleepSessionRecord.STAGE_TYPE_AWAKE,
                        SleepSessionRecord.STAGE_TYPE_AWAKE_IN_BED,
                        SleepSessionRecord.STAGE_TYPE_OUT_OF_BED -> 2
                        SleepSessionRecord.STAGE_TYPE_SLEEPING -> 1
                        SleepSessionRecord.STAGE_TYPE_LIGHT -> 3
                        SleepSessionRecord.STAGE_TYPE_DEEP -> 4
                        SleepSessionRecord.STAGE_TYPE_REM -> 5
                        else -> null
                    }
                    if (category != null) add(stage.startTime, stage.endTime, index.toString(), category = category)
                }
            }
        }
    }
}

class HealthConnectRationaleActivity : Activity() {
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        AlertDialog.Builder(this)
            .setTitle("健康数据访问")
            .setMessage("健康管家从 Health Connect 读取您授权的心率、静息心率、血氧、体重、睡眠、血压和饮食营养，用于应用内的健康图表。保存饮食时可另行授权把营养记录写入 Health Connect。您可以随时在 Health Connect 的应用权限中撤回授权。")
            .setPositiveButton(android.R.string.ok) { _, _ -> finish() }
            .setOnCancelListener { finish() }
            .show()
    }
}
