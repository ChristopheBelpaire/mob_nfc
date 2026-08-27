// mob_nfc plugin — Android bridge (NfcAdapter reader mode).
//
// MobPluginBootstrap.registerAll() calls register() at startup and hands over
// the Activity (MobActivityAware). The native thunks (nativeRegister + the
// deliver hooks) are exported from the sibling zig NIF mob_nfc_nif.zig.
//
// No MobPermissionProvider: android.permission.NFC is an install-time "normal"
// permission, so there is nothing to request at runtime — availability is a
// hardware/settings question, answered by nfc_available().
//
// DESIGN NOTE: reader mode (enableReaderMode) rather than the foreground
// dispatch / intent-filter route. Reader mode needs no <intent-filter> in the
// host AndroidManifest — which the plugin manifest cannot contribute anyway —
// keeps the platform's own tag-discovered UI and sound out of the way, and
// binds the tag to a callback we own instead of to an Activity relaunch.
// The cost is that it only works while the host Activity is in the foreground.
package io.mob.nfc

import android.app.Activity
import android.nfc.NfcAdapter
import android.nfc.Tag
import android.nfc.tech.IsoDep
import android.nfc.tech.Ndef
import android.nfc.tech.NfcA
import android.nfc.tech.NfcB
import android.nfc.tech.NfcF
import android.nfc.tech.NfcV
import android.nfc.tech.TagTechnology
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.util.Log
import org.json.JSONObject
import java.io.IOException
import java.lang.ref.WeakReference
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicLong

object MobNfcBridge : io.mob.plugin.MobActivityAware {
    private const val TAG = "MobNfc"

    private var activityRef: WeakReference<Activity>? = null

    @JvmStatic external fun nativeRegister()

    // {:nfc, :tag, %{id:, tech:, ndef:, max_transceive:}} — an empty `ndef`
    // array means the tag carries no NDEF message (the Zig side maps it to nil).
    @JvmStatic external fun nativeDeliverTag(
        pid: Long,
        id: ByteArray,
        tech: String,
        ndef: ByteArray,
        maxTransceive: Int,
    )

    // {:nfc, :response, binary}
    @JvmStatic external fun nativeDeliverResponse(
        pid: Long,
        bytes: ByteArray,
    )

    // {:nfc, :error, %{reason:, message:}}
    @JvmStatic external fun nativeDeliverError(
        pid: Long,
        reason: String,
        message: String,
    )

    // {:nfc, :session_closed}
    @JvmStatic external fun nativeDeliverClosed(pid: Long)

    @JvmStatic fun register() = nativeRegister()

    override fun setActivity(activity: Activity) {
        activityRef = WeakReference(activity)
    }

    // ── Session state ─────────────────────────────────────────────────────
    // Written from the NIF (a BEAM scheduler thread) and from the reader
    // callback (a binder thread), read from both plus the io executor, hence
    // @Volatile throughout.
    @Volatile private var sessionPid: Long = 0L

    @Volatile private var sessionMode: String = "ndef"

    @Volatile private var transport: TagTransport? = null

    private val mainHandler = Handler(Looper.getMainLooper())

    // IsoDep.transceive and Ndef.connect are blocking I/O against the tag. The
    // NIF calls in on a BEAM scheduler thread, so every tag operation hops here
    // instead — a blocked scheduler stalls the whole VM.
    private val io = Executors.newSingleThreadExecutor()

    private var timeoutRunnable: Runnable? = null

    // Reader mode suppresses Android's own tag dispatch while it is enabled.
    // :ndef mode closes the session on the first read — but the tag is still
    // against the phone at that moment, so disabling the reader immediately
    // hands that same tag straight to the platform, which launches a browser
    // for any URI record. Keep the reader on a moment longer, long enough for
    // the tag to leave the field.
    private const val DISPATCH_GRACE_MS = 2_500L

    // Guards the delayed disable above: if a new session starts inside the
    // grace window, the pending disable must not tear down its reader mode.
    private val sessionGen = AtomicLong(0L)

    @JvmStatic
    fun nfc_available(): String {
        val activity = activityRef?.get() ?: return "unavailable"
        val adapter = NfcAdapter.getDefaultAdapter(activity) ?: return "unavailable"
        return if (adapter.isEnabled) "ok" else "disabled"
    }

