import 'dart:convert';

import '../models/channel_playback.dart';
import '../models/channel_ui.dart';
import '../services/remote_config_service.dart';
import 'embed_api_resolver.dart';
import 'playback_http_headers.dart';

/// DRM protection applied to an EaMax stream.
enum EamaxChannelDrm { none, widevine, clearkey }

EamaxChannelDrm eamaxChannelDrmFromString(String? value) {
  final v = (value ?? 'none').trim().toLowerCase().replaceAll(RegExp(r'[\s\-]+'), '_');
  return switch (v) {
    'widevine' => EamaxChannelDrm.widevine,
    'clearkey' || 'clear_key' => EamaxChannelDrm.clearkey,
    _ => EamaxChannelDrm.none,
  };
}

/// Playback descriptor loaded into EaMax Player.
class EamaxPlaybackSource {
  const EamaxPlaybackSource({
    required this.title,
    required this.subtitle,
    required this.isChannel,
    this.channelId,
    this.imageUrl,
    this.url = '',
    this.drm = EamaxChannelDrm.none,
    this.clearKey = '',
    this.licenseUrl = '',
    this.headers = const {},
    this.playerEngine = 'exoplayer',
    this.defaultQuality = '360p',
    this.defaultLanguage = 'sw',
    this.fallbackStreams = const [],
  });

  final String title;
  final String subtitle;
  final bool isChannel;
  final int? channelId;
  final String? imageUrl;
  final String url;
  final EamaxChannelDrm drm;
  final String clearKey;
  final String licenseUrl;
  final Map<String, String> headers;
  final String playerEngine;
  final String defaultQuality;
  final String defaultLanguage;
  final List<PlaybackStream> fallbackStreams;

  EamaxPlaybackSource copyWith({
    String? title,
    String? subtitle,
    bool? isChannel,
    int? channelId,
    String? imageUrl,
    String? url,
    EamaxChannelDrm? drm,
    String? clearKey,
    String? licenseUrl,
    Map<String, String>? headers,
    String? playerEngine,
    String? defaultQuality,
    String? defaultLanguage,
    List<PlaybackStream>? fallbackStreams,
  }) {
    return EamaxPlaybackSource(
      title: title ?? this.title,
      subtitle: subtitle ?? this.subtitle,
      isChannel: isChannel ?? this.isChannel,
      channelId: channelId ?? this.channelId,
      imageUrl: imageUrl ?? this.imageUrl,
      url: url ?? this.url,
      drm: drm ?? this.drm,
      clearKey: clearKey ?? this.clearKey,
      licenseUrl: licenseUrl ?? this.licenseUrl,
      headers: headers ?? this.headers,
      playerEngine: playerEngine ?? this.playerEngine,
      defaultQuality: defaultQuality ?? this.defaultQuality,
      defaultLanguage: defaultLanguage ?? this.defaultLanguage,
      fallbackStreams: fallbackStreams ?? this.fallbackStreams,
    );
  }

