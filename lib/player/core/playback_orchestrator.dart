import 'dart:async';
import 'dart:io' show HttpClient, HttpHeaders;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import '../../config/api.dart';
import '../../models/channel_playback.dart';
import '../../models/remote_config_bundle.dart';
import '../../services/native_android_player.dart';
import '../../services/player_engine.dart';
import '../../services/remote_config_service.dart';
import '../analytics/playback_analytics.dart';
import 'playback_session.dart';
import '../../screens/fullscreen_video_page.dart';
import '../../player/flutter_playback_mode.dart';
import '../../player/playback_http_headers.dart';
import '../../player/stream_url_utils.dart';

typedef ClearKeyExtractor = String Function(Map<String, dynamic>?);
typedef DrmNormalizer = String Function(Map<String, dynamic>?, String, String);
typedef TokenExtractor = String Function(Map<String, dynamic>?);
typedef HeadersExtractor = Map<String, String> Function(Map<String, dynamic>?);
typedef AudioLanguageExtractor = String Function(Map<String, dynamic>?);

/// Central playback engine — routes to native Kotlin or Flutter fallback
/// using fully admin-driven policy from the server.
class PlaybackOrchestrator {
  PlaybackOrchestrator._();

  static final PlaybackOrchestrator instance = PlaybackOrchestrator._();

  RemotePlayerConfig get _globalPolicy => RemoteConfigService.playerConfig;

  /// Resolves v2 playback bundle; returns null when channel unavailable.
  Future<PlaybackSession?> resolveSession(int channelId) async {
    try {
      final bundle = await channelsApi.getChannelPlayback(channelId);
      if (bundle.streams.isEmpty) return null;
      return PlaybackSession.fromBundle(bundle);
    } catch (_) {
      return null;
    }
  }

