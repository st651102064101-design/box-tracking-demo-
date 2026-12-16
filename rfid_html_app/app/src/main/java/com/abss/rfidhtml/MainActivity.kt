package com.abss.rfidhtml

import android.annotation.SuppressLint
import android.content.Context
import android.content.Intent
import android.graphics.Color
import android.graphics.Typeface
import android.content.pm.PackageManager
import android.net.Uri
import android.provider.MediaStore
import androidx.core.content.FileProvider
import java.io.File
import android.os.Bundle
import android.text.InputType
import android.util.Log
import android.util.TypedValue
import android.view.Gravity
import android.view.KeyEvent
import android.view.View
import android.view.ViewGroup
import android.view.inputmethod.EditorInfo
import android.view.inputmethod.InputMethodManager
import android.webkit.ConsoleMessage
import android.webkit.WebChromeClient
import android.webkit.WebResourceError
import android.webkit.WebResourceRequest
import android.webkit.ValueCallback
import android.webkit.WebView
import android.webkit.WebViewClient
import android.widget.Button
import android.widget.EditText
import android.widget.FrameLayout
import android.widget.LinearLayout
import android.widget.ScrollView
import android.widget.TextView
import androidx.appcompat.app.AppCompatActivity
import java.net.HttpURLConnection
import java.net.URL
import kotlin.concurrent.thread

/**
 * Full-screen WebView for WMS Lite. Chrome on the MC3390R cannot see the
 * RFID reader; this host injects the `rfid` object the page already speaks.
 *
 * The warehouse server lives on the LAN with no internet, so the host
 * remembers the last address that loaded and opens it again from the icon.
 * With no address yet, or when it will not load, a setup screen asks for one.
 * Holding the back key (or backing out past the first page) brings that
 * screen up, so the address can be changed on the handheld without adb.
 */
class MainActivity : AppCompatActivity() {

    private lateinit var web: WebView
    private var bridge: RfidBridge? = null

    private lateinit var setup: View
    private lateinit var setupMsg: TextView
    private lateinit var setupInput: EditText
    private lateinit var setupTry: Button
    private lateinit var setupBack: Button

    /** Address being loaded; saved once its page finishes without error. */
    private var pending: String? = null
    private var pendingFailed = false
    /** A page from the server is loaded behind the setup screen. */
    private var pageShown = false

    @SuppressLint("SetJavaScriptEnabled", "AddJavascriptInterface")
    private var chooserCb: ValueCallback<Array<Uri>>? = null
    private var camUri: Uri? = null

