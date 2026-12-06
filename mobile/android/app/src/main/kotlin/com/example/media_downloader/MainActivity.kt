package com.example.media_downloader

import android.webkit.CookieManager
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        // Returns the WebView's cookie jar for a URL, including HttpOnly cookies
        // that document.cookie cannot see.
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "nazel/cookies")
            .setMethodCallHandler { call, result ->
                if (call.method == "getCookie") {
                    val url = call.argument<String>("url")
                    result.success(if (url == null) "" else (CookieManager.getInstance().getCookie(url) ?: ""))
                } else {
                    result.notImplemented()
                }
            }
    }
}
