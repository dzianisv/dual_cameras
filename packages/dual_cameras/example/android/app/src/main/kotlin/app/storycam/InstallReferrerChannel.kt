package app.storycam

import android.content.Context
import android.os.Handler
import android.os.Looper
import android.os.RemoteException
import android.util.Log
import com.android.installreferrer.api.InstallReferrerClient
import com.android.installreferrer.api.InstallReferrerStateListener
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.ByteArrayOutputStream
import java.nio.ByteBuffer
import java.nio.charset.CharacterCodingException
import java.nio.charset.CodingErrorAction
import java.nio.charset.StandardCharsets
import java.util.concurrent.atomic.AtomicBoolean

/**
 * `dual_cameras_example/install_referrer` — Play install-referrer
 * attribution (lever 73, issue #139). No pub dependency: one Gradle
 * line (`com.android.installreferrer:installreferrer:2.2`, pure
 * Java/Kotlin AAR, no native libs) and this channel, following the
 * UpdateChannel precedent (lever 63).
 *
 * One method, `getInstallReferrer`, returning a map with `status`
 * (`ok`, `service_unavailable`, `feature_not_supported`,
 * `developer_error`, `service_disconnected`, `timeout`, `error`) and,
 * on `ok` only, the sanitized `utm_source` / `utm_medium` /
 * `utm_campaign` fields that survived the allowlist. Absent keys mean
 * absent/organic. The raw referrer string never crosses the channel,
 * and the `ReferrerDetails` timestamps and `googlePlayInstantParam`
 * are never read — only `installReferrer` is.
 *
 * A fresh client is built per call with the application context (no
 * Activity needed; the client binds to the Play Store service). A
 * second call while one is in flight joins the pending-result list
 * and receives the same map — never a second client/connection. There
 * is no in-call reconnect loop: the retry unit is the next launch,
 * under the Dart attempt cap.
 *
 * Sanitization here mirrors the Dart side in analytics.dart exactly —
 * a change to one without the other is a defect. Only allowlisted
 * values may leave this object; click IDs, timestamps, and arbitrary
 * parameters never persist, never leave, never log. Logging is the
 * status only, never referrer content or field values.
 */
object InstallReferrerChannel {
    const val NAME = "dual_cameras_example/install_referrer"

    private const val TAG = "InstallReferrer"
    private const val TIMEOUT_MS = 4_000L
    private const val MAX_REFERRER_LENGTH = 512

    // Allowlists, identical to analytics.dart. The campaign set is the
    // 28 published page slugs; a future slug is dropped until it is
    // added here and in Dart in the same change that starts emitting
    // the tag.
    private val allowedSources = setOf("website", "share")
    private val allowedMediums = setOf("cta", "share", "qr", "video", "app")
    private val allowedCampaigns = setOf(
        "home",
        "storycam",
        "privacy",
        "blog-hub",
        "latest",
        "404",
        "add-map-to-video-android",
        "avtosubtitry-na-video",
        "bereal-style-dual-camera-video",
        "dual-camera-compatibility-check-android",
        "dual-camera-recording-guide",
        "dual-camera-sports-action-video",
        "dual-camera-video-tiktok-reels-shorts-android",
        "front-aur-back-camera-ek-saath-record-kaise-karein-android",
        "front-und-rueckkamera-gleichzeitig-aufnehmen-android",
        "grabar-camara-frontal-y-trasera-a-la-vez-android",
        "gravar-camera-frontal-e-traseira-ao-mesmo-tempo-android",
        "how-to-record-front-and-back-cameras-android",
        "intervyu-na-odin-telefon",
        "merekam-kamera-depan-dan-belakang-bersamaan-android",
        "offline-captions-russian-english",
        "reaction-videos-front-back-camera",
        "record-interview-both-sides-one-phone",
        "travel-vlog-story",
        "video-reaktsiya-kartinka-v-kartinke",
        "video-s-veloprogulki",
        "videoblog-puteshestviy",
        "zapis-s-dvuh-kamer",
    )
    private val campaignPattern = Regex("^[a-z0-9][a-z0-9-]{0,63}$")
    private val knownKeys = setOf("utm_source", "utm_medium", "utm_campaign")

    private val handler = Handler(Looper.getMainLooper())

    /** One in-flight resolution: its client, exactly-once guard, and
     * every result waiting on it. Identity matters — a stale callback
     * from a previous session must never finish a later one. */
    private class Session(val client: InstallReferrerClient) {
        val completed = AtomicBoolean(false)
        val pending = mutableListOf<MethodChannel.Result>()
        var timeout: Runnable? = null
    }

    private var session: Session? = null

    @Synchronized
    fun handle(context: Context, call: MethodCall, result: MethodChannel.Result) {
        if (call.method != "getInstallReferrer") {
            result.notImplemented()
            return
        }
        val inFlight = session
        if (inFlight != null) {
            inFlight.pending.add(result)
            return
        }
        val client = InstallReferrerClient.newBuilder(context.applicationContext)
            .build()
        val newSession = Session(client)
        newSession.pending.add(result)
        session = newSession
        val timeout = Runnable { finish(newSession, "timeout", emptyMap()) }
        newSession.timeout = timeout
        handler.postDelayed(timeout, TIMEOUT_MS)
        try {
            client.startConnection(listenerFor(newSession))
        } catch (e: Exception) {
            finish(newSession, "error", emptyMap())
        }
    }

