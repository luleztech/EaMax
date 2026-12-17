import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';

import '../../player/eamax_playback_source.dart';
import '../../player/playback_http_headers.dart';

typedef EamaxStreamStateCallback = void Function({
  bool? playing,
  bool? buffering,
  double? position,
  double? duration,
});

/// Unified controller bridging EaMax Player UI to native ExoPlayer and WebView playback.
class EamaxPlayerController {
  static const _native = MethodChannel('eamax/player');

  InAppWebViewController? _web;
  bool useNative = false;

  static Future<void> prewarmNative() async {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) return;
    try {
      await _native.invokeMethod<void>('prewarm');
    } catch (_) {}
  }

  static Future<void> preconnectNative(String url) async {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) return;
    final trimmed = url.trim();
    if (trimmed.isEmpty) return;
    try {
      await _native.invokeMethod<void>('preconnect', {'url': trimmed});
    } catch (_) {}
  }

  static Future<void> preconnectManyNative(List<String> urls) async {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) return;
    final clean = urls.map((u) => u.trim()).where((u) => u.isNotEmpty).toList();
    if (clean.isEmpty) return;
    try {
      await _native.invokeMethod<void>('preconnect', {'urls': clean});
    } catch (_) {}
  }

  Future<int?> openNative({
    required String url,
    required Map<String, String> headers,
    required String drm,
    required String clearKey,
    required String licenseUrl,
    String quality = '360p',
    String language = 'sw',
  }) async {
    return _native.invokeMethod<int>('open', {
      'url': url,
      'headers': headers,
      'drm': drm,
      'clearKey': clearKey,
      'licenseUrl': licenseUrl,
      'quality': quality,
      'language': language,
    });
  }

  Future<void> disposeNative(int textureId) async {
    try {
      await _native.invokeMethod<void>('dispose', {'textureId': textureId});
    } catch (_) {}
  }

  Future<void> play() {
    if (useNative) return _nativeCall('play');
    return _run('window.eamaxPlayer&&window.eamaxPlayer.play&&window.eamaxPlayer.play()');
  }

  Future<void> pause() {
    if (useNative) return _nativeCall('pause');
    return _run('window.eamaxPlayer&&window.eamaxPlayer.pause&&window.eamaxPlayer.pause()');
  }

  Future<void> seek(double seconds) {
    final safe = seconds.isFinite ? seconds : 0;
    if (useNative) return _nativeCall('seek', {'seconds': safe});
    return _run('window.eamaxPlayer&&window.eamaxPlayer.seek&&window.eamaxPlayer.seek($safe)');
  }

  Future<void> setQuality(String quality) {
    if (useNative) return _nativeCall('setQuality', {'quality': quality});
    return _run(
      'window.eamaxPlayer&&window.eamaxPlayer.setQuality&&window.eamaxPlayer.setQuality(${jsonEncode(quality)})',
    );
  }

  Future<void> setFit(String mode) {
    final fit = mode == 'tanua' ? 'tanua' : 'kamili';
    if (useNative) return _nativeCall('setFit', {'mode': fit});
    return _run('window.eamaxSetFit&&window.eamaxSetFit(${jsonEncode(fit)})');
  }

  Future<void> setZoom(double scale, String fit) {
    if (useNative) return _nativeCall('setZoom', {'scale': scale, 'fit': fit});
    return _run('window.eamaxSetZoom&&window.eamaxSetZoom($scale, ${jsonEncode(fit)})');
  }

  Future<void> toggleFullscreen(bool enter) {
    if (useNative) return _nativeCall('toggleFullscreen', {'enter': enter});
    return _run('window.eamaxToggleFullscreen&&window.eamaxToggleFullscreen($enter)');
  }

  Future<void> setMuted(bool muted) {
    if (useNative) return _nativeCall('setMuted', {'muted': muted});
    return _run('window.eamaxPlayer&&window.eamaxPlayer.setMuted&&window.eamaxPlayer.setMuted($muted)');
  }

  Future<void> setPlaybackRate(double rate) {
    if (useNative) return _nativeCall('setSpeed', {'rate': rate});
    return _run(
      'window.eamaxPlayer&&window.eamaxPlayer.setPlaybackRate&&window.eamaxPlayer.setPlaybackRate($rate)',
    );
  }

  Future<void> setLanguage(String language) {
    if (useNative) return _nativeCall('setLanguage', {'language': language});
    return _run(
      'window.eamaxPlayer&&window.eamaxPlayer.setLanguage&&window.eamaxPlayer.setLanguage(${jsonEncode(language)})',
    );
  }

  Future<void> _nativeCall(String method, [Map<String, Object?>? args]) async {
    try {
      await _native.invokeMethod<void>(method, args);
    } catch (_) {}
  }

  Future<void> _run(String source) async {
    try {
      await _web?.evaluateJavascript(source: source);
    } catch (_) {}
  }
}

