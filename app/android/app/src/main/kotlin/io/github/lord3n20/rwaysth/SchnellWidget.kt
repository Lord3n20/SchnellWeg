package io.github.lord3n20.schnellweg

import android.Manifest
import android.app.Activity
import android.app.AlarmManager
import android.app.PendingIntent
import android.appwidget.AppWidgetManager
import android.appwidget.AppWidgetProvider
import android.content.BroadcastReceiver
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.content.res.Configuration
import android.location.Location
import android.location.LocationManager
import android.net.Uri
import android.os.Bundle
import android.os.CancellationSignal
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import android.util.TypedValue
import android.view.View
import android.widget.RemoteViews
import io.flutter.FlutterInjector
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.dart.DartExecutor
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import org.json.JSONObject
import java.io.File

/** Homescreen-Widget (D-66): Den Inhalt rechnet Dart (lib/widget_daten.dart), hier wird nur gezeichnet. */
class SchnellWidget : AppWidgetProvider() {
    override fun onUpdate(c: Context, m: AppWidgetManager, ids: IntArray) {
        zeichnen(c)
        nachrechnen(c)
    }

    override fun onAppWidgetOptionsChanged(c: Context, m: AppWidgetManager, id: Int, neu: Bundle) = zeichnen(c)

    override fun onDisabled(c: Context) = c.getSystemService(AlarmManager::class.java).cancel(nachrechnenAbsicht(c))

    /** Startet Dart widgetNachrechnen in einer Engine ohne Oberfläche (wie LosgehWecker.Nachrechner). */
    class Nachrechner : BroadcastReceiver() {
        override fun onReceive(c: Context, i: Intent) {
            val fertig = goAsync()
            val app = c.applicationContext
            val haupt = Handler(Looper.getMainLooper())
            val loader = FlutterInjector.instance().flutterLoader()
            loader.startInitialization(app)
            loader.ensureInitializationCompleteAsync(app, null, haupt) {
                val engine = FlutterEngine(app)
                var aus = false
                val ende = Runnable {
                    if (!aus) {
                        aus = true
                        engine.destroy()
                        fertig.finish()
                    }
                }
                haupt.postDelayed(ende, 45_000)
                MethodChannel(engine.dartExecutor.binaryMessenger, KANAL).setMethodCallHandler { call, result ->
                    if (call.method != "fertig") return@setMethodCallHandler kanal(app, call, result)
                    result.success(null)
                    haupt.post(ende)
                }
                engine.dartExecutor.executeDartEntrypoint(
                    DartExecutor.DartEntrypoint(loader.findAppBundlePath(), "widgetNachrechnen"))
            }
        }
    }

