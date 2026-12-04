package com.abss.rfidhtml

import android.content.Context
import android.media.AudioManager
import android.media.ToneGenerator
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import android.util.Log
import android.webkit.JavascriptInterface
import android.webkit.WebView
import com.zebra.rfid.api3.*
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicBoolean

/**
 * Zebra RFIDAPI3 → WebView bridge, cut down to exactly what a "one input,
 * fire as fast as the reader can read" test page needs.
 *
 * Deliberately *not* carried over from the fuller controller in pda_flutter:
 *
 *  - No explicit TID read-back. That path has to `Inventory.stop()` to run an
 *    access operation and start it again afterwards, which puts a hole of tens
 *    of milliseconds between reads — the exact delay this page exists to rule
 *    out.
 *  - No per-tag beep on the SDK's callback thread. `ToneGenerator.startTone`
 *    from inside `eventReadNotify` serialises against the next read event; the
 *    page beeps in WebAudio instead, off the read path.
 *
 * Tag reads are handed to JS a whole read-event at a time (`window.__rfid.push`
 * takes an array), so one burst of 50 tags costs one `evaluateJavascript` hop
 * rather than 50.
 */
class RfidBridge(private val context: Context, private val web: WebView) {

    companion object { private const val TAG = "RfidHtml" }

    private val main = Handler(Looper.getMainLooper())
    private val exec = Executors.newSingleThreadExecutor()
    private val chirpExec = Executors.newSingleThreadExecutor()
    private val tone = ToneGenerator(AudioManager.STREAM_MUSIC, ToneGenerator.MAX_VOLUME)
    private val chirpBusy = AtomicBoolean(false)

    private var readers: Readers? = null
    private var reader: RFIDReader? = null
    private var events: EventHandler? = null
    @Volatile private var running = false
    @Volatile private var locating = false
    @Volatile private var rssiLocate = false
    @Volatile private var sawLocation = false
    @Volatile private var opGen = 0
    @Volatile private var wantRfidTrigger = false

    // ── JS → native ───────────────────────────────────────────────────────
    /** WMS calls this first. Reply with the reader id, or zero devices. */
    @JavascriptInterface
    fun enumerate() {
        exec.execute {
            try {
                patchApi3UtilsContext()
                if (readers == null) readers = Readers(context, ENUM_TRANSPORT.SERVICE_SERIAL)
                var list = safeList()
                if (list.isEmpty()) { readers?.setTransport(ENUM_TRANSPORT.BLUETOOTH); list = safeList() }
                if (list.isEmpty()) { readers?.setTransport(ENUM_TRANSPORT.SERVICE_USB); list = safeList() }
                if (list.isEmpty()) {
                    eval("if(window.Rfid)Rfid._enum({numberOfDevices:0})")
                } else {
                    val name = list[0].name ?: "RFID1"
                    eval("if(window.Rfid)Rfid._enum({readerID:${quote(name)},numberOfDevices:1})")
                }
            } catch (e: Exception) {
                Log.e(TAG, "enumerate failed", e)
                eval("if(window.Rfid)Rfid._enum({numberOfDevices:0})")
            }
        }
    }

    @JavascriptInterface
    fun connect() = connectInternal()

    @JavascriptInterface
    fun performInventory() = exec.execute { begin(locate = false, target = null) }

    @JavascriptInterface
    fun locateTag(tagId: String) = exec.execute { begin(locate = true, target = tagId.trim()) }

    @JavascriptInterface
    fun setTagID(from: String, to: String) = exec.execute {
        val src = from.trim().uppercase()
        val dst = to.trim().uppercase()
        try {
            stopReader()
            writeEpc(src, dst)
            eval("if(window.Rfid)Rfid._status({method:'setTagID',errorCode:0})")
            eval("if(window.Rfid)Rfid._tags({TagData:[{tagID:${quote(dst)},accessStatus:0}]})")
        } catch (e: Exception) {
            Log.w(TAG, "write failed${why(e)}", e)
            val msg = (e.message ?: "เขียนแท็กไม่ได้") + why(e)
            eval("if(window.Rfid)Rfid._status({method:'setTagID',errorCode:1,vendorMessage:${quote(msg)}})")
        }
    }

    @JavascriptInterface
    fun start() = performInventory()

    @JavascriptInterface
    fun stop() = exec.execute { stopReader() }

    /** Same chirp for a barcode wedge and an RFID batch. Dropped, never queued, so it cannot slow the radio. */
    @JavascriptInterface
    fun beep() = chirp()

