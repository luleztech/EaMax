package com.eamax.player

import android.content.Context
import android.net.Uri
import androidx.annotation.OptIn
import androidx.media3.common.util.UnstableApi
import androidx.media3.database.StandaloneDatabaseProvider
import androidx.media3.datasource.DataSource
import androidx.media3.datasource.DataSpec
import androidx.media3.datasource.HttpDataSource
import androidx.media3.datasource.TransferListener
import androidx.media3.datasource.cache.CacheDataSource
import androidx.media3.datasource.cache.LeastRecentlyUsedCacheEvictor
import androidx.media3.datasource.cache.SimpleCache
import androidx.media3.datasource.okhttp.OkHttpDataSource
import okhttp3.ConnectionPool
import okhttp3.Dispatcher
import okhttp3.HttpUrl.Companion.toHttpUrlOrNull
import okhttp3.OkHttpClient
import okhttp3.Request
import java.io.File
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit

/**
 * High-throughput pooled OkHttp stack for EaMax Player.
 * - Live HLS / DASH / MPEG-TS streams bypass disk cache completely (zero SQLite / flash I/O stalls).
 * - Finite VOD files optionally use an LRU disk cache initialized off the main thread.
 * - TCP + TLS preconnect warms stream hosts before the user taps play.
 */
@OptIn(UnstableApi::class)
object EamaxStreamHttpClient {
    private const val CONNECT_TIMEOUT_SEC = 10L
    // Live HTTP MPEG-TS stays open across brief upstream pauses; a short read timeout
    // tears down the socket and forces a restart (audible scratch / freeze).
    private const val READ_TIMEOUT_SEC = 45L
    private const val WRITE_TIMEOUT_SEC = 20L
    private const val MAX_CACHE_SIZE = 100L * 1024L * 1024L // 100MB VOD cache
    private const val PRECONNECT_COOLDOWN_MS = 20_000L

    @Volatile
    private var simpleCache: SimpleCache? = null
    private val cacheLock = Any()
    private val recentPreconnects = ConcurrentHashMap<String, Long>()

    private val warmExecutor = Executors.newFixedThreadPool(2) { r ->
        Thread(r, "eamax-net-warm").apply {
            isDaemon = true
            priority = Thread.NORM_PRIORITY - 1
        }
    }

    val okHttpClient: OkHttpClient by lazy {
        OkHttpClient.Builder()
            .connectTimeout(CONNECT_TIMEOUT_SEC, TimeUnit.SECONDS)
            .readTimeout(READ_TIMEOUT_SEC, TimeUnit.SECONDS)
            .writeTimeout(WRITE_TIMEOUT_SEC, TimeUnit.SECONDS)
            .retryOnConnectionFailure(true)
            .followRedirects(true)
            .followSslRedirects(true)
            // Keep pooled HTTP/2 + TCP/TLS sockets warm across manifests, segments & DRM calls.
            .connectionPool(ConnectionPool(12, 5, TimeUnit.MINUTES))
            .dispatcher(
                Dispatcher().apply {
                    maxRequests = 64
                    maxRequestsPerHost = 16
                },
            )
            .build()
    }

    /** Warms OkHttp + optional VOD disk cache off the UI thread so first channel open never blocks. */
    fun warmUpAsync(context: Context) {
        val appContext = context.applicationContext
        warmExecutor.execute {
            runCatching { okHttpClient }
            runCatching { getOrInitCache(appContext) }
        }
    }