    @JvmStatic
    fun nfc_start_session(
        pid: Long,
        optsJson: String,
    ) {
        val activity =
            activityRef?.get() ?: run {
                nativeDeliverError(pid, "unavailable", "no host activity")
                return
            }
        val adapter =
            NfcAdapter.getDefaultAdapter(activity) ?: run {
                nativeDeliverError(pid, "unavailable", "device has no NFC adapter")
                return
            }
        if (!adapter.isEnabled) {
            nativeDeliverError(pid, "disabled", "NFC is switched off in system settings")
            return
        }

        val opts =
            try {
                JSONObject(optsJson)
            } catch (e: org.json.JSONException) {
                JSONObject()
            }
        // This object is a JVM singleton and outlives the BEAM: `mix mob.deploy`
        // without --native restarts the Elixir app but not the Android process,
        // so state from a session whose owner is long gone is still sitting
        // here. A stale `transport` was the worst of it — armTimeout only fires
        // while `transport == null`, so one leftover connection disabled the
        // timeout permanently. Start from a clean slate instead of trusting it.
        resetSessionState()

        sessionPid = pid
        sessionGen.incrementAndGet()
        sessionMode = opts.optString("mode", "ndef")
        val timeoutMs = opts.optLong("timeout_ms", 20_000L)

        var flags = pollingFlags(opts) or NfcAdapter.FLAG_READER_NO_PLATFORM_SOUNDS
        // In :tag mode the platform's NDEF probe costs a round trip we never
        // use — we connect IsoDep ourselves the moment the tag appears.
        if (sessionMode == "tag") flags = flags or NfcAdapter.FLAG_READER_SKIP_NDEF_CHECK

        // The reader checks the tag is still there every 125 ms by default, and
        // treats one missed check as a removal. A hand holding a phone against a
        // tag drops the field far more often than that, which shows up as a tag
        // that "won't read". A longer window rides over the jitter; the cost is
        // only that an actual removal is noticed later.
        val extras = Bundle().apply { putInt(NfcAdapter.EXTRA_READER_PRESENCE_CHECK_DELAY, 500) }

        // enableReaderMode runs inside a post, where a throw would be swallowed by
        // the looper and leave the caller waiting for a tag nobody is looking
        // for. Report it instead, and log the flags — a session that polls the
        // wrong technology looks identical to one that polls nothing.
        mainHandler.post {
            try {
                adapter.enableReaderMode(activity, ::onTagDiscovered, flags, extras)
                Log.i(TAG, "reader mode enabled: mode=$sessionMode flags=0x${flags.toString(16)}")
            } catch (e: RuntimeException) {
                Log.e(TAG, "enableReaderMode failed: ${e.message}")
                nativeDeliverError(pid, "unavailable", e.message ?: "enableReaderMode failed")
            }
        }
        armTimeout(timeoutMs)
    }

    // Mirrors MobNfc's :polling option. Defaults to ISO 14443 (NFC-A/B) alone:
    // the controller round-robins across the technologies it polls, so each
    // extra one makes an NFC-A tag take longer to spot, and NFC-A/B is what
    // NTAG, MIFARE and DESFire all speak.
    private fun pollingFlags(opts: JSONObject): Int {
        val names = opts.optJSONArray("polling")
        var flags = 0
        for (i in 0 until (names?.length() ?: 0)) {
            flags =
                flags or
                when (names?.optString(i)) {
                    "iso14443" -> NfcAdapter.FLAG_READER_NFC_A or NfcAdapter.FLAG_READER_NFC_B
                    "iso15693" -> NfcAdapter.FLAG_READER_NFC_V
                    "iso18092" -> NfcAdapter.FLAG_READER_NFC_F
                    else -> 0
                }
        }
        return if (flags == 0) NfcAdapter.FLAG_READER_NFC_A or NfcAdapter.FLAG_READER_NFC_B else flags
    }

    @JvmStatic
    fun nfc_stop_session() {
        closeSession(deliverClosed = true)
    }