  /// Opens playback for a resolved session.
  Future<void> openSession({
    required BuildContext context,
    required PlaybackSession session,
    required ClearKeyExtractor extractClearKey,
    required DrmNormalizer normalizeDrm,
    required TokenExtractor extractToken,
    required HeadersExtractor extractHeaders,
    required AudioLanguageExtractor extractAudioLanguage,
  }) async {
    final parsedUrl = parseInlineHeaders(session.url);
    final url = parsedUrl.url;
    if (url.isEmpty) return;

    unawaited(PlaybackAnalytics.trackChannelOpen(
      channelId: session.channelId,
      channelName: session.channelName,
      engine: session.effectiveEngine ?? _globalPolicy.preferredEngine,
    ));

    final policy = session.policy;

    final channelData = session.channelData;
    final gatewayPage = isGatewayUrl(url) || useWebViewForUrl(url);

    var engine = session.effectiveEngine != null && session.effectiveEngine!.isNotEmpty
        ? PlayerEngine.resolve(
            channelEngine: session.effectiveEngine,
            globalEngine: _globalPolicy.preferredEngine,
          )
        : PlayerEngine.resolveFromChannelData(channelData);

    engine = PlayerEngine.resolveInAppEngine(engine, gatewayPage: gatewayPage);

    final ck = extractClearKey(channelData);
    // Embed/gateway: no app-level DRM — native resolves player.php then attaches Widevine.
    final drm = gatewayPage ? 'NONE' : normalizeDrm(channelData, ck, url);
    final licenseRelay = (channelData['licenseRelayUrl'] ??
            channelData['license_relay_url'] ??
            '')
        .toString()
        .trim();
    final realLicense = gatewayPage
        ? ''
        : '${channelData['licenseUrl'] ?? channelData['license_url'] ?? ''}'.trim();
    // Prefer license relay for Exo and WebView — server injects nv-authorizations
    // and avoids Nagra 400 from leaked Origin/Referer on the license POST.
    final licenseForExo =
        licenseRelay.isNotEmpty ? licenseRelay : realLicense;
    final licenseForWeb =
        licenseRelay.isNotEmpty ? licenseRelay : realLicense;
    final token = extractToken(channelData);
    final playbackHeaders = <String, String>{
      ...extractHeaders(channelData),
      ...session.primaryStream.headers,
      ...parsedUrl.inlineHeaders,
    };
    final audioLanguage = _resolveAudioLanguage(channelData, policy);
    final merged = mergePlaybackHeaders(url, playbackHeaders);
    final hasNvAuth =
        merged.keys.any((k) => k.toLowerCase() == 'nv-authorizations');
    // SokaMax authXmlToken is nv-authorizations, not Authorization Bearer.
    if (token.isNotEmpty &&
        !hasNvAuth &&
        !merged.keys.any((k) => k.toLowerCase() == 'authorization')) {
      merged['Authorization'] = 'Bearer $token';
    }

    // Android: Orizon native player — gateway resolve → ExoPlayer, WebView last.
    if (NativeAndroidPlayer.supported) {
      // Warm the server's resolve + MPD cache while the native activity starts.
      _prewarmManifest(url);
      // Platform-channel calls run in order, so the policy reaches Kotlin before `open`
      // without making the tap wait for a round trip.
      unawaited(_syncNativePolicy(policy));
      await NativeAndroidPlayer.open(
        url: url,
        channelId: session.channelId,
        channelName: session.channelName,
        licenseUrl: licenseForExo,
        token: hasNvAuth
            ? (merged.entries
                    .firstWhere(
                      (e) => e.key.toLowerCase() == 'nv-authorizations',
                    )
                    .value)
            : token,
        drmType: drm,
        clearKeyHex: gatewayPage ? '' : ck,
        headers: merged.isEmpty ? null : merged,
        fallbackStreams: session.fallbackStreams.isEmpty
            ? null
            : session.fallbackStreams,
        playbackEngine: engine,
        audioLanguage: audioLanguage,
        playerPolicy: policy,
      );
      return;
    }

    unawaited(_syncNativePolicy(policy));

    final flutterMode = PlayerEngine.flutterModeFor(engine) ??
        (kIsWeb ? FlutterPlaybackMode.webEmbedded : FlutterPlaybackMode.mediaKit);
    final effectiveFlutterMode = gatewayPage &&
            flutterMode != FlutterPlaybackMode.webEmbedded &&
            flutterMode != FlutterPlaybackMode.shaka
        ? FlutterPlaybackMode.webEmbedded
        : flutterMode;

    if (!context.mounted) return;
    await Navigator.of(context).push<void>(
      MaterialPageRoute<void>(
        builder: (_) => FullscreenVideoPage(
          videoUrl: url,
          channelName: session.channelName,
          channelId: session.channelId,
          httpHeaders: merged.isEmpty ? null : merged,
          drmType: drm,
          licenseUrl: licenseForWeb,
          clearKeyRaw: gatewayPage ? '' : ck,
          playbackToken: token,
          playbackMode: effectiveFlutterMode,
          audioLanguage: audioLanguage,
          defaultQuality: policy.defaultQuality,
        ),
      ),
    );
  }

  static String _resolveAudioLanguage(
    Map<String, dynamic>? channelData,
    RemotePlayerConfig policy,
  ) {
    final fallback = policy.defaultLanguage == 'en' ? 'en' : 'sw';
    if (channelData == null) return fallback;
    final raw = channelData['audioLanguage'] ?? channelData['audio_language'];
    final lang = raw?.toString().trim().toLowerCase() ?? '';
    if (lang.isEmpty || lang == 'auto' || lang == 'default') return fallback;
    if (lang == 'sw' || lang == 'en') return lang;
    if (lang.startsWith('en')) return 'en';
    return fallback;
  }