/// WebView player for EaMax Player.
/// - Direct media (`.m3u8` / `.mpd` / `.mp4` …) → Shaka Player with real origin.
/// - YouTube URLs → clean fullscreen embed iframe.
/// - HTML / PHP embed pages → loaded directly with proper headers.
class EamaxWebPlayer extends StatefulWidget {
  final EamaxPlaybackSource source;
  final EamaxPlayerController controller;
  final EamaxStreamStateCallback onState;
  final ValueChanged<List<String>> onQualities;
  final ValueChanged<List<String>> onLanguages;
  final ValueChanged<String> onQualityChanged;
  final ValueChanged<String> onLanguageChanged;
  final ValueChanged<String> onError;
  final ValueChanged<bool> onHumanCheck;
  final bool controlsVisible;
  final VoidCallback? onToggleControls;

  const EamaxWebPlayer({
    super.key,
    required this.source,
    required this.controller,
    required this.onState,
    required this.onQualities,
    required this.onLanguages,
    required this.onQualityChanged,
    required this.onLanguageChanged,
    required this.onError,
    required this.onHumanCheck,
    this.controlsVisible = true,
    this.onToggleControls,
  });

  @override
  State<EamaxWebPlayer> createState() => _EamaxWebPlayerState();
}

String? _extractYouTubeVideoId(String raw) {
  final trimmed = raw.trim();
  if (trimmed.isEmpty) return null;
  final uri = Uri.tryParse(trimmed);
  if (uri == null) return null;
  final host = uri.host.toLowerCase();
  if (!host.contains('youtube.com') && !host.contains('youtu.be')) return null;
  String? videoId;
  if (uri.pathSegments.contains('live')) {
    final idx = uri.pathSegments.indexOf('live');
    if (idx + 1 < uri.pathSegments.length) videoId = uri.pathSegments[idx + 1];
  } else if (uri.queryParameters.containsKey('v')) {
    videoId = uri.queryParameters['v'];
  } else if (uri.pathSegments.contains('embed')) {
    final idx = uri.pathSegments.indexOf('embed');
    if (idx + 1 < uri.pathSegments.length) videoId = uri.pathSegments[idx + 1];
  } else if (uri.pathSegments.contains('shorts')) {
    final idx = uri.pathSegments.indexOf('shorts');
    if (idx + 1 < uri.pathSegments.length) videoId = uri.pathSegments[idx + 1];
  } else if (host.contains('youtu.be') && uri.pathSegments.isNotEmpty) {
    videoId = uri.pathSegments.first;
  }
  if (videoId != null && videoId.isNotEmpty) {
    return videoId.split('?').first.split('&').first;
  }
  return null;
}

String _youtubeEmbedHtml(String videoId) {
  return '''<!DOCTYPE html>
<html>
<head>
  <meta charset="utf-8">
  <meta name="viewport" content="width=device-width, initial-scale=1.0, maximum-scale=1.0, user-scalable=no">
  <style>
    * { margin:0; padding:0; box-sizing:border-box; }
    html, body { width:100%; height:100%; background:#000; overflow:hidden; }
    iframe { width:100%; height:100%; border:none; display:block; }
  </style>
</head>
<body>
  <iframe
    id="ytplayer"
    type="text/html"
    width="100%"
    height="100%"
    src="https://www.youtube.com/embed/$videoId?autoplay=1&playsinline=1&controls=1&rel=0&modestbranding=1&enablejsapi=1"
    frameborder="0"
    allow="accelerometer; autoplay; clipboard-write; encrypted-media; gyroscope; picture-in-picture; web-share"
    allowfullscreen>
  </iframe>
</body>
</html>''';
}