    /**
     * Opens TCP + TLS (HTTP/2) to the stream host ahead of time so the player's first manifest
     * fetch reuses an established socket instead of paying DNS + TLS handshake latency.
     */
    fun preconnect(url: String) {
        val httpUrl = url.trim().substringBefore('|').toHttpUrlOrNull() ?: return
        if (httpUrl.scheme != "http" && httpUrl.scheme != "https") return
        val hostKey = "${httpUrl.scheme}://${httpUrl.host}:${httpUrl.port}"
        val now = System.currentTimeMillis()
        val last = recentPreconnects[hostKey]
        if (last != null && now - last < PRECONNECT_COOLDOWN_MS) return
        recentPreconnects[hostKey] = now

        warmExecutor.execute {
            try {
                val root = httpUrl.newBuilder().encodedPath("/").query(null).fragment(null).build()
                okHttpClient.newCall(
                    Request.Builder()
                        .url(root)
                        .head()
                        .header("User-Agent", EamaxPlaybackHttpHeaders.USER_AGENT)
                        .build(),
                ).execute().close()
            } catch (_: Exception) {
                // Best effort only.
            }
        }
    }

    private fun getOrInitCache(context: Context): SimpleCache {
        simpleCache?.let { return it }
        synchronized(cacheLock) {
            simpleCache?.let { return it }
            val cacheDir = File(context.applicationContext.cacheDir, "eamax_player_media_cache")
            val evictor = LeastRecentlyUsedCacheEvictor(MAX_CACHE_SIZE)
            val databaseProvider = StandaloneDatabaseProvider(context.applicationContext)
            val cache = SimpleCache(cacheDir, evictor, databaseProvider)
            simpleCache = cache
            return cache
        }
    }

    /** Direct pooled OkHttp data source — zero disk cache overhead for live HLS/DASH/TS streams. */
    fun dataSourceFactory(headers: Map<String, String>): HttpDataSource.Factory {
        val userAgent = headers.entries
            .firstOrNull { it.key.equals("User-Agent", ignoreCase = true) }
            ?.value
            ?.trim()
            ?.takeIf { it.isNotEmpty() }
            ?: EamaxPlaybackHttpHeaders.USER_AGENT
        return OkHttpDataSource.Factory(okHttpClient)
            .setUserAgent(userAgent)
            .setDefaultRequestProperties(headers)
    }

    /**
     * VOD-aware data source factory.
     * Never blocks the UI thread initializing SimpleCache; only caches finite VOD media files
     * once the cache is already warm, while all live streams and manifests go straight to OkHttp.
     */
    fun vodCachedDataSourceFactory(context: Context, headers: Map<String, String>): DataSource.Factory {
        val httpFactory = dataSourceFactory(headers)
        val readyCache = simpleCache
        if (readyCache == null) {
            warmUpAsync(context)
            return httpFactory
        }

        val cacheDataSourceFactory = CacheDataSource.Factory()
            .setCache(readyCache)
            .setUpstreamDataSourceFactory(httpFactory)
            .setFlags(CacheDataSource.FLAG_IGNORE_CACHE_ON_ERROR)

        return DataSource.Factory {
            val cacheSource = cacheDataSourceFactory.createDataSource()
            val upstreamSource = httpFactory.createDataSource()

            object : DataSource {
                private var activeSource: DataSource = upstreamSource

                override fun addTransferListener(transferListener: TransferListener) {
                    cacheSource.addTransferListener(transferListener)
                    upstreamSource.addTransferListener(transferListener)
                }

                override fun open(dataSpec: DataSpec): Long {
                    val path = dataSpec.uri.path?.lowercase().orEmpty()
                    val isCacheableVod = path.endsWith(".mp4") ||
                        path.endsWith(".m4v") ||
                        path.endsWith(".webm") ||
                        path.endsWith(".mkv") ||
                        path.endsWith(".mp3") ||
                        path.endsWith(".m4a") ||
                        path.endsWith(".aac") ||
                        path.endsWith(".ogg") ||
                        path.endsWith(".flac") ||
                        path.endsWith(".wav")

                    activeSource = if (isCacheableVod) cacheSource else upstreamSource
                    return activeSource.open(dataSpec)
                }

                override fun read(buffer: ByteArray, offset: Int, length: Int): Int =
                    activeSource.read(buffer, offset, length)

                override fun getUri(): Uri? = activeSource.uri

                override fun getResponseHeaders(): Map<String, List<String>> =
                    activeSource.responseHeaders

                override fun close() {
                    activeSource.close()
                }
            }
        }
    }
}
