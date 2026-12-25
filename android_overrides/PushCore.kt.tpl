package __PKG__

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.os.Build
import androidx.work.Constraints
import androidx.work.ExistingPeriodicWorkPolicy
import androidx.work.NetworkType
import androidx.work.PeriodicWorkRequest
import androidx.work.WorkManager
import androidx.work.Worker
import androidx.work.WorkerParameters
import java.net.HttpURLConnection
import java.net.URL
import java.text.SimpleDateFormat
import java.util.Locale
import java.util.TimeZone
import java.util.concurrent.TimeUnit
import org.json.JSONObject

/**
 * ڈویلپر کی خبریں (نوٹیفکیشن) Firestore سے لینا اور ایپ انسٹال ہونے کی "heartbeat" بھیجنا۔
 * Firebase SDK کے بغیر، صرف REST۔ ایپ بند ہو تو بھی WorkManager تقریباً ہر 15 منٹ بعد چلتا ہے
 * (کمپنی کے بیٹری سیور اور Doze کی وجہ سے کبھی زیادہ دیر بھی لگ سکتی ہے)۔
 *
 *  - عام خبر:      broadcast/{id}              (سب ڈیوائسز)
 *  - منتخب فون:    inbox/{installId}/items/{id} (صرف وہی فون)
 */
object PushCore {
    private const val PREFS = "gps_camera_push"
    private const val CHANNEL = "gps_camera_news"
    private const val WORK = "gps_camera_push_poll"

    fun prefs(ctx: Context) = ctx.getSharedPreferences(PREFS, Context.MODE_PRIVATE)

    fun configure(
        ctx: Context, push: Boolean, stats: Boolean, project: String, apiKey: String,
        androidKey: String, pkg: String, sha1: String, install: String, version: String
    ) {
        prefs(ctx).edit()
            .putBoolean("push", push)
            .putBoolean("stats", stats)
            .putString("project", project)
            .putString("apiKey", apiKey)
            .putString("androidKey", androidKey)
            .putString("pkg", pkg)
            .putString("sha1", sha1)
            .putString("install", install)
            .putString("version", version)
            .apply()

        val wm = WorkManager.getInstance(ctx)
        if ((push || stats) && project.isNotEmpty() && install.isNotEmpty()) {
            val req = PeriodicWorkRequest.Builder(PushWorker::class.java, 15, TimeUnit.MINUTES)
                .setConstraints(
                    Constraints.Builder().setRequiredNetworkType(NetworkType.CONNECTED).build()
                )
                .build()
            wm.enqueueUniquePeriodicWork(WORK, ExistingPeriodicWorkPolicy.KEEP, req)
        } else {
            wm.cancelUniqueWork(WORK)
        }
    }

    // ---------------- HTTP ----------------
    private fun http(
        method: String, url: String, body: String?, asAndroid: Boolean, pkg: String, sha1: String
    ): Pair<Int, String> {
        val c = URL(url).openConnection() as HttpURLConnection
        try {
            c.requestMethod = method
            c.connectTimeout = 10000
            c.readTimeout = 15000
            if (asAndroid) {
                c.setRequestProperty("X-Android-Package", pkg)
                c.setRequestProperty("X-Android-Cert", sha1)
            }
            if (body != null) {
                c.doOutput = true
                c.setRequestProperty("Content-Type", "application/json")
                c.outputStream.use { it.write(body.toByteArray(Charsets.UTF_8)) }
            }
            val code = c.responseCode
            val stream = if (code in 200..299) c.inputStream else c.errorStream
            val text = stream?.bufferedReader(Charsets.UTF_8)?.use { it.readText() } ?: ""
            return Pair(code, text)
        } finally {
            c.disconnect()
        }
    }

    /** پہلے Web key، ناکام ہو تو Android key (Dart والے fsRequest جیسا) */
    private fun call(ctx: Context, method: String, path: String, body: String?): Pair<Int, String>? {
        val p = prefs(ctx)
        val project = p.getString("project", "") ?: ""
        val apiKey = p.getString("apiKey", "") ?: ""
        val androidKey = p.getString("androidKey", "") ?: ""
        val pkg = p.getString("pkg", "") ?: ""
        val sha1 = p.getString("sha1", "") ?: ""
        if (project.isEmpty()) return null
        val base = "https://firestore.googleapis.com/v1/projects/$project/databases/(default)/documents"
        val keys = ArrayList<Pair<String, Boolean>>()
        if (apiKey.isNotEmpty()) keys.add(Pair(apiKey, false))
        if (androidKey.isNotEmpty()) keys.add(Pair(androidKey, true))
        var last: Pair<Int, String>? = null
        for (k in keys) {
            val sep = if (path.contains("?")) "&" else "?"
            val r: Pair<Int, String>? = try {
                http(method, base + path + sep + "key=" + k.first, body, k.second, pkg, sha1)
            } catch (e: Exception) {
                null
            }
            if (r == null) continue
            last = r
            if (r.first == 200) return r
        }
        return last
    }

    // ---------------- نئی خبریں ----------------
    private class Item(val key: String, val title: String, val body: String)

    private fun strField(f: JSONObject, name: String): String =
        f.optJSONObject(name)?.optString("stringValue", "") ?: ""

    private fun expired(f: JSONObject): Boolean {
        val ts = f.optJSONObject("expireAt")?.optString("timestampValue", "") ?: ""
        if (ts.length < 19) return false
        return try {
            val fmt = SimpleDateFormat("yyyy-MM-dd'T'HH:mm:ss", Locale.US)
            fmt.timeZone = TimeZone.getTimeZone("UTC")
            val d = fmt.parse(ts.substring(0, 19))
            d != null && d.time < System.currentTimeMillis()
        } catch (e: Exception) {
            false
        }
    }