String _resolveUniversalEmbedUrl(String raw) {
  final trimmed = raw.trim();
  if (trimmed.isEmpty) return trimmed;
  final ytId = _extractYouTubeVideoId(trimmed);
  if (ytId != null && ytId.isNotEmpty) {
    return 'https://www.youtube.com/embed/$ytId?autoplay=1&playsinline=1&controls=1&rel=0';
  }
  return trimmed;
}

bool _isPublicEmbedService(String targetUrl) {
  final lower = targetUrl.toLowerCase();
  return lower.contains('youtube.com') ||
      lower.contains('youtu.be') ||
      lower.contains('vimeo.com') ||
      lower.contains('dailymotion.com');
}

class _EamaxWebPlayerState extends State<EamaxWebPlayer> {
  bool get _isMediaStream =>
      widget.source.playerEngine != 'webview' && _looksLikeMediaUrl(widget.source.url);

  Widget? _cachedView;
  String? _cachedUrl;

  late EamaxStreamStateCallback _onState = widget.onState;
  late ValueChanged<List<String>> _onQualities = widget.onQualities;
  late ValueChanged<List<String>> _onLanguages = widget.onLanguages;
  late ValueChanged<String> _onQualityChanged = widget.onQualityChanged;
  late ValueChanged<String> _onLanguageChanged = widget.onLanguageChanged;
  late ValueChanged<String> _onError = widget.onError;
  late ValueChanged<bool> _onHumanCheck = widget.onHumanCheck;

  @override
  void initState() {
    super.initState();
    widget.controller.useNative = false;
  }

  @override
  void didUpdateWidget(covariant EamaxWebPlayer oldWidget) {
    super.didUpdateWidget(oldWidget);
    _onState = widget.onState;
    _onQualities = widget.onQualities;
    _onLanguages = widget.onLanguages;
    _onQualityChanged = widget.onQualityChanged;
    _onLanguageChanged = widget.onLanguageChanged;
    _onError = widget.onError;
    _onHumanCheck = widget.onHumanCheck;
    if (oldWidget.source.url.trim() != widget.source.url.trim() ||
        oldWidget.source.clearKey != widget.source.clearKey) {
      _cachedView = null;
      _cachedUrl = null;
    }
  }

  @override
  Widget build(BuildContext context) {
    final url = widget.source.url.trim();
    if (url.isEmpty) {
      return const _EamaxPlayerMessage(
        icon: Icons.link_off_rounded,
        message: 'Kituo hiki hakina URL ya video.',
      );
    }

    if (!kIsWeb && defaultTargetPlatform == TargetPlatform.linux) {
      return const _EamaxPlayerMessage(
        icon: Icons.desktop_windows_rounded,
        message: 'EaMax Player inafanya kazi kwenye Android, iOS na Chrome.',
      );
    }

    if (_cachedView != null && _cachedUrl == url) {
      return _cachedView!;
    }
    _cachedUrl = url;
    _cachedView = RepaintBoundary(child: _buildWebView(url));
    return _cachedView!;
  }

