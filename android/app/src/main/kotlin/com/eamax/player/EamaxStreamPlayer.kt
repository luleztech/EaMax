package com.eamax.player

import android.content.Context
import android.net.Uri
import android.os.Handler
import android.os.Looper
import android.util.Base64
import android.util.Log
import android.view.Surface
import androidx.annotation.OptIn
import androidx.media3.common.AudioAttributes
import androidx.media3.common.C
import androidx.media3.common.MediaItem
import androidx.media3.common.PlaybackException
import androidx.media3.common.Player
import androidx.media3.common.Tracks
import androidx.media3.common.VideoSize
import androidx.media3.common.util.UnstableApi
import androidx.media3.datasource.HttpDataSource
import androidx.media3.exoplayer.DefaultLoadControl
import androidx.media3.exoplayer.DefaultRenderersFactory
import androidx.media3.exoplayer.ExoPlayer
import androidx.media3.exoplayer.audio.AudioSink
import androidx.media3.exoplayer.audio.DefaultAudioSink
import androidx.media3.exoplayer.dash.DashMediaSource
import androidx.media3.exoplayer.drm.DefaultDrmSessionManager
import androidx.media3.exoplayer.drm.FrameworkMediaDrm
import androidx.media3.exoplayer.drm.HttpMediaDrmCallback
import androidx.media3.exoplayer.drm.LocalMediaDrmCallback
import androidx.media3.exoplayer.hls.HlsMediaSource
import androidx.media3.exoplayer.source.ProgressiveMediaSource
import androidx.media3.exoplayer.trackselection.AdaptiveTrackSelection
import androidx.media3.exoplayer.trackselection.DefaultTrackSelector
import androidx.media3.exoplayer.upstream.DefaultBandwidthMeter
import androidx.media3.exoplayer.upstream.DefaultLoadErrorHandlingPolicy
import androidx.media3.exoplayer.upstream.LoadErrorHandlingPolicy
import androidx.media3.extractor.DefaultExtractorsFactory
import androidx.media3.extractor.ts.DefaultTsPayloadReaderFactory
import androidx.media3.extractor.ts.TsExtractor
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.view.TextureRegistry
import org.json.JSONArray
import org.json.JSONObject

/**
 * EaMax Player — low-latency, scratch-free native ExoPlayer backed by a Flutter Texture.
 *
 * Key stability & speed engineering:
 * - Reuses a single warm ExoPlayer + SurfaceTexture across channel switches (instant swap, zero pop).
 * - DiscontinuityTolerantAudioSink + SteadyAudioBufferSizeProvider eliminate PTS-jump & underrun scratches.
 * - Live HLS/DASH/TS streams bypass disk cache completely (zero flash I/O or SQLite lock stalls).
 * - HLS chunkless preparation + live MPEG-TS extractor flags dramatically cut time-to-first-frame.
 * - Live target offset sits safely inside the window with 1.0x speed lock (no edge-chasing micro-stutters).
 */