    @Synchronized
    fun poll(ctx: Context) {
        val p = prefs(ctx)
        val install = p.getString("install", "") ?: ""
        if ((p.getString("project", "") ?: "").isEmpty() || install.isEmpty()) return

        val shown = LinkedHashSet<String>()
        val saved = p.getString("shown", "") ?: ""
        if (saved.isNotEmpty()) for (k in saved.split("\n")) if (k.isNotEmpty()) shown.add(k)

        val items = ArrayList<Item>()
        var anyOk = false
        val sources = listOf(
            Pair("b:", "/broadcast?orderBy=createdAt%20desc&pageSize=15"),
            Pair("i:", "/inbox/$install/items?orderBy=createdAt%20desc&pageSize=15")
        )
        for (src in sources) {
            val r = call(ctx, "GET", src.second, null) ?: continue
            if (r.first != 200) continue
            anyOk = true
            val docs: org.json.JSONArray? = try {
                JSONObject(r.second).optJSONArray("documents")
            } catch (e: Exception) {
                null
            }
            if (docs == null) continue
            for (i in 0 until docs.length()) {
                val d = docs.optJSONObject(i) ?: continue
                val id = d.optString("name", "").substringAfterLast('/')
                if (id.isEmpty()) continue
                val f = d.optJSONObject("fields") ?: continue
                if (expired(f)) continue
                items.add(Item(src.first + id, strField(f, "title"), strField(f, "body")))
            }
        }
        if (!anyOk) return

        // پہلی بار: پرانی خبریں چپ چاپ "دیکھی ہوئی" مان لیں، نئے انسٹال پر پرانا شور نہ ہو
        if (!p.getBoolean("synced", false)) {
            for (x in items) shown.add(x.key)
            save(p, shown, true)
            return
        }

        // پرانی سے نئی کی ترتیب میں دکھائیں
        for (x in items.reversed()) {
            if (shown.contains(x.key)) continue
            if (show(ctx, x.key, x.title, x.body)) shown.add(x.key) else return
        }
        save(p, shown, true)
    }

    private fun save(p: android.content.SharedPreferences, shown: LinkedHashSet<String>, synced: Boolean) {
        var list = shown.toList()
        if (list.size > 100) list = list.subList(list.size - 100, list.size)
        p.edit().putString("shown", list.joinToString("\n")).putBoolean("synced", synced).apply()
    }

    /** true: دکھا دیا گیا (یا ضرورت نہیں)؛ false: نوٹیفکیشن بند ہیں، بعد میں دوبارہ کوشش ہو */
    private fun show(ctx: Context, key: String, title: String, body: String): Boolean {
        val nm = ctx.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        if (Build.VERSION.SDK_INT >= 24 && !nm.areNotificationsEnabled()) return false
        if (Build.VERSION.SDK_INT >= 26) {
            nm.createNotificationChannel(
                NotificationChannel(CHANNEL, "News and updates", NotificationManager.IMPORTANCE_DEFAULT)
            )
        }
        val launch = ctx.packageManager.getLaunchIntentForPackage(ctx.packageName)
        val flags = if (Build.VERSION.SDK_INT >= 23)
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT
        else PendingIntent.FLAG_UPDATE_CURRENT
        val b: Notification.Builder
        if (Build.VERSION.SDK_INT >= 26) {
            b = Notification.Builder(ctx, CHANNEL)
        } else {
            b = Notification.Builder(ctx)
        }
        val t = if (title.isEmpty()) "GPS Camera" else title
        b.setSmallIcon(android.R.drawable.ic_menu_camera)
            .setContentTitle(t)
            .setContentText(body)
            .setStyle(Notification.BigTextStyle().bigText(body))
            .setAutoCancel(true)
        if (launch != null) {
            b.setContentIntent(PendingIntent.getActivity(ctx, key.hashCode(), launch, flags))
        }
        nm.notify(key.hashCode(), b.build())
        return true
    }

    // ---------------- "ایپ انسٹال ہے" کی نشانی ----------------
    fun heartbeat(ctx: Context) {
        val p = prefs(ctx)
        if (!p.getBoolean("stats", false)) return
        val project = p.getString("project", "") ?: ""
        val install = p.getString("install", "") ?: ""
        if (project.isEmpty() || install.isEmpty()) return
        val doc = "projects/$project/databases/(default)/documents/installs/$install"
        val version = (p.getString("version", "") ?: "").replace("\"", "")
        val body = "{\"writes\":[{\"update\":{\"name\":\"$doc\",\"fields\":{\"version\":{\"stringValue\":\"$version\"}}}," +
            "\"updateMask\":{\"fieldPaths\":[\"version\"]}," +
            "\"updateTransforms\":[{\"fieldPath\":\"lastPing\",\"setToServerValue\":\"REQUEST_TIME\"}]}]}"
        call(ctx, "POST", ":commit", body)
    }
}

class PushWorker(ctx: Context, params: WorkerParameters) : Worker(ctx, params) {
    override fun doWork(): Result {
        try {
            val p = PushCore.prefs(applicationContext)
            if (p.getBoolean("push", true)) PushCore.poll(applicationContext)
            PushCore.heartbeat(applicationContext)
        } catch (e: Throwable) {
            // خاموشی سے نظر انداز - اگلی بار پھر کوشش
        }
        return Result.success()
    }
}
