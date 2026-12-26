package com.flavordrake.mobissh.mobissh

import android.app.Activity
import android.content.ClipData
import android.content.ClipDescription
import android.content.ClipboardManager
import android.content.ContentValues
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.os.Environment
import android.provider.MediaStore
import android.util.Log
import android.webkit.MimeTypeMap
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.FileInputStream
import java.io.FileOutputStream
import java.io.PrintWriter
import java.io.StringWriter
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale
import java.util.TimeZone

/**
 * MobiSSH Flutter host activity.
 *
 * Installs a JVM-level uncaught exception handler the moment the engine is
 * configured so that crashes happening before the Dart side has booted (e.g.
 * plugin init failures — the very class of crash that motivated #501) still
 * land in a JSON file the Dart-side crash reporter can later upload to the
 * bridge.
 *
 * The on-disk format intentionally mirrors what `crash_reporter.dart` writes
 * so both kinds of crash flow through one upload path.
 *
 * Crashes are written into `filesDir/app_flutter/crashes/<ts>.json`, because
 * Flutter's `path_provider` package returns `filesDir/app_flutter` from
 * `getApplicationDocumentsDirectory()`. Keeping both producers in the same
 * directory means uploadPending() can sweep both with a single readDir.
 */
class MainActivity : FlutterActivity() {
    private val tag = "MobiSSHCrash"

    // ── Storage Access Framework file picker (#529 — custom MethodChannel
    // bypass of the broken `file_picker` package). The bridge between Dart's
    // `MethodChannelFilePickerAdapter` and Android's `ACTION_OPEN_DOCUMENT`
    // intent. Result holds the pending MethodChannel result so
    // `onActivityResult` can complete it asynchronously.
    private var pendingPickerResult: MethodChannel.Result? = null
    private val pickerChannel = "mobissh/storage_picker"
    private val pickerRequestCode = 0xC0DE

    // ── SAF create-document save (#1124 — encrypted backup export). Mirrors
    // the picker above with ACTION_CREATE_DOCUMENT: Dart hands us the file
    // bytes (always CIPHERTEXT — the envelope JSON) + a suggested name, the
    // user picks the destination, and we write the bytes to the returned URI.
    private var pendingCreateResult: MethodChannel.Result? = null
    private var pendingCreateBytes: ByteArray? = null
    private val createRequestCode = 0xC0DF

    // ── Hardened clipboard write (#845). Flutter's `Clipboard.setData` builds a
    // `ClipData` with an EMPTY label, which doesn't reliably reach Gboard's
    // clipboard HISTORY. This channel writes a LABELED plain-text clip so the
    // copy surfaces in history immediately (not "empty-until-tapped").
    private val clipboardChannel = "mobissh/clipboard"

    // ── Public Downloads publisher (#559). SFTP downloads stream to an
    // app-private staging file (offset-honoring reassembly); this channel
    // copies the finished file into the user-visible shared Downloads
    // collection so it lands where the system file manager / "Downloads"
    // shows it. API 29+ uses MediaStore (scoped storage, no permission);
    // older devices fall back to the public Downloads dir behind the legacy
    // WRITE_EXTERNAL_STORAGE perm (declared maxSdkVersion=28 in the manifest).
    private val downloadsChannel = "mobissh/downloads"

