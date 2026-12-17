package com.eamax.player

import android.content.Context
import android.net.Uri
import android.os.Handler
import android.os.Looper
import android.util.Log
import androidx.annotation.OptIn
import androidx.media3.common.AudioAttributes
import androidx.media3.common.C
import androidx.media3.common.MediaItem
import androidx.media3.common.MediaMetadata
import androidx.media3.common.PlaybackException
import androidx.media3.common.Player
import androidx.media3.common.Tracks
import androidx.media3.common.util.UnstableApi
import androidx.media3.datasource.okhttp.OkHttpDataSource
import androidx.media3.exoplayer.DefaultLoadControl
import androidx.media3.exoplayer.ExoPlayer
import androidx.media3.exoplayer.hls.HlsMediaSource
import androidx.media3.exoplayer.source.DefaultMediaSourceFactory
import androidx.media3.exoplayer.source.ProgressiveMediaSource
import androidx.media3.extractor.DefaultExtractorsFactory
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

/**
 * Lightweight, low-latency native audio player for Tanzania live FM/online radio streams.
 *
 * Uses Media3 ExoPlayer + pooled OkHttpDataSource with:
 * - Audio focus handling (pauses cleanly on calls / other media)
 * - Network wake lock (keeps streaming smoothly with screen off)
 * - Shoutcast / Icecast / Zeno.fm / HLS support + ICY live track metadata extraction
 * - Automatic brief-drop recovery
 */
