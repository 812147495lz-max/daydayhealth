package whale.brain.probe

import android.Manifest
import android.app.AlarmManager
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.job.JobInfo
import android.app.job.JobParameters
import android.app.job.JobScheduler
import android.app.job.JobService
import android.content.BroadcastReceiver
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.provider.Settings
import androidx.activity.ComponentActivity
import androidx.activity.result.contract.ActivityResultContracts
import java.lang.ref.WeakReference
import java.util.UUID
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import org.json.JSONObject

object AndroidNotificationPlatform {
    private const val training = "training_reminders"
    private const val digest = "health_digest"
    private const val alarmAction = "whalebrain.notifications.ALARM"
    private const val taskAction = "whalebrain.notifications.TASK_ACTION"
    private const val digestExtra = "whalebrain.notifications.DIGEST_ID"
    private const val flushJob = 8101
    private const val digestJob = 8102

    internal val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main)
    internal var recordAction: (suspend (String, Int, String) -> Unit)? = null
    internal var flushActions: (suspend () -> Boolean)? = null
    internal var openDigest: (suspend (String) -> Unit)? = null
    internal var refreshDigest: (suspend () -> Unit)? = null

    internal fun installHooks(
        context: Context,
        digestEnabled: Boolean,
        record: suspend (String, Int, String) -> Unit,
        flush: suspend () -> Boolean,
        open: suspend (String) -> Unit,
        refresh: suspend () -> Unit,
    ) {
        recordAction = record
        flushActions = flush
        openDigest = open
        refreshDigest = refresh
        configureDigestBackground(context, digestEnabled)
    }

    data class Request(
        val id: String,
        val epoch: Long,
        val title: String,
        val body: String,
        val taskId: Int,
        val digestId: String?,
        val server: String,
        val token: String,
    ) {
        fun encode(): String = JSONObject()
            .put("epoch", epoch).put("title", title).put("body", body)
            .put("taskId", taskId).put("digestId", digestId)
            .put("server", server).put("token", token).toString()
    }

    private class PermissionPrompt(activity: ComponentActivity) {
        val owner = WeakReference(activity)
        var pending: CompletableDeferred<Boolean>? = null
        val launcher = activity.registerForActivityResult(ActivityResultContracts.RequestPermission()) {
            val result = pending
            pending = null
            result?.complete(it)
        }
    }

    private var prompt: PermissionPrompt? = null

    fun attach(activity: ComponentActivity) {
        prompt?.pending?.cancel()
        prompt = PermissionPrompt(activity)
        channels(activity)
        restore(activity)
    }

    fun detach(activity: ComponentActivity) {
        if (prompt?.owner?.get() !== activity) return
        prompt?.pending?.cancel()
        prompt = null
    }

    fun handleIntent(intent: Intent) {
        val id = intent.getStringExtra(digestExtra) ?: return
        intent.removeExtra(digestExtra)
        scope.launch { openDigest?.invoke(id) }
    }

    internal fun status(context: Context): Int {
        val granted = Build.VERSION.SDK_INT < 33 ||
            context.checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) == PackageManager.PERMISSION_GRANTED
        if (granted && manager(context).areNotificationsEnabled()) return 2
        return if (Build.VERSION.SDK_INT >= 33 && !granted &&
            !preferences(context).getBoolean("asked", false)) 0 else 1
    }

    internal suspend fun requestPermission(context: Context): Boolean = withContext(Dispatchers.Main.immediate) {
        if (status(context) == 2) return@withContext true
        if (Build.VERSION.SDK_INT < 33) return@withContext false
        val current = prompt ?: return@withContext false
        val owner = current.owner.get() ?: return@withContext false
        if (status(context) == 1 && !owner.shouldShowRequestPermissionRationale(
                Manifest.permission.POST_NOTIFICATIONS
            )) return@withContext false
        val result = current.pending ?: CompletableDeferred<Boolean>().also {
            current.pending = it
            try {
                current.launcher.launch(Manifest.permission.POST_NOTIFICATIONS)
            } catch (error: Exception) {
                current.pending = null
                throw error
            }
        }
        val granted = result.await()
        if (granted || owner.shouldShowRequestPermissionRationale(Manifest.permission.POST_NOTIFICATIONS)) {
            preferences(context).edit().putBoolean("asked", true).apply()
        }
        granted && status(context) == 2
    }

    internal fun openSettings(context: Context) {
        context.startActivity(Intent(Settings.ACTION_APP_NOTIFICATION_SETTINGS)
            .putExtra(Settings.EXTRA_APP_PACKAGE, context.packageName)
            .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
    }

    @Synchronized
    internal fun pending(context: Context): List<Request> = preferences(context).all.mapNotNull { (key, value) ->
        if (key.startsWith("request:") && value is String) decode(key.removePrefix("request:"), value) else null
    }

    @Synchronized
    internal fun schedule(
        context: Context, id: String, epoch: Long, title: String, body: String,
        taskId: Int, digestId: String?, server: String,
    ) {
        channels(context)
        val channel = if (digestId == null) training else digest
        check(status(context) == 2 && manager(context).getNotificationChannel(channel).importance !=
            NotificationManager.IMPORTANCE_NONE) { "通知权限未授予" }
        val request = Request(id, epoch, title, body, taskId, digestId, server, UUID.randomUUID().toString())
        val previous = lookup(context, id)
        persist(context, id, request)
        try {
            if (epoch <= System.currentTimeMillis() / 1000) {
                deliver(context, id, request.token)
            } else {
                arm(context, request)
            }
        } catch (error: Exception) {
            persist(context, id, previous)
            if (previous != null && previous.epoch > System.currentTimeMillis() / 1000) arm(context, previous)
            throw error
        }
    }

    @Synchronized
    internal fun cancel(context: Context, id: String) {
        persist(context, id, null)
        val intent = alarmIntent(context, id)
        PendingIntent.getBroadcast(context, 0, intent, PendingIntent.FLAG_NO_CREATE or PendingIntent.FLAG_IMMUTABLE)
            ?.let { context.getSystemService(AlarmManager::class.java).cancel(it); it.cancel() }
    }

    internal fun cancelDelivered(context: Context, id: String) = manager(context).cancel(id, 0)

    @Synchronized
    internal fun restore(context: Context, dropExpired: Boolean = false) {
        val now = System.currentTimeMillis() / 1000
        for (request in pending(context)) {
            if (dropExpired && request.epoch <= now) cancel(context, request.id) else arm(context, request)
        }
    }

    @Synchronized
    internal fun deliver(context: Context, id: String, token: String) {
        val request = lookup(context, id)?.takeIf { it.token == token } ?: return
        val channel = if (request.digestId == null) training else digest
        channels(context)
        if (status(context) == 2) {
            val launch = context.packageManager.getLaunchIntentForPackage(context.packageName)
                ?.addFlags(Intent.FLAG_ACTIVITY_CLEAR_TOP or Intent.FLAG_ACTIVITY_SINGLE_TOP)
                ?.apply {
                    data = identity("open", id, token)
                    request.digestId?.let { putExtra(digestExtra, it) }
                }
            val builder = Notification.Builder(context, channel)
                .setSmallIcon(android.R.drawable.ic_popup_reminder)
                .setContentTitle(request.title).setContentText(request.body)
                .setStyle(Notification.BigTextStyle().bigText(request.body))
                .setVisibility(Notification.VISIBILITY_PRIVATE)
                .setAutoCancel(true)
            if (launch != null) builder.setContentIntent(PendingIntent.getActivity(
                context, 0, launch, PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
            ))
            if (request.taskId > 0) {
                for ((label, action) in listOf(
                    "去健身" to "acknowledge", "延期一小时" to "postpone", "今天休息" to "skip"
                )) {
                    val intent = Intent(context, WhaleNotificationReceiver::class.java)
                        .setAction(taskAction).setData(identity(action, id, token))
                        .putExtra("id", id).putExtra("server", request.server)
                        .putExtra("task", request.taskId).putExtra("operation", action)
                    val pending = PendingIntent.getBroadcast(context, 0, intent, PendingIntent.FLAG_IMMUTABLE)
                    builder.addAction(Notification.Action.Builder(null, label, pending).build())
                }
            }
            manager(context).notify(id, 0, builder.build())
        }
        persist(context, id, null)
    }

    internal fun receive(context: Context, intent: Intent, receiver: WhaleNotificationReceiver) {
        when (intent.action) {
            Intent.ACTION_BOOT_COMPLETED -> restore(context, dropExpired = true)
            AlarmManager.ACTION_SCHEDULE_EXACT_ALARM_PERMISSION_STATE_CHANGED -> restore(context)
            alarmAction -> {
                val id = intent.getStringExtra("id") ?: return
                val token = intent.getStringExtra("token") ?: return
                deliver(context, id, token)
            }
            taskAction -> {
                val task = intent.getIntExtra("task", 0)
                val operation = intent.getStringExtra("operation") ?: return
                val server = intent.getStringExtra("server") ?: return
                val record = recordAction ?: return
                if (task <= 0 || operation !in setOf("acknowledge", "postpone", "skip")) return
                val result = receiver.goAsync()
                scope.launch {
                    try {
                        record(server, task, operation)
                        if (enqueueFlush(context)) {
                            intent.getStringExtra("id")?.let { cancelDelivered(context, it) }
                        } else if (flushActions?.invoke() == false) {
                            intent.getStringExtra("id")?.let { cancelDelivered(context, it) }
                        }
                    } catch (error: CancellationException) {
                        throw error
                    } catch (error: Exception) {
                        android.util.Log.w("WhaleNotifications", "Could not complete notification action", error)
                    } finally {
                        result.finish()
                    }
                }
            }
        }
    }

    private fun enqueueFlush(context: Context): Boolean {
        val scheduler = context.getSystemService(JobScheduler::class.java)
        if (scheduler.getPendingJob(flushJob) != null) return true
        val request = JobInfo.Builder(flushJob, ComponentName(context, WhaleNotificationActionJob::class.java))
            .setRequiredNetworkType(JobInfo.NETWORK_TYPE_ANY).setPersisted(true).build()
        return scheduler.schedule(request) == JobScheduler.RESULT_SUCCESS
    }

    internal fun configureDigestBackground(context: Context, enabled: Boolean) {
        val scheduler = context.getSystemService(JobScheduler::class.java)
        if (!enabled) {
            scheduler.cancel(digestJob)
            return
        }
        if (scheduler.getPendingJob(digestJob) != null) return
        val request = JobInfo.Builder(digestJob, ComponentName(context, WhaleNotificationActionJob::class.java))
            .setRequiredNetworkType(JobInfo.NETWORK_TYPE_ANY)
            .setPeriodic(15 * 60 * 1000L)
            .setPersisted(true)
            .build()
        scheduler.schedule(request)
    }

    internal suspend fun runJob(id: Int): Boolean {
        if (id == digestJob) {
            refreshDigest?.invoke()
            return false
        }
        return flushActions?.invoke() ?: true
    }

    private fun arm(context: Context, request: Request) {
        val operation = PendingIntent.getBroadcast(context, 0,
            alarmIntent(context, request.id).putExtra("id", request.id).putExtra("token", request.token),
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE)
        val alarms = context.getSystemService(AlarmManager::class.java)
        val millis = request.epoch * 1000
        if (Build.VERSION.SDK_INT < 31 || alarms.canScheduleExactAlarms()) {
            try {
                alarms.setExactAndAllowWhileIdle(AlarmManager.RTC_WAKEUP, millis, operation)
                return
            } catch (_: SecurityException) {
                // The user may revoke special alarm access between checking and scheduling.
            }
        }
        alarms.setAndAllowWhileIdle(AlarmManager.RTC_WAKEUP, millis, operation)
    }

    private fun alarmIntent(context: Context, id: String) =
        Intent(context, WhaleNotificationReceiver::class.java).setAction(alarmAction).setData(identity("alarm", id))

    private fun identity(kind: String, id: String, token: String = "") =
        Uri.Builder().scheme("whalebrain-notification").authority(kind).appendPath(id).appendPath(token).build()

    private fun channels(context: Context) {
        manager(context).createNotificationChannels(listOf(
            NotificationChannel(training, "训练提醒", NotificationManager.IMPORTANCE_DEFAULT),
            NotificationChannel(digest, "AI 健康日报", NotificationManager.IMPORTANCE_DEFAULT),
        ))
    }

    private fun manager(context: Context) = context.getSystemService(NotificationManager::class.java)
    private fun preferences(context: Context) =
        context.getSharedPreferences("whalebrain_notifications", Context.MODE_PRIVATE)

    private fun persist(context: Context, id: String, request: Request?) {
        val edit = preferences(context).edit()
        if (request == null) edit.remove("request:$id") else edit.putString("request:$id", request.encode())
        check(edit.commit()) { "无法保存通知安排。" }
    }

    private fun lookup(context: Context, id: String): Request? =
        preferences(context).getString("request:$id", null)?.let { decode(id, it) }

    private fun decode(id: String, value: String): Request? = try {
        val json = JSONObject(value)
        Request(id, json.getLong("epoch"), json.getString("title"), json.getString("body"),
            json.getInt("taskId"), if (json.isNull("digestId")) null else json.getString("digestId"),
            json.getString("server"), json.getString("token"))
    } catch (_: org.json.JSONException) {
        null
    }
}

class WhaleNotificationReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) =
        AndroidNotificationPlatform.receive(context, intent, this)
}

class WhaleNotificationActionJob : JobService() {
    private val work = mutableMapOf<Int, Job>()

    override fun onStartJob(params: JobParameters): Boolean {
        work[params.jobId] = AndroidNotificationPlatform.scope.launch {
            val retry = try {
                AndroidNotificationPlatform.runJob(params.jobId)
            } catch (error: CancellationException) {
                throw error
            } catch (_: Exception) {
                true
            }
            work.remove(params.jobId)
            jobFinished(params, retry)
        }
        return true
    }

    override fun onStopJob(params: JobParameters): Boolean {
        work.remove(params.jobId)?.cancel()
        return true
    }
}