  Widget _buildWebView(String url) {
    final resolvedUrl = _resolveUniversalEmbedUrl(url);
    final headers = widget.source.headers.isNotEmpty
        ? widget.source.headers
        : mergePlaybackHeaders(resolvedUrl);
    final userAgent = _headerValue(headers, 'User-Agent') ?? playbackChromeUserAgent;

    final settings = InAppWebViewSettings(
      javaScriptEnabled: true,
      mediaPlaybackRequiresUserGesture: false,
      allowsInlineMediaPlayback: true,
      transparentBackground: false,
      disableContextMenu: true,
      supportZoom: false,
      useHybridComposition: true,
      allowsBackForwardNavigationGestures: false,
      iframeAllow:
          'accelerometer; autoplay; clipboard-write; encrypted-media; gyroscope; picture-in-picture; fullscreen',
      iframeAllowFullscreen: true,
      allowsLinkPreview: false,
      isInspectable: kDebugMode,
      mixedContentMode: MixedContentMode.MIXED_CONTENT_ALWAYS_ALLOW,
      allowContentAccess: true,
      allowFileAccess: true,
      domStorageEnabled: true,
      databaseEnabled: true,
      thirdPartyCookiesEnabled: true,
      hardwareAcceleration: true,
      preferredContentMode: UserPreferredContentMode.MOBILE,
      cacheEnabled: true,
      userAgent: userAgent,
      useShouldInterceptRequest: false,
    );

    final ytVideoId = _extractYouTubeVideoId(url);
    final isYouTube = ytVideoId != null;

    final webView = InAppWebView(
      key: ValueKey('${_isMediaStream ? 'media' : isYouTube ? 'youtube' : 'embed'}|$url'),
      initialUrlRequest: (kIsWeb || (!_isMediaStream && !isYouTube))
          ? URLRequest(
              url: WebUri(resolvedUrl),
              headers: kIsWeb ? null : _webViewLoadHeaders(headers, resolvedUrl),
            )
          : null,
      initialData: (!kIsWeb && isYouTube)
          ? InAppWebViewInitialData(
              data: _youtubeEmbedHtml(ytVideoId),
              baseUrl: WebUri('https://www.youtube.com'),
              historyUrl: WebUri('https://www.youtube.com'),
              mimeType: 'text/html',
              encoding: 'utf-8',
            )
          : (!kIsWeb && _isMediaStream)
              ? InAppWebViewInitialData(
                  data: _shakaHtml(widget.source, headers),
                  baseUrl: WebUri(_documentBase(url, headers)),
                  historyUrl: WebUri(_documentBase(url, headers)),
                  mimeType: 'text/html',
                  encoding: 'utf-8',
                )
              : null,
      initialSettings: settings,
      onWebViewCreated: (controller) {
        widget.controller._web = controller;
        _bindHandlers(controller);
      },
      onEnterFullscreen: (_) async {
        await SystemChrome.setPreferredOrientations(const [
          DeviceOrientation.landscapeLeft,
          DeviceOrientation.landscapeRight,
        ]);
        await SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
      },
      onExitFullscreen: (_) async {
        await SystemChrome.setPreferredOrientations(const [
          DeviceOrientation.landscapeLeft,
          DeviceOrientation.landscapeRight,
        ]);
        await SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
      },
      onLoadStart: (_, _) {
        _onState(playing: false, buffering: true);
      },
      onLoadStop: (controller, _) async {
        _onState(playing: true, buffering: false);
        _onHumanCheck(false);
      },
      onReceivedError: (_, request, error) {
        final isMain = request.isForMainFrame ?? true;
        if (isMain && !_isMediaStream) {
          _onError(error.description);
        }
      },
      onReceivedHttpError: (_, request, response) {
        final isMain = request.isForMainFrame ?? true;
        if (!isMain) return;
        final code = response.statusCode ?? 0;
        if (code == 403) {
          _onError(
            'Seva ya stream imezuia ufikiaji (403). '
            'Weka URL halisi ya .m3u8/.mpd kwenye EaAdmin.',
          );
          return;
        }
        if (_isMediaStream && code >= 400) {
          _onError('HTTP $code — stream haipatikani.');
        }
      },
      onConsoleMessage: (_, msg) {
        if (kDebugMode && msg.messageLevel == ConsoleMessageLevel.ERROR) {
          final text = msg.message;
          if (text.contains('grecaptcha') || text.contains('requestStorageAccess')) return;
          debugPrint('EamaxWebPlayer: $text');
        }
      },
    );

    return ColoredBox(
      color: Colors.black,
      child: kIsWeb
          ? IgnorePointer(
              ignoring: widget.controlsVisible,
              child: webView,
            )
          : webView,
    );
  }