@OptIn(UnstableApi::class)
class EamaxRadioPlayer(
    context: Context,
    flutterEngine: FlutterEngine,
) : MethodChannel.MethodCallHandler, Player.Listener {

    private val appContext: Context = context.applicationContext
    private val methodChannel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, METHOD)
    private val eventChannel = EventChannel(flutterEngine.dartExecutor.binaryMessenger, EVENTS)
    private val mainHandler = Handler(Looper.getMainLooper())

    private var eventSink: EventChannel.EventSink? = null
    private var exoPlayer: ExoPlayer? = null
    private var released = false

    private var currentStationId = ""
    private var currentUrl = ""
    private var currentTitle = ""
    private var currentNowPlaying = ""
    private var currentBitrateKbps = 0
    private var currentVolume = 1.0f
    private var isPausedByUser = false
    private var retryCount = 0
    private var triedAltSource = false
    private var lastError = ""
    private var sessionToken = 0

    fun attach() {
        methodChannel.setMethodCallHandler(this)
        eventChannel.setStreamHandler(object : EventChannel.StreamHandler {
            override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
                eventSink = events
                emitState()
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
            "play" -> {
                val url = call.argument<String>("url")?.trim().orEmpty()
                val stationId = call.argument<String>("stationId")?.trim().orEmpty()
                val title = call.argument<String>("title")?.trim().orEmpty()
                if (url.isEmpty()) {
                    result.error("invalid_url", "Radio stream URL is empty", null)
                    return
                }
                playStation(url, stationId, title)
                result.success(true)
            }
            "pause" -> {
                isPausedByUser = true
                exoPlayer?.pause()
                emitState(explicitState = "paused")
                result.success(true)
            }
            "resume" -> {
                isPausedByUser = false
                val p = exoPlayer
                if (p != null && currentUrl.isNotEmpty()) {
                    if (p.playbackState == Player.STATE_IDLE || p.playbackState == Player.STATE_ENDED) {
                        prepareCurrentStream(forceHls = false)
                    } else {
                        p.play()
                    }
                    emitState()
                } else if (currentUrl.isNotEmpty()) {
                    playStation(currentUrl, currentStationId, currentTitle)
                }
                result.success(true)
            }
            "stop" -> {
                stopPlayback()
                result.success(true)
            }
            "setVolume" -> {
                val vol = (call.argument<Number>("volume")?.toFloat() ?: 1.0f).coerceIn(0f, 1f)
                currentVolume = vol
                exoPlayer?.volume = vol
                result.success(true)
            }
            "getState" -> {
                result.success(buildStateMap())
            }
            else -> result.notImplemented()
        }
    }

    private fun ensurePlayer(): ExoPlayer {
        exoPlayer?.let { return it }
        val loadControl = DefaultLoadControl.Builder()
            .setBufferDurationsMs(
                /* minBufferMs = */ 4_000,
                /* maxBufferMs = */ 20_000,
                /* bufferForPlaybackMs = */ 1_200,
                /* bufferForPlaybackAfterRebufferMs = */ 2_500,
            )
            .build()

        val audioAttrs = AudioAttributes.Builder()
            .setUsage(C.USAGE_MEDIA)
            .setContentType(C.AUDIO_CONTENT_TYPE_MUSIC)
            .build()

        val player = ExoPlayer.Builder(appContext)
            .setLoadControl(loadControl)
            .build()
            .apply {
                setAudioAttributes(audioAttrs, true)
                setHandleAudioBecomingNoisy(true)
                setWakeMode(C.WAKE_MODE_NETWORK)
                volume = currentVolume
                addListener(this@EamaxRadioPlayer)
            }
        exoPlayer = player
        return player
    }

    private fun playStation(url: String, stationId: String, title: String) {
        sessionToken += 1
        mainHandler.removeCallbacksAndMessages(null)
        currentUrl = url
        currentStationId = stationId
        currentTitle = title
        currentNowPlaying = ""
        currentBitrateKbps = 0
        lastError = ""
        isPausedByUser = false
        retryCount = 0
        triedAltSource = false

        prepareCurrentStream(forceHls = isHlsUrl(url))
        emitState(explicitState = "buffering")
    }

    private fun isHlsUrl(url: String): Boolean {
        val lower = url.lowercase()
        return lower.contains(".m3u8") || lower.contains("format=hls")
    }

    private fun prepareCurrentStream(forceHls: Boolean) {
        if (released || currentUrl.isEmpty()) return
        val player = ensurePlayer()
        val headers = mapOf(
            "User-Agent" to RADIO_USER_AGENT,
            "Icy-MetaData" to "1",
            "Accept" to "*/*",
        )
        val httpFactory = OkHttpDataSource.Factory(EamaxStreamHttpClient.okHttpClient)
            .setUserAgent(RADIO_USER_AGENT)
            .setDefaultRequestProperties(headers)

        val mediaItem = MediaItem.fromUri(Uri.parse(currentUrl))
        val mediaSource = try {
            if (forceHls) {
                HlsMediaSource.Factory(httpFactory)
                    .setAllowChunklessPreparation(true)
                    .createMediaSource(mediaItem)
            } else {
                val extractors = DefaultExtractorsFactory()
                    .setConstantBitrateSeekingEnabled(true)
                ProgressiveMediaSource.Factory(httpFactory, extractors)
                    .createMediaSource(mediaItem)
            }
        } catch (_: Throwable) {
            DefaultMediaSourceFactory(httpFactory).createMediaSource(mediaItem)
        }

        player.stop()
        player.setMediaSource(mediaSource)
        player.playWhenReady = true
        player.prepare()
    }

    private fun stopPlayback() {
        sessionToken += 1
        mainHandler.removeCallbacksAndMessages(null)
        currentStationId = ""
        currentUrl = ""
        currentTitle = ""
        currentNowPlaying = ""
        currentBitrateKbps = 0
        lastError = ""
        isPausedByUser = false
        retryCount = 0
        triedAltSource = false
        exoPlayer?.stop()
        exoPlayer?.clearMediaItems()
        emitState(explicitState = "idle")
    }

    private fun releasePlayer() {
        runCatching {
            exoPlayer?.removeListener(this)
            exoPlayer?.release()
        }
        exoPlayer = null
    }

    override fun onPlaybackStateChanged(playbackState: Int) {
        if (released) return
        if (playbackState == Player.STATE_READY) {
            retryCount = 0
            lastError = ""
        } else if (playbackState == Player.STATE_ENDED && !isPausedByUser && currentUrl.isNotEmpty()) {
            // Live radio streams should never end — auto-reconnect cleanly.
            scheduleRetry("Stream ended")
            return
        }
        emitState()
    }

    override fun onIsPlayingChanged(isPlaying: Boolean) {
        if (released) return
        emitState()
    }

    override fun onMediaMetadataChanged(mediaMetadata: MediaMetadata) {
        if (released) return
        val title = mediaMetadata.title?.toString()?.trim().orEmpty()
        val artist = mediaMetadata.artist?.toString()?.trim().orEmpty()
        val combined = when {
            artist.isNotEmpty() && title.isNotEmpty() && !title.contains(artist, ignoreCase = true) ->
                "$artist — $title"
            title.isNotEmpty() -> title
            artist.isNotEmpty() -> artist
            else -> ""
        }
        if (combined.isNotEmpty() &&
            combined != currentNowPlaying &&
            !combined.equals(currentTitle, ignoreCase = true)
        ) {
            currentNowPlaying = combined
            emitState()
        }
    }

    override fun onTracksChanged(tracks: Tracks) {
        if (released) return
        for (group in tracks.groups) {
            if (group.type == C.TRACK_TYPE_AUDIO && group.isSelected) {
                for (i in 0 until group.length) {
                    val fmt = group.getTrackFormat(i)
                    if (fmt.bitrate > 0) {
                        val kbps = fmt.bitrate / 1000
                        if (kbps != currentBitrateKbps) {
                            currentBitrateKbps = kbps
                            emitState()
                        }
                        return
                    }
                }
            }
        }
    }

    override fun onPlayerError(error: PlaybackException) {
        if (released) return
        Log.w(TAG, "Radio stream error ($currentTitle): ${error.errorCodeName} / ${error.message}")

        // If progressive failed on an unlabeled HLS stream (or vice versa), try the alternate source once.
        if (!triedAltSource && currentUrl.isNotEmpty()) {
            triedAltSource = true
            val nextHls = !isHlsUrl(currentUrl)
            mainHandler.post {
                if (!released && currentUrl.isNotEmpty()) {
                    prepareCurrentStream(forceHls = nextHls)
                }
            }
            return
        }

        if (retryCount < MAX_RETRIES && !isPausedByUser && currentUrl.isNotEmpty()) {
            scheduleRetry(error.message ?: error.errorCodeName)
            return
        }

        lastError = "Kituo hakipatikani kwa sasa. Jaribu tena au chagua redio nyingine."
        emitState(explicitState = "error")
    }

    private fun scheduleRetry(reason: String) {
        retryCount += 1
        val token = sessionToken
        val delayMs = (retryCount * 1_500L).coerceAtMost(4_500L)
        Log.d(TAG, "Retrying radio ($retryCount/$MAX_RETRIES) in ${delayMs}ms: $reason")
        emitState(explicitState = "buffering")
        mainHandler.postDelayed({
            if (!released && token == sessionToken && !isPausedByUser && currentUrl.isNotEmpty()) {
                prepareCurrentStream(forceHls = isHlsUrl(currentUrl))
            }
        }, delayMs)
    }

    private fun computeState(): String {
        val p = exoPlayer ?: return "idle"
        if (currentUrl.isEmpty()) return "idle"
        if (lastError.isNotEmpty()) return "error"
        return when (p.playbackState) {
            Player.STATE_BUFFERING -> if (isPausedByUser) "paused" else "buffering"
            Player.STATE_READY -> if (p.playWhenReady) "playing" else "paused"
            Player.STATE_ENDED -> "buffering"
            else -> if (isPausedByUser) "paused" else "idle"
        }
    }

    private fun buildStateMap(explicitState: String? = null): Map<String, Any> {
        return mapOf(
            "state" to (explicitState ?: computeState()),
            "stationId" to currentStationId,
            "title" to currentTitle,
            "nowPlaying" to currentNowPlaying,
            "bitrateKbps" to currentBitrateKbps,
            "volume" to currentVolume.toDouble(),
            "error" to lastError,
        )
    }

    private fun emitState(explicitState: String? = null) {
        val payload = buildStateMap(explicitState)
        mainHandler.post {
            runCatching { eventSink?.success(payload) }
        }
    }

    companion object {
        private const val TAG = "EamaxRadioPlayer"
        private const val METHOD = "com.eamax/radio_player"
        private const val EVENTS = "com.eamax/radio_player/events"
        private const val MAX_RETRIES = 2
        private const val RADIO_USER_AGENT =
            "Mozilla/5.0 (Linux; Android 14) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/125.0.0.0 Mobile Safari/537.36"
    }
}
