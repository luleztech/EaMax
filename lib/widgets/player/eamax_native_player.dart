import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../player/eamax_playback_source.dart';
import '../../player/playback_http_headers.dart';
import 'eamax_web_player.dart';

/// Texture-backed Android native surface for EaMax Player.
/// Renders ExoPlayer frames directly onto a Flutter Texture with real HTTP headers,
/// keeping the native ExoPlayer & SurfaceTexture warm across channel switches.
class EamaxNativePlayer extends StatefulWidget {
  final EamaxPlaybackSource source;
  final EamaxPlayerController controller;
  final String fitMode;
  final int reloadToken;
  final EamaxStreamStateCallback onState;
  final ValueChanged<List<String>> onQualities;
  final ValueChanged<List<String>> onLanguages;
  final ValueChanged<String> onQualityChanged;
  final ValueChanged<String> onLanguageChanged;
  final ValueChanged<String> onError;

  const EamaxNativePlayer({
    super.key,
    required this.source,
    required this.controller,
    this.fitMode = 'kamili',
    this.reloadToken = 0,
    required this.onState,
    required this.onQualities,
    required this.onLanguages,
    required this.onQualityChanged,
    required this.onLanguageChanged,
    required this.onError,
  });

  @override
  State<EamaxNativePlayer> createState() => _EamaxNativePlayerState();
}

class _EamaxNativePlayerState extends State<EamaxNativePlayer> {
  static final _events = const EventChannel('eamax/player_events')
      .receiveBroadcastStream()
      .asBroadcastStream();

  StreamSubscription<dynamic>? _subscription;
  int? _textureId;
  double _aspect = 16 / 9;
  var _closed = false;
  var _openEpoch = 0;

  late EamaxStreamStateCallback _onState = widget.onState;
  late ValueChanged<List<String>> _onQualities = widget.onQualities;
  late ValueChanged<List<String>> _onLanguages = widget.onLanguages;
  late ValueChanged<String> _onQualityChanged = widget.onQualityChanged;
  late ValueChanged<String> _onLanguageChanged = widget.onLanguageChanged;
  late ValueChanged<String> _onError = widget.onError;

  @override
  void initState() {
    super.initState();
    widget.controller.useNative = true;
    _subscription = _events.listen(_onEvent);
    unawaited(_open());
  }

  @override
  void didUpdateWidget(covariant EamaxNativePlayer oldWidget) {
    super.didUpdateWidget(oldWidget);
    _onState = widget.onState;
    _onQualities = widget.onQualities;
    _onLanguages = widget.onLanguages;
    _onQualityChanged = widget.onQualityChanged;
    _onLanguageChanged = widget.onLanguageChanged;
    _onError = widget.onError;
    widget.controller.useNative = true;

    final sourceChanged = oldWidget.source.url.trim() != widget.source.url.trim() ||
        oldWidget.source.clearKey != widget.source.clearKey ||
        oldWidget.source.licenseUrl != widget.source.licenseUrl ||
        oldWidget.source.drm != widget.source.drm ||
        oldWidget.reloadToken != widget.reloadToken;
    if (sourceChanged) {
      // Hot-swap stream on the existing warm ExoPlayer & SurfaceTexture (zero pop/flicker).
      unawaited(_open());
    }
  }

  Future<void> _open() async {
    final epoch = ++_openEpoch;
    final headers = mergePlaybackHeaders(
      widget.source.url,
      widget.source.headers.isEmpty ? null : widget.source.headers,
    );
    try {
      final id = await widget.controller.openNative(
        url: widget.source.url,
        headers: headers,
        drm: widget.source.drm.name,
        clearKey: widget.source.clearKey,
        licenseUrl: widget.source.licenseUrl,
        quality: widget.source.defaultQuality,
        language: widget.source.defaultLanguage,
      );
      if (!mounted || _closed) {
        if (id != null && id >= 0) {
          await widget.controller.disposeNative(id);
        }
        return;
      }
      if (epoch != _openEpoch) return;
      if (id == null || id < 0) {
        _onError('Video haikuweza kuchezwa.');
        return;
      }
      if (_textureId != id) {
        setState(() => _textureId = id);
      }
    } on PlatformException catch (error) {
      if (!mounted || _closed || epoch != _openEpoch) return;
      _onError(error.message ?? 'Video haikuweza kuchezwa.');
    }
  }

  void _onEvent(dynamic raw) {
    if (_closed || raw is! Map) return;
    final event = Map<String, dynamic>.from(raw);
    switch (event['type']) {
      case 'state':
        _onState(
          playing: event['playing'] as bool?,
          buffering: event['buffering'] as bool?,
          position: (event['position'] as num?)?.toDouble(),
          duration: (event['duration'] as num?)?.toDouble(),
        );
      case 'tracks':
        final qualities = (event['qualities'] as List<dynamic>? ?? const [])
            .map((item) => item.toString())
            .toList();
        final languages = (event['languages'] as List<dynamic>? ?? const ['sw', 'en'])
            .map((item) => item.toString())
            .toList();
        if (qualities.isNotEmpty) _onQualities(qualities);
        if (languages.isNotEmpty) _onLanguages(languages);
        final quality = event['activeQuality'] as String?;
        final language = event['activeLanguage'] as String?;
        if (quality != null && quality.isNotEmpty) _onQualityChanged(quality);
        if (language != null && language.isNotEmpty) _onLanguageChanged(language);
      case 'videoSize':
        final width = (event['width'] as num?)?.toDouble() ?? 0;
        final height = (event['height'] as num?)?.toDouble() ?? 0;
        if (width > 0 && height > 0 && mounted) {
          final nextAspect = width / height;
          if ((nextAspect - _aspect).abs() > 0.01) {
            setState(() => _aspect = nextAspect);
          }
        }
      case 'error':
        _onError(event['message']?.toString() ?? 'Video haikuweza kuchezwa.');
    }
  }

  @override
  void dispose() {
    _closed = true;
    widget.controller.useNative = false;
    final id = _textureId;
    _textureId = null;
    unawaited(_subscription?.cancel());
    if (id != null) {
      unawaited(widget.controller.disposeNative(id));
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final id = _textureId;
    final aspect = _aspect <= 0 ? 16 / 9 : _aspect;
    final fit = widget.fitMode == 'tanua' ? BoxFit.cover : BoxFit.contain;

    return ColoredBox(
      color: Colors.black,
      child: id == null
          ? const SizedBox.expand()
          : RepaintBoundary(
              child: ClipRect(
                child: FittedBox(
                  fit: fit,
                  alignment: Alignment.center,
                  child: SizedBox(
                    width: aspect * 1000,
                    height: 1000,
                    child: Texture(textureId: id),
                  ),
                ),
              ),
            ),
    );
  }
}