  /// Creates an [EamaxPlaybackSource] from raw EaMax API / channel metadata.
  factory EamaxPlaybackSource.fromRaw({
    required String rawUrl,
    String? channelName,
    String? subtitle,
    int? channelId,
    String? imageUrl,
    Map<String, dynamic>? channelData,
    List<PlaybackStream>? fallbackStreams,
    String? playbackEngineOverride,
    String? defaultQuality,
    String? defaultLanguage,
  }) {
    final parsed = parseInlineHeaders(rawUrl);
    final cleanUrl = parsed.url;
    final fromApi = <String, String>{...parsed.inlineHeaders};

    void putIfPresent(String key, Object? rawVal) {
      final v = rawVal?.toString().trim() ?? '';
      if (v.isNotEmpty) fromApi[key] = v;
    }

    if (channelData != null) {
      for (final candidate in [
        channelData['headers'],
        channelData['headersJson'],
        channelData['streamHeaders'],
        channelData['stream_headers'],
        channelData['drmHeaders'],
        channelData['drm_headers'],
      ]) {
        _extractHeaderMap(candidate).forEach((k, v) {
          if (k.isNotEmpty && v.isNotEmpty) fromApi[k] = v;
        });
      }
      putIfPresent('Origin', channelData['streamOrigin'] ?? channelData['stream_origin']);
      putIfPresent('Referer', channelData['streamReferer'] ?? channelData['stream_referer']);
      putIfPresent('User-Agent', channelData['streamUserAgent'] ?? channelData['stream_user_agent']);
    }

    final rawLicense =
        (channelData?['licenseRelayUrl'] ??
                channelData?['license_relay_url'] ??
                channelData?['licenseUrl'] ??
                channelData?['license_url'] ??
                channelData?['drmLicenseUrl'] ??
                channelData?['drm_license_url'] ??
                '')
            .toString()
            .trim();

    var licenseUrl = rawLicense;
    if (rawLicense.startsWith('{')) {
      try {
        final decoded = jsonDecode(rawLicense);
        if (decoded is Map) {
          putIfPresent('Referer', decoded['ref'] ?? decoded['referer']);
          putIfPresent('Origin', decoded['orig'] ?? decoded['origin']);
          putIfPresent('User-Agent', decoded['ua'] ?? decoded['userAgent']);
        }
      } catch (_) {}
      licenseUrl = '';
    }

    final clearKey = _extractClearKey(channelData);
    final rawDrm = (channelData?['drmType'] ?? channelData?['drm_type'] ?? 'NONE').toString();
    var drm = eamaxChannelDrmFromString(rawDrm);
    if (clearKey.isNotEmpty) {
      drm = EamaxChannelDrm.clearkey;
    } else if (drm == EamaxChannelDrm.none && licenseUrl.isNotEmpty) {
      drm = EamaxChannelDrm.widevine;
    }

    // Inject nv-authorizations or bearer token if present and not already set.
    final token = _extractToken(channelData, fromApi);
    final hasNvAuth = fromApi.keys.any((k) => k.toLowerCase() == 'nv-authorizations');
    final hasAuth = fromApi.keys.any((k) => k.toLowerCase() == 'authorization');
    if (token.isNotEmpty && !hasNvAuth && !hasAuth) {
      final rawAuthXml = channelData?['authXmlToken'] ?? channelData?['auth_xml_token'];
      if (rawAuthXml != null && rawAuthXml.toString().trim().isNotEmpty) {
        fromApi['nv-authorizations'] = rawAuthXml.toString().trim();
      } else {
        fromApi['Authorization'] = 'Bearer $token';
      }
    }

    final policy = RemoteConfigService.playerConfig;
    final rawEngine = (playbackEngineOverride ??
            channelData?['effectiveEngine'] ??
            channelData?['effective_engine'] ??
            channelData?['playbackEngine'] ??
            channelData?['playback_engine'] ??
            channelData?['playerEngine'] ??
            policy.preferredEngine)
        .toString()
        .trim()
        .toLowerCase();

    final normalizedEngine = (rawEngine == 'webview' || rawEngine == 'webplayer' || rawEngine == 'shaka')
        ? 'webview'
        : 'exoplayer';

    final lang = _resolveLanguage(
      defaultLanguage ?? channelData?['audioLanguage']?.toString() ?? channelData?['audio_language']?.toString(),
      fallback: policy.defaultLanguage,
    );

    final quality = (defaultQuality != null && defaultQuality.trim().isNotEmpty)
        ? defaultQuality.trim()
        : '360p';

    return EamaxPlaybackSource(
      title: (channelName?.trim().isNotEmpty == true) ? channelName!.trim() : 'EaMax',
      subtitle: (subtitle?.trim().isNotEmpty == true)
          ? subtitle!.trim()
          : (channelData?['category']?.toString().trim() ?? 'Live TV'),
      isChannel: channelId != null && channelId > 0,
      channelId: channelId,
      imageUrl: imageUrl ?? channelData?['thumbnailUrl']?.toString() ?? channelData?['thumbnail_url']?.toString(),
      url: cleanUrl,
      drm: drm,
      clearKey: clearKey,
      licenseUrl: licenseUrl,
      headers: mergePlaybackHeaders(cleanUrl, fromApi.isEmpty ? null : fromApi),
      playerEngine: normalizedEngine,
      defaultQuality: quality,
      defaultLanguage: lang,
      fallbackStreams: fallbackStreams ?? const [],
    );
  }

  /// Creates an [EamaxPlaybackSource] directly from a catalog [ChannelUi].
  factory EamaxPlaybackSource.fromChannelUi(
    ChannelUi ch, {
    Map<String, dynamic>? channelData,
    List<PlaybackStream>? fallbackStreams,
    String? playbackEngineOverride,
  }) {
    final data = channelData ?? ch.apiRow;
    final rawUrl = (data?['streamUrl'] ?? data?['stream_url'] ?? ch.streamUrl ?? '').toString().trim();
    return EamaxPlaybackSource.fromRaw(
      rawUrl: rawUrl,
      channelName: ch.name,
      subtitle: ch.category != null && ch.category!.isNotEmpty
          ? RemoteConfigService.categoryLabel(ch.category!)
          : 'Live TV',
      channelId: ch.id,
      imageUrl: ch.thumbnailUrl,
      channelData: data,
      fallbackStreams: fallbackStreams,
      playbackEngineOverride: playbackEngineOverride,
    );
  }