  void _bindHandlers(InAppWebViewController controller) {
    controller.addJavaScriptHandler(
      handlerName: 'playerState',
      callback: (args) {
        if (args.isEmpty || args.first is! Map) return null;
        final data = Map<String, dynamic>.from(args.first as Map);
        final isPlaying = data['playing'] as bool? ?? false;
        final isBuffering = isPlaying ? false : (data['buffering'] as bool? ?? false);
        _onState(
          playing: isPlaying,
          buffering: isBuffering,
          position: (data['position'] as num?)?.toDouble(),
          duration: (data['duration'] as num?)?.toDouble(),
        );
        return null;
      },
    );
    controller.addJavaScriptHandler(
      handlerName: 'playerTracks',
      callback: (args) {
        if (args.isEmpty || args.first is! Map) return null;
        final data = Map<String, dynamic>.from(args.first as Map);
        final qualities = (data['qualities'] as List<dynamic>? ?? const [])
            .map((e) => e.toString())
            .toList();
        final languages = (data['languages'] as List<dynamic>? ?? const [])
            .map((e) => e.toString())
            .toList();
        _onQualities(qualities);
        _onLanguages(languages);
        final quality = data['activeQuality'] as String?;
        final language = data['activeLanguage'] as String?;
        if (quality != null) _onQualityChanged(quality);
        if (language != null && language.isNotEmpty) {
          _onLanguageChanged(language);
        }
        return null;
      },
    );
    controller.addJavaScriptHandler(
      handlerName: 'playerError',
      callback: (args) {
        _onError(args.isEmpty ? 'Video haikuweza kuchezwa.' : args.first.toString());
        return null;
      },
    );
    controller.addJavaScriptHandler(
      handlerName: 'toggleControls',
      callback: (_) {
        widget.onToggleControls?.call();
        return null;
      },
    );
  }