    /** The side trigger is shared. RFID screens take it; every other screen gives it back to the barcode imager. */
    @JavascriptInterface
    fun setTriggerMode(rfid: Boolean) {
        wantRfidTrigger = rfid
        exec.execute { applyTrigger(rfid) }
    }

    /**
     * `OperationFailureException.toString()` carries no message at all, so an
     * unadorned log line is just a stack trace and a class name — useless for
     * telling "another app owns the reader" apart from "region not configured".
     * The result code is the only thing that distinguishes them.
     */
    private fun why(e: Exception): String =
        if (e is OperationFailureException) " (${e.getResults()}: ${e.getVendorMessage()})" else ""

    private fun eval(js: String) {
        main.post {
            try { web.evaluateJavascript(js, null) }
            catch (e: Exception) { Log.w(TAG, "eval failed", e) }
        }
    }

    private fun begin(locate: Boolean, target: String?) {
        val rd = reader
        if (rd == null || !rd.isConnected) {
            eval("if(window.Rfid)Rfid._status({method:'inventory',errorCode:1,vendorMessage:'หัวอ่านยังไม่เชื่อม'})")
            return
        }
        stopReader()
        val gen = opGen
        try { Thread.sleep(120) } catch (_: InterruptedException) {}
        if (gen != opGen) return
        try {
            if (locate) {
                val epc = target?.trim().orEmpty()
                if (epc.isEmpty()) throw IllegalArgumentException("ไม่มีเลขแท็กให้หา")
                // TagLocationing.Perform on this MC3390R accepts the call and then
                // reports no tags, and a blocked Perform also stops the fallback
                // from ever starting. Proximity is the live RSSI of an inventory.
                Log.i(TAG, "locate by RSSI for $epc")
                rssiLocate = true
                locating = false
                sawLocation = false
                try { rd.Events.setAttachTagDataWithReadEvent(false) } catch (_: Exception) {}
                rd.Actions.Inventory.perform()
                running = true
            } else {
                rssiLocate = false
                try { rd.Events.setAttachTagDataWithReadEvent(false) } catch (_: Exception) {}
                rd.Actions.Inventory.perform()
                locating = false
                running = true
            }
        } catch (e: Exception) {
            running = false
            locating = false
            rssiLocate = false
            Log.w(TAG, "begin failed${why(e)}", e)
            val msg = "เริ่มอ่านไม่ได้${why(e)}"
            eval("if(window.Rfid)Rfid._status({method:'${if (locate) "locateTag" else "inventory"}',errorCode:1,vendorMessage:${quote(msg)}})")
        }
    }

    private fun stopReader() {
        opGen++
        val rd = reader
        running = false
        locating = false
        rssiLocate = false
        if (rd == null || !rd.isConnected) return
        try { rd.Actions.Inventory.stop() } catch (_: Exception) {}
        try { rd.Actions.TagLocationing.Stop() } catch (_: Exception) {}
    }

    /** Map a seen RSSI onto the page's 0–100 meter when the reader gives no locate distance. */
    private fun rssiMeter(rssi: Int): Int = ((rssi + 80) * 2).coerceIn(0, 100)

    /** EPC memory: word 0 is CRC, word 1 is PC, the id the reader reports starts at word 2. */
    private fun writeEpc(from: String, to: String) {
        val rd = reader
        if (rd == null || !rd.isConnected) throw IllegalStateException("หัวอ่านยังไม่เชื่อม")
        if (from.length % 4 != 0 || to.length % 4 != 0 ||
            !from.matches(Regex("[0-9A-F]+")) || !to.matches(Regex("[0-9A-F]+"))) {
            throw IllegalArgumentException("เลขแท็กต้องเป็นเลขฐานสิบหก ครบเวิร์ด")
        }
        val params = TagAccess().WriteAccessParams()
        params.setMemoryBank(MEMORY_BANK.MEMORY_BANK_EPC)
        params.setOffset(2)
        params.setWriteData(to)
        params.setWriteDataLength(to.length / 4)
        params.setWriteRetries(1)
        params.setAccessPassword(0L)
        rd.Config.setAccessOperationWaitTimeout(1500)
        try { rd.Actions.TagAccess.stopAccess() } catch (_: Exception) {}
        val written = TagData()
        try {
            rd.Actions.TagAccess.writeWait(from, params, null, written, true, false)
            val status = written.opStatus
            if (status != null && status != ACCESS_OPERATION_STATUS.ACCESS_SUCCESS) {
                throw IllegalStateException(status.toString())
            }
        } finally {
            try { rd.Actions.TagAccess.stopAccess() } catch (_: Exception) {}
        }
    }