    @Deprecated("Deprecated in Java")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        if (requestCode != REQ_FILE) { super.onActivityResult(requestCode, resultCode, data); return }
        val cb = chooserCb; chooserCb = null
        var out: Array<Uri>? = null
        if (resultCode == RESULT_OK) {
            val clip = data?.clipData
            out = when {
                clip != null && clip.itemCount > 0 -> Array(clip.itemCount) { clip.getItemAt(it).uri }
                data?.data != null -> arrayOf(data.data!!)
                camUri != null -> arrayOf(camUri!!)
                else -> null
            }
        }
        cb?.onReceiveValue(out)
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)

        // แอปเป็นโหมดสว่าง: แถบสถานะ (บน) และแถบปุ่มระบบ (ล่าง) เป็นสีขาว ไอคอนสีเข้ม
        window.statusBarColor = Color.WHITE
        window.navigationBarColor = Color.WHITE
        @Suppress("DEPRECATION")
        window.decorView.systemUiVisibility = window.decorView.systemUiVisibility or
            View.SYSTEM_UI_FLAG_LIGHT_STATUS_BAR or View.SYSTEM_UI_FLAG_LIGHT_NAVIGATION_BAR

        web = WebView(this)
        setup = buildSetup()
        val root = FrameLayout(this)
        root.addView(web, FrameLayout.LayoutParams(MATCH, MATCH))
        root.addView(setup, FrameLayout.LayoutParams(MATCH, MATCH))
        setContentView(root)

        web.settings.javaScriptEnabled = true
        web.settings.domStorageEnabled = true
        web.settings.useWideViewPort = true
        web.settings.loadWithOverviewMode = true
        web.settings.mediaPlaybackRequiresUserGesture = false
        WebView.setWebContentsDebuggingEnabled(true)

        val rfid = RfidBridge(applicationContext, web)
        bridge = rfid
        web.addJavascriptInterface(rfid, "AndroidRfid")
        web.webChromeClient = object : WebChromeClient() {
            override fun onConsoleMessage(msg: ConsoleMessage): Boolean {
                Log.d(TAG, "${msg.messageLevel()} ${msg.message()} @${msg.lineNumber()}")
                return true
            }

            /** <input type=file>: camera when the page asks for capture (and the gun has one), else the file picker. */
            override fun onShowFileChooser(w: WebView, cb: ValueCallback<Array<Uri>>, params: FileChooserParams): Boolean {
                chooserCb?.onReceiveValue(null)
                chooserCb = cb
                camUri = null
                var cam: Intent? = null
                if (packageManager.hasSystemFeature(PackageManager.FEATURE_CAMERA_ANY)) {
                    try {
                        val dir = File(cacheDir, "snap").apply { mkdirs() }
                        val f = File.createTempFile("snap_", ".jpg", dir)
                        val uri = FileProvider.getUriForFile(this@MainActivity, "$packageName.files", f)
                        val i = Intent(MediaStore.ACTION_IMAGE_CAPTURE).putExtra(MediaStore.EXTRA_OUTPUT, uri)
                            .addFlags(Intent.FLAG_GRANT_WRITE_URI_PERMISSION or Intent.FLAG_GRANT_READ_URI_PERMISSION)
                        if (i.resolveActivity(packageManager) != null) { cam = i; camUri = uri }
                    } catch (e: Exception) { Log.w(TAG, "camera intent: $e") }
                }
                val intent = if (params.isCaptureEnabled && cam != null) cam else {
                    val types = params.acceptTypes.filter { it.isNotBlank() }
                    val pick = Intent(Intent.ACTION_GET_CONTENT).addCategory(Intent.CATEGORY_OPENABLE)
                        .setType(if (types.size == 1) types[0] else "*/*")
                        .putExtra(Intent.EXTRA_ALLOW_MULTIPLE, params.mode == FileChooserParams.MODE_OPEN_MULTIPLE)
                    if (types.size > 1) pick.putExtra(Intent.EXTRA_MIME_TYPES, types.toTypedArray())
                    Intent.createChooser(pick, null).also { if (cam != null) it.putExtra(Intent.EXTRA_INITIAL_INTENTS, arrayOf(cam)) }
                }
                return try { startActivityForResult(intent, REQ_FILE); true } catch (e: Exception) {
                    Log.w(TAG, "file chooser: $e"); chooserCb = null; cb.onReceiveValue(null); false }
            }
        }
        web.webViewClient = object : WebViewClient() {
            override fun onPageFinished(view: WebView, url: String) {
                view.evaluateJavascript(SHIM, null)
                val want = pending ?: return
                pending = null
                if (pendingFailed) return
                saveUrl(want)
                pageShown = true
                hideSetup()
            }

            override fun onReceivedError(view: WebView, req: WebResourceRequest, err: WebResourceError) {
                if (!req.isForMainFrame) return
                Log.w(TAG, "load failed ${req.url}: ${err.errorCode} ${err.description}")
                pendingFailed = true
                pageShown = false
                showSetup(FAIL.replace("%s", req.url.toString()))
            }
        }

        val fromIntent = intentUrl(intent)
        val saved = savedUrl()
        when {
            fromIntent != null -> open(fromIntent)
            saved != null -> open(saved)
            else -> showSetup("ยังไม่ได้ตั้งที่อยู่เซิร์ฟเวอร์ของคลัง")
        }
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        if (!::web.isInitialized) return
        val url = intentUrl(intent) ?: return
        open(url)
    }

    override fun onDestroy() {
        bridge?.dispose()
        bridge = null
        web.destroy()
        super.onDestroy()
    }

    // ── back key: short = back in the page, past its start = setup; long = setup
    override fun onKeyDown(keyCode: Int, event: KeyEvent): Boolean {
        if (keyCode == KeyEvent.KEYCODE_BACK) {
            event.startTracking()
            return true
        }
        return super.onKeyDown(keyCode, event)
    }

    override fun onKeyLongPress(keyCode: Int, event: KeyEvent): Boolean {
        if (keyCode == KeyEvent.KEYCODE_BACK) {
            showSetup("แก้ที่อยู่เซิร์ฟเวอร์")
            return true
        }
        return super.onKeyLongPress(keyCode, event)
    }

    override fun onKeyUp(keyCode: Int, event: KeyEvent): Boolean {
        if (keyCode == KeyEvent.KEYCODE_BACK && event.isTracking && !event.isCanceled) {
            when {
                setup.visibility == View.VISIBLE && pageShown -> hideSetup()
                setup.visibility == View.VISIBLE -> finish()
                web.canGoBack() -> web.goBack()
                else -> showSetup("แก้ที่อยู่เซิร์ฟเวอร์ หรือกด \"กลับไปหน้าเดิม\"")
            }
            return true
        }
        return super.onKeyUp(keyCode, event)
    }

    // ── loading and remembering the address ──────────────────────────────────
    private fun open(url: String) {
        pending = url
        pendingFailed = false
        web.loadUrl(url)
    }

    private fun intentUrl(i: Intent?): String? {
        val extra = i?.getStringExtra("url")?.trim().orEmpty()
        if (isHttp(extra)) return extra
        val data = i?.dataString?.trim().orEmpty()
        if (isHttp(data)) return data
        return null
    }

    private fun prefs() = getSharedPreferences(PREFS, Context.MODE_PRIVATE)
    private fun savedUrl(): String? = prefs().getString(KEY_URL, null)?.takeIf { isHttp(it) }
    private fun saveUrl(url: String) {
        if (url == savedUrl()) return
        if (url == DEMO_URL) { Log.i(TAG, "demo opened, server address NOT changed (kept ${savedUrl()})"); return }
        val old = savedUrl()
        val at = java.text.SimpleDateFormat("yyyy-MM-dd HH:mm", java.util.Locale.US).format(java.util.Date())
        prefs().edit().putString(KEY_URL, url).putString(KEY_URL_PREV, old).putString(KEY_URL_AT, at).apply()
        Log.i(TAG, "server address saved: $url (was $old) at $at")
    }

    /** Ask the server's /api/health first, so a wrong address says so plainly. */
    private fun tryConnect() {
        val url = normalize(setupInput.text.toString())
        if (url == null) {
            setupMsg.text = "พิมพ์ไอพีของเครื่องเซิร์ฟเวอร์ เช่น 192.168.1.20:8790"
            return
        }
        setupInput.setText(url)
        setupInput.setSelection(url.length)
        setupTry.isEnabled = false
        setupMsg.text = "กำลังเชื่อมต่อ $url …"
        thread(name = "wms-health") {
            val problem = health(url)
            runOnUiThread {
                if (isDestroyed) return@runOnUiThread
                setupTry.isEnabled = true
                if (problem == null) {
                    hideKeyboard()
                    setupMsg.text = "เชื่อมต่อได้ กำลังเปิดหน้า…"
                    open(url)
                } else {
                    setupMsg.text = "เชื่อมต่อ $url ไม่ได้\n$problem\n\n$CHECK"
                }
            }
        }
    }

    /** null = the server answered; otherwise a short Thai reason. */
    private fun health(base: String): String? {
        val u = Uri.parse(base)
        val origin = "${u.scheme}://${u.encodedAuthority}/"
        return try {
            val c = URL(origin + "api/health").openConnection() as HttpURLConnection
            c.connectTimeout = 4000
            c.readTimeout = 4000
            c.useCaches = false
            try {
                val code = c.responseCode
                if (code == 200) null else "เครื่องนี้ตอบรหัส $code (ไม่ใช่เซิร์ฟเวอร์ WMS Lite หรือพอร์ตผิด)"
            } finally {
                c.disconnect()
            }
        } catch (e: java.net.SocketTimeoutException) {
            "หมดเวลารอ (ไอพีผิด หรืออยู่คนละวง Wi-Fi)"
        } catch (e: java.net.ConnectException) {
            "ไม่มีโปรแกรมรอที่พอร์ตนี้ (พอร์ตผิด หรือเซิร์ฟเวอร์ไม่ได้เปิด)"
        } catch (e: Exception) {
            e.javaClass.simpleName + (e.message?.let { ": $it" } ?: "")
        }
    }

    // ── setup screen: native views, so it works with no page loaded at all ───
    private fun buildSetup(): View {
        val col = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setPadding(dp(20), dp(24), dp(20), dp(24))
        }
        col.addView(TextView(this).apply {
            text = "ตั้งที่อยู่เซิร์ฟเวอร์ WMS"
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 24f)
            setTypeface(typeface, Typeface.BOLD)
            setTextColor(INK)
        })
        setupMsg = TextView(this).apply {
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 17f)
            setTextColor(INK)
            setPadding(0, dp(12), 0, dp(16))
        }
        col.addView(TextView(this).apply {
            text = "ที่อยู่เซิร์ฟเวอร์ (ไอพี:พอร์ต)"
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 16f)
            setTextColor(MUTED)
        })
        setupInput = EditText(this).apply {
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 22f)
            setTextColor(INK)
            setHintTextColor(MUTED)
            hint = "http://192.168.1.2:8790/"
            inputType = InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_VARIATION_URI
            imeOptions = EditorInfo.IME_ACTION_GO
            isSingleLine = true
            minHeight = dp(64)
            setOnEditorActionListener { _, action, _ ->
                if (action == EditorInfo.IME_ACTION_GO || action == EditorInfo.IME_ACTION_DONE) {
                    tryConnect(); true
                } else false
            }
        }
        col.addView(setupInput, LinearLayout.LayoutParams(MATCH, WRAP))

        setupTry = bigButton("ลองเชื่อมต่อ", PRIMARY, Color.WHITE) { tryConnect() }
        col.addView(setupTry, buttonLp(dp(16)))
        setupBack = bigButton("กลับไปหน้าเดิม", GREY, INK) { hideSetup() }
        col.addView(setupBack, buttonLp(dp(12)))
        col.addView(setupMsg) // under the buttons, so they stay on screen on small guns
        col.addView(bigButton("ใช้ตัวลอง (GitHub Pages ต้องมีอินเทอร์เน็ต)", GREY, INK) {
            hideKeyboard()
            setupMsg.text = "กำลังเปิดตัวลอง…"
            open(DEMO_URL)
        }, buttonLp(dp(12)))

        col.addView(TextView(this).apply {
            text = "ครั้งต่อไปกดไอคอนแล้วเข้าที่อยู่นี้เอง\nจะแก้ที่อยู่ภายหลัง: กดปุ่มย้อนกลับค้างไว้"
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 15f)
            setTextColor(MUTED)
            setPadding(0, dp(24), 0, 0)
        })

        return ScrollView(this).apply {
            setBackgroundColor(Color.WHITE)
            isFillViewport = true
            addView(col, ViewGroup.LayoutParams(MATCH, WRAP))
            visibility = View.GONE
            isClickable = true // swallow taps meant for the page behind
        }
    }

    private fun showSetup(message: String) {
        val at = prefs().getString(KEY_URL_AT, null)
        val prev = prefs().getString(KEY_URL_PREV, null)
        setupMsg.text = if (at != null) "$message\n\nตั้งที่อยู่นี้ไว้เมื่อ $at" + (if (prev != null) " (ก่อนหน้า: $prev)" else "") else message
        val current = pending ?: savedUrl()
        if (current != null) {
            setupInput.setText(current)
            setupInput.setSelection(current.length)
        } else {
            setupInput.setText(BLANK)
            setupInput.setSelection("http://".length)
        }
        setupBack.visibility = if (pageShown) View.VISIBLE else View.GONE
        setup.visibility = View.VISIBLE
        setup.bringToFront()
    }

    private fun hideSetup() {
        hideKeyboard()
        setup.visibility = View.GONE
        web.requestFocus()
    }

    private fun hideKeyboard() {
        val imm = getSystemService(Context.INPUT_METHOD_SERVICE) as InputMethodManager
        imm.hideSoftInputFromWindow(setupInput.windowToken, 0)
    }

    private fun bigButton(label: String, bg: Int, fg: Int, onTap: () -> Unit) = Button(this).apply {
        text = label
        isAllCaps = false
        setTextSize(TypedValue.COMPLEX_UNIT_SP, 20f)
        setTextColor(fg)
        setBackgroundColor(bg)
        minHeight = dp(64)
        gravity = Gravity.CENTER
        setOnClickListener { onTap() }
    }

    private fun buttonLp(top: Int) = LinearLayout.LayoutParams(MATCH, WRAP).apply { topMargin = top }
    private fun dp(v: Int) = (v * resources.displayMetrics.density + 0.5f).toInt()

    companion object {
        private const val TAG = "WmsWeb"
        private const val REQ_FILE = 7711
        private const val PREFS = "wms_host"
        private const val KEY_URL = "server_url"
        private const val KEY_URL_PREV = "server_url_prev"
        private const val KEY_URL_AT = "server_url_at"
        private const val DEMO_URL = "https://st651102064101-design.github.io/wms-lite/"
        private const val BLANK = "http://:8790/"
        private const val CHECK = "ตรวจว่าปืนต่อ Wi-Fi วงเดียวกับเซิร์ฟเวอร์ และเปิดเซิร์ฟเวอร์อยู่"
        private const val FAIL = "เปิด %s ไม่ได้\n$CHECK แล้วกด \"ลองเชื่อมต่อ\""
        private const val MATCH = ViewGroup.LayoutParams.MATCH_PARENT
        private const val WRAP = ViewGroup.LayoutParams.WRAP_CONTENT
        private val INK = Color.rgb(0x11, 0x18, 0x27)
        private val MUTED = Color.rgb(0x4B, 0x55, 0x63)
        private val GREY = Color.rgb(0xE5, 0xE7, 0xEB)
        private val PRIMARY = Color.rgb(0x25, 0x63, 0xEB)

        private fun isHttp(s: String) = s.startsWith("http://") || s.startsWith("https://")

        /**
         * "192.168.1.20" → "http://192.168.1.20:8790/"; "192.168.1.20:9000" →
         * "http://192.168.1.20:9000/". An address typed with http(s):// keeps
         * its port (or none); a bare origin gets a trailing slash. null = no host.
         */
        internal fun normalize(raw: String): String? {
            var s = raw.trim().replace(" ", "")
            if (s.isEmpty()) return null
            val typedScheme = isHttp(s)
            if (!typedScheme) s = "http://$s"
            val u = Uri.parse(s)
            val host = u.host
            if (host.isNullOrEmpty()) return null
            val port = if (u.port == -1 && !typedScheme) 8790 else u.port
            val path = u.encodedPath.takeUnless { it.isNullOrEmpty() } ?: "/"
            val b = StringBuilder().append(u.scheme).append("://").append(host)
            if (port != -1) b.append(':').append(port)
            b.append(path)
            u.encodedQuery?.let { b.append('?').append(it) }
            return b.toString()
        }

        /**
         * Installed after the page's own script, which boots RFID once and
         * gives up when `rfid` is missing. Reset that and boot again.
         */
        private const val SHIM = """
            (function(){
              if (!window.AndroidRfid) return;
              var h = window.rfid || (window.rfid = {});
              h._native = true;
              h._async = true;
              h.transport = 'serial';
              h.enumerate = function(){ AndroidRfid.enumerate(); };
              h.connect = function(){ AndroidRfid.connect(); };
              h.stop = function(){ try { AndroidRfid.stop(); } catch (e) {} };
              h.performInventory = function(){ AndroidRfid.performInventory(); };
              h.locateTag = function(){ AndroidRfid.locateTag(String(h.tagID || '')); };
              h.setTagID = function(){ AndroidRfid.setTagID(String(h.tagID || ''), String(h.newTagID || '')); };
              window.__rfidTrigger = function(down){ if (window.Rfid && Rfid.onTrigger) Rfid.onTrigger(down); };
              if (window.Rfid) { Rfid.booted = false; Rfid.boot(); }
            })();
        """
    }
}