@OptIn(UnstableApi::class)
class EamaxStreamPlayer(
    private val context: Context,
    flutterEngine: FlutterEngine,
) : MethodChannel.MethodCallHandler, Player.Listener {

    private val appContext: Context = context.applicationContext
    private val textureRegistry: TextureRegistry = flutterEngine.renderer
    private val methodChannel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, METHOD)
    private val eventChannel = EventChannel(flutterEngine.dartExecutor.binaryMessenger, EVENTS)
    private val mainHandler = Handler(Looper.getMainLooper())

    // Shared across channel switches so measured network throughput carries over immediately.
    private val bandwidthMeter: DefaultBandwidthMeter by lazy {
        DefaultBandwidthMeter.Builder(appContext)
            .setInitialBitrateEstimate(INITIAL_BITRATE_ESTIMATE)
            .build()
    }

    private var eventSink: EventChannel.EventSink? = null
    private var exoPlayer: ExoPlayer? = null
    private var trackSelector: DefaultTrackSelector? = null
    private var textureEntry: TextureRegistry.SurfaceTextureEntry? = null
    private var surface: Surface? = null
    private var activeTextureId: Long = -1
    private var session = 0
    private var recoveries = 0
    private var pendingLanguage = "sw"
    private var pendingQuality = "360p"
    private var appliedQuality: String? = null
    private var appliedLanguage: String? = null
    private var lastHeightsKey = ""
    private var released = false
    private var currentUrl = ""
    private var currentHeaders: Map<String, String> = emptyMap()
    private var currentFormat = Format.HLS
    private var currentDrm = ""
    private var currentClearKey = ""
    private var currentLicenseUrl = ""
    private var triedPageHeaders = false
    private var triedBareHeaders = false
    private var triedOtherFormat = false
    private var firstFrameRendered = false
    private var lastEmittedPlaying: Boolean? = null
    private var lastEmittedBuffering: Boolean? = null
    private var lastEmittedPosSec: Long = -1L

    private val tick = object : Runnable {
        override fun run() {
            if (released) return
            emitState(force = false)
            mainHandler.postDelayed(this, STATE_TICK_MS)
        }
    }

    fun attach() {
        EamaxStreamHttpClient.warmUpAsync(appContext)
        methodChannel.setMethodCallHandler(this)
        eventChannel.setStreamHandler(object : EventChannel.StreamHandler {
            override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
                eventSink = events
            }

            override fun onCancel(arguments: Any?) {
                eventSink = null
            }
        })
    }

    fun detach() {
        released = true
        mainHandler.removeCallbacksAndMessages(null)
        methodChannel.setMethodCallHandler(null)
        eventChannel.setStreamHandler(null)
        eventSink = null
        releasePlayer()
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "preconnect" -> {
                val url = call.argument<String>("url")
                if (!url.isNullOrBlank()) {
                    EamaxStreamHttpClient.preconnect(url)
                }
                @Suppress("UNCHECKED_CAST")
                val urls = call.argument<List<String>>("urls")
                urls?.forEach { u ->
                    if (u.isNotBlank()) EamaxStreamHttpClient.preconnect(u)
                }
                result.success(null)
            }
            "prewarm" -> {
                EamaxStreamHttpClient.warmUpAsync(appContext)
                bandwidthMeter
                // Pre-build idle ExoPlayer + SurfaceTexture after home settles so the first
                // channel open skips 80+ frame binder/AudioFlinger init stalls.
                if (exoPlayer == null && !released) {
                    mainHandler.postDelayed({
                        if (!released && exoPlayer == null) {
                            runCatching { ensurePlayer() }
                        }
                    }, 350L)
                }
                result.success(null)
            }
            "open" -> {
                try {
                    val id = open(call)
                    result.success(id)
                } catch (e: Exception) {
                    Log.e(TAG, "open failed", e)
                    result.error("open_failed", e.message ?: "Imeshindwa kufungua stream", null)
                }
            }
            "play" -> {
                exoPlayer?.let { p ->
                    if (p.playbackState == Player.STATE_IDLE && currentUrl.isNotEmpty()) {
                        p.prepare()
                    }
                    if (!p.playWhenReady) p.playWhenReady = true
                }
                result.success(null)
            }
            "pause" -> {
                exoPlayer?.playWhenReady = false
                result.success(null)
            }
            "seek" -> {
                val seconds = call.argument<Double>("seconds") ?: 0.0
                exoPlayer?.seekTo((seconds * 1000).toLong().coerceAtLeast(0L))
                result.success(null)
            }
            "setQuality" -> {
                val quality = call.argument<String>("quality") ?: "Auto"
                pendingQuality = quality
                applyTrackPreferences(force = false)
                result.success(null)
            }
            "setLanguage" -> {
                val language = call.argument<String>("language") ?: "sw"
                pendingLanguage = if (language.lowercase().startsWith("en")) "en" else "sw"
                applyTrackPreferences(force = false)
                result.success(null)
            }
            "setMuted" -> {
                val muted = call.argument<Boolean>("muted") ?: false
                exoPlayer?.volume = if (muted) 0f else 1f
                result.success(null)
            }
            "setSpeed" -> {
                val rate = (call.argument<Number>("rate")?.toFloat() ?: 1.0f).coerceIn(0.25f, 3.0f)
                exoPlayer?.setPlaybackSpeed(rate)
                result.success(null)
            }
            "setFit" -> {
                val mode = call.argument<String>("mode") ?: "kamili"
                exoPlayer?.videoScalingMode = if (mode == "tanua") {
                    C.VIDEO_SCALING_MODE_SCALE_TO_FIT_WITH_CROPPING
                } else {
                    C.VIDEO_SCALING_MODE_SCALE_TO_FIT
                }
                result.success(null)
            }
            "setZoom", "toggleFullscreen" -> {
                // Handled smoothly in Flutter viewport layer.
                result.success(null)
            }
            "dispose" -> {
                val textureId = (call.argument<Number>("textureId"))?.toLong()
                if (textureId == null || textureId == activeTextureId) {
                    session++
                    stopAndKeepWarm()
                }
                result.success(null)
            }
            else -> result.notImplemented()
        }
    }

    private fun extractInlineHeaders(raw: String): Pair<String, Map<String, String>> {
        val trimmed = raw.trim()
        if (!trimmed.contains('|')) return Pair(trimmed, emptyMap())
        val parts = trimmed.split('|')
        val cleanUrl = parts[0].trim()
        val headers = LinkedHashMap<String, String>()
        for (i in 1 until parts.size) {
            val segment = parts[i].trim()
            val pairs = segment.split('&')
            for (pair in pairs) {
                val idx = pair.indexOf('=')
                if (idx > 0) {
                    val k = pair.substring(0, idx).trim()
                    val v = pair.substring(idx + 1).trim()
                    if (k.isNotEmpty() && v.isNotEmpty()) {
                        headers[k] = v
                    }
                }
            }
        }
        return Pair(cleanUrl, headers)
    }

    private fun ensurePlayer(): Pair<ExoPlayer, Long> {
        val existingPlayer = exoPlayer
        val existingEntry = textureEntry
        val existingSurface = surface
        if (existingPlayer != null && existingEntry != null && existingSurface != null && activeTextureId >= 0) {
            // Instant reuse: avoids 400–1300ms MediaCodec/AudioTrack/SurfaceTexture teardown & pop.
            existingPlayer.stop()
            existingPlayer.clearMediaItems()
            existingPlayer.volume = 1f
            existingPlayer.setPlaybackSpeed(1.0f)
            existingPlayer.videoScalingMode = C.VIDEO_SCALING_MODE_SCALE_TO_FIT
            return existingPlayer to activeTextureId
        }

        releasePlayer()

        val entry = textureRegistry.createSurfaceTexture()
        val surfaceTexture = entry.surfaceTexture()
        surfaceTexture.setDefaultBufferSize(1280, 720)
        val videoSurface = Surface(surfaceTexture)
        textureEntry = entry
        surface = videoSurface
        activeTextureId = entry.id()

        // Slow, steady ABR upswitches prevent quality-flip scratches on live DASH/HLS.
        val selector = DefaultTrackSelector(
            appContext,
            AdaptiveTrackSelection.Factory(
                /* minDurationForQualityIncreaseMs = */ 15_000,
                /* maxDurationForQualityDecreaseMs = */ 8_000,
                /* minDurationToRetainAfterDiscardMs = */ 15_000,
                /* bandwidthFraction = */ 0.7f,
            ),
        )
        trackSelector = selector

        val loadControl = DefaultLoadControl.Builder()
            .setBufferDurationsMs(
                MIN_BUFFER_MS,
                MAX_BUFFER_MS,
                BUFFER_FOR_PLAYBACK_MS,
                BUFFER_FOR_PLAYBACK_AFTER_REBUFFER_MS,
            )
            .setPrioritizeTimeOverSizeThresholds(true)
            .setBackBuffer(BACK_BUFFER_MS, /* retainBackBufferFromKeyframe = */ false)
            .build()

        val renderers = object : DefaultRenderersFactory(appContext) {
            override fun buildAudioSink(
                context: Context,
                enableFloatOutput: Boolean,
                enableAudioTrackPlaybackParams: Boolean,
            ): AudioSink {
                val base = DefaultAudioSink.Builder(context)
                    .setEnableFloatOutput(enableFloatOutput)
                    .setEnableAudioTrackPlaybackParams(false)
                    .setAudioTrackBufferSizeProvider(SteadyAudioBufferSizeProvider)
                    .build()
                return DiscontinuityTolerantAudioSink(base)
            }
        }.apply {
            setEnableDecoderFallback(true)
            forceEnableMediaCodecAsynchronousQueueing()
            setEnableAudioTrackPlaybackParams(false)
            setAllowedVideoJoiningTimeMs(VIDEO_JOIN_MS)
            setExtensionRendererMode(DefaultRenderersFactory.EXTENSION_RENDERER_MODE_ON)
        }

        val audioAttributes = AudioAttributes.Builder()
            .setUsage(C.USAGE_MEDIA)
            .setContentType(C.AUDIO_CONTENT_TYPE_MOVIE)
            .build()

        val player = ExoPlayer.Builder(appContext)
            .setRenderersFactory(renderers)
            .setTrackSelector(selector)
            .setLoadControl(loadControl)
            .setBandwidthMeter(bandwidthMeter)
            .setWakeMode(C.WAKE_MODE_LOCAL)
            .setHandleAudioBecomingNoisy(true)
            // Fullscreen live TV: ignore transient notification audio-focus flaps so playback never hiccups.
            .setAudioAttributes(audioAttributes, /* handleAudioFocus = */ false)
            .build()
        player.setVideoSurface(videoSurface)
        player.videoScalingMode = C.VIDEO_SCALING_MODE_SCALE_TO_FIT
        player.videoChangeFrameRateStrategy = C.VIDEO_CHANGE_FRAME_RATE_STRATEGY_OFF
        player.setForegroundMode(true)
        player.repeatMode = Player.REPEAT_MODE_OFF
        player.playWhenReady = false
        player.addListener(this)
        exoPlayer = player
        return player to entry.id()
    }

    private fun open(call: MethodCall): Long {
        val mine = ++session
        val rawUrl = call.argument<String>("url")?.trim().orEmpty()
        if (rawUrl.isEmpty()) throw IllegalArgumentException("URL is empty")
        val (url, inlineHeaders) = extractInlineHeaders(rawUrl)
        @Suppress("UNCHECKED_CAST")
        val incoming = (call.argument<Map<String, Any?>>("headers") ?: emptyMap())
            .mapNotNull { (key, value) ->
                val text = value?.toString()?.trim().orEmpty()
                if (key.isBlank() || text.isEmpty()) null else key to text
            }
            .toMap()
        val allIncoming = LinkedHashMap<String, String>().apply {
            putAll(inlineHeaders)
            putAll(incoming)
        }
        val headers = EamaxPlaybackHttpHeaders.merge(allIncoming, url)
        val drm = call.argument<String>("drm")?.lowercase().orEmpty()
        val clearKey = call.argument<String>("clearKey").orEmpty()
        val licenseUrl = call.argument<String>("licenseUrl").orEmpty()
        pendingQuality = call.argument<String>("quality")?.takeIf { it.isNotBlank() } ?: "360p"
        pendingLanguage = if ((call.argument<String>("language") ?: "sw").lowercase().startsWith("en")) {
            "en"
        } else {
            "sw"
        }
        currentUrl = url
        currentHeaders = headers
        currentFormat = classify(url)
        currentDrm = drm
        currentClearKey = clearKey
        currentLicenseUrl = licenseUrl
        triedPageHeaders = headers.keys.any { it.equals("Referer", ignoreCase = true) }
        triedBareHeaders = !triedPageHeaders
        triedOtherFormat = false
        recoveries = 0
        lastHeightsKey = ""
        firstFrameRendered = false
        lastEmittedPlaying = null
        lastEmittedBuffering = null
        lastEmittedPosSec = -1L
        Log.i(TAG, "open format=$currentFormat headerKeys=${headers.keys.sorted()}")

        val (player, textureId) = ensurePlayer()
        if (mine != session) return -1

        // Apply quality + language in a single TrackSelector update before loading the source.
        applyTrackPreferences(force = true)
        loadSource(player, currentHeaders, currentFormat)

        mainHandler.removeCallbacks(tick)
        mainHandler.postDelayed(tick, STATE_TICK_MS)
        emitState(force = true)
        return textureId
    }

    private fun buildMediaItem(
        url: String,
        format: Format,
        drm: String,
        clearKey: String,
        licenseUrl: String,
        headers: Map<String, String>,
    ): MediaItem {
        val builder = MediaItem.Builder().setUri(url)
        when (format) {
            Format.HLS -> {
                builder.setMimeType("application/x-mpegurl")
                builder.setLiveConfiguration(liveConfiguration())
            }
            Format.DASH -> {
                builder.setMimeType("application/dash+xml")
                builder.setLiveConfiguration(liveConfiguration())
            }
            Format.PROGRESSIVE -> {
                val path = url.substringBefore('?').substringBefore('#').lowercase()
                when {
                    path.endsWith(".ts") || path.endsWith(".js") || path.endsWith(".pdf") -> builder.setMimeType("video/mp2t")
                    path.endsWith(".mp3") -> builder.setMimeType("audio/mpeg")
                    path.endsWith(".aac") -> builder.setMimeType("audio/aac")
                    path.endsWith(".m4a") -> builder.setMimeType("audio/mp4")
                    path.endsWith(".mp4") || path.endsWith(".m4v") -> builder.setMimeType("video/mp4")
                    path.endsWith(".webm") -> builder.setMimeType("video/webm")
                    path.endsWith(".mkv") -> builder.setMimeType("video/x-matroska")
                }
            }
        }
        if (drm == "clearkey" || drm == "clear_key") {
            val json = clearKeyLicense(clearKey)
            if (json != null) {
                builder.setDrmConfiguration(
                    MediaItem.DrmConfiguration.Builder(C.CLEARKEY_UUID)
                        .setMultiSession(true)
                        .build(),
                )
            }
        } else if (drm.startsWith("widevine") && licenseUrl.isNotBlank()) {
            builder.setDrmConfiguration(
                MediaItem.DrmConfiguration.Builder(C.WIDEVINE_UUID)
                    .setLicenseUri(licenseUrl)
                    .setLicenseRequestHeaders(headers)
                    .setMultiSession(true)
                    .build(),
            )
        }
        return builder.build()
    }

    /**
     * Sits comfortably inside the live window with playback speed locked to 1.0x so ExoPlayer
     * never speed-ramps or chases the live tip (which causes pitch artifacts & play-pause stutters).
     */
    private fun liveConfiguration(): MediaItem.LiveConfiguration =
        MediaItem.LiveConfiguration.Builder()
            .setTargetOffsetMs(LIVE_TARGET_OFFSET_MS)
            .setMinOffsetMs(LIVE_MIN_OFFSET_MS)
            .setMaxOffsetMs(LIVE_MAX_OFFSET_MS)
            .setMinPlaybackSpeed(1.0f)
            .setMaxPlaybackSpeed(1.0f)
            .build()

    private fun attachDrm(
        factory: androidx.media3.exoplayer.source.MediaSource.Factory,
        drm: String,
        clearKey: String,
        licenseUrl: String,
        headers: Map<String, String>,
    ) {
        val manager = when {
            drm == "clearkey" || drm == "clear_key" -> {
                val json = clearKeyLicense(clearKey) ?: return
                DefaultDrmSessionManager.Builder()
                    .setUuidAndExoMediaDrmProvider(C.CLEARKEY_UUID, FrameworkMediaDrm.DEFAULT_PROVIDER)
                    .setMultiSession(true)
                    .setPlayClearSamplesWithoutKeys(true)
                    .build(LocalMediaDrmCallback(json))
            }
            drm.startsWith("widevine") && licenseUrl.isNotBlank() -> {
                val callback = HttpMediaDrmCallback(
                    licenseUrl,
                    EamaxStreamHttpClient.dataSourceFactory(headers),
                )
                headers.forEach { (name, value) ->
                    if (value.isNotBlank()) callback.setKeyRequestProperty(name, value)
                }
                DefaultDrmSessionManager.Builder()
                    .setUuidAndExoMediaDrmProvider(C.WIDEVINE_UUID, FrameworkMediaDrm.DEFAULT_PROVIDER)
                    .setMultiSession(true)
                    .setPlayClearSamplesWithoutKeys(true)
                    .build(callback)
            }
            else -> return
        }
        factory.setDrmSessionManagerProvider { manager }
    }

    private enum class Format { DASH, HLS, PROGRESSIVE }

    private fun classify(url: String): Format {
        val trimmed = url.trim()
        val path = trimmed.substringBefore('?').substringBefore('#').lowercase()
        return when {
            path.endsWith(".mpd") -> Format.DASH
            path.endsWith(".m3u8") || path.endsWith(".m3u") -> Format.HLS
            path.endsWith(".mp4") || path.endsWith(".m4v") || path.endsWith(".webm") ||
                path.endsWith(".mkv") || path.endsWith(".ts") || path.endsWith(".pdf") ||
                path.endsWith(".js") || path.endsWith(".bin") || path.endsWith(".dat") ||
                path.endsWith(".mp3") || path.endsWith(".aac") || path.endsWith(".flac") ||
                path.endsWith(".wav") || path.endsWith(".m4a") || path.endsWith(".ogg") -> Format.PROGRESSIVE
            trimmed.contains(".mpd", ignoreCase = true) &&
                !trimmed.contains(".m3u8", ignoreCase = true) -> Format.DASH
            trimmed.contains(".m3u8", ignoreCase = true) ||
                trimmed.contains(".m3u", ignoreCase = true) -> Format.HLS
            isRawTransportStream(trimmed) -> Format.PROGRESSIVE
            else -> Format.HLS
        }
    }

    /** Xtream and extension-less HTTP links are raw TS, not an HLS playlist. */
    private fun isRawTransportStream(url: String): Boolean {
        val uri = runCatching { Uri.parse(url) }.getOrNull() ?: return false
        val path = uri.path?.lowercase().orEmpty()
        if (uri.scheme.equals("http", ignoreCase = true) && !path.contains('.')) return true
        return Regex(
            """^https?://[^/]+/(live|stream)/[^/]+/[^/]+/[^/?#]+$""",
            RegexOption.IGNORE_CASE,
        ).containsMatchIn(url.substringBefore('#'))
    }

    private fun isFiniteVodFile(url: String): Boolean {
        val path = url.substringBefore('?').substringBefore('#').lowercase()
        return path.endsWith(".mp4") || path.endsWith(".m4v") || path.endsWith(".webm") ||
            path.endsWith(".mkv") || path.endsWith(".mp3") || path.endsWith(".m4a") ||
            path.endsWith(".aac") || path.endsWith(".ogg") || path.endsWith(".flac") ||
            path.endsWith(".wav")
    }

    private fun loadSource(player: ExoPlayer, headers: Map<String, String>, format: Format) {
        // Live streams (HLS/DASH/TS) always bypass SimpleCache to eliminate flash/SQLite I/O stalls.
        val dataSource = if (format == Format.PROGRESSIVE && isFiniteVodFile(currentUrl)) {
            EamaxStreamHttpClient.vodCachedDataSourceFactory(appContext, headers)
        } else {
            EamaxStreamHttpClient.dataSourceFactory(headers)
        }
        val mediaItem = buildMediaItem(
            currentUrl,
            format,
            currentDrm,
            currentClearKey,
            currentLicenseUrl,
            headers,
        )
        val factory = when (format) {
            Format.DASH -> DashMediaSource.Factory(dataSource)
                .setFallbackTargetLiveOffsetMs(LIVE_TARGET_OFFSET_MS)
                .setLoadErrorHandlingPolicy(retryPolicy())
            Format.HLS -> HlsMediaSource.Factory(dataSource)
                .setAllowChunklessPreparation(true)
                .setLoadErrorHandlingPolicy(hlsRetryPolicy())
            Format.PROGRESSIVE -> ProgressiveMediaSource.Factory(dataSource, liveTsExtractors())
                .setLoadErrorHandlingPolicy(retryPolicy())
        }
        attachDrm(factory, currentDrm, currentClearKey, currentLicenseUrl, headers)
        player.setMediaSource(factory.createMediaSource(mediaItem))
        player.prepare()
        player.playWhenReady = true
    }

    private fun pageHeaders(headers: Map<String, String>, url: String): Map<String, String>? {
        if (headers.keys.any { it.equals("Referer", ignoreCase = true) }) return null
        val uri = runCatching { Uri.parse(url) }.getOrNull() ?: return null
        if (uri.scheme.isNullOrBlank() || uri.host.isNullOrBlank()) return null
        val port = when (uri.port) {
            -1, 80, 443 -> ""
            else -> ":${uri.port}"
        }
        val origin = "${uri.scheme}://${uri.host}$port"
        return LinkedHashMap(headers).apply {
            put("Origin", origin)
            put("Referer", "$origin/")
        }
    }

    /**
     * Applies video quality and preferred audio language in one atomic, idempotent update.
     * Skipping redundant updates prevents ExoPlayer from re-evaluating tracks right after startup.
     */
    private fun applyTrackPreferences(force: Boolean) {
        val selector = trackSelector ?: return
        if (!force && appliedQuality == pendingQuality && appliedLanguage == pendingLanguage) {
            return
        }
        val builder = selector.parameters.buildUpon()
            .clearOverridesOfType(C.TRACK_TYPE_VIDEO)
            .setForceHighestSupportedBitrate(false)
            .setAllowVideoMixedMimeTypeAdaptiveness(true)
            .setAllowAudioMixedMimeTypeAdaptiveness(true)
            .setTunnelingEnabled(false)
            .setPreferredAudioLanguages(*audioAliases(pendingLanguage))

        if (pendingQuality.equals("Auto", ignoreCase = true)) {
            builder
                .setMaxVideoSize(Int.MAX_VALUE, AUTO_MAX_HEIGHT)
                .setMaxVideoBitrate(AUTO_MAX_BITRATE)
        } else {
            val height = pendingQuality.filter { it.isDigit() }.toIntOrNull() ?: DEFAULT_MAX_HEIGHT
            val bitrate = when {
                height <= 240 -> 450_000
                height <= 360 -> 1_100_000
                height <= 480 -> 1_800_000
                height <= 720 -> 3_800_000
                else -> Int.MAX_VALUE
            }
            builder
                .setMaxVideoSize(Int.MAX_VALUE, height)
                .setMaxVideoBitrate(bitrate)
        }
        selector.parameters = builder.build()
        appliedQuality = pendingQuality
        appliedLanguage = pendingLanguage
    }

    private fun audioAliases(language: String): Array<String> {
        return if (language.lowercase().startsWith("en")) {
            arrayOf("en", "eng", "en-us", "en-gb")
        } else {
            arrayOf("sw", "swa", "swh", "sw-tz", "sw-ke")
        }
    }

    private fun bareHeaders(headers: Map<String, String>): Map<String, String>? {
        val hasOriginOrReferer = headers.keys.any {
            it.equals("Referer", ignoreCase = true) || it.equals("Origin", ignoreCase = true)
        }
        if (!hasOriginOrReferer) return null
        return LinkedHashMap<String, String>().apply {
            headers.forEach { (k, v) ->
                if (!k.equals("Referer", ignoreCase = true) && !k.equals("Origin", ignoreCase = true)) {
                    put(k, v)
                }
            }
        }
    }

    /**
     * Never waste 15s retrying guaranteed 401/403/404/410 responses — fail immediately so
     * header-fallback or backup-stream failover happens in milliseconds instead of 16+ seconds.
     */
    private fun retryPolicy(): LoadErrorHandlingPolicy {
        return object : DefaultLoadErrorHandlingPolicy(5) {
            override fun getRetryDelayMsFor(loadErrorInfo: LoadErrorHandlingPolicy.LoadErrorInfo): Long {
                val code = (loadErrorInfo.exception as? HttpDataSource.InvalidResponseCodeException)?.responseCode
                if (code == 401 || code == 403 || code == 404 || code == 410) return C.TIME_UNSET
                return super.getRetryDelayMsFor(loadErrorInfo)
            }
        }
    }

    private fun hlsRetryPolicy(): LoadErrorHandlingPolicy {
        return object : DefaultLoadErrorHandlingPolicy(4) {
            override fun getRetryDelayMsFor(loadErrorInfo: LoadErrorHandlingPolicy.LoadErrorInfo): Long {
                val code = (loadErrorInfo.exception as? HttpDataSource.InvalidResponseCodeException)?.responseCode
                if (code == 401 || code == 403 || code == 404 || code == 410 || loadErrorInfo.errorCount >= 4) {
                    return C.TIME_UNSET
                }
                return super.getRetryDelayMsFor(loadErrorInfo)
            }
        }
    }

    override fun onRenderedFirstFrame() {
        firstFrameRendered = true
        recoveries = 0
        emitState(force = true)
    }

    override fun onPlaybackStateChanged(playbackState: Int) {
        emitState(force = true)
    }

    override fun onIsPlayingChanged(isPlaying: Boolean) {
        if (isPlaying) recoveries = 0
        emitState(force = true)
    }

    override fun onTracksChanged(tracks: Tracks) {
        val heights = linkedSetOf<Int>()
        for (group in tracks.groups) {
            if (group.type != C.TRACK_TYPE_VIDEO) continue
            for (i in 0 until group.length) {
                if (!group.isTrackSupported(i)) continue
                val height = group.getTrackFormat(i).height
                if (height > 0) heights.add(height)
            }
        }
        val key = heights.sorted().joinToString(",")
        if (key == lastHeightsKey) return
        lastHeightsKey = key
        val qualities = heights.sorted().map { "${it}p" } + "Auto"
        emit(
            mapOf(
                "type" to "tracks",
                "qualities" to qualities,
                "languages" to listOf("sw", "en"),
                "activeQuality" to pendingQuality,
                "activeLanguage" to pendingLanguage,
            ),
        )
    }

    override fun onVideoSizeChanged(videoSize: VideoSize) {
        if (videoSize.width <= 0 || videoSize.height <= 0) return
        emit(
            mapOf(
                "type" to "videoSize",
                "width" to videoSize.width,
                "height" to videoSize.height,
            ),
        )
    }

    override fun onPlayerError(error: PlaybackException) {
        val player = exoPlayer
        val isLiveReset = error.errorCode == PlaybackException.ERROR_CODE_BEHIND_LIVE_WINDOW ||
            generateSequence(error as Throwable) { it.cause }
                .any { it.javaClass.simpleName == "PlaylistResetException" }
        if (player != null && isLiveReset && recoveries < MAX_LIVE_RECOVERIES) {
            recoveries++
            Log.w(TAG, "recover live playback #$recoveries")
            player.seekToDefaultPosition()
            player.prepare()
            player.playWhenReady = true
            return
        }

        val isAudioTrackHiccup = error.errorCode == PlaybackException.ERROR_CODE_AUDIO_TRACK_WRITE_FAILED ||
            error.errorCode == PlaybackException.ERROR_CODE_AUDIO_TRACK_INIT_FAILED
        if (player != null && isAudioTrackHiccup && recoveries < 2) {
            recoveries++
            Log.w(TAG, "recover audio track #$recoveries")
            player.seekToDefaultPosition()
            player.prepare()
            player.playWhenReady = true
            return
        }

        val code = httpStatus(error)
        if (player != null && (code == 403 || code == 404) && !triedPageHeaders) {
            val withPage = pageHeaders(currentHeaders, currentUrl)
            if (withPage != null) {
                triedPageHeaders = true
                currentHeaders = withPage
                Log.i(TAG, "retry with page headers after HTTP $code keys=${withPage.keys.sorted()}")
                loadSource(player, withPage, currentFormat)
                return
            }
        }
        if (player != null && (code == 403 || code == 404) && !triedBareHeaders) {
            val withoutPage = bareHeaders(currentHeaders)
            if (withoutPage != null) {
                triedBareHeaders = true
                currentHeaders = withoutPage
                Log.i(TAG, "retry without page headers after HTTP $code keys=${withoutPage.keys.sorted()}")
                loadSource(player, withoutPage, currentFormat)
                return
            }
        }
        val badContainer = error.errorCode == PlaybackException.ERROR_CODE_PARSING_CONTAINER_MALFORMED ||
            error.errorCode == PlaybackException.ERROR_CODE_PARSING_CONTAINER_UNSUPPORTED ||
            error.errorCode == PlaybackException.ERROR_CODE_PARSING_MANIFEST_MALFORMED ||
            code == 404
        if (player != null && badContainer && !triedOtherFormat && currentFormat != Format.DASH) {
            triedOtherFormat = true
            currentFormat = if (currentFormat == Format.HLS) Format.PROGRESSIVE else Format.HLS
            Log.i(TAG, "retry format=$currentFormat after ${code ?: error.errorCode}")
            loadSource(player, currentHeaders, currentFormat)
            return
        }

        val isTransientNetwork = error.errorCode == PlaybackException.ERROR_CODE_IO_NETWORK_CONNECTION_FAILED ||
            error.errorCode == PlaybackException.ERROR_CODE_IO_NETWORK_CONNECTION_TIMEOUT ||
            error.errorCode == PlaybackException.ERROR_CODE_IO_READ_POSITION_OUT_OF_RANGE ||
            code == 500 || code == 502 || code == 503 || code == 504
        if (player != null && isTransientNetwork && recoveries < 2) {
            recoveries++
            val mine = session
            val delayMs = 450L * recoveries
            Log.w(TAG, "transient IO recovery #$recoveries (code=${code ?: error.errorCode}) in ${delayMs}ms")
            mainHandler.postDelayed({
                if (released || mine != session) return@postDelayed
                val active = exoPlayer ?: return@postDelayed
                active.seekToDefaultPosition()
                active.prepare()
                active.playWhenReady = true
            }, delayMs)
            return
        }

        Log.e(TAG, "playback failed code=$code", error)
        emit(mapOf("type" to "error", "message" to "Video haikuweza kuchezwa."))
    }

    private fun httpStatus(error: PlaybackException): Int? {
        return generateSequence(error as Throwable) { it.cause }
            .filterIsInstance<HttpDataSource.InvalidResponseCodeException>()
            .firstOrNull()
            ?.responseCode
    }

    private fun emitState(force: Boolean) {
        val player = exoPlayer ?: return
        val playing = player.isPlaying || (firstFrameRendered && player.playbackState == Player.STATE_READY && player.playWhenReady)
        val buffering = player.playbackState == Player.STATE_BUFFERING && !playing
        val posMs = player.currentPosition.coerceAtLeast(0L)
        val posSec = posMs / 1000L

        if (!force &&
            playing == lastEmittedPlaying &&
            buffering == lastEmittedBuffering &&
            posSec == lastEmittedPosSec
        ) {
            return
        }
        lastEmittedPlaying = playing
        lastEmittedBuffering = buffering
        lastEmittedPosSec = posSec

        emit(
            mapOf(
                "type" to "state",
                "playing" to playing,
                "buffering" to buffering,
                "position" to posMs / 1000.0,
                "duration" to if (player.duration > 0 && player.duration != C.TIME_UNSET) {
                    player.duration / 1000.0
                } else {
                    0.0
                },
                "force" to force,
            ),
        )
    }

    private fun emit(payload: Map<String, Any?>) {
        val sink = eventSink ?: return
        if (Looper.myLooper() == Looper.getMainLooper()) {
            sink.success(payload)
        } else {
            mainHandler.post { eventSink?.success(payload) }
        }
    }

    /**
     * Stops playback and frees all active decoders, AudioTrack, DRM sessions, and buffers
     * while keeping the lightweight ExoPlayer shell + SurfaceTexture warm for instant next open.
     */
    private fun stopAndKeepWarm() {
        mainHandler.removeCallbacks(tick)
        exoPlayer?.let { p ->
            p.playWhenReady = false
            p.volume = 0f
            p.stop()
            p.clearMediaItems()
        }
        firstFrameRendered = false
        lastEmittedPlaying = null
        lastEmittedBuffering = null
        lastEmittedPosSec = -1L
        lastHeightsKey = ""
        currentUrl = ""
    }

    private fun releasePlayer() {
        mainHandler.removeCallbacks(tick)
        exoPlayer?.let { p ->
            p.removeListener(this)
            p.playWhenReady = false
            p.volume = 0f
            p.clearVideoSurface()
            p.release()
        }
        exoPlayer = null
        trackSelector = null
        appliedQuality = null
        appliedLanguage = null
        surface?.release()
        surface = null
        textureEntry?.release()
        textureEntry = null
        activeTextureId = -1
        firstFrameRendered = false
    }

    /**
     * Parses ClearKey payloads in all common forms:
     * - `kidHex:keyHex` (or comma/semicolon-separated pairs)
     * - JSON `{"keys":[{"kid":"...","k":"..."}]}`
     * - JSON `{"kidHex":"keyHex"}`
     */
    private fun clearKeyLicense(raw: String): ByteArray? {
        val trimmed = raw.trim()
        if (trimmed.isEmpty()) return null
        val keys = JSONArray()

        fun addPair(rawKid: String, rawKey: String) {
            val kid = encodeKeyField(rawKid) ?: return
            val key = encodeKeyField(rawKey) ?: return
            keys.put(
                JSONObject()
                    .put("kty", "oct")
                    .put("kid", kid)
                    .put("k", key),
            )
        }

        if (trimmed.startsWith("{")) {
            runCatching {
                val obj = JSONObject(trimmed)
                val arr = obj.optJSONArray("keys")
                if (arr != null && arr.length() > 0) {
                    return obj.toString().toByteArray(Charsets.UTF_8)
                }
                val iter = obj.keys()
                while (iter.hasNext()) {
                    val k = iter.next()
                    addPair(k, obj.optString(k))
                }
            }
        }

        if (keys.length() == 0) {
            for (segment in trimmed.split(',', ';', '|')) {
                val parts = segment.trim().split(':')
                if (parts.size == 2) {
                    addPair(parts[0], parts[1])
                }
            }
        }

        if (keys.length() == 0) return null
        return JSONObject()
            .put("keys", keys)
            .put("type", "temporary")
            .toString()
            .toByteArray(Charsets.UTF_8)
    }

    private fun encodeKeyField(raw: String): String? {
        val cleaned = raw.trim().replace("-", "")
        if (cleaned.isEmpty()) return null
        val isHex = cleaned.length % 2 == 0 && cleaned.all { it in '0'..'9' || it in 'a'..'f' || it in 'A'..'F' }
        return if (isHex) hexToBase64Url(cleaned) else cleaned
    }

    private fun hexToBase64Url(hex: String): String? {
        if (hex.length < 2 || hex.length % 2 != 0) return null
        return try {
            val bytes = ByteArray(hex.length / 2)
            for (i in bytes.indices) {
                bytes[i] = hex.substring(i * 2, i * 2 + 2).toInt(16).toByte()
            }
            Base64.encodeToString(bytes, Base64.URL_SAFE or Base64.NO_WRAP or Base64.NO_PADDING)
        } catch (_: Exception) {
            null
        }
    }

    companion object {
        private const val TAG = "EamaxPlayer"
        private const val METHOD = "eamax/player"
        private const val EVENTS = "eamax/player_events"
        private const val STATE_TICK_MS = 1_000L
        private const val INITIAL_BITRATE_ESTIMATE = 1_500_000L
        // Fast start (~1.8s eliminates startup AudioTrack underrun) + deep lean live cushion (20s–45s).
        private const val MIN_BUFFER_MS = 20_000
        private const val MAX_BUFFER_MS = 45_000
        private const val BUFFER_FOR_PLAYBACK_MS = 1_800
        private const val BUFFER_FOR_PLAYBACK_AFTER_REBUFFER_MS = 4_000
        private const val BACK_BUFFER_MS = 5_000
        // Sit inside the live window with 1.0x locked speed so Exo never chases the edge.
        private const val LIVE_TARGET_OFFSET_MS = 25_000L
        private const val LIVE_MIN_OFFSET_MS = 12_000L
        private const val LIVE_MAX_OFFSET_MS = 90_000L
        private const val VIDEO_JOIN_MS = 15_000L
        private const val MAX_LIVE_RECOVERIES = 5
        private const val DEFAULT_MAX_HEIGHT = 360
        private const val AUTO_MAX_HEIGHT = 720
        private const val AUTO_MAX_BITRATE = 3_800_000

        /** Single-PMT, non-IDR keyframes allowed — dramatically speeds up & stabilizes raw HTTP MPEG-TS. */
        private fun liveTsExtractors(): DefaultExtractorsFactory =
            DefaultExtractorsFactory()
                .setTsExtractorMode(TsExtractor.MODE_SINGLE_PMT)
                .setTsExtractorFlags(
                    DefaultTsPayloadReaderFactory.FLAG_ALLOW_NON_IDR_KEYFRAMES or
                        DefaultTsPayloadReaderFactory.FLAG_DETECT_ACCESS_UNITS,
                )
                .setTsExtractorTimestampSearchBytes(TsExtractor.TS_PACKET_SIZE * 3_000)
    }
}