    // Drops any connection and pending timer without delivering anything: the
    // process that would have received it may no longer exist.
    private fun resetSessionState() {
        cancelTimeout()
        transport?.let {
            try {
                it.close()
            } catch (e: IOException) {
                Log.w(TAG, "stale ${it.name} close failed: ${e.message}")
            }
        }
        if (transport != null) Log.i(TAG, "discarded stale tag connection")
        transport = null
        sessionPid = 0L
    }

    @JvmStatic
    fun nfc_transceive(
        pid: Long,
        hexApdu: String,
    ) {
        val open =
            transport ?: run {
                nativeDeliverError(pid, "no_tag", "no connected tag — start a :tag session and wait for {:nfc, :tag, _}")
                return
            }
        val apdu =
            try {
                decodeHex(hexApdu)
            } catch (e: IllegalArgumentException) {
                nativeDeliverError(pid, "badarg", "APDU is not valid base16")
                return
            }
        io.execute {
            try {
                Log.i(TAG, "transceive -> ${hexApdu} via ${open.name}")
                val reply = open.transceive(apdu)
                Log.i(TAG, "transceive <- ${reply.size} bytes")
                nativeDeliverResponse(pid, reply)
            } catch (e: IOException) {
                // Tag left the field mid-exchange, or the applet dropped the
                // connection. The session is dead either way.
                nativeDeliverError(pid, "tag_lost", e.message ?: "transceive failed")
                closeSession(deliverClosed = true)
            }
        }
    }

    // ── Reader callback ───────────────────────────────────────────────────
    // Runs on a binder thread supplied by NfcAdapter, never the main thread,
    // so the blocking connect/read below is already off the UI path.
    private fun onTagDiscovered(tag: Tag) {
        try {
            handleTag(tag)
        } catch (e: Throwable) {
            // This runs on a binder thread owned by NfcAdapter. Anything thrown
            // here dies with that thread — no crash, no log, and a caller left
            // waiting for a tag that was in fact found and dropped.
            Log.e(TAG, "onTagDiscovered failed: ${e.javaClass.simpleName}: ${e.message}", e)
            val pid = sessionPid
            if (pid != 0L) nativeDeliverError(pid, "tag_lost", e.message ?: e.javaClass.simpleName)
        }
    }

    private fun handleTag(tag: Tag) {
        val pid = sessionPid
        val tech = tag.techList.joinToString(",") { it.substringAfterLast('.') }
        Log.i(TAG, "tag discovered: tech=$tech pid=$pid")
        if (pid == 0L) return

        if (sessionMode == "tag") {
            val open =
                openTransport(tag) ?: run {
                    nativeDeliverError(pid, "unsupported_tag", "no transceivable interface on tag (tech: $tech)")
                    return
                }
            try {
                open.connect()
            } catch (e: IOException) {
                nativeDeliverError(pid, "tag_lost", e.message ?: "connect failed")
                return
            }
            transport = open
            cancelTimeout()
            Log.i(TAG, "tag connected: transport=${open.name} maxTransceive=${open.maxTransceiveLength}")
            nativeDeliverTag(pid, tag.id, tech, ByteArray(0), open.maxTransceiveLength)
            return
        }

        // :ndef — read the message and end the session; there is nothing more
        // this mode can do with the tag.
        val ndefBytes = readNdef(tag)
        Log.i(TAG, "delivering tag: id=${tag.id.size}B ndef=${ndefBytes.size}B")
        nativeDeliverTag(pid, tag.id, tech, ndefBytes, 0)
        Log.i(TAG, "delivered tag")
        closeSession(deliverClosed = true)
    }

    // ── Transport selection ───────────────────────────────────────────────
    // Android declares transceive() separately on each tech class rather than on
    // the shared TagTechnology interface, so there is nothing to hold a
    // "connected tag" in without a wrapper. This is that wrapper.
    private class TagTransport(
        val name: String,
        private val tech: TagTechnology,
        private val send: (ByteArray) -> ByteArray,
        val maxTransceiveLength: Int,
    ) {
        fun connect() = tech.connect()

        fun close() = tech.close()

        fun transceive(bytes: ByteArray): ByteArray = send(bytes)
    }