    // ── native → JS ───────────────────────────────────────────────────────
    private fun status(state: String, message: String) {
        main.post {
            web.evaluateJavascript(
                "window.__rfid && window.__rfid.status(${quote(state)},${quote(message)})", null
            )
        }
        if (state == "connected") eval("if(window.Rfid)Rfid._link(true,'')")
        else if (state == "error") eval("if(window.Rfid)Rfid._link(false,${quote(message)})")
    }

    private fun pushTags(json: String) {
        main.post { web.evaluateJavascript("window.__rfid && window.__rfid.push($json)", null) }
    }

    /** Minimal JSON string escaping — EPCs are hex, but status text is free-form Thai. */
    private fun quote(s: String): String {
        val sb = StringBuilder(s.length + 2).append('"')
        for (c in s) when (c) {
            '"' -> sb.append("\\\"")
            '\\' -> sb.append("\\\\")
            '\n' -> sb.append("\\n")
            '\r' -> sb.append("\\r")
            else -> if (c < ' ') sb.append(String.format("\\u%04x", c.code)) else sb.append(c)
        }
        return sb.append('"').toString()
    }

    // ── connect / configure ───────────────────────────────────────────────
    private fun connectInternal() {
        if (reader?.isConnected == true) { status("connected", "เชื่อมต่อแล้ว"); return }
        status("connecting", "กำลังค้นหาเครื่องอ่าน…")
        exec.execute {
            try {
                patchApi3UtilsContext()
                if (readers == null) readers = Readers(context, ENUM_TRANSPORT.SERVICE_SERIAL)

                var list = safeList()
                if (list.isEmpty()) { readers?.setTransport(ENUM_TRANSPORT.BLUETOOTH); list = safeList() }
                if (list.isEmpty()) { readers?.setTransport(ENUM_TRANSPORT.SERVICE_USB); list = safeList() }
                if (list.isEmpty()) { status("error", "ไม่พบเครื่องอ่าน RFID"); return@execute }

                val rd = list[0].getRFIDReader()
                reader = rd
                try {
                    rd.connect()
                } catch (e: OperationFailureException) {
                    if (e.getResults() == RFIDResults.RFID_READER_REGION_NOT_CONFIGURED) {
                        configureRegion(rd); rd.connect()
                    } else throw e
                }

                if (rd.isConnected) {
                    configureReader(rd)
                    status("connected", "SDK: ${rd.getHostName()}")
                } else {
                    status("error", "เชื่อมต่อไม่สำเร็จ")
                }
            } catch (e: Exception) {
                val detail = if (e is OperationFailureException) " (${e.getResults()})" else ""
                Log.e(TAG, "connect failed$detail", e)
                status("error", (e.message ?: "เชื่อมต่อไม่สำเร็จ") + detail)
            }
        }
    }

    /**
     * Works around a bug inside rfidapi3lib: on Android ≤ 9 `TransportSerial`
     * asks the package-private `API3Utils.m_scontext` for a Context, but only
     * `Readers.m_scontext` — a different static field on a different class — is
     * ever assigned. The result is an NPE on every connect on this MC3390R's
     * Android 8.1, reachable only by reflection since `API3Utils` isn't public.
     * Same fix as pda_flutter's RfidReaderController; see its comment for the
     * full story.
     */
    private fun patchApi3UtilsContext() {
        try {
            val f = Class.forName("com.zebra.rfid.api3.API3Utils").getDeclaredField("m_scontext")
            f.isAccessible = true
            f.set(null, context.applicationContext)
        } catch (e: Exception) {
            Log.w(TAG, "patchApi3UtilsContext: reflection failed (${e.message})")
        }
    }

    /**
     * Enumerating a transport can throw rather than return empty when the
     * on-device RFID service and the bundled client SDK are different versions
     * — seen as a raw RuntimeException from SERVICE_SERIAL, not the
     * InvalidUsageException the docs suggest. Catch broadly: any failure here
     * just means "nothing on this transport, try the next".
     */
    private fun safeList(): ArrayList<ReaderDevice> =
        try { readers?.GetAvailableRFIDReaderList() ?: ArrayList() }
        catch (e: Exception) { Log.w(TAG, "enumeration failed for this transport", e); ArrayList() }

