package com.abss.rfidhtml

import android.annotation.SuppressLint
import android.content.Intent
import android.os.Bundle
import android.util.Log
import android.webkit.ConsoleMessage
import android.webkit.WebChromeClient
import android.webkit.WebView
import android.webkit.WebViewClient
import androidx.appcompat.app.AppCompatActivity

/**
 * Full-screen WebView for WMS Lite. Chrome on the MC3390R cannot see the
 * RFID reader; this host injects the `rfid` object the page already speaks.
 */
class MainActivity : AppCompatActivity() {

    private lateinit var web: WebView
    private var bridge: RfidBridge? = null

    @SuppressLint("SetJavaScriptEnabled", "AddJavascriptInterface")
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)

        web = WebView(this)
        setContentView(web)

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
        }
        web.webViewClient = object : WebViewClient() {
            override fun onPageFinished(view: WebView, url: String) {
                view.evaluateJavascript(SHIM, null)
            }
        }
        web.loadUrl(pageUrl())
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        if (::web.isInitialized) web.loadUrl(pageUrl())
    }

    override fun onDestroy() {
        bridge?.dispose()
        bridge = null
        web.destroy()
        super.onDestroy()
    }

    private fun pageUrl(): String {
        val extra = intent?.getStringExtra("url")?.trim().orEmpty()
        if (extra.startsWith("http://") || extra.startsWith("https://")) return extra
        val data = intent?.dataString?.trim().orEmpty()
        if (data.startsWith("http://") || data.startsWith("https://")) return data
        return DEFAULT_URL
    }

    companion object {
        private const val TAG = "WmsWeb"
        private const val DEFAULT_URL = "https://st651102064101-design.github.io/wms-lite/"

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
