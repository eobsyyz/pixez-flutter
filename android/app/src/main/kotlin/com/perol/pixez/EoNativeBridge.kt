package com.perol.pixez

import android.app.Activity
import android.app.Dialog
import android.content.Intent
import android.graphics.Color
import android.graphics.Typeface
import android.net.Uri
import android.net.http.SslError
import android.os.Build
import android.text.TextUtils
import android.util.TypedValue
import android.view.Gravity
import android.view.KeyEvent
import android.view.View
import android.view.ViewGroup
import android.webkit.CookieManager
import android.webkit.SslErrorHandler
import android.webkit.WebChromeClient
import android.webkit.WebResourceError
import android.webkit.WebResourceRequest
import android.webkit.WebView
import android.webkit.WebViewClient
import android.widget.Button
import android.widget.LinearLayout
import android.widget.ProgressBar
import android.widget.TextView
import androidx.core.view.ViewCompat
import androidx.core.view.WindowInsetsCompat
import androidx.webkit.ProxyConfig
import androidx.webkit.ProxyController
import androidx.webkit.WebViewFeature
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

object EoNativeBridge {
    private const val CHANNEL = "pixez/ios_share"

    fun register(activity: Activity, flutterEngine: FlutterEngine) {
        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            CHANNEL
        ).setMethodCallHandler { call, result ->
            when (call.method) {
                "openEoReader" -> {
                    val port = call.argument<Int>("port") ?: 0
                    val intent = Intent(
                        Intent.ACTION_VIEW,
                        Uri.parse("eoreader://pull?port=$port")
                    ).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                    activity.startActivity(intent)
                    result.success(true)
                }

                "generateCealerCert" -> {
                    Thread {
                        try {
                            val cert = CealerTls.generateEphemeralCert()
                            activity.runOnUiThread {
                                result.success(
                                    mapOf(
                                        "certPem" to cert.certPem,
                                        "keyPem" to cert.keyPem,
                                        "sha256" to cert.sha256Hex,
                                    )
                                )
                            }
                        } catch (t: Throwable) {
                            activity.runOnUiThread {
                                result.error("CERT_GEN_FAILED", t.message, null)
                            }
                        }
                    }.start()
                }

                "openCealerLogin" -> {
                    if (!WebViewFeature.isFeatureSupported(WebViewFeature.PROXY_OVERRIDE)) {
                        result.error(
                            "PROXY_UNSUPPORTED",
                            "当前系统 WebView 版本过低，不支持本地代理直连（请更新 Android System WebView）",
                            null
                        )
                        return@setMethodCallHandler
                    }
                    val fakeSniPort = call.argument<Int>("port") ?: 0
                    val splitPort = call.argument<Int>("splitPort") ?: 0
                    val url = call.argument<String>("url") ?: ""
                    val certSha256 = call.argument<String>("certSha256")
                    val initialLabel = call.argument<String>("strategyLabel") ?: "伪造SNI / ECH 直连"

                    if (fakeSniPort <= 0 || url.isBlank()) {
                        result.error("INVALID_ARGS", "Missing proxy port or login URL", null)
                        return@setMethodCallHandler
                    }

                    openLoginDialog(
                        activity = activity,
                        fakeSniPort = fakeSniPort,
                        splitPort = splitPort,
                        url = url,
                        certSha256 = certSha256,
                        initialLabel = initialLabel,
                        result = result,
                    )
                }

                else -> result.notImplemented()
            }
        }
    }

    private fun applyProxy(activity: Activity, port: Int, onDone: () -> Unit) {
        val proxyConfig = ProxyConfig.Builder()
            .addProxyRule("127.0.0.1:$port")
            .build()
        ProxyController.getInstance().setProxyOverride(
            proxyConfig,
            { r -> activity.runOnUiThread(r) },
            onDone
        )
    }

    private fun openLoginDialog(
        activity: Activity,
        fakeSniPort: Int,
        splitPort: Int,
        url: String,
        certSha256: String?,
        initialLabel: String,
        result: MethodChannel.Result,
    ) {
        val useFakeSniInitial = !certSha256.isNullOrBlank()
        var usingSplitMode = !useFakeSniInitial && splitPort > 0
        val initialPort = if (usingSplitMode) splitPort else fakeSniPort

        applyProxy(activity, initialPort) {
            if (activity.isFinishing || activity.isDestroyed) {
                ProxyController.getInstance().clearProxyOverride({ r -> activity.runOnUiThread(r) }) {}
                result.success(null)
                return@applyProxy
            }

            var replied = false
            var webView: WebView? = null
            val dialog = Dialog(activity, android.R.style.Theme_DeviceDefault_Light_NoActionBar)

            fun finish(callbackUrl: String?) {
                if (replied) return
                replied = true
                try {
                    ProxyController.getInstance().clearProxyOverride({ r -> activity.runOnUiThread(r) }) {}
                } catch (_: Throwable) {
                }
                try {
                    webView?.stopLoading()
                    webView?.destroy()
                } catch (_: Throwable) {
                }
                webView = null
                try {
                    if (dialog.isShowing) dialog.dismiss()
                } catch (_: Throwable) {
                }
                result.success(callbackUrl)
            }

            val root = LinearLayout(activity).apply {
                orientation = LinearLayout.VERTICAL
                setBackgroundColor(Color.WHITE)
                layoutParams = ViewGroup.LayoutParams(
                    ViewGroup.LayoutParams.MATCH_PARENT,
                    ViewGroup.LayoutParams.MATCH_PARENT,
                )
            }

            val toolbar = LinearLayout(activity).apply {
                orientation = LinearLayout.HORIZONTAL
                gravity = Gravity.CENTER_VERTICAL
                setBackgroundColor(Color.parseColor("#F5F6FA"))
                val padH = dp(activity, 8)
                val padV = dp(activity, 4)
                setPadding(padH, padV, padH, padV)
            }

            ViewCompat.setOnApplyWindowInsetsListener(root) { _, insets ->
                val bars = insets.getInsets(WindowInsetsCompat.Type.systemBars())
                toolbar.setPadding(
                    dp(activity, 8) + bars.left,
                    dp(activity, 4) + bars.top,
                    dp(activity, 8) + bars.right,
                    dp(activity, 4),
                )
                root.setPadding(0, 0, 0, bars.bottom)
                insets
            }

            val closeBtn = makeBarButton(activity, "关闭")
            closeBtn.setOnClickListener { finish(null) }

            val titleView = TextView(activity).apply {
                text = if (usingSplitMode) "分片直连" else initialLabel
                setTextColor(Color.parseColor("#1F2329"))
                setTextSize(TypedValue.COMPLEX_UNIT_SP, 14f)
                typeface = Typeface.DEFAULT_BOLD
                gravity = Gravity.CENTER
                maxLines = 1
                ellipsize = TextUtils.TruncateAt.END
                layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f)
            }

            val modeBtn = makeBarButton(activity, if (usingSplitMode) "切SNI" else "切分片")
            modeBtn.visibility = if (splitPort > 0 && useFakeSniInitial) View.VISIBLE else View.GONE

            val reloadBtn = makeBarButton(activity, "刷新")

            toolbar.addView(closeBtn)
            toolbar.addView(titleView)
            toolbar.addView(modeBtn)
            toolbar.addView(reloadBtn)

            val progressBar = ProgressBar(activity, null, android.R.attr.progressBarStyleHorizontal).apply {
                max = 100
                layoutParams = LinearLayout.LayoutParams(
                    ViewGroup.LayoutParams.MATCH_PARENT,
                    dp(activity, 3),
                )
            }

            val errorBanner = TextView(activity).apply {
                visibility = View.GONE
                setBackgroundColor(Color.parseColor("#FFF2F0"))
                setTextColor(Color.parseColor("#CF1322"))
                setTextSize(TypedValue.COMPLEX_UNIT_SP, 12f)
                val p = dp(activity, 8)
                setPadding(p, p, p, p)
            }

            val createdWebView = WebView(activity).apply {
                layoutParams = LinearLayout.LayoutParams(
                    ViewGroup.LayoutParams.MATCH_PARENT,
                    0,
                    1f,
                )
                settings.javaScriptEnabled = true
                settings.domStorageEnabled = true
                settings.userAgentString =
                    "Mozilla/5.0 (Linux; Android 14; Pixel 8) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0.0.0 Mobile Safari/537.36"
                CookieManager.getInstance().setAcceptCookie(true)
                CookieManager.getInstance().setAcceptThirdPartyCookies(this, true)

                webChromeClient = object : WebChromeClient() {
                    override fun onProgressChanged(view: WebView?, newProgress: Int) {
                        progressBar.progress = newProgress
                        progressBar.visibility = if (newProgress in 1..99) View.VISIBLE else View.GONE
                    }
                }

                webViewClient = object : WebViewClient() {
                    override fun onPageStarted(
                        view: WebView?,
                        pageUrl: String?,
                        favicon: android.graphics.Bitmap?,
                    ) {
                        if (pageUrl != null && pageUrl.startsWith("pixiv://")) {
                            finish(pageUrl)
                            return
                        }
                        errorBanner.visibility = View.GONE
                    }

                    override fun onReceivedSslError(
                        view: WebView?,
                        handler: SslErrorHandler?,
                        error: SslError?,
                    ) {
                        val failingHost = error?.url?.let {
                            try {
                                Uri.parse(it).host
                            } catch (_: Throwable) {
                                null
                            }
                        }
                        val allowPinnedLoopback =
                            !usingSplitMode &&
                                CealerTls.isAllowedHost(failingHost) &&
                                CealerTls.matchesPinnedCertificate(error?.certificate, certSha256)
                        if (allowPinnedLoopback) {
                            handler?.proceed()
                        } else {
                            handler?.cancel()
                            activity.runOnUiThread {
                                errorBanner.text =
                                    "TLS 证书校验失败 (${failingHost ?: "unknown"})，已阻止不安全连接"
                                errorBanner.visibility = View.VISIBLE
                            }
                        }
                    }

                    override fun onReceivedError(
                        view: WebView?,
                        request: WebResourceRequest?,
                        error: WebResourceError?,
                    ) {
                        if (request?.isForMainFrame != true) return
                        if (request.url?.scheme == "pixiv") return
                        val desc = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                            error?.description?.toString() ?: "未知网络错误"
                        } else {
                            "未知网络错误"
                        }
                        errorBanner.text = "连接失败 ($desc)。可点右上角「刷新」或尝试「切分片」"
                        errorBanner.visibility = View.VISIBLE
                    }

                    override fun shouldOverrideUrlLoading(
                        view: WebView?,
                        request: WebResourceRequest?,
                    ): Boolean {
                        val target = request?.url?.toString() ?: return false
                        if (target.startsWith("pixiv://")) {
                            finish(target)
                            return true
                        }
                        return false
                    }
                }
                loadUrl(url)
            }
            webView = createdWebView

            reloadBtn.setOnClickListener {
                errorBanner.visibility = View.GONE
                val cur = createdWebView.url
                if (cur.isNullOrBlank() || cur == "about:blank") {
                    createdWebView.loadUrl(url)
                } else {
                    createdWebView.reload()
                }
            }

            modeBtn.setOnClickListener {
                if (splitPort <= 0) return@setOnClickListener
                usingSplitMode = !usingSplitMode
                val targetPort = if (usingSplitMode) splitPort else fakeSniPort
                titleView.text = if (usingSplitMode) "分片直连" else initialLabel
                modeBtn.text = if (usingSplitMode) "切SNI" else "切分片"
                errorBanner.visibility = View.GONE
                applyProxy(activity, targetPort) {
                    if (!replied) {
                        createdWebView.loadUrl(url)
                    }
                }
            }

            root.addView(toolbar)
            root.addView(progressBar)
            root.addView(errorBanner)
            root.addView(createdWebView)

            dialog.setContentView(root)
            dialog.setOnKeyListener { _, keyCode, event ->
                if (keyCode == KeyEvent.KEYCODE_BACK && event.action == KeyEvent.ACTION_UP) {
                    if (createdWebView.canGoBack()) {
                        createdWebView.goBack()
                    } else {
                        finish(null)
                    }
                    true
                } else {
                    false
                }
            }
            dialog.setOnCancelListener { finish(null) }
            dialog.setOnDismissListener { finish(null) }
            dialog.show()
        }
    }

    private fun makeBarButton(activity: Activity, label: String): Button {
        return Button(activity, null, android.R.attr.borderlessButtonStyle).apply {
            text = label
            isAllCaps = false
            setTextColor(Color.parseColor("#1677FF"))
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 13f)
            minWidth = dp(activity, 48)
            minHeight = dp(activity, 36)
            val p = dp(activity, 8)
            setPadding(p, 0, p, 0)
        }
    }

    private fun dp(activity: Activity, value: Int): Int =
        TypedValue.applyDimension(
            TypedValue.COMPLEX_UNIT_DIP,
            value.toFloat(),
            activity.resources.displayMetrics,
        ).toInt()
}