    private fun applyTrigger(rfid: Boolean) {
        val rd = reader ?: return
        if (!rd.isConnected) return
        try {
            rd.Config.setKeylayoutType(
                if (rfid) ENUM_KEYLAYOUT_TYPE.UPPER_TRIGGER_FOR_RFID
                else ENUM_KEYLAYOUT_TYPE.UPPER_TRIGGER_FOR_SCAN
            )
        } catch (e: Exception) {
            Log.w(TAG, "key layout", e)
        }
        try {
            val applied = rd.Config.setTriggerMode(
                if (rfid) ENUM_TRIGGER_MODE.RFID_MODE else ENUM_TRIGGER_MODE.BARCODE_MODE,
                true
            )
            Log.i(TAG, "trigger ${if (rfid) "RFID" else "BARCODE"} applied=$applied")
        } catch (e: Exception) {
            Log.e(TAG, "trigger mode", e)
        }
    }

    /** One short chirp. A second call while it is playing is dropped, never lined up. */
    private fun chirp() {
        if (!chirpBusy.compareAndSet(false, true)) return
        chirpExec.execute {
            try { tone.startTone(ToneGenerator.TONE_PROP_BEEP, 28) }
            catch (e: Exception) { Log.w(TAG, "chirp failed", e) }
            finally {
                SystemClock.sleep(28)
                chirpBusy.set(false)
            }
        }
    }

    /** Highest backscatter rate in the reader's own table. Mode 23 is the measured maximum on the MC3390R that still sees the tags; a higher rate on this firmware drops them. */
    private fun fastestRfMode(rd: RFIDReader): Int {
        try {
            if (hasRfMode(rd, 23)) return 23
            var best = 0
            var bdr = -1
            val modes = rd.ReaderCapabilities.RFModes
            for (t in 0 until modes.Length()) {
                val table = modes.getRFModeTableInfo(t) ?: continue
                for (i in 0 until table.length()) {
                    val e = table.getRFModeTableEntryInfo(i) ?: continue
                    if (e.getBdrValue() > bdr) { bdr = e.getBdrValue(); best = e.getModeIdentifer() }
                }
            }
            return best
        } catch (e: Exception) {
            Log.w(TAG, "rf mode table", e)
            return 0
        }
    }

    private fun hasRfMode(rd: RFIDReader, id: Int): Boolean {
        val modes = rd.ReaderCapabilities.RFModes
        for (t in 0 until modes.Length()) {
            val table = modes.getRFModeTableInfo(t) ?: continue
            for (i in 0 until table.length()) {
                val e = table.getRFModeTableEntryInfo(i) ?: continue
                if (e.getModeIdentifer() == id) return true
            }
        }
        return false
    }

    private fun configureRegion(rd: RFIDReader) {
        try {
            val cfg = rd.Config.getRegulatoryConfig() ?: return
            val region = rd.ReaderCapabilities.SupportedRegions.getRegionInfo(0)
            cfg.setRegion(region.getRegionCode())
            cfg.setIsHoppingOn(region.isHoppingConfigurable())
            cfg.setEnabledChannels(region.getSupportedChannels())
            cfg.setStandardName(region.getName())
            rd.Config.setRegulatoryConfig(cfg)
        } catch (e: Exception) {
            Log.w(TAG, "region config failed", e)
        }
    }

