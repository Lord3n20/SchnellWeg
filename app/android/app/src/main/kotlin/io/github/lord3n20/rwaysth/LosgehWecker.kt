package io.github.lord3n20.schnellweg

import android.app.AlarmManager
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.ContentUris
import android.content.Context
import android.content.Intent
import android.os.Handler
import android.os.Looper
import android.provider.CalendarContract
import io.flutter.FlutterInjector
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.dart.DartExecutor
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

// Losgeh-Wecker (D-29): liest Termine mit Ort aus dem Android-Kalender (bleiben auf dem Handy; die App sucht nur den
// Ortstext wie eine eingetippte Suche) und meldet sich zur berechneten Losgehzeit. Die Zeit rechnet die App, sobald
// sie geöffnet wird; hier liegen der Wecker (AlarmManager), die Meldung und ein zweiter Wecker 10 min vorher, der die
// Zeit einmal im Hintergrund nachrechnen lässt (Nachrechner: Flutter-Engine ohne Oberfläche, Dart losgehNachrechnen). Vorerst lautlos (Kanal ohne Ton und
// Vibration, Betreiber 28.10.); Ton lässt sich in den Android-Einstellungen des Kanals einschalten.
object LosgehWecker {
    private const val KANAL = "losgehen"
    private const val NR = 31
    private const val NR_REISE = 32 // „Wann muss ich los?“ der aktiven Route: eigener Wecker und eigene Meldung

    /** Termine mit Ort, die in den nächsten [stunden] beginnen; ganztägige zählen nicht. */
    fun termine(c: Context, stunden: Int): List<Map<String, Any>> {
        val jetzt = System.currentTimeMillis()
        val uri = CalendarContract.Instances.CONTENT_URI.buildUpon().also {
            ContentUris.appendId(it, jetzt)
            ContentUris.appendId(it, jetzt + stunden * 3_600_000L)
        }.build()
        val spalten = arrayOf(CalendarContract.Instances.TITLE, CalendarContract.Instances.EVENT_LOCATION,
            CalendarContract.Instances.BEGIN, CalendarContract.Instances.ALL_DAY)
        val out = mutableListOf<Map<String, Any>>()
        c.contentResolver.query(uri, spalten, null, null, "${CalendarContract.Instances.BEGIN} ASC")?.use { z ->
            while (z.moveToNext()) {
                val ort = z.getString(1)?.trim().orEmpty()
                if (ort.isEmpty() || z.getInt(3) == 1 || z.getLong(2) < jetzt) continue
                out += mapOf("titel" to (z.getString(0) ?: "Termin"), "ort" to ort, "beginn" to z.getLong(2))
            }
        }
        return out
    }

    /** Wecker auf [zeit] (ms) stellen; ersetzt einen vorherigen. Exakt, wenn das System es erlaubt, sonst ungefähr.
     *  [nachrechnen] (ms) stellt zusätzlich den Nachrechner, null löscht ihn. */
    fun stellen(c: Context, zeit: Long, titel: String, text: String, nachrechnen: Long?, reise: Boolean = false) {
        val am = c.getSystemService(AlarmManager::class.java)
        val pi = absicht(c, titel, text, reise)
        if (am.canScheduleExactAlarms()) am.setExactAndAllowWhileIdle(AlarmManager.RTC_WAKEUP, zeit, pi)
        else am.setWindow(AlarmManager.RTC_WAKEUP, zeit - 60_000, 120_000, pi)
        if (nachrechnen == null) am.cancel(nachrechnenAbsicht(c, reise))
        else am.setAndAllowWhileIdle(AlarmManager.RTC_WAKEUP, nachrechnen, nachrechnenAbsicht(c, reise))
    }

    fun loeschen(c: Context, reise: Boolean = false) = c.getSystemService(AlarmManager::class.java).run {
        cancel(absicht(c, "", "", reise))
        cancel(nachrechnenAbsicht(c, reise))
    }

    /** stellen/loeschen vom Kanal schnellweg/losgehen (App und Nachrechner). */
    fun kanal(c: Context, call: MethodCall, result: MethodChannel.Result) = when (call.method) {
        "stellen", "stellenReise" -> result.success(stellen(c, call.argument<Number>("zeit")!!.toLong(),
            call.argument<String>("titel")!!, call.argument<String>("text")!!,
            call.argument<Number>("nachrechnen")?.toLong(), call.method == "stellenReise").let { null })
        "loeschen", "loeschenReise" -> result.success(loeschen(c, call.method == "loeschenReise").let { null })
        else -> result.notImplemented()
    }

    private fun absicht(c: Context, titel: String, text: String, reise: Boolean) = PendingIntent.getBroadcast(c,
        if (reise) 2 else 0,
        Intent(c, Melder::class.java).putExtra("titel", titel).putExtra("text", text)
            .putExtra("nr", if (reise) NR_REISE else NR),
        PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT)

    private fun nachrechnenAbsicht(c: Context, reise: Boolean) = PendingIntent.getBroadcast(c, if (reise) 3 else 1,
        Intent(c, Nachrechner::class.java), PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT)

    /** Startet Dart losgehNachrechnen in einer Engine ohne Oberfläche; die stellt den Wecker neu und meldet „fertig“.
     *  Nach 45 s wird spätestens aufgeräumt (Broadcast darf im Hintergrund knapp eine Minute laufen). */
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
                MethodChannel(engine.dartExecutor.binaryMessenger, "schnellweg/losgehen").setMethodCallHandler { call, result ->
                    if (call.method != "fertig") return@setMethodCallHandler kanal(app, call, result)
                    result.success(null)
                    haupt.post(ende)
                }
                engine.dartExecutor.executeDartEntrypoint(
                    DartExecutor.DartEntrypoint(loader.findAppBundlePath(), "losgehNachrechnen"))
            }
        }
    }

    class Melder : BroadcastReceiver() {
        override fun onReceive(c: Context, i: Intent) {
            val nm = c.getSystemService(NotificationManager::class.java)
            nm.createNotificationChannel(NotificationChannel(KANAL, "Losgeh-Wecker", NotificationManager.IMPORTANCE_DEFAULT)
                .apply { setSound(null, null); enableVibration(false) })
            val oeffnen = PendingIntent.getActivity(c, 0, Intent(c, MainActivity::class.java)
                .addFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP), PendingIntent.FLAG_IMMUTABLE)
            nm.notify(i.getIntExtra("nr", NR), Notification.Builder(c, KANAL)
                .setSmallIcon(android.R.drawable.ic_lock_idle_alarm)
                .setContentTitle(i.getStringExtra("titel"))
                .setContentText(i.getStringExtra("text"))
                .setStyle(Notification.BigTextStyle().bigText(i.getStringExtra("text")))
                .setContentIntent(oeffnen)
                .setAutoCancel(true)
                .build())
        }
    }
}