  String _shakaHtml(EamaxPlaybackSource source, Map<String, String> headers) {
    final sourceJson = jsonEncode(source.url.trim());
    final headersJson = jsonEncode(headers);
    final clearKeys = <String, String>{};

    void addKey(String rawKid, String rawK) {
      final kid = rawKid.trim().replaceAll('-', '').toLowerCase();
      final key = rawK.trim().replaceAll('-', '').toLowerCase();
      if (kid.isNotEmpty && key.isNotEmpty) clearKeys[kid] = key;
    }

    final rawKeys = source.clearKey.trim();
    if (rawKeys.isNotEmpty) {
      if (rawKeys.startsWith('{') || rawKeys.startsWith('[')) {
        try {
          final decoded = jsonDecode(rawKeys);
          if (decoded is Map && decoded['keys'] is List) {
            for (final item in decoded['keys'] as List) {
              if (item is Map) {
                addKey(item['kid']?.toString() ?? '', item['k']?.toString() ?? '');
              }
            }
          } else if (decoded is Map) {
            decoded.forEach((k, v) => addKey(k.toString(), v.toString()));
          }
        } catch (_) {}
      }
      if (clearKeys.isEmpty) {
        for (final pair in rawKeys.split(RegExp(r'[;,|]'))) {
          final parts = pair.trim().split(':');
          if (parts.length == 2) addKey(parts[0], parts[1]);
        }
      }
    }

    final clearKeysJson = jsonEncode(clearKeys);
    final widevineServersJson = jsonEncode(
      source.drm == EamaxChannelDrm.widevine && source.licenseUrl.trim().isNotEmpty
          ? {'com.widevine.alpha': source.licenseUrl.trim()}
          : <String, String>{},
    );

    return '''
<!doctype html>
<html>
<head>
  <meta charset="utf-8">
  <meta name="referrer" content="no-referrer">
  <meta name="viewport" content="width=device-width,initial-scale=1,maximum-scale=1,user-scalable=no">
  <link rel="preconnect" href="https://cdn.jsdelivr.net" crossorigin>
  <link rel="preconnect" href="https://cdnjs.cloudflare.com" crossorigin>
  <style>
    html,body{margin:0;width:100%;height:100%;overflow:hidden;background:#000}
    video{position:fixed;inset:0;width:100vw;height:100vh;object-fit:contain;object-position:center;background:#000;pointer-events:none}
  </style>
  <script src="https://cdnjs.cloudflare.com/ajax/libs/mux.js/6.0.1/mux.min.js"></script>
  <script src="https://cdn.jsdelivr.net/npm/shaka-player@4.16.12/dist/shaka-player.compiled.js"></script>
</head>
<body>
  <video id="video" autoplay playsinline webkit-playsinline muted poster=""></video>
  <script>
    const video = document.getElementById('video');
    let player = null;
    let lastStateAt = 0;
    let started = false;
    let preferredLang = ${jsonEncode(source.defaultLanguage)};
    let preferredQuality = ${jsonEncode(source.defaultQuality)};
    let isBuffering = true;
    const requestHeaders = $headersJson;

    function call(name, payload) {
      try {
        if (window.flutter_inappwebview) {
          window.flutter_inappwebview.callHandler(name, payload);
        }
      } catch (_) {}
    }
    window.eamaxSetFit = function (mode) {
      video.style.objectFit = mode === 'tanua' ? 'cover' : 'contain';
    };
    window.eamaxSetZoom = function (scale, fit) {
      video.style.objectFit = fit || 'contain';
      video.style.transform = scale > 1 ? 'scale(' + scale + ')' : 'none';
    };
    window.eamaxToggleFullscreen = function () {};

    function errorText(error) {
      if (!error) return 'Video haikuweza kuchezwa.';
      if (error.detail) error = error.detail;
      return error.message || ('EaMax Player error ' + (error.code || 'unknown'));
    }
    function emitState(force) {
      const now = Date.now();
      if (!force && now - lastStateAt < 800) return;
      lastStateAt = now;
      call('playerState', {
        playing: !video.paused && !video.ended,
        buffering: isBuffering,
        position: Number.isFinite(video.currentTime) ? video.currentTime : 0,
        duration: Number.isFinite(video.duration) ? video.duration : 0
      });
    }
    function languageCode(value) {
      return (value || 'und').toLowerCase().split('-')[0];
    }
    function trackHeight(track) {
      if (track && track.height) return track.height;
      const bw = track && track.bandwidth ? track.bandwidth : 0;
      if (bw <= 0) return 0;
      if (bw < 900000) return 360;
      if (bw < 1800000) return 480;
      if (bw < 3500000) return 720;
      return 1080;
    }
    function pickClosestTrack(tracks, targetHeight) {
      if (!tracks.length) return null;
      const exact = tracks.find(t => trackHeight(t) === targetHeight);
      if (exact) return exact;
      return tracks.slice().sort((a, b) =>
        Math.abs(trackHeight(a) - targetHeight) - Math.abs(trackHeight(b) - targetHeight)
      )[0];
    }
    function tracksForLang(lang) {
      const all = player.getVariantTracks();
      const code = languageCode(lang);
      const matched = all.filter(t => languageCode(t.language) === code);
      return matched.length ? matched : all;
    }
    function emitTracks() {
      if (!player) return;
      const tracks = player.getVariantTracks();
      const heights = [...new Set(tracks.map(t => trackHeight(t)).filter(Boolean))].sort((a,b) => a-b);
      const base = [360, 480, 720, 1080];
      const merged = [...new Set([...base, ...heights])].sort((a,b) => a-b);
      const qualities = [...merged.map(h => h + 'p'), 'Auto'];
      const active = tracks.find(t => t.active);
      const abr = player.getConfiguration().abr.enabled;
      const activeHeight = active ? trackHeight(active) + 'p' : preferredQuality;
      call('playerTracks', {
        qualities,
        languages: ['sw', 'en'],
        activeQuality: abr ? 'Auto' : activeHeight,
        activeLanguage: preferredLang
      });
    }
    async function unmutePlay() {
      try {
        video.muted = false;
        await video.play();
      } catch (_) {
        try { await video.play(); } catch (__) {}
      }
    }
    function applyQuality(value) {
      if (!player) return false;
      preferredQuality = value || 'Auto';
      if (preferredQuality === 'Auto') {
        player.configure({
          abr: {
            enabled: true,
            switchInterval: 24,
            bandwidthUpgradeTarget: 0.95,
            bandwidthDowngradeTarget: 0.75,
            restrictions: { maxHeight: 720, maxBandwidth: 3500000 }
          }
        });
        return true;
      }
      const target = parseInt(preferredQuality, 10) || 360;
      player.configure({
        abr: { enabled: false, restrictions: { maxHeight: target, maxBandwidth: target <= 360 ? 900000 : (target <= 480 ? 1600000 : 8000000) } }
      });
      const pool = tracksForLang(preferredLang);
      const chosen = pickClosestTrack(pool, target);
      if (!chosen) return false;
      const active = (player.getVariantTracks() || []).find(track => track.active);
      if (active && Math.abs(trackHeight(active) - trackHeight(chosen)) <= 40) {
        preferredQuality = trackHeight(active) + 'p';
        return true;
      }
      try {
        player.selectVariantTrack(chosen, false);
      } catch (_) {
        return false;
      }
      preferredQuality = trackHeight(chosen) + 'p';
      return true;
    }
    function applyLanguage(value) {
      if (!player) return;
      preferredLang = (value === 'en') ? 'en' : 'sw';
      try { player.selectAudioLanguage(preferredLang); } catch (_) {}
    }

    window.eamaxPlayer = {
      play: () => unmutePlay(),
      pause: () => video.pause(),
      seek: value => {
        if (Number.isFinite(value) && Number.isFinite(video.duration)) video.currentTime = value;
      },
      setMuted: muted => { video.muted = !!muted; },
      setPlaybackRate: rate => { if (Number.isFinite(rate) && rate > 0) video.playbackRate = rate; },
      setQuality: value => {
        applyQuality(value);
        setTimeout(emitTracks, 150);
      },
      setLanguage: value => {
        applyLanguage(value);
        setTimeout(emitTracks, 180);
      }
    };

    video.addEventListener('waiting', () => { isBuffering = true; emitState(true); });
    video.addEventListener('playing', () => { isBuffering = false; emitState(true); });
    video.addEventListener('canplay', () => { isBuffering = false; emitState(true); });
    ['play','pause','seeking','seeked','timeupdate','durationchange','ended']
      .forEach(name => video.addEventListener(name, () => emitState(name !== 'timeupdate')));

    function isAdaptiveUrl(url) {
      var u = String(url || '').toLowerCase().split('?')[0].split('#')[0];
      return u.endsWith('.m3u8') || u.endsWith('.m3u') || u.endsWith('.mpd') || u.indexOf('m3u8') !== -1;
    }

    async function loadNative() {
      video.removeAttribute('src');
      video.src = $sourceJson;
      video.load();
      await unmutePlay();
      emitState(true);
      started = true;
      call('playerTracks', {
        qualities: ['360p','480p','720p','1080p','Auto'],
        languages: ['sw','en'],
        activeQuality: 'Auto',
        activeLanguage: preferredLang
      });
    }

    async function init() {
      if (started) return;
      try {
        if (typeof shaka === 'undefined') throw new Error('EaMax Player engine haikupakiwa');
        shaka.polyfill.installAll();
        if (!shaka.Player.isBrowserSupported()) throw new Error('Kifaa hiki hakitumii EaMax Web Player.');
        player = new shaka.Player();
        await player.attach(video);
        player.getNetworkingEngine().registerRequestFilter(function(type, request) {
          Object.keys(requestHeaders || {}).forEach(function(key) {
            var value = requestHeaders[key];
            if (value == null || value === '') return;
            try { request.headers[key] = String(value); } catch (e) {}
          });
          if (type === shaka.net.NetworkingEngine.RequestType.MANIFEST && !request.headers['Accept']) {
            request.headers['Accept'] = 'application/dash+xml,application/vnd.apple.mpegurl,*/*';
          }
        });
        player.addEventListener('error', event => {
          var detail = event && event.detail ? event.detail : event;
          var fatal = !detail || detail.severity === 2;
          if (!started && !isAdaptiveUrl($sourceJson)) {
            loadNative().catch(() => call('playerError', errorText(event)));
            return;
          }
          if (fatal) call('playerError', errorText(event));
        });
        player.addEventListener('trackschanged', emitTracks);
        player.addEventListener('variantchanged', emitTracks);
        player.addEventListener('adaptation', emitTracks);
        player.addEventListener('buffering', event => {
          isBuffering = !!event.buffering;
          call('playerState', {
            playing: !video.paused,
            buffering: isBuffering,
            position: video.currentTime || 0,
            duration: Number.isFinite(video.duration) ? video.duration : 0
          });
        });
        player.configure({
          abr: {
            enabled: false,
            restrictions: { maxHeight: 360, maxBandwidth: 900000 }
          },
          preferredAudioLanguage: preferredLang,
          preferredTextLanguage: preferredLang,
          streaming: {
            bufferingGoal: 25,
            rebufferingGoal: 2.5,
            bufferBehind: 15,
            stallEnabled: true,
            stallThreshold: 0.5,
            smallGapLimit: 0.8,
            jumpLargeGaps: true,
            gapDetectionThreshold: 0.5,
            ignoreTextStreamFailures: true,
            retryParameters: { maxAttempts: 8, baseDelay: 250, backoffFactor: 1.3, timeout: 12000 }
          },
          manifest: {
            retryParameters: { maxAttempts: 8, baseDelay: 300, backoffFactor: 1.4, timeout: 12000 }
          },
          drm: {
            clearKeys: $clearKeysJson,
            servers: $widevineServersJson
          }
        });
        await player.load($sourceJson);
        started = true;
        isBuffering = false;
        applyQuality(preferredQuality);
        emitTracks();
        emitState(true);
        await unmutePlay();
      } catch (error) {
        if (isAdaptiveUrl($sourceJson)) {
          call('playerError', errorText(error));
          return;
        }
        try {
          if (player) { try { await player.destroy(); } catch (_) {} player = null; }
          await loadNative();
        } catch (_) {
          call('playerError', errorText(error));
        }
      }
    }
    document.addEventListener('flutterInAppWebViewPlatformReady', init, {once:true});
    setTimeout(() => { if (!started) init(); }, 120);
  </script>
</body>
</html>
''';
  }
}