    private fun listenerFor(session: Session): InstallReferrerStateListener =
        object : InstallReferrerStateListener {
            override fun onInstallReferrerSetupFinished(responseCode: Int) {
                when (responseCode) {
                    InstallReferrerClient.InstallReferrerResponse.OK -> {
                        try {
                            val details = session.client.installReferrer
                            val fields = sanitize(details.installReferrer)
                            finish(session, "ok", fields)
                        } catch (e: RemoteException) {
                            finish(session, "error", emptyMap())
                        } catch (e: Exception) {
                            finish(session, "error", emptyMap())
                        }
                    }
                    InstallReferrerClient.InstallReferrerResponse
                        .SERVICE_UNAVAILABLE ->
                        finish(session, "service_unavailable", emptyMap())
                    InstallReferrerClient.InstallReferrerResponse
                        .FEATURE_NOT_SUPPORTED ->
                        finish(session, "feature_not_supported", emptyMap())
                    InstallReferrerClient.InstallReferrerResponse
                        .DEVELOPER_ERROR ->
                        finish(session, "developer_error", emptyMap())
                    InstallReferrerClient.InstallReferrerResponse
                        .SERVICE_DISCONNECTED ->
                        finish(session, "service_disconnected", emptyMap())
                    else -> finish(session, "error", emptyMap())
                }
            }

            override fun onInstallReferrerServiceDisconnected() {
                finish(session, "service_disconnected", emptyMap())
            }
        }

    /**
     * Terminal path for every outcome: exactly once per session,
     * cancels the timeout, ends the connection, and completes every
     * pending result once with the same map. A callback arriving after
     * completion (timeout, detach, disconnect race) is a no-op.
     */
    private fun finish(
        session: Session,
        status: String,
        fields: Map<String, String>,
    ) {
        val results: List<MethodChannel.Result>
        synchronized(this) {
            if (!session.completed.compareAndSet(false, true)) return
            session.timeout?.let { handler.removeCallbacks(it) }
            if (this.session === session) this.session = null
            results = session.pending.toList()
            session.pending.clear()
        }
        endConnection(session)
        Log.i(TAG, "install referrer: $status")
        val reply = HashMap<String, Any?>()
        reply["status"] = status
        reply.putAll(fields)
        // MethodChannel results complete on the main thread.
        handler.post {
            for (result in results) {
                try {
                    result.success(reply)
                } catch (e: Exception) {
                    // Engine went away mid-completion; nothing to do.
                }
            }
        }
    }

    private fun endConnection(session: Session) {
        try {
            session.client.endConnection()
        } catch (e: Exception) {
            // Never thrown through: ending a never-connected or
            // already-ended client is guarded, per the design.
        }
    }

    /**
     * Engine detach: cancel the timeout, end the connection, and
     * abandon pending results without completing them (same documented
     * semantic as UpdateChannel.detach() — completing into a dead
     * engine is unsafe; if the Dart isolate somehow survives, its 5 s
     * timeout fires).
     */
    @Synchronized
    fun detach() {
        val current = session ?: return
        session = null
        current.completed.set(true)
        current.timeout?.let { handler.removeCallbacks(it) }
        current.pending.clear()
        endConnection(current)
    }

    /**
     * Parse + sanitize the raw referrer. Longer than 512 chars drops
     * all fields. Split on `&`; each segment splits at the first `=`;
     * keys must match exactly (case-sensitive), unknown keys are
     * ignored, duplicate keys drop the field entirely, empty values
     * drop, no trimming. Values are URL-decoded once as UTF-8 with
     * `+` kept literal; malformed escapes or invalid UTF-8 drop the
     * field. Survivors must pass the allowlists.
     */
    private fun sanitize(referrer: String?): Map<String, String> {
        if (referrer == null || referrer.length > MAX_REFERRER_LENGTH) {
            return emptyMap()
        }
        val seen = mutableSetOf<String>()
        val values = mutableMapOf<String, String>()
        for (segment in referrer.split('&')) {
            val eq = segment.indexOf('=')
            if (eq < 0) continue
            val key = segment.substring(0, eq)
            if (key !in knownKeys) continue
            if (!seen.add(key)) {
                // Duplicate key: ambiguity drops the field entirely.
                values.remove(key)
                continue
            }
            val rawValue = segment.substring(eq + 1)
            if (rawValue.isEmpty()) continue
            val decoded = decodeOnce(rawValue) ?: continue
            values[key] = decoded
        }
        val fields = mutableMapOf<String, String>()
        values["utm_source"]?.takeIf { it in allowedSources }
            ?.let { fields["utm_source"] = it }
        values["utm_medium"]?.takeIf { it in allowedMediums }
            ?.let { fields["utm_medium"] = it }
        values["utm_campaign"]
            ?.takeIf { it in allowedCampaigns && campaignPattern.matches(it) }
            ?.let { fields["utm_campaign"] = it }
        return fields
    }

    /** Percent-decode once as strict UTF-8; `+` stays literal.
     * Returns null on malformed escapes or invalid UTF-8. */
    private fun decodeOnce(value: String): String? {
        val bytes = ByteArrayOutputStream(value.length)
        var i = 0
        while (i < value.length) {
            val c = value[i]
            if (c == '%') {
                if (i + 2 >= value.length) return null
                val hi = Character.digit(value[i + 1], 16)
                val lo = Character.digit(value[i + 2], 16)
                if (hi < 0 || lo < 0) return null
                bytes.write(hi * 16 + lo)
                i += 3
            } else {
                bytes.write(c.toString().toByteArray(StandardCharsets.UTF_8))
                i++
            }
        }
        return try {
            StandardCharsets.UTF_8.newDecoder()
                .onMalformedInput(CodingErrorAction.REPORT)
                .onUnmappableCharacter(CodingErrorAction.REPORT)
                .decode(ByteBuffer.wrap(bytes.toByteArray()))
                .toString()
        } catch (e: CharacterCodingException) {
            null
        }
    }
}