  /// Legacy-compatible open from raw URL + channel data.
  Future<void> open({
    required BuildContext context,
    required String url,
    String? channelName,
    int? channelId,
    Map<String, dynamic>? channelData,
    List<PlaybackStream>? fallbackStreams,
    String? playbackEngineOverride,
    RemotePlayerConfig? policyOverride,
    required ClearKeyExtractor extractClearKey,
    required DrmNormalizer normalizeDrm,
    required TokenExtractor extractToken,
    required HeadersExtractor extractHeaders,
    required AudioLanguageExtractor extractAudioLanguage,
  }) async {
    final parsedUrl = parseInlineHeaders(url);
    if (parsedUrl.url.isEmpty) return;

    final policy = policyOverride ?? _globalPolicy;
    unawaited(_syncNativePolicy(policy));

    if (channelId != null) {
      unawaited(PlaybackAnalytics.trackChannelOpen(
        channelId: channelId,
        channelName: channelName ?? '',
        engine: playbackEngineOverride ?? policy.preferredEngine,
      ));
    }

    final primary = PlaybackStream(
      priority: 0,
      url: parsedUrl.url,
      drmType: (channelData?['drmType'] ?? channelData?['drm_type'] ?? 'NONE')
          .toString()
          .toUpperCase(),
      drmClearKey: channelData?['drmClearKey']?.toString() ??
          channelData?['drm_clear_key']?.toString(),
      licenseUrl: channelData?['licenseUrl']?.toString() ??
          channelData?['license_url']?.toString(),
      headers: {...extractHeaders(channelData), ...parsedUrl.inlineHeaders},
    );

    final session = PlaybackSession(
      channelId: channelId ?? 0,
      channelName: channelName ?? '',
      primaryStream: primary,
      fallbackStreams: fallbackStreams ?? const [],
      channelData: channelData ?? const {},
      policy: policy,
      playbackEngineOverride: playbackEngineOverride,
    );

    if (!context.mounted) return;
    await openSession(
      context: context,
      session: session,
      extractClearKey: extractClearKey,
      normalizeDrm: normalizeDrm,
      extractToken: extractToken,
      extractHeaders: extractHeaders,
      extractAudioLanguage: extractAudioLanguage,
    );
  }

  /// Fire-and-forget GET of a server-proxied manifest (`/api/channels/:id/play.mpd|m3u8`).
  /// The backend caches the resolved link and rewritten MPD for a few seconds and shares
  /// in-flight work, so the player's own request starts from a warm server.
  static void _prewarmManifest(String url) {
    final lower = url.toLowerCase();
    if (!(lower.contains('/api/channels/') && lower.contains('/play.'))) return;
    final uri = Uri.tryParse(url);
    if (uri == null) return;
    unawaited(() async {
      final client = HttpClient()..connectionTimeout = const Duration(seconds: 5);
      try {
        final req = await client.getUrl(uri);
        req.headers.set(HttpHeaders.userAgentHeader, 'ExoPlayer');
        final resp = await req.close().timeout(const Duration(seconds: 12));
        await resp.drain<void>();
      } catch (_) {
        // Best effort only.
      } finally {
        client.close(force: true);
      }
    }());
  }

  Future<void> _syncNativePolicy(RemotePlayerConfig policy) async {
    if (!NativeAndroidPlayer.supported) return;
    try {
      await NativeAndroidPlayer.syncPlayerConfig(
        preferredEngine: policy.preferredEngine,
        bufferMinMs: policy.bufferMinMs,
        bufferMaxMs: policy.bufferMaxMs,
        initialBufferMs: policy.initialBufferMs,
        retryMax: policy.retryMax,
        retryDelayMs: policy.retryDelayMs,
        reconnectEnabled: policy.reconnectEnabled,
        autoPlay: policy.autoPlay,
        defaultQuality: policy.defaultQuality,
        failoverToWebview: policy.failoverToWebview,
        hardwareAcceleration: policy.hardwareAcceleration,
        softwareDecodeFallback: policy.softwareDecodeFallback,
        backgroundPlayback: policy.backgroundPlayback,
        resumePlayback: policy.resumePlayback,
        networkTimeoutMs: policy.networkTimeoutMs,
        reconnectionPolicy: policy.reconnectionPolicy,
      );
    } catch (e) {
      debugPrint('[PlaybackOrchestrator] native policy sync: $e');
    }
  }
}