bool _looksLikeMediaUrl(String raw) {
  final url = raw.trim().toLowerCase();
  if (url.isEmpty) return false;
  if (url.contains('player.php') ||
      url.contains('/embed/') ||
      url.contains('embed.php') ||
      (url.contains('/player/') && url.contains('.php'))) {
    return false;
  }
  final uri = Uri.tryParse(raw.trim());
  final path = (uri?.path ?? url).toLowerCase();
  if (path.endsWith('.m3u8') ||
      path.endsWith('.mpd') ||
      path.endsWith('.mp4') ||
      path.endsWith('.webm') ||
      path.endsWith('.mkv') ||
      path.endsWith('.ts') ||
      path.endsWith('.m4v')) {
    return true;
  }
  return url.contains('m3u8') ||
      url.contains('mpd') ||
      url.contains('format=mp4') ||
      url.contains('type=hls') ||
      url.contains('type=dash');
}

String _pageOrigin(String raw) {
  final uri = Uri.tryParse(raw.trim());
  if (uri == null || !uri.hasScheme || uri.host.isEmpty) return '';
  return '${uri.scheme}://${uri.host}/';
}

String? _headerValue(Map<String, String> headers, String name) {
  for (final entry in headers.entries) {
    if (entry.key.toLowerCase() == name.toLowerCase() && entry.value.trim().isNotEmpty) {
      return entry.value.trim();
    }
  }
  return null;
}