    companion object {
        const val KANAL = "schnellweg/widget"

        fun ids(c: Context): IntArray =
            AppWidgetManager.getInstance(c).getAppWidgetIds(ComponentName(c, SchnellWidget::class.java))

        fun kanal(c: Context, call: MethodCall, result: MethodChannel.Result) {
            when (call.method) {
                "liste" -> result.success(ids(c).toList())
                "zeichnen" -> {
                    zeichnen(c)
                    result.success(null)
                }
                else -> result.notImplemented()
            }
        }

        fun nachrechnen(c: Context) = c.sendBroadcast(Intent(c, Nachrechner::class.java))

        private fun nachrechnenAbsicht(c: Context) = PendingIntent.getBroadcast(c, 0,
            Intent(c, Nachrechner::class.java), PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT)

        /** Für „Nächste Haltestelle“: zuletzt bekannter Standort. */
        fun ortMerken(c: Context, l: Location) {
            if (ids(c).isEmpty()) return
            val f = File(c.filesDir, "widget_ort.json")
            if (System.currentTimeMillis() - f.lastModified() < 60_000) return // beim Fahren kommt jede Sekunde einer
            f.writeText(
                JSONObject().put("lat", l.latitude).put("lon", l.longitude).toString())
        }

        private fun lesen(c: Context, id: Int): JSONObject? = try {
            JSONObject(File(c.filesDir, "widget_$id.json").readText())
        } catch (_: Exception) {
            null
        }

        // Eigene data-URI je Ziel: sonst teilen sich die PendingIntents ihre Extras.
        private fun oeffnen(c: Context, ziel: JSONObject?, nr: String): PendingIntent {
            val i = Intent(c, MainActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP)
                .setData(Uri.parse("schnellweg://widget/$nr"))
            if (ziel != null) i.setAction(MainActivity.KURZBEFEHL)
                .putExtra("art", ziel.getString("kind")).putExtra("name", ziel.getString("name"))
                .putExtra("detail", ziel.optString("detail"))
                .putExtra("lat", ziel.getDouble("lat")).putExtra("lon", ziel.getDouble("lon"))
            return PendingIntent.getActivity(c, 0, i, PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT)
        }

        fun zeichnen(c: Context) {
            val m = AppWidgetManager.getInstance(c)
            val jetzt = System.currentTimeMillis()
            var naechste = Long.MAX_VALUE
            for (id in ids(c)) {
                val j = lesen(c, id)
                m.updateAppWidget(id, ansicht(c, id, j, m.getAppWidgetOptions(id)))
                val n = j?.optLong("naechste") ?: 0L
                if (n > 0) naechste = minOf(naechste, maxOf(n, jetzt + 60_000))
            }
            val alarm = c.getSystemService(AlarmManager::class.java)
            // ohne Aufwecken: kommt erst, wenn das Gerät ohnehin wach ist
            if (naechste == Long.MAX_VALUE) alarm.cancel(nachrechnenAbsicht(c))
            else alarm.setWindow(AlarmManager.ELAPSED_REALTIME, SystemClock.elapsedRealtime() + naechste - jetzt,
                60_000, nachrechnenAbsicht(c))
        }

        private fun ansicht(c: Context, id: Int, j: JSONObject?, groesseDp: Bundle): RemoteViews {
            val v = RemoteViews(c.packageName, R.layout.widget)
            val nachts = c.resources.configuration.uiMode and Configuration.UI_MODE_NIGHT_MASK == Configuration.UI_MODE_NIGHT_YES
            val dunkel = when (j?.optString("farbe")) { "dunkel" -> true; "hell" -> false; else -> nachts }
            val vorn = if (dunkel) 0xFFF1F1F4.toInt() else 0xFF16181D.toInt()
            val leise = if (dunkel) 0xFFA9ADB8.toInt() else 0xFF5B606B.toInt()
            val g = 13f + 2f * ((j?.optInt("groesse", 1) ?: 1) - 1)
            v.setImageViewResource(R.id.grund, if (dunkel) R.drawable.widget_dunkel else R.drawable.widget_hell)
            v.setInt(R.id.grund, "setImageAlpha", (j?.optInt("deckkraft", 90) ?: 90) * 255 / 100)
            fun text(view: RemoteViews, wo: Int, t: String, farbe: Int, sp: Float) {
                view.setTextViewText(wo, t)
                view.setTextColor(wo, farbe)
                view.setTextViewTextSize(wo, TypedValue.COMPLEX_UNIT_SP, sp)
                view.setViewVisibility(wo, if (t.isEmpty()) View.GONE else View.VISIBLE)
            }
            text(v, R.id.titel, j?.optString("titel") ?: "SchnellWeg", vorn, g)
            text(v, R.id.stand, j?.optString("stand") ?: "", leise, g - 3)
            text(v, R.id.hinweis, j?.optString("hinweis") ?: "Lädt … (↻)", leise, g - 1)
            v.setInt(R.id.neu, "setColorFilter", leise)
            v.setOnClickPendingIntent(R.id.wurzel, oeffnen(c, null, "$id"))
            v.setOnClickPendingIntent(R.id.neu, PendingIntent.getActivity(c, 0,
                Intent(c, WidgetStandort::class.java).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK),
                PendingIntent.FLAG_IMMUTABLE))
            v.removeAllViews(R.id.zeilen)
            val zeilen = j?.optJSONArray("zeilen") ?: return v
            // so viele, wie in die aktuelle Höhe passen
            val hoehe = groesseDp.getInt(AppWidgetManager.OPTION_APPWIDGET_MAX_HEIGHT, 0)
            val passen = if (hoehe > 0) maxOf(1, ((hoehe - 16 - g * 2) / (g * 1.7f)).toInt()) else zeilen.length()
            var frei = passen
            val jetzt = System.currentTimeMillis()
            for (n in 0 until zeilen.length()) {
                val z = zeilen.getJSONObject(n)
                val bis = z.optLong("bis")
                if (bis > 0 && bis < jetzt - 60_000) continue
                if (frei-- <= 0) break
                val r = RemoteViews(c.packageName, R.layout.widget_zeile)
                text(r, R.id.text, z.getString("text"), vorn, g)
                text(r, R.id.unter, z.optString("unter"), leise, g - 3)
                text(r, R.id.rechts, z.optString("rechts"), vorn, g)
                z.optJSONObject("ziel")?.let { r.setOnClickPendingIntent(R.id.zeile, oeffnen(c, it, "$id/$n")) }
                v.addView(R.id.zeilen, r)
            }
            return v
        }
    }
}

/** ↻ im Widget: Standort holen (geht nur mit sichtbarer Activity, darum eine durchsichtige) und neu rechnen. */
class WidgetStandort : Activity() {
    private var fertig = false

    override fun onCreate(b: Bundle?) {
        super.onCreate(b)
        if (checkSelfPermission(Manifest.permission.ACCESS_COARSE_LOCATION) != PackageManager.PERMISSION_GRANTED) return ende()
        val lm = getSystemService(LocationManager::class.java)
        val ab = CancellationSignal()
        Handler(Looper.getMainLooper()).postDelayed({ ab.cancel(); ende() }, 5_000)
        try {
            lm.getCurrentLocation(LocationManager.FUSED_PROVIDER, ab, mainExecutor) { l ->
                if (l != null) SchnellWidget.ortMerken(this, l)
                ende()
            }
        } catch (_: Exception) {
            ende()
        }
    }

    private fun ende() {
        if (fertig) return
        fertig = true
        SchnellWidget.nachrechnen(applicationContext)
        finish()
    }
}

/** Einstellseite: Flutter mit dem Einstieg widgetKonfig. */
class WidgetEinstellen : FlutterActivity() {
    private val id get() = intent.getIntExtra(AppWidgetManager.EXTRA_APPWIDGET_ID, AppWidgetManager.INVALID_APPWIDGET_ID)

    override fun getDartEntrypointFunctionName() = "widgetKonfig"

    override fun configureFlutterEngine(engine: FlutterEngine) {
        super.configureFlutterEngine(engine)
        MethodChannel(engine.dartExecutor.binaryMessenger, SchnellWidget.KANAL).setMethodCallHandler { call, result ->
            when (call.method) {
                "id" -> result.success(id)
                "fertig" -> {
                    setResult(RESULT_OK, Intent().putExtra(AppWidgetManager.EXTRA_APPWIDGET_ID, id))
                    result.success(null)
                    finish()
                }
                else -> SchnellWidget.kanal(applicationContext, call, result)
            }
        }
    }
}