    // ── Browser enumeration + package-targeted open (#1196, slice 1 of #1195
    // "per-profile browser for extracted links"). `url_launcher` cannot name a
    // target app and `android_intent_plus` cannot ENUMERATE the installed
    // browsers, so one channel does both jobs and no dependency is added.
    // Contract (method names / argument keys / result keys) is pinned on the
    // Dart side by `test/services/browser_targets_test.dart`.
    private val browserChannel = "mobissh/browser"

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        installNativeCrashHandler()
        installStoragePickerChannel(flutterEngine)
        installClipboardChannel(flutterEngine)
        installDownloadsChannel(flutterEngine)
        installBrowserChannel(flutterEngine)
        installPathsChannel(flutterEngine)
        // #1216: self-update verify (R10) + installer hand-off (R11).
        UpdatesChannel(this).install(flutterEngine)
    }

    // #1271: path_provider has no getNoBackupFilesDir(). The bug-report outbox
    // (screenshots, terminal traces) lives there so Auto Backup and
    // device-to-device transfer never copy it.
    private fun installPathsChannel(flutterEngine: FlutterEngine) {
        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "mobissh/paths",
        ).setMethodCallHandler { call, result ->
            when (call.method) {
                "noBackupDir" -> result.success(noBackupFilesDir.absolutePath)
                else -> result.notImplemented()
            }
        }
    }

    private fun installBrowserChannel(flutterEngine: FlutterEngine) {
        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            browserChannel,
        ).setMethodCallHandler { call, result ->
            when (call.method) {
                "listBrowsers" -> {
                    try {
                        result.success(listBrowsers())
                    } catch (err: Throwable) {
                        Log.w(tag, "listBrowsers failed", err)
                        result.error("LIST_FAILED", err.message, null)
                    }
                }
                "open" -> {
                    val url = call.argument<String>("url")
                    if (url.isNullOrEmpty()) {
                        result.error("BAD_ARGS", "url required", null)
                        return@setMethodCallHandler
                    }
                    // Package-targeted launch is cheap and must happen on the
                    // UI thread (it starts an activity from this one).
                    result.success(openUrl(url, call.argument<String>("package")))
                }
                else -> result.notImplemented()
            }
        }
    }

    /** The probe intent used both to ENUMERATE handlers and to launch. A
     *  concrete https URL is required — package-visibility filtering and
     *  intent resolution both match on the data scheme. BROWSABLE keeps the
     *  result to apps that accept web links rather than every app that happens
     *  to deep-link an https host. */
    private fun viewIntent(uri: Uri): Intent =
        Intent(Intent.ACTION_VIEW, uri).apply {
            addCategory(Intent.CATEGORY_BROWSABLE)
        }

    /**
     * Enumerate the activities that can view an `https://` URL, deduplicated by
     * package and sorted by label.
     *
     * Visible at all on API 30+ only because `AndroidManifest.xml` already
     * declares `<queries>` for `ACTION_VIEW` http/https (added for #570) —
     * WITHOUT that declaration this returns an empty list rather than an error,
     * which is exactly why the emulator test (#1196 A4) exists.
     *
     * Labels come from `loadLabel` (R5): a browser this app has never heard of
     * must still be listable, so there is no hardcoded package table anywhere.
     */
    private fun listBrowsers(): List<Map<String, Any?>> {
        val pm = packageManager
        val probe = viewIntent(Uri.parse("https://example.com"))
        // MATCH_ALL (API 23+) suppresses the "preferred activity" short-circuit
        // that would otherwise collapse the result to the current default.
        val flags = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
            PackageManager.MATCH_ALL
        } else {
            0
        }
        val defaultPackage = pm.resolveActivity(probe, PackageManager.MATCH_DEFAULT_ONLY)
            ?.activityInfo
            ?.packageName
            // The disambiguation dialog is not a browser — "no default set".
            ?.takeIf { it != "android" && !it.startsWith("com.android.internal") }

        // A browser can expose several VIEW activities; the picker wants ONE
        // row per app. First activity wins (the resolver orders by priority).
        val byPackage = LinkedHashMap<String, Map<String, Any?>>()
        for (info in pm.queryIntentActivities(probe, flags)) {
            val pkg = info.activityInfo?.packageName ?: continue
            if (byPackage.containsKey(pkg)) continue
            val label = info.loadLabel(pm)?.toString()?.takeIf { it.isNotBlank() } ?: pkg
            byPackage[pkg] = mapOf(
                "package" to pkg,
                "label" to label,
                "isDefault" to (pkg == defaultPackage),
            )
        }
        return byPackage.values.sortedBy { (it["label"] as String).lowercase(Locale.US) }
    }

    /**
     * Open [url], in [pkg] when named. Falls back to the system default when
     * the package is not installed or the start fails, and REPORTS that it did
     * (R2) — a bare bool cannot express "opened, but not where you asked".
     *
     * `usedFallback` stays false when nothing opened at all: no other target
     * was used either, so the caller's message is "could not open", not
     * "opened elsewhere".
     */
    private fun openUrl(url: String, pkg: String?): Map<String, Any?> {
        val uri = Uri.parse(url)
        var usedFallback = false
        if (!pkg.isNullOrEmpty()) {
            try {
                startActivity(
                    viewIntent(uri).apply {
                        setPackage(pkg)
                        addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                    },
                )
                return mapOf(
                    "opened" to true,
                    "usedFallback" to false,
                    "requestedPackage" to pkg,
                )
            } catch (err: Throwable) {
                // Not installed / disabled / refused the intent.
                Log.w(tag, "open in $pkg failed — falling back to default", err)
                usedFallback = true
            }
        }
        return try {
            startActivity(viewIntent(uri).apply { addFlags(Intent.FLAG_ACTIVITY_NEW_TASK) })
            mapOf(
                "opened" to true,
                "usedFallback" to usedFallback,
                "requestedPackage" to pkg,
            )
        } catch (err: Throwable) {
            Log.w(tag, "open of $url failed", err)
            mapOf(
                "opened" to false,
                "usedFallback" to false,
                "requestedPackage" to pkg,
            )
        }
    }

    private fun installDownloadsChannel(flutterEngine: FlutterEngine) {
        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            downloadsChannel,
        ).setMethodCallHandler { call, result ->
            when (call.method) {
                "publishToDownloads" -> {
                    val srcPath = call.argument<String>("srcPath")
                    val fileName = call.argument<String>("fileName")
                    val mimeArg = call.argument<String>("mimeType")
                    if (srcPath.isNullOrEmpty() || fileName.isNullOrEmpty()) {
                        result.error("BAD_ARGS", "srcPath and fileName required", null)
                        return@setMethodCallHandler
                    }
                    // Copy off the UI thread — files can be large. Complete the
                    // MethodChannel result back on the UI thread.
                    Thread {
                        try {
                            val location = publishToDownloads(srcPath, fileName, mimeArg)
                            runOnUiThread { result.success(location) }
                        } catch (err: Throwable) {
                            Log.w(tag, "publishToDownloads failed", err)
                            runOnUiThread {
                                result.error("PUBLISH_FAILED", err.message, null)
                            }
                        }
                    }.start()
                }
                else -> result.notImplemented()
            }
        }
    }

    /** Copy [srcPath] into the user-visible Downloads collection under
     *  [fileName]. Returns a human-readable location ("Downloads/<name>").
     *  Throws on failure so the caller can fall back to the staging path. */
    private fun publishToDownloads(srcPath: String, fileName: String, mimeType: String?): String {
        val src = File(srcPath)
        if (!src.exists()) throw IllegalStateException("staging file missing: $srcPath")
        val mime = mimeType ?: guessMimeType(fileName)
        return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            publishViaMediaStore(src, fileName, mime)
        } else {
            publishViaLegacyDir(src, fileName)
        }
    }

    private fun publishViaMediaStore(src: File, fileName: String, mime: String): String {
        val resolver = contentResolver
        val collection = MediaStore.Downloads.EXTERNAL_CONTENT_URI
        val values = ContentValues().apply {
            put(MediaStore.Downloads.DISPLAY_NAME, fileName)
            put(MediaStore.Downloads.MIME_TYPE, mime)
            put(MediaStore.Downloads.RELATIVE_PATH, Environment.DIRECTORY_DOWNLOADS)
            put(MediaStore.Downloads.IS_PENDING, 1)
        }
        val uri = resolver.insert(collection, values)
            ?: throw IllegalStateException("MediaStore insert returned null")
        try {
            resolver.openOutputStream(uri)?.use { out ->
                FileInputStream(src).use { input -> input.copyTo(out) }
            } ?: throw IllegalStateException("openOutputStream returned null")
            values.clear()
            values.put(MediaStore.Downloads.IS_PENDING, 0)
            resolver.update(uri, values, null, null)
        } catch (err: Throwable) {
            // Roll back the half-written pending entry so it doesn't linger.
            try {
                resolver.delete(uri, null, null)
            } catch (_: Throwable) {
            }
            throw err
        }
        // MediaStore resolves DISPLAY_NAME collisions itself ("name (1).ext").
        val saved = displayNameFor(uri) ?: fileName
        return "Downloads/$saved"
    }

    private fun publishViaLegacyDir(src: File, fileName: String): String {
        @Suppress("DEPRECATION")
        val dir = Environment.getExternalStoragePublicDirectory(
            Environment.DIRECTORY_DOWNLOADS,
        )
        if (!dir.exists()) dir.mkdirs()
        var dest = File(dir, fileName)
        // Avoid clobbering an existing file: append " (n)" before the extension.
        if (dest.exists()) {
            val dot = fileName.lastIndexOf('.')
            val stem = if (dot > 0) fileName.substring(0, dot) else fileName
            val ext = if (dot > 0) fileName.substring(dot) else ""
            var n = 1
            while (dest.exists()) {
                dest = File(dir, "$stem ($n)$ext")
                n++
            }
        }
        FileInputStream(src).use { input ->
            FileOutputStream(dest).use { out -> input.copyTo(out) }
        }
        return "Downloads/${dest.name}"
    }

    private fun guessMimeType(fileName: String): String {
        // Not MimeTypeMap.getFileExtensionFromUrl: it returns "" for names with
        // spaces, brackets or '&', so MediaStore got octet-stream and put its
        // collision suffix after the extension ("x.webm (1)", #1346 owner report).
        val dot = fileName.lastIndexOf('.')
        val ext = if (dot > 0 && dot < fileName.length - 1) {
            fileName.substring(dot + 1).lowercase(java.util.Locale.US)
        } else {
            null
        }
        val fromMap = if (!ext.isNullOrEmpty()) {
            MimeTypeMap.getSingleton().getMimeTypeFromExtension(ext)
        } else {
            null
        }
        return fromMap ?: "application/octet-stream"
    }

    private fun installClipboardChannel(flutterEngine: FlutterEngine) {
        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            clipboardChannel,
        ).setMethodCallHandler { call, result ->
            when (call.method) {
                "setText" -> {
                    val text = call.argument<String>("text")
                    val label = call.argument<String>("label") ?: "MobiSSH"
                    if (text.isNullOrEmpty()) {
                        result.success(false)
                        return@setMethodCallHandler
                    }
                    // MethodChannel handlers already run on the platform (UI)
                    // thread; post anyway to be explicit about the requirement.
                    runOnUiThread {
                        try {
                            val clip = ClipData.newPlainText(label, text)
                            // #924 — On Android 13+ (API 33) a clip with no
                            // explicit sensitivity flag can be treated/surfaced
                            // oddly (preview suppression, redacted history),
                            // which matched "appears correct but won't paste".
                            // A URL/path is not a secret, so mark it explicitly
                            // NON-sensitive so the system propagates it for
                            // normal cross-app paste.
                            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                                clip.description.extras = android.os.PersistableBundle().apply {
                                    putBoolean(
                                        ClipDescription.EXTRA_IS_SENSITIVE,
                                        false,
                                    )
                                }
                            }
                            // Resolve the ClipboardManager from the foreground
                            // activity context (this Activity), not
                            // applicationContext — the system surfaces the
                            // primary clip for the focused activity's manager.
                            val manager = getSystemService(Context.CLIPBOARD_SERVICE)
                                as ClipboardManager
                            manager.setPrimaryClip(clip)
                            // #962 instrumentation: read back from the SAME
                            // manager immediately so a device repro shows exactly
                            // what the system holds — does a primary clip exist,
                            // does its text match, is it flagged sensitive, and
                            // did the activity have WINDOW FOCUS at write time
                            // (Android gates cross-app clip propagation on the
                            // writer being the focused foreground app).
                            val back = manager.primaryClip?.let { pc ->
                                if (pc.itemCount > 0) {
                                    pc.getItemAt(0)
                                        .coerceToText(this@MainActivity)?.toString()
                                } else {
                                    null
                                }
                            }
                            val sensitiveBack =
                                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                                    manager.primaryClipDescription?.extras
                                        ?.getBoolean(ClipDescription.EXTRA_IS_SENSITIVE)
                                } else {
                                    null
                                }
                            result.success(
                                mapOf(
                                    "ok" to true,
                                    "sdk" to Build.VERSION.SDK_INT,
                                    "release" to Build.VERSION.RELEASE,
                                    "model" to Build.MODEL,
                                    "wroteLen" to text.length,
                                    "hasPrimaryClip" to manager.hasPrimaryClip(),
                                    "readbackLen" to (back?.length ?: -1),
                                    "matches" to (back == text),
                                    "sensitiveReadback" to sensitiveBack,
                                    "windowFocus" to hasWindowFocus(),
                                ),
                            )
                        } catch (err: Throwable) {
                            result.error("CLIPBOARD_FAILED", err.message, null)
                        }
                    }
                }
                else -> result.notImplemented()
            }
        }
    }

    private fun installStoragePickerChannel(flutterEngine: FlutterEngine) {
        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            pickerChannel,
        ).setMethodCallHandler { call, result ->
            when (call.method) {
                "pickJsonBytes" -> {
                    if (pendingPickerResult != null) {
                        result.error("ALREADY_OPEN", "picker already in flight", null)
                        return@setMethodCallHandler
                    }
                    pendingPickerResult = result
                    val intent = Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
                        addCategory(Intent.CATEGORY_OPENABLE)
                        type = "*/*"
                        // Multiple MIME types because the SAF mime filter is
                        // strict — "application/json" alone hides files the
                        // PWA names with .json that Android stamps with the
                        // generic "application/octet-stream" mime.
                        putExtra(
                            Intent.EXTRA_MIME_TYPES,
                            arrayOf("application/json", "text/plain", "application/octet-stream"),
                        )
                    }
                    try {
                        startActivityForResult(intent, pickerRequestCode)
                    } catch (err: Throwable) {
                        pendingPickerResult = null
                        result.error(
                            "NO_PICKER",
                            "Storage picker unavailable: ${err.message}",
                            null,
                        )
                    }
                }
                "createDocumentBytes" -> {
                    if (pendingCreateResult != null) {
                        result.error("ALREADY_OPEN", "create-document already in flight", null)
                        return@setMethodCallHandler
                    }
                    val name = call.argument<String>("name")
                    val bytes = call.argument<ByteArray>("bytes")
                    if (name.isNullOrEmpty() || bytes == null) {
                        result.error("BAD_ARGS", "name and bytes required", null)
                        return@setMethodCallHandler
                    }
                    pendingCreateResult = result
                    pendingCreateBytes = bytes
                    val intent = Intent(Intent.ACTION_CREATE_DOCUMENT).apply {
                        addCategory(Intent.CATEGORY_OPENABLE)
                        type = "application/octet-stream"
                        putExtra(Intent.EXTRA_TITLE, name)
                    }
                    try {
                        startActivityForResult(intent, createRequestCode)
                    } catch (err: Throwable) {
                        pendingCreateResult = null
                        pendingCreateBytes = null
                        result.error(
                            "NO_PICKER",
                            "Storage picker unavailable: ${err.message}",
                            null,
                        )
                    }
                }
                else -> result.notImplemented()
            }
        }
    }

    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        if (requestCode == createRequestCode) {
            val pending = pendingCreateResult
            val bytes = pendingCreateBytes
            pendingCreateResult = null
            pendingCreateBytes = null
            val uri: Uri? = data?.data
            if (resultCode != Activity.RESULT_OK || uri == null || bytes == null) {
                pending?.success(false) // user cancelled
                return
            }
            try {
                // "wt" truncates in case the user overwrote an existing file —
                // otherwise a shorter envelope would leave stale trailing bytes.
                val out = contentResolver.openOutputStream(uri, "wt")
                    ?: throw IllegalStateException("could not open output stream")
                out.use { it.write(bytes) }
                pending?.success(true)
            } catch (err: Throwable) {
                Log.w(tag, "createDocumentBytes write failed", err)
                pending?.error("WRITE_FAILED", err.message, uri.toString())
            }
            return
        }
        if (requestCode == pickerRequestCode) {
            val pending = pendingPickerResult
            pendingPickerResult = null
            if (resultCode != Activity.RESULT_OK || data == null) {
                pending?.success(null) // user cancelled
                return
            }
            val uri: Uri? = data.data
            if (uri == null) {
                pending?.success(null)
                return
            }
            try {
                val bytes = contentResolver.openInputStream(uri)?.use { it.readBytes() }
                if (bytes == null) {
                    pending?.error("READ_FAILED", "Could not read picked URI", uri.toString())
                    return
                }
                val name = displayNameFor(uri) ?: "backup.json"
                pending?.success(mapOf("name" to name, "bytes" to bytes))
            } catch (err: Throwable) {
                pending?.error("READ_FAILED", err.message, uri.toString())
            }
            return
        }
        super.onActivityResult(requestCode, resultCode, data)
    }

    /** Resolve a human-friendly display name for a content URI. SAF returns
     *  `content://` URIs whose path is opaque; the OpenableColumns query is
     *  the documented way to recover the original filename. */
    private fun displayNameFor(uri: Uri): String? {
        return try {
            contentResolver.query(uri, arrayOf(android.provider.OpenableColumns.DISPLAY_NAME), null, null, null)?.use { cursor ->
                if (cursor.moveToFirst()) cursor.getString(0) else null
            }
        } catch (err: Throwable) {
            Log.w(tag, "displayNameFor failed", err)
            null
        }
    }

    private fun installNativeCrashHandler() {
        try {
            val previous = Thread.getDefaultUncaughtExceptionHandler()
            Thread.setDefaultUncaughtExceptionHandler { thread, throwable ->
                try {
                    writeCrashFile(thread, throwable)
                } catch (writeErr: Throwable) {
                    Log.e(tag, "failed to persist crash", writeErr)
                }
                // Chain to the previous handler so the OS still records the
                // crash in logcat and shows the "App keeps stopping" dialog.
                previous?.uncaughtException(thread, throwable)
            }
            Log.i(tag, "native uncaught-exception handler installed")
        } catch (err: Throwable) {
            // Crash reporter must never crash. Swallow and log.
            Log.e(tag, "failed to install crash handler", err)
        }
    }

    private fun writeCrashFile(thread: Thread, throwable: Throwable) {
        val docs = File(applicationContext.filesDir, "app_flutter/crashes")
        if (!docs.exists()) {
            docs.mkdirs()
        }

        val stamp = compactStamp()
        val outFile = File(docs, "$stamp-native.json")

        val stackWriter = StringWriter()
        throwable.printStackTrace(PrintWriter(stackWriter))

        val sb = StringBuilder()
        sb.append('{')
        appendStringField(sb, "schema", "1", true, raw = true)
        appendStringField(sb, "kind", "native")
        appendStringField(sb, "ts", isoNow())
        appendStringField(sb, "appVersion", appVersionString())
        appendStringField(sb, "buildSha", buildShaString())
        appendStringField(
            sb,
            "platformVersion",
            "Android ${Build.VERSION.SDK_INT} (${Build.VERSION.RELEASE})"
        )
        appendStringField(sb, "deviceModel", "${Build.MANUFACTURER} ${Build.MODEL}")
        appendStringField(sb, "error", throwable.toString())
        appendStringField(sb, "errorType", throwable.javaClass.name)
        appendStringField(sb, "stack", stackWriter.toString())
        appendStringField(sb, "threadName", thread.name ?: "")
        appendStringField(sb, "context", "android-uncaught")
        sb.append('}')

        outFile.writeText(sb.toString(), Charsets.UTF_8)
        Log.w(tag, "native crash recorded: ${outFile.absolutePath}")
    }

    private fun appendStringField(
        sb: StringBuilder,
        key: String,
        value: String,
        first: Boolean = false,
        raw: Boolean = false,
    ) {
        if (!first) sb.append(',')
        sb.append('"').append(escapeJson(key)).append('"').append(':')
        if (raw) {
            sb.append(value)
        } else {
            sb.append('"').append(escapeJson(value)).append('"')
        }
    }

    private fun escapeJson(s: String): String {
        val sb = StringBuilder(s.length + 8)
        for (c in s) {
            when {
                c == '\\' -> sb.append("\\\\")
                c == '"' -> sb.append("\\\"")
                c == '\n' -> sb.append("\\n")
                c == '\r' -> sb.append("\\r")
                c == '\t' -> sb.append("\\t")
                c.code == 0x08 -> sb.append("\\b")
                c.code == 0x0C -> sb.append("\\f")
                c.code < 0x20 ->
                    sb.append(String.format(Locale.US, "\\u%04x", c.code))
                else -> sb.append(c)
            }
        }
        return sb.toString()
    }

    private fun compactStamp(): String {
        val fmt = SimpleDateFormat("yyyyMMdd'T'HHmmss", Locale.US)
        fmt.timeZone = TimeZone.getTimeZone("UTC")
        return fmt.format(Date())
    }

    private fun isoNow(): String {
        val fmt = SimpleDateFormat("yyyy-MM-dd'T'HH:mm:ss'Z'", Locale.US)
        fmt.timeZone = TimeZone.getTimeZone("UTC")
        return fmt.format(Date())
    }

    private fun appVersionString(): String {
        return try {
            val info = packageManager.getPackageInfo(packageName, 0)
            "${info.versionName ?: ""}+${info.longVersionCode}"
        } catch (err: Throwable) {
            ""
        }
    }

    private fun buildShaString(): String {
        // Flutter doesn't ship a built-in git sha on Android; the pubspec
        // version + build number is the most reliable build identifier and is
        // already in appVersion. Leave a marker so the schema is uniform.
        return "android-${Build.VERSION.SDK_INT}"
    }
}