  /// Builds the next fallback [EamaxPlaybackSource] when [fallbackStreams] is non-empty.
  EamaxPlaybackSource? nextFallback() {
    if (fallbackStreams.isEmpty) return null;
    final next = fallbackStreams.first;
    final rest = fallbackStreams.length > 1 ? fallbackStreams.sublist(1) : const <PlaybackStream>[];
    final ck = (next.drmClearKey ?? '').trim();
    final lic = (next.licenseUrl ?? '').trim();
    var nextDrm = eamaxChannelDrmFromString(next.drmType);
    if (ck.isNotEmpty) {
      nextDrm = EamaxChannelDrm.clearkey;
    } else if (nextDrm == EamaxChannelDrm.none && lic.isNotEmpty) {
      nextDrm = EamaxChannelDrm.widevine;
    }
    return copyWith(
      url: next.url,
      drm: nextDrm,
      clearKey: ck,
      licenseUrl: lic,
      headers: mergePlaybackHeaders(next.url, next.headers.isEmpty ? null : next.headers),
      fallbackStreams: rest,
    );
  }

  static Map<String, String> _extractHeaderMap(Object? raw) {
    if (raw == null) return const {};
    if (raw is Map) {
      final out = <String, String>{};
      raw.forEach((k, v) {
        final key = k.toString().trim();
        final val = v?.toString().trim() ?? '';
        if (key.isNotEmpty && val.isNotEmpty) out[key] = val;
      });
      return out;
    }
    if (raw is String && raw.trim().isNotEmpty) {
      try {
        final decoded = jsonDecode(raw.trim());
        if (decoded is Map) return _extractHeaderMap(decoded);
      } catch (_) {}
    }
    return const {};
  }

  static String _extractClearKey(Map<String, dynamic>? data) {
    if (data == null) return '';
    final raw = data['drmClearKey'] ??
        data['drm_clear_key'] ??
        data['clearKeyHex'] ??
        data['clear_keys'] ??
        data['clearKeys'];
    if (raw == null) return '';
    if (raw is String) return raw.trim();
    try {
      return jsonEncode(raw);
    } catch (_) {
      return raw.toString();
    }
  }

  static String _extractToken(Map<String, dynamic>? data, Map<String, String> headers) {
    if (data == null) return '';
    final nv = headers.entries
        .where((e) => e.key.toLowerCase() == 'nv-authorizations')
        .map((e) => e.value)
        .firstOrNull;
    if (nv != null && nv.trim().isNotEmpty) return nv.trim();
    final raw = data['authXmlToken'] ??
        data['auth_xml_token'] ??
        data['token'] ??
        data['streamToken'] ??
        data['stream_token'] ??
        data['authToken'] ??
        data['auth_token'];
    return raw?.toString().trim() ?? '';
  }

  static String _resolveLanguage(String? raw, {String fallback = 'sw'}) {
    final base = fallback.toLowerCase().startsWith('en') ? 'en' : 'sw';
    final l = (raw ?? '').trim().toLowerCase();
    if (l.isEmpty || l == 'auto' || l == 'default') return base;
    if (l.startsWith('en')) return 'en';
    if (l.startsWith('sw')) return 'sw';
    return base;
  }
}

/// Resolves PHP/embed gateway URLs into direct DASH/HLS streams when possible.
Future<EamaxPlaybackSource> prepareEamaxPlaybackSource(EamaxPlaybackSource source) async {
  if (source.playerEngine == 'webview') return source;
  if (!EmbedApiResolver.isGatewayUrl(source.url)) return source;
  final resolved = await EmbedApiResolver.resolve(source.url);
  if (resolved == null) return source;
  final merged = <String, String>{
    ...source.headers,
    ...resolved.headers,
  };
  final drm = resolved.clearKey.isNotEmpty
      ? EamaxChannelDrm.clearkey
      : (resolved.licenseUrl.isNotEmpty ? EamaxChannelDrm.widevine : source.drm);
  return source.copyWith(
    url: resolved.streamUrl,
    licenseUrl: resolved.licenseUrl.isNotEmpty ? resolved.licenseUrl : source.licenseUrl,
    drm: drm,
    clearKey: resolved.clearKey.isNotEmpty ? resolved.clearKey : source.clearKey,
    headers: mergePlaybackHeaders(resolved.streamUrl, merged),
  );
}