Map<String, String> _webViewLoadHeaders(Map<String, String> headers, [String targetUri = '']) {
  const drop = {
    'connection',
    'user-agent',
    'host',
    'content-length',
    'accept-encoding',
    'keep-alive',
    'origin',
  };
  final result = <String, String>{
    for (final entry in headers.entries)
      if (!drop.contains(entry.key.toLowerCase()) && entry.value.trim().isNotEmpty)
        entry.key: entry.value,
  };
  if (!_isPublicEmbedService(targetUri)) {
    result.putIfAbsent('X-Requested-With', playbackAppPackageMarker);
  }
  return result;
}

String _documentBase(String url, Map<String, String> headers) {
  final origin = _headerValue(headers, 'Origin');
  if (origin != null) {
    final parsed = Uri.tryParse(origin);
    if (parsed != null && parsed.hasScheme && parsed.host.isNotEmpty) {
      return origin.endsWith('/') ? origin : '$origin/';
    }
  }
  return _pageOrigin(url);
}

class _EamaxPlayerMessage extends StatelessWidget {
  final IconData icon;
  final String message;

  const _EamaxPlayerMessage({required this.icon, required this.message});

  @override
  Widget build(BuildContext context) {
    return ColoredBox(
      color: Colors.black,
      child: Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, color: Colors.white54, size: 44),
            const SizedBox(height: 12),
            Text(
              message,
              textAlign: TextAlign.center,
              style: const TextStyle(color: Colors.white70, fontSize: 14),
            ),
          ],
        ),
      ),
    );
  }
}