    // ISO-DEP first, then the bare ISO 14443-3 / 15693 / 18092 transports.
    //
    // The fallback is what makes :tag mode reach a Type 2 tag at all: an
    // NTAG213/215/216 exposes NfcA, MifareUltralight, Ndef and NdefFormatable
    // but NO IsoDep — it speaks 0x30 READ / 0xA2 WRITE frames, not APDUs — so
    // requiring IsoDep locked out the most common NDEF tag on the market.
    // iOS never had the problem: CoreNFC hands those tags over as
    // NFCMiFareTag and sendMiFareCommand passes raw bytes through.
    //
    // MifareUltralight is deliberately absent: a tag that exposes it always
    // exposes NfcA too, and at this level their transceive is the same frame.
    private fun openTransport(tag: Tag): TagTransport? {
        IsoDep.get(tag)?.let { return TagTransport("IsoDep", it, it::transceive, it.maxTransceiveLength) }
        NfcA.get(tag)?.let { return TagTransport("NfcA", it, it::transceive, it.maxTransceiveLength) }
        NfcB.get(tag)?.let { return TagTransport("NfcB", it, it::transceive, it.maxTransceiveLength) }
        NfcF.get(tag)?.let { return TagTransport("NfcF", it, it::transceive, it.maxTransceiveLength) }
        NfcV.get(tag)?.let { return TagTransport("NfcV", it, it::transceive, it.maxTransceiveLength) }
        return null
    }

    // Returns an empty array for a tag with no NDEF message, or one that went
    // out of range mid-read: the caller already has the tag id and tech list,
    // and an empty message says "nothing to parse" as well as an error would.
    private fun readNdef(tag: Tag): ByteArray {
        val ndef = Ndef.get(tag) ?: return ByteArray(0)
        return try {
            ndef.connect()
            (ndef.ndefMessage ?: ndef.cachedNdefMessage)?.toByteArray() ?: ByteArray(0)
        } catch (e: IOException) {
            Log.w(TAG, "NDEF read failed: ${e.message}")
            ByteArray(0)
        } catch (e: android.nfc.FormatException) {
            Log.w(TAG, "NDEF malformed: ${e.message}")
            ByteArray(0)
        } finally {
            try {
                ndef.close()
            } catch (e: IOException) {
                Log.w(TAG, "NDEF close failed: ${e.message}")
            }
        }
    }

    // ── Session teardown ──────────────────────────────────────────────────
    private fun closeSession(deliverClosed: Boolean) {
        cancelTimeout()
        val pid = sessionPid
        sessionPid = 0L
        transport?.let {
            try {
                it.close()
            } catch (e: IOException) {
                Log.w(TAG, "${it.name} close failed: ${e.message}")
            }
        }
        transport = null
        val activity = activityRef?.get()
        if (activity != null) {
            val gen = sessionGen.get()
            mainHandler.postDelayed({
                if (sessionGen.get() == gen) {
                    NfcAdapter.getDefaultAdapter(activity)?.disableReaderMode(activity)
                    Log.i(TAG, "reader mode disabled")
                }
            }, DISPATCH_GRACE_MS)
        }
        if (deliverClosed && pid != 0L) nativeDeliverClosed(pid)
    }

    private fun armTimeout(timeoutMs: Long) {
        cancelTimeout()
        if (timeoutMs <= 0L) return
        val runnable =
            Runnable {
                val pid = sessionPid
                // A connected :tag session is an open conversation, not an idle
                // wait — only time out while still hunting for a tag.
                if (pid != 0L && transport == null) {
                    nativeDeliverError(pid, "timeout", "no tag presented within ${timeoutMs}ms")
                    closeSession(deliverClosed = true)
                }
            }
        timeoutRunnable = runnable
        mainHandler.postDelayed(runnable, timeoutMs)
    }

    private fun cancelTimeout() {
        timeoutRunnable?.let { mainHandler.removeCallbacks(it) }
        timeoutRunnable = null
    }

    private fun decodeHex(hex: String): ByteArray {
        require(hex.length % 2 == 0) { "odd-length hex" }
        return ByteArray(hex.length / 2) { i ->
            val hi = Character.digit(hex[i * 2], 16)
            val lo = Character.digit(hex[i * 2 + 1], 16)
            require(hi >= 0 && lo >= 0) { "non-hex digit" }
            ((hi shl 4) or lo).toByte()
        }
    }
}
