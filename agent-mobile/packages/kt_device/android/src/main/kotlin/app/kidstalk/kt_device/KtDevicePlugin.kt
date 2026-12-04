package app.kidstalk.kt_device

import android.app.KeyguardManager
import android.app.admin.DeviceAdminReceiver
import android.app.admin.DevicePolicyManager
import android.app.usage.UsageEvents
import android.app.usage.UsageStatsManager
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.media.AudioAttributes
import android.media.AudioFocusRequest
import android.media.AudioManager
import android.net.Uri
import android.os.BatteryManager
import android.os.Build
import android.os.PowerManager
import android.os.Process
import android.provider.Settings
import android.app.AppOpsManager
import android.Manifest
import android.os.UserManager
import android.telecom.TelecomManager
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.util.Calendar

/** Device admin with only "force lock": DevicePolicyManager.lockNow() while the parents want the phone locked. */
class KtAdminReceiver : DeviceAdminReceiver() {
    override fun onDisableRequested(context: Context, intent: Intent): CharSequence =
        "Tắt quyền này thì bố mẹ không khóa được điện thoại, và bố mẹ sẽ được báo."
}

/**
 * Phone features for the agent (registered in every Flutter engine: the screen and the background service).
 * Channel "kidstalk/device".
 */
class KtDevicePlugin : FlutterPlugin, MethodChannel.MethodCallHandler {
    private lateinit var channel: MethodChannel
    private lateinit var ctx: Context
    private var focus: AudioFocusRequest? = null

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        ctx = binding.applicationContext
        channel = MethodChannel(binding.binaryMessenger, "kidstalk/device")
        channel.setMethodCallHandler(this)
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        channel.setMethodCallHandler(null)
    }

    private val admin get() = ComponentName(ctx, KtAdminReceiver::class.java)
    private val dpm get() = ctx.getSystemService(Context.DEVICE_POLICY_SERVICE) as DevicePolicyManager
    private val audio get() = ctx.getSystemService(Context.AUDIO_SERVICE) as AudioManager

    private fun open(intent: Intent) {
        intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        ctx.startActivity(intent)
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        try {
            when (call.method) {
                "platform" -> result.success("android")
                "adminActive" -> result.success(dpm.isAdminActive(admin))
                "requestAdmin" -> {
                    open(Intent(DevicePolicyManager.ACTION_ADD_DEVICE_ADMIN)
                        .putExtra(DevicePolicyManager.EXTRA_DEVICE_ADMIN, admin)
                        .putExtra(DevicePolicyManager.EXTRA_ADD_EXPLANATION,
                            "Cho phép bố mẹ khóa điện thoại từ xa (chỉ khóa màn hình, không xoá gì)."))
                    result.success(true)
                }
                "lockNow" -> {
                    if (dpm.isAdminActive(admin)) { dpm.lockNow(); result.success(true) } else result.success(false)
                }
                "usageAccess" -> result.success(usageAccess())
                "openUsageAccess" -> {
                    open(Intent(Settings.ACTION_USAGE_ACCESS_SETTINGS)); result.success(true)
                }
                "openAppSettings" -> {
                    open(Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, Uri.parse("package:${ctx.packageName}")))
                    result.success(true)
                }
                "screen" -> {
                    val pm = ctx.getSystemService(Context.POWER_SERVICE) as PowerManager
                    val km = ctx.getSystemService(Context.KEYGUARD_SERVICE) as KeyguardManager
                    result.success(mapOf("on" to pm.isInteractive, "locked" to km.isKeyguardLocked))
                }
                "battery" -> {
                    val bm = ctx.getSystemService(Context.BATTERY_SERVICE) as BatteryManager
                    result.success(mapOf(
                        "level" to bm.getIntProperty(BatteryManager.BATTERY_PROPERTY_CAPACITY),
                        "charging" to bm.isCharging))
                }
                "usage" -> result.success(usage())
                "volume" -> {
                    val max = audio.getStreamMaxVolume(AudioManager.STREAM_MUSIC)
                    result.success(mapOf("music" to audio.getStreamVolume(AudioManager.STREAM_MUSIC).toDouble() / max,
                        "ringer" to audio.ringerMode))
                }
                "setVolume" -> {
                    val v = (call.argument<Double>("v") ?: 0.85).coerceIn(0.0, 1.0)
                    val max = audio.getStreamMaxVolume(AudioManager.STREAM_MUSIC)
                    audio.setStreamVolume(AudioManager.STREAM_MUSIC, Math.round(v * max).toInt(), 0)
                    result.success(true)
                }
                // Transient audio focus: YouTube, music players and games pause while a message is read.
                "focus" -> {
                    val on = call.argument<Boolean>("on") ?: false
                    if (on && focus == null && Build.VERSION.SDK_INT >= 26) {
                        val f = AudioFocusRequest.Builder(AudioManager.AUDIOFOCUS_GAIN_TRANSIENT)
                            .setAudioAttributes(AudioAttributes.Builder()
                                .setUsage(AudioAttributes.USAGE_ASSISTANT)
                                .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH).build())
                            .build()
                        audio.requestAudioFocus(f)
                        focus = f
                    } else if (!on && focus != null && Build.VERSION.SDK_INT >= 26) {
                        audio.abandonAudioFocusRequest(focus!!)
                        focus = null
                    }
                    result.success(true)
                }
                // ---- Device Owner (set once with adb on a freshly reset phone, see agent-mobile/README.md)
                "owner" -> result.success(dpm.isDeviceOwnerApp(ctx.packageName))
                "apps" -> result.success(apps())
                "suspend" -> {
                    val pkgs = call.argument<List<String>>("pkgs") ?: emptyList()
                    val on = call.argument<Boolean>("on") ?: true
                    if (!dpm.isDeviceOwnerApp(ctx.packageName)) { result.success(pkgs); return }
                    val keep = protectedPkgs()
                    val todo = pkgs.filter { it !in keep }
                    val failed = dpm.setPackagesSuspended(admin, todo.toTypedArray(), on).toList()
                    result.success(failed + pkgs.filter { it in keep })
                }
                "harden" -> result.success(harden(call.argument<Boolean>("no_install") ?: false,
                    call.argument<Boolean>("no_debug") ?: false))
                "release" -> {
                    if (!dpm.isDeviceOwnerApp(ctx.packageName)) { result.success(false); return }
                    val pkgs = call.argument<List<String>>("pkgs") ?: emptyList()
                    if (pkgs.isNotEmpty()) dpm.setPackagesSuspended(admin, pkgs.toTypedArray(), false)
                    for (r in ALWAYS + OPTIONAL) dpm.clearUserRestriction(admin, r)
                    dpm.setUninstallBlocked(admin, ctx.packageName, false)
                    @Suppress("DEPRECATION") dpm.clearDeviceOwnerApp(ctx.packageName)
                    result.success(true)
                }
                "registerPush" -> result.success(null)   // iOS only
                else -> result.notImplemented()
            }
        } catch (e: Exception) {
            result.error("device", e.message, null)
        }
    }

    /** Apps never paused: this app, the home screen, the phone app, the system UI. */
    private fun protectedPkgs(): Set<String> {
        val pm = ctx.packageManager
        val home = pm.resolveActivity(Intent(Intent.ACTION_MAIN).addCategory(Intent.CATEGORY_HOME), 0)?.activityInfo?.packageName
        val dialer = try {
            (ctx.getSystemService(Context.TELECOM_SERVICE) as TelecomManager).defaultDialerPackage
        } catch (e: Exception) { null }
        return setOfNotNull(ctx.packageName, home, dialer, "com.android.systemui", "com.android.settings")
    }

    /** The apps the child can open (those with an icon on the home screen), with whether they are paused now. */
    private fun apps(): List<Map<String, Any>> {
        val pm = ctx.packageManager
        val owner = dpm.isDeviceOwnerApp(ctx.packageName)
        val keep = protectedPkgs()
        val seen = HashSet<String>()
        return pm.queryIntentActivities(Intent(Intent.ACTION_MAIN).addCategory(Intent.CATEGORY_LAUNCHER), 0)
            .mapNotNull { it.activityInfo?.packageName }
            .filter { it != ctx.packageName && seen.add(it) }
            .map { p ->
                mapOf("pkg" to p, "app" to label(p), "keep" to (p in keep),
                    "off" to (owner && try { dpm.isPackageSuspended(admin, p) } catch (e: Exception) { false }))
            }
            .sortedBy { (it["app"] as String).lowercase() }
    }

    /** As Device Owner: the child cannot remove, stop or clear this app, reset the phone or boot to safe mode;
     *  the app gets its permissions without asking. Optional: no installing apps, no developer options. */
    private fun harden(noInstall: Boolean, noDebug: Boolean): Boolean {
        if (!dpm.isDeviceOwnerApp(ctx.packageName)) return false
        dpm.setUninstallBlocked(admin, ctx.packageName, true)
        for (r in ALWAYS) dpm.addUserRestriction(admin, r)
        for (r in INSTALL) if (noInstall) dpm.addUserRestriction(admin, r) else dpm.clearUserRestriction(admin, r)
        if (noDebug) dpm.addUserRestriction(admin, UserManager.DISALLOW_DEBUGGING_FEATURES)
        else dpm.clearUserRestriction(admin, UserManager.DISALLOW_DEBUGGING_FEATURES)
        val perms = mutableListOf(Manifest.permission.RECORD_AUDIO, Manifest.permission.CAMERA)
        if (Build.VERSION.SDK_INT >= 33) perms.add(Manifest.permission.POST_NOTIFICATIONS)
        if (Build.VERSION.SDK_INT >= 31) perms.add(Manifest.permission.BLUETOOTH_CONNECT)
        for (p in perms) try {
            dpm.setPermissionGrantState(admin, ctx.packageName, p, DevicePolicyManager.PERMISSION_GRANT_STATE_GRANTED)
        } catch (e: Exception) { }
        return true
    }

    companion object {
        private val ALWAYS = listOf(UserManager.DISALLOW_FACTORY_RESET, UserManager.DISALLOW_SAFE_BOOT,
            UserManager.DISALLOW_APPS_CONTROL, UserManager.DISALLOW_ADD_USER)
        private val INSTALL = listOf(UserManager.DISALLOW_INSTALL_APPS, UserManager.DISALLOW_INSTALL_UNKNOWN_SOURCES,
            UserManager.DISALLOW_UNINSTALL_APPS)
        private val OPTIONAL = INSTALL + UserManager.DISALLOW_DEBUGGING_FEATURES
    }

    private fun usageAccess(): Boolean {
        val ops = ctx.getSystemService(Context.APP_OPS_SERVICE) as AppOpsManager
        val mode = if (Build.VERSION.SDK_INT >= 29)
            ops.unsafeCheckOpNoThrow(AppOpsManager.OPSTR_GET_USAGE_STATS, Process.myUid(), ctx.packageName)
        else @Suppress("DEPRECATION") ops.checkOpNoThrow(AppOpsManager.OPSTR_GET_USAGE_STATS, Process.myUid(), ctx.packageName)
        return mode == AppOpsManager.MODE_ALLOWED
    }

    private fun label(pkg: String): String = try {
        val pm = ctx.packageManager
        pm.getApplicationLabel(pm.getApplicationInfo(pkg, 0)).toString()
    } catch (e: PackageManager.NameNotFoundException) { pkg }

    /** Today's foreground time per app (from the system's own usage events) and the app in front now. */
    private fun usage(): Map<String, Any?> {
        if (!usageAccess()) return mapOf("access" to false)
        val usm = ctx.getSystemService(Context.USAGE_STATS_SERVICE) as UsageStatsManager
        val cal = Calendar.getInstance().apply {
            set(Calendar.HOUR_OF_DAY, 0); set(Calendar.MINUTE, 0); set(Calendar.SECOND, 0); set(Calendar.MILLISECOND, 0)
        }
        val start = cal.timeInMillis
        val now = System.currentTimeMillis()
        val ev = usm.queryEvents(start, now)
        val e = UsageEvents.Event()
        val since = HashMap<String, Long>()
        val total = HashMap<String, Long>()
        val recent = ArrayList<Map<String, Any>>()
        var front: String? = null
        val home = ctx.packageManager.resolveActivity(Intent(Intent.ACTION_MAIN).addCategory(Intent.CATEGORY_HOME), 0)
            ?.activityInfo?.packageName
        while (ev.hasNextEvent()) {
            ev.getNextEvent(e)
            val p = e.packageName ?: continue
            when (e.eventType) {
                UsageEvents.Event.ACTIVITY_RESUMED -> {
                    if (p != front && p != ctx.packageName && p != home) recent.add(mapOf("at" to e.timeStamp, "app" to p))
                    since[p] = e.timeStamp; front = p
                }
                UsageEvents.Event.ACTIVITY_PAUSED, UsageEvents.Event.ACTIVITY_STOPPED -> {
                    since.remove(p)?.let { total[p] = (total[p] ?: 0) + (e.timeStamp - it) }
                    if (front == p) front = null
                }
                UsageEvents.Event.SCREEN_NON_INTERACTIVE -> {
                    for ((k, t) in since) total[k] = (total[k] ?: 0) + (e.timeStamp - t)
                    since.clear(); front = null
                }
            }
        }
        for ((k, t) in since) total[k] = (total[k] ?: 0) + (now - t)
        val skip = setOf(home, "com.android.systemui")
        val apps = total.filter { it.key !in skip && it.value >= 1000 }.entries.sortedByDescending { it.value }
        val labels = HashMap<String, String>()
        val lab = { p: String -> labels.getOrPut(p) { label(p) } }
        return mapOf(
            "access" to true,
            "front" to front?.let { if (it in skip) null else mapOf("pkg" to it, "app" to lab(it)) },
            "today" to apps.take(12).map { mapOf("app" to lab(it.key), "pkg" to it.key, "sec" to it.value / 1000) },
            "pkgs" to apps.associate { it.key to it.value / 1000 },
            "total" to apps.sumOf { it.value } / 1000,
            "recent" to recent.takeLast(15).reversed().map { mapOf("at" to it["at"], "app" to lab(it["app"] as String), "title" to "") },
        )
    }
}