    private fun configureReader(rd: RFIDReader) {
        try {
            if (events == null) events = EventHandler()
            rd.Events.addEventsListener(events)
            rd.Events.setHandheldEvent(true)
            rd.Events.setTagReadEvent(true)
            rd.Events.setAttachTagDataWithReadEvent(false) // EPC + RSSI is all the page shows
            rd.Events.setReaderDisconnectEvent(true)

            val trigger = TriggerInfo()
            trigger.StartTrigger.setTriggerType(START_TRIGGER_TYPE.START_TRIGGER_TYPE_IMMEDIATE)
            trigger.StopTrigger.setTriggerType(STOP_TRIGGER_TYPE.STOP_TRIGGER_TYPE_IMMEDIATE)
            rd.Config.setStartTrigger(trigger.StartTrigger)
            rd.Config.setStopTrigger(trigger.StopTrigger)

            val levels = rd.ReaderCapabilities.getTransmitPowerLevelValues()
            var powerIndex = 0
            var powerValue = Int.MIN_VALUE
            for (i in levels.indices) {
                val v = levels[i].toInt()
                if (v > powerValue) { powerValue = v; powerIndex = i }
            }
            val mode = fastestRfMode(rd)
            val ant = rd.Config.Antennas.getAntennaRfConfig(1)
            ant.setTransmitPowerIndex(powerIndex)
            ant.setrfModeTableIndex(mode.toLong())
            ant.setTari(0L)
            rd.Config.Antennas.setAntennaRfConfig(1, ant)
            Log.i(TAG, "radio max power index=$powerIndex value=$powerValue rfMode=$mode")

            try { rd.Config.setUniqueTagReport(false) } catch (e: Exception) { Log.w(TAG, "unique tag report", e) }
            try { rd.Config.setDPOState(DYNAMIC_POWER_OPTIMIZATION.DISABLE) } catch (e: Exception) { Log.w(TAG, "DPO", e) }
            try {
                val storage = rd.Config.getTagStorageSettings()
                storage.setTagFields(arrayOf(TAG_FIELD.PEAK_RSSI))
                rd.Config.setTagStorageSettings(storage)
            } catch (e: Exception) { Log.w(TAG, "tag fields", e) }

            // S0 + AB flip: a tag that answered flips A→B and would go silent
            // under target A while it stays in the field. Flipping the target
            // each round is what lets the radio re-read at its own rate.
            val s = rd.Config.Antennas.getSingulationControl(1)
            s.setSession(SESSION.SESSION_S0)
            s.Action.setInventoryState(INVENTORY_STATE.INVENTORY_STATE_AB_FLIP)
            s.Action.setSLFlag(SL_FLAG.SL_ALL)
            s.setTagPopulation(64.toShort())
            rd.Config.Antennas.setSingulationControl(1, s)

            rd.Actions.PreFilters.deleteAll()
            applyTrigger(wantRfidTrigger)
        } catch (e: Exception) {
            Log.e(TAG, "configure failed", e)
        }
    }

    fun dispose() {
        try {
            reader?.let { rd ->
                events?.let { rd.Events.removeEventsListener(it) }
                if (rd.isConnected) rd.disconnect()
            }
            reader = null
            readers?.Dispose()
            readers = null
            try { tone.release() } catch (_: Exception) {}
        } catch (e: Exception) {
            Log.w(TAG, "dispose failed", e)
        }
    }

    // ── SDK callbacks ─────────────────────────────────────────────────────
    private inner class EventHandler : RfidEventsListener {
        override fun eventReadNotify(e: RfidReadEvents?) {
            val rd = reader ?: return
            val tags = rd.Actions.getReadTags(1000) ?: return
            if (tags.isEmpty()) return
            chirp()
            val sb = StringBuilder("[")
            val eb = StringBuilder("{\"TagData\":[")
            for ((i, t) in tags.withIndex()) {
                if (i > 0) { sb.append(','); eb.append(',') }
                val epc = t.getTagID() ?: ""
                val rssi = t.getPeakRSSI().toInt()
                var dist = try {
                    if (t.isContainsLocationInfo() && t.LocationInfo != null) t.LocationInfo.getRelativeDistance().toInt() else null
                } catch (_: Exception) { null }
                if (dist != null) sawLocation = true
                if (dist == null && rssiLocate) dist = rssiMeter(rssi)
                if (locating && i == 0) Log.i(TAG, "locate epc=$epc hasLoc=${t.isContainsLocationInfo()} dist=$dist rssi=$rssi")
                sb.append("{\"epc\":").append(quote(epc)).append(",\"rssi\":").append(rssi).append('}')
                eb.append("{\"tagID\":").append(quote(epc)).append(",\"RSSI\":").append(rssi)
                if (dist != null) eb.append(",\"relativeDistance\":").append(dist)
                eb.append('}')
            }
            pushTags(sb.append(']').toString())
            eb.append("]}")
            eval("if(window.Rfid)Rfid._tags($eb)")
        }

        override fun eventStatusNotify(e: RfidStatusEvents?) {
            val data = e?.StatusEventData ?: return
            when (data.getStatusEventType()) {
                STATUS_EVENT_TYPE.HANDHELD_TRIGGER_EVENT ->
                    when (data.HandheldTriggerEventData.getHandheldEvent()) {
                        HANDHELD_TRIGGER_EVENT_TYPE.HANDHELD_TRIGGER_PRESSED ->
                            eval("window.__rfidTrigger&&__rfidTrigger(true)")
                        HANDHELD_TRIGGER_EVENT_TYPE.HANDHELD_TRIGGER_RELEASED ->
                            eval("window.__rfidTrigger&&__rfidTrigger(false)")
                        else -> {}
                    }
                STATUS_EVENT_TYPE.DISCONNECTION_EVENT -> status("error", "เครื่องอ่านหลุดการเชื่อมต่อ")
                else -> {}
            }
        }
    }
}
