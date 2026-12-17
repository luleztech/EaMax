import 'dart:async';

import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:wakelock_plus/wakelock_plus.dart';

import '../models/channel_ui.dart';
import '../player/eamax_playback_source.dart';
import '../player/eamax_player_theme.dart';
import '../player/embed_api_resolver.dart';
import '../player/playback_http_headers.dart';
import '../services/remote_config_service.dart';
import '../utils/player_orientation.dart';
import '../widgets/player/eamax_native_player.dart';
import '../widgets/player/eamax_player_chrome.dart';
import '../widgets/player/eamax_web_player.dart';

typedef EamaxChannelResolver = Future<EamaxPlaybackSource?> Function(ChannelUi channel);

/// EaMax Player — fast, full-screen video player with auto-hiding controls,
/// green accent chrome, buffering indicator, quality/language pickers, and an
/// in-player live-channel switcher that swaps streams without leaving playback.
class EamaxPlayerScreen extends StatefulWidget {
  const EamaxPlayerScreen({
    super.key,
    required this.initialSource,
    this.allChannels = const [],
    this.isPremium = false,
    this.channelsPremiumOnly = false,
    this.onOpenPayments,
    this.onResolveChannel,
  });

  final EamaxPlaybackSource initialSource;
  final List<ChannelUi> allChannels;
  final bool isPremium;
  final bool channelsPremiumOnly;
  final VoidCallback? onOpenPayments;
  final EamaxChannelResolver? onResolveChannel;

  static Future<void> open(
    BuildContext context, {
    required EamaxPlaybackSource source,
    List<ChannelUi> allChannels = const [],
    bool isPremium = false,
    bool channelsPremiumOnly = false,
    VoidCallback? onOpenPayments,
    EamaxChannelResolver? onResolveChannel,
  }) {
    if (!kIsWeb) {
      unawaited(SystemChrome.setPreferredOrientations(const [
        DeviceOrientation.landscapeLeft,
        DeviceOrientation.landscapeRight,
      ]));
      unawaited(SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky));
    }
    return Navigator.of(context).push(PageRouteBuilder<void>(
      opaque: true,
      transitionDuration: Duration.zero,
      reverseTransitionDuration: Duration.zero,
      pageBuilder: (_, _, _) => EamaxPlayerScreen(
        initialSource: source,
        allChannels: allChannels,
        isPremium: isPremium,
        channelsPremiumOnly: channelsPremiumOnly,
        onOpenPayments: onOpenPayments,
        onResolveChannel: onResolveChannel,
      ),
    ));
  }

  @override
  State<EamaxPlayerScreen> createState() => _EamaxPlayerScreenState();
}

class _EamaxPlayerScreenState extends State<EamaxPlayerScreen> with WidgetsBindingObserver {
  late EamaxPlaybackSource _source;
  bool _resolvingSource = false;
  int _loadEpoch = 0;

  bool _controls = true;
  bool _playing = false;
  bool _userPaused = false;
  bool _buffering = true;
  double _position = 0;
  double _duration = 0;
  String _lang = 'sw';
  String _quality = '360p';
  List<String> _languages = const ['sw', 'en'];
  List<String> _qualities = const ['360p', '480p', '720p', '1080p', 'Auto'];
  String? _playerError;
  int _reloadToken = 0;
  bool _humanCheck = false;
  bool _isExiting = false;
  String _fitMode = 'kamili';
  bool _defaultsApplied = false;
  bool _isLocked = false;
  bool _isMuted = false;
  double _playbackSpeed = 1.0;
  double _zoomLevel = 1.0;
  bool _isFullscreen = true;
  bool _isPortrait = false;
  DateTime _lastPosUi = DateTime.fromMillisecondsSinceEpoch(0);

  final _streamController = EamaxPlayerController();
  Timer? _hideTimer;
  Timer? _rebufferTimer;
  Timer? _surfaceTimer;
  Timer? _bufferSafetyTimer;
  Future<void>? _orientationTask;

  static const _langLabels = <String, String>{
    'sw': 'Kiswahili',
    'en': 'English',
  };

  static const _defaultLanguages = <String>['sw', 'en'];
  static const _defaultQualities = <String>['360p', '480p', '720p', '1080p', 'Auto'];

  Future<void> _runOrientation(Future<void> Function() action) {
    final previous = _orientationTask ?? Future<void>.value();
    final next = previous.catchError((_) {}).then((_) => action());
    _orientationTask = next;
    return next;
  }

  Future<void> _enterLandscapeMode() {
    if (kIsWeb) return Future<void>.value();
    return _runOrientation(() async {
      await SystemChrome.setPreferredOrientations(const [
        DeviceOrientation.landscapeLeft,
        DeviceOrientation.landscapeRight,
      ]);
      await SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
    });
  }

  Future<void> _toggleOrientation() async {
    final nextIsPortrait = !_isPortrait;
    setState(() {
      _isPortrait = nextIsPortrait;
      _isFullscreen = !nextIsPortrait;
    });
    if (!kIsWeb) {
      await _runOrientation(() async {
        if (nextIsPortrait) {
          await SystemChrome.setPreferredOrientations(const [
            DeviceOrientation.portraitUp,
            DeviceOrientation.portraitDown,
          ]);
          await SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
        } else {
          await SystemChrome.setPreferredOrientations(const [
            DeviceOrientation.landscapeLeft,
            DeviceOrientation.landscapeRight,
          ]);
          await SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
        }
      });
    }
    _scheduleHide();
  }

  @override
  void initState() {
    super.initState();
    _source = widget.initialSource;
    _lang = _source.defaultLanguage;
    _quality = _source.defaultQuality;
    WidgetsBinding.instance.addObserver(this);
    WakelockPlus.enable();
    unawaited(_enterLandscapeMode());
    _scheduleHide();
    _loadSource(_source);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed && mounted && !_isExiting && !_userPaused) {
      unawaited(_streamController.play());
    }
  }

  @override
  void didChangeMetrics() {
    if (!mounted || _isExiting || _userPaused || _playing) return;
    _surfaceTimer?.cancel();
    _surfaceTimer = Timer(const Duration(milliseconds: 350), () {
      if (!mounted || _isExiting || _userPaused || _playing) return;
      unawaited(_streamController.play());
    });
  }

  void _loadSource(EamaxPlaybackSource nextSource) {
    final epoch = ++_loadEpoch;
    final needsGatewayResolve = nextSource.playerEngine != 'webview' &&
        EmbedApiResolver.isGatewayUrl(nextSource.url);

    if (nextSource.url.isNotEmpty) {
      unawaited(EamaxPlayerController.preconnectNative(nextSource.url));
    }

    _rebufferTimer?.cancel();
    _bufferSafetyTimer?.cancel();
    // Web embeds may never report JS playback events; keep a fallback timer for web only.
    if (nextSource.playerEngine == 'webview') {
      _bufferSafetyTimer = Timer(const Duration(milliseconds: 4000), () {
        if (mounted && !_resolvingSource) {
          setState(() {
            _buffering = false;
            _playing = true;
          });
        }
      });
    }

    setState(() {
      _source = nextSource;
      _resolvingSource = needsGatewayResolve;
      _buffering = true;
      _playing = false;
      _userPaused = false;
      _humanCheck = false;
      _defaultsApplied = false;
      _position = 0;
      _duration = 0;
      _lang = nextSource.defaultLanguage;
      _quality = nextSource.defaultQuality;
      _qualities = _defaultQualities;
      _languages = _defaultLanguages;
      _playerError = null;
      _fitMode = 'kamili';
      _isMuted = false;
      _playbackSpeed = 1.0;
      _reloadToken++;
    });

    if (needsGatewayResolve) {
      unawaited(prepareEamaxPlaybackSource(nextSource).then((prepared) {
        if (!mounted || epoch != _loadEpoch || _isExiting) return;
        if (prepared.url.isNotEmpty) {
          unawaited(EamaxPlayerController.preconnectNative(prepared.url));
        }
        setState(() {
          _source = prepared;
          _resolvingSource = false;
          _reloadToken++;
        });
      }).catchError((_) {
        if (!mounted || epoch != _loadEpoch || _isExiting) return;
        setState(() => _resolvingSource = false);
      }));
    }
  }

  void _startBuffer() {
    _loadSource(_source);
  }

  List<String> _mergeQualities(List<String> fromStream) {
    final heights = <int>{};
    for (final q in [..._defaultQualities, ...fromStream]) {
      if (q == 'Auto') continue;
      final n = int.tryParse(q.replaceAll(RegExp(r'[^0-9]'), ''));
      if (n != null && n > 0) heights.add(n);
    }
    final sorted = heights.toList()..sort();
    return [...sorted.map((h) => '${h}p'), 'Auto'];
  }

  Future<void> _applySmartDefaults() async {
    if (_defaultsApplied) return;
    _defaultsApplied = true;
    // Native ExoPlayer applies quality & language atomically inside open() before prepare().
    if (_streamController.useNative) return;
    await _streamController.setQuality(_quality);
    await _streamController.setLanguage(_lang);
  }

  void _scheduleHide() {
    _hideTimer?.cancel();
    _hideTimer = Timer(const Duration(seconds: 4), () {
      if (mounted) setState(() => _controls = false);
    });
  }

  void _toggleControls() {
    setState(() => _controls = !_controls);
    if (_controls) _scheduleHide();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _hideTimer?.cancel();
    _rebufferTimer?.cancel();
    _surfaceTimer?.cancel();
    _bufferSafetyTimer?.cancel();
    WakelockPlus.disable();
    if (!kIsWeb) {
      unawaited(PlayerOrientation.exitFullscreenPlayer());
    }
    super.dispose();
  }

  void _onPlaybackState({
    bool? playing,
    bool? buffering,
    double? position,
    double? duration,
  }) {
    if (!mounted) return;
    final isNowPlaying = playing == true || (playing == null && position != null && position > _position);
    bool? nextBuffering = buffering;
    if (isNowPlaying || buffering == false) {
      _rebufferTimer?.cancel();
      _rebufferTimer = null;
      _bufferSafetyTimer?.cancel();
      nextBuffering = false;
    } else if (buffering == true && _playing && !_buffering) {
      _rebufferTimer ??= Timer(const Duration(milliseconds: 1500), () {
        if (!mounted) return;
        setState(() => _buffering = true);
      });
      nextBuffering = null;
    }

    final playChanged = (playing != null && playing != _playing) || (isNowPlaying && !_playing);
    final bufChanged = nextBuffering != null && nextBuffering != _buffering;
    final durChanged = duration != null && duration != _duration;
    final now = DateTime.now();
    final showSeekUi = _controls && !_source.isChannel && _duration > 0;
    final posDue = now.difference(_lastPosUi).inMilliseconds >= 800;
    final posChanged = showSeekUi && position != null && posDue && (position - _position).abs() >= 0.5;

    // Keep position fresh without triggering unnecessary rebuilds / GC while watching live TV.
    if (position != null && !posChanged) {
      _position = position;
    }

    if (!playChanged && !bufChanged && !durChanged && !posChanged) {
      return;
    }
    if (posChanged) _lastPosUi = now;

    setState(() {
      if (playing != null) _playing = playing;
      if (isNowPlaying) _playing = true;
      if (nextBuffering != null) _buffering = nextBuffering;
      if (position != null && (posChanged || playChanged)) _position = position;
      if (duration != null) _duration = duration;
    });
  }

  void _onQualities(List<String> items) {
    if (!mounted) return;
    final merged = _mergeQualities(items);
    if (listEquals(merged, _qualities)) {
      unawaited(_applySmartDefaults());
      return;
    }
    setState(() => _qualities = merged);
    unawaited(_applySmartDefaults());
  }

  void _onLanguages(List<String> items) {
    if (!mounted) return;
    if (!listEquals(_languages, _defaultLanguages)) {
      setState(() => _languages = _defaultLanguages);
    }
    unawaited(_applySmartDefaults());
  }

  void _onQualityChanged(String value) {
    if (!mounted || value.isEmpty || value == _quality) return;
    setState(() => _quality = value);
  }

  void _onLanguageChanged(String value) {
    if (!mounted) return;
    final code = value.toLowerCase().split('-').first;
    if ((code == 'sw' || code == 'en') && code != _lang) {
      setState(() => _lang = code);
    }
  }

  void _onPlayerError(String message) {
    if (!mounted) return;
    final fallback = _source.nextFallback();
    if (fallback != null && fallback.url.isNotEmpty) {
      _loadSource(fallback);
      return;
    }
    _rebufferTimer?.cancel();
    setState(() {
      _humanCheck = false;
      _buffering = false;
      _playing = false;
      _playerError = message;
    });
  }

  String _fmt(double seconds) {
    if (!seconds.isFinite || seconds < 0) return '0:00';
    final s = seconds.floor();
    final hours = s ~/ 3600;
    final minutes = (s % 3600) ~/ 60;
    final secs = (s % 60).toString().padLeft(2, '0');
    return hours > 0
        ? '$hours:${minutes.toString().padLeft(2, '0')}:$secs'
        : '$minutes:$secs';
  }

  Future<void> _exit() async {
    if (_isExiting) return;
    setState(() => _isExiting = true);
    _hideTimer?.cancel();
    _surfaceTimer?.cancel();
    _rebufferTimer?.cancel();
    _bufferSafetyTimer?.cancel();
    // Silence and pause immediately so closing never has trailing audio scratch.
    unawaited(_streamController.setMuted(true));
    unawaited(_streamController.pause());
    if (!kIsWeb) {
      await PlayerOrientation.exitFullscreenPlayer();
    }
    if (mounted) Navigator.of(context).pop();
  }

  bool _isChannelLocked(ChannelUi ch) {
    if (widget.isPremium) return false;
    return !channelIsFreeForCatalog(ch, widget.channelsPremiumOnly);
  }

  Future<void> _switchToChannel(ChannelUi ch) async {
    if (_isChannelLocked(ch)) {
      await _exit();
      widget.onOpenPayments?.call();
      return;
    }
    if (widget.onResolveChannel != null) {
      setState(() {
        _buffering = true;
        _playerError = null;
      });
      final resolved = await widget.onResolveChannel!(ch);
      if (!mounted || _isExiting) return;
      if (resolved != null && resolved.url.isNotEmpty) {
        _loadSource(resolved);
        return;
      }
    }
    final quick = EamaxPlaybackSource.fromChannelUi(ch);
    if (quick.url.isNotEmpty) {
      _loadSource(quick);
    } else {
      _onPlayerError('Kituo hiki hakina link ya video kwa sasa.');
    }
  }

  Future<void> _openSwitcher() async {
    if (widget.allChannels.isEmpty) return;
    await EamaxChannelSwitcherSheet.show(
      context,
      channels: widget.allChannels,
      currentChannelId: _source.channelId,
      isPremium: widget.isPremium,
      channelsPremiumOnly: widget.channelsPremiumOnly,
      onSelectChannel: (ch) => unawaited(_switchToChannel(ch)),
    );
    _scheduleHide();
  }

  Future<void> _openLanguagePicker() async {
    _hideTimer?.cancel();
    final picked = await EamaxLanguagePickerSheet.show(
      context,
      languages: _languages.isEmpty ? _defaultLanguages : _languages,
      selected: _lang,
    );
    if (!mounted) return;
    if (picked != null && picked != _lang) {
      setState(() => _lang = picked);
      await _streamController.setLanguage(picked);
    }
    _scheduleHide();
  }

  Future<void> _openQualityPicker() async {
    _hideTimer?.cancel();
    final picked = await EamaxQualityPickerSheet.show(
      context,
      qualities: _qualities.isEmpty ? _defaultQualities : _qualities,
      selected: _quality,
    );
    if (!mounted) return;
    if (picked != null && picked != _quality) {
      setState(() => _quality = picked);
      await _streamController.setQuality(picked);
    }
    _scheduleHide();
  }

  @override
  Widget build(BuildContext context) {
    final src = _source;

    if (_isExiting) {
      return const Scaffold(backgroundColor: EamaxPlayerColors.navyDeep);
    }

    final isWebEmbed = src.playerEngine == 'webview' || isGatewayPlaybackUrl(src.url);
    final isNative = !kIsWeb &&
        defaultTargetPlatform == TargetPlatform.android &&
        !isWebEmbed &&
        src.url.isNotEmpty;

    return PopScope<void>(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) unawaited(_exit());
      },
      child: Scaffold(
        backgroundColor: EamaxPlayerColors.navyDeep,
        body: Stack(
          fit: StackFit.expand,
          children: [
            if (_resolvingSource)
              const ColoredBox(
                color: Colors.black,
                child: Center(
                  child: SizedBox(
                    width: 54,
                    height: 54,
                    child: CircularProgressIndicator(
                      strokeWidth: 4,
                      color: EamaxPlayerColors.green,
                    ),
                  ),
                ),
              )
            else
              Transform.scale(
                scale: _zoomLevel,
                alignment: Alignment.center,
                child: isNative
                    ? EamaxNativePlayer(
                        key: const ValueKey('eamax-native-player'),
                        source: src,
                        controller: _streamController,
                        fitMode: _fitMode,
                        reloadToken: _reloadToken,
                        onState: _onPlaybackState,
                        onQualities: _onQualities,
                        onLanguages: _onLanguages,
                        onQualityChanged: _onQualityChanged,
                        onLanguageChanged: _onLanguageChanged,
                        onError: _onPlayerError,
                      )
                    : EamaxWebPlayer(
                        key: ValueKey('web|${src.channelId ?? src.title}|${src.url}|$_reloadToken'),
                        source: src,
                        controller: _streamController,
                        onState: _onPlaybackState,
                        onQualities: _onQualities,
                        onLanguages: _onLanguages,
                        onQualityChanged: _onQualityChanged,
                        onLanguageChanged: _onLanguageChanged,
                        onHumanCheck: (needed) {
                          if (!mounted) return;
                          setState(() {
                            _humanCheck = needed;
                            if (needed) {
                              _controls = false;
                              _buffering = false;
                              _playerError = null;
                              _hideTimer?.cancel();
                            }
                          });
                        },
                        onError: _onPlayerError,
                        controlsVisible: _controls,
                        onToggleControls: _toggleControls,
                      ),
              ),

            if (isWebEmbed) ...[
              if (!_humanCheck && !_controls && _playerError == null)
                Positioned.fill(
                  child: GestureDetector(
                    behavior: HitTestBehavior.translucent,
                    onTap: () {
                      setState(() => _controls = true);
                      _scheduleHide();
                    },
                  ),
                ),
              if (_controls)
                SafeArea(
                  child: Align(
                    alignment: Alignment.topLeft,
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
                      child: Row(
                        children: [
                          _circleBtn(Icons.chevron_left_rounded, _exit),
                          const Spacer(),
                          _circleBtn(
                            _isPortrait
                                ? Icons.screen_lock_landscape_rounded
                                : Icons.screen_lock_portrait_rounded,
                            _toggleOrientation,
                          ),
                          const SizedBox(width: 8),
                          _circleBtn(Icons.refresh_rounded, _startBuffer),
                        ],
                      ),
                    ),
                  ),
                ),
              if (_playerError != null && !_humanCheck) _errorOverlay(),
            ] else ...[
              if (!_humanCheck && !_controls && _playerError == null && !_isLocked)
                Positioned.fill(
                  child: GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onTap: () {
                      setState(() => _controls = true);
                      _scheduleHide();
                    },
                  ),
                ),

              if (_isLocked && !_humanCheck && _playerError == null)
                Positioned(
                  top: MediaQuery.of(context).padding.top + 16,
                  left: 20,
                  child: GestureDetector(
                    onTap: _toggleLock,
                    child: Container(
                      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
                      decoration: BoxDecoration(
                        color: const Color(0xCC06122A),
                        borderRadius: BorderRadius.circular(20),
                        border: Border.all(color: EamaxPlayerColors.green, width: 1.5),
                        boxShadow: [
                          BoxShadow(
                            color: EamaxPlayerColors.green.withValues(alpha: 0.3),
                            blurRadius: 10,
                          ),
                        ],
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          const Icon(Icons.lock_rounded, color: EamaxPlayerColors.green, size: 18),
                          const SizedBox(width: 8),
                          Text(
                            'Imefungwa · Gusa Kufungua',
                            style: EamaxPlayerTheme.body(12, color: Colors.white, weight: FontWeight.w700),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),

              if (_buffering && !_playing && _playerError == null && !_humanCheck && !_resolvingSource)
                const IgnorePointer(
                  child: Center(
                    child: SizedBox(
                      width: 54,
                      height: 54,
                      child: CircularProgressIndicator(
                        strokeWidth: 4,
                        color: EamaxPlayerColors.green,
                      ),
                    ),
                  ),
                ),

              if (_playerError != null && !_humanCheck) _errorOverlay(),

              if (_humanCheck)
                Align(
                  alignment: Alignment.topLeft,
                  child: Padding(
                    padding: EdgeInsets.fromLTRB(16, MediaQuery.of(context).padding.top + 8, 16, 0),
                    child: _circleBtn(Icons.chevron_left_rounded, _exit),
                  ),
                )
              else if (_controls && !_isLocked)
                GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: _toggleControls,
                  child: Container(
                    decoration: BoxDecoration(
                      gradient: LinearGradient(
                        begin: Alignment.topCenter,
                        end: Alignment.bottomCenter,
                        colors: [
                          const Color(0xFF06122A).withValues(alpha: 0.7),
                          Colors.transparent,
                          Colors.transparent,
                          const Color(0xFF06122A).withValues(alpha: 0.85),
                        ],
                        stops: const [0, 0.25, 0.65, 1],
                      ),
                    ),
                    child: Stack(
                      children: [
                        _topBar(src),
                        _centerTransport(),
                        _bottomBar(src),
                      ],
                    ),
                  ),
                ),
            ],
          ],
        ),
      ),
    );
  }

  void _seekRelative(double delta) {
    final next = (_position + delta).clamp(0.0, _duration > 0 ? _duration : 86400.0);
    setState(() => _position = next);
    _streamController.seek(next);
    _scheduleHide();
  }

  void _toggleMute() {
    setState(() => _isMuted = !_isMuted);
    _streamController.setMuted(_isMuted);
    _scheduleHide();
  }

  void _toggleSpeed() {
    const speeds = [0.75, 1.0, 1.25, 1.5, 2.0];
    final idx = speeds.indexOf(_playbackSpeed);
    final next = speeds[(idx + 1) % speeds.length];
    setState(() => _playbackSpeed = next);
    _streamController.setPlaybackRate(next);
    _scheduleHide();
  }

  void _toggleLock() {
    setState(() {
      _isLocked = !_isLocked;
      if (_isLocked) _controls = false;
    });
  }

  void _cycleZoom() {
    const levels = [1.0, 1.25, 1.5, 2.0];
    final idx = levels.indexOf(_zoomLevel);
    final next = levels[(idx + 1) % levels.length];
    setState(() => _zoomLevel = next);
    final fit = next > 1.0 ? 'cover' : (_fitMode == 'tanua' ? 'fill' : 'contain');
    _streamController.setZoom(next, fit);
    _scheduleHide();
  }

  Future<void> _toggleFullscreen() async {
    final next = !_isFullscreen;
    setState(() => _isFullscreen = next);
    if (!kIsWeb) {
      await _runOrientation(() async {
        await SystemChrome.setEnabledSystemUIMode(
          next ? SystemUiMode.immersiveSticky : SystemUiMode.edgeToEdge,
        );
      });
    }
    await _streamController.toggleFullscreen(next);
    _scheduleHide();
  }

  void _switchChannelDelta(int delta) {
    final all = widget.allChannels;
    if (all.isEmpty) return;
    final currentId = _source.channelId;
    var idx = all.indexWhere((c) => c.id == currentId);
    if (idx == -1) idx = 0;
    final nextIdx = (idx + delta + all.length) % all.length;
    unawaited(_switchToChannel(all[nextIdx]));
  }

  void _showStreamInfo(EamaxPlaybackSource src) {
    _hideTimer?.cancel();
    showModalBottomSheet<void>(
      context: context,
      backgroundColor: EamaxPlayerColors.bg,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
      ),
      builder: (ctx) => Padding(
        padding: const EdgeInsets.all(22),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                const Icon(Icons.info_outline_rounded, color: EamaxPlayerColors.green, size: 24),
                const SizedBox(width: 10),
                Text('Taarifa ya Kituo · EaMax Player', style: EamaxPlayerTheme.heading(17)),
              ],
            ),
            const SizedBox(height: 16),
            _infoRow('Jina la Kituo', src.title),
            _infoRow('Aina ya Player', 'EaMax Player'),
            _infoRow('Mfumo wa Mtiririko', src.url.startsWith('https') ? 'HTTPS (Salama)' : 'HTTP'),
            _infoRow('Cache ya Vipande', 'Vipande 15+ (Buffered & Cached)'),
            _infoRow(
              'Hali ya Video',
              _playing ? 'Inacheza (Live)' : (_buffering ? 'Inapakia...' : 'Imesimama'),
            ),
            const SizedBox(height: 16),
            Center(
              child: ElevatedButton.icon(
                onPressed: () => Navigator.pop(ctx),
                icon: const Icon(Icons.check_rounded, color: Colors.white),
                label: const Text(
                  'Funga',
                  style: TextStyle(color: Colors.white, fontWeight: FontWeight.bold),
                ),
                style: ElevatedButton.styleFrom(backgroundColor: EamaxPlayerColors.green),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _infoRow(String label, String value) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          Text(label, style: EamaxPlayerTheme.body(12, color: EamaxPlayerColors.textHint, weight: FontWeight.w600)),
          Flexible(
            child: Text(
              value,
              textAlign: TextAlign.end,
              overflow: TextOverflow.ellipsis,
              style: EamaxPlayerTheme.body(12.5, color: Colors.white, weight: FontWeight.w700),
            ),
          ),
        ],
      ),
    );
  }

  void _setFit(String mode) {
    if (_fitMode == mode) return;
    setState(() => _fitMode = mode);
    unawaited(_streamController.setFit(mode));
    _scheduleHide();
  }

  Widget _topBar(EamaxPlaybackSource src) {
    final logoUrl = (src.imageUrl ?? '').trim();
    final isWide = MediaQuery.sizeOf(context).width >= 520;
    return Align(
      alignment: Alignment.topCenter,
      child: Padding(
        padding: EdgeInsets.fromLTRB(10, MediaQuery.of(context).padding.top + 6, 10, 0),
        child: Row(
          children: [
            _circleBtn(Icons.chevron_left_rounded, _exit),
            const SizedBox(width: 8),
            GestureDetector(
              onTap: () => _showStreamInfo(src),
              child: Container(
                width: 36,
                height: 36,
                decoration: BoxDecoration(
                  color: EamaxPlayerColors.section,
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(
                    color: EamaxPlayerColors.green.withValues(alpha: 0.4),
                    width: 1.2,
                  ),
                ),
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(9),
                  child: logoUrl.isNotEmpty
                      ? CachedNetworkImage(
                          imageUrl: logoUrl,
                          fit: BoxFit.cover,
                          errorWidget: (_, _, _) => const Icon(
                            Icons.tv_rounded,
                            color: EamaxPlayerColors.green,
                            size: 20,
                          ),
                        )
                      : const Icon(Icons.tv_rounded, color: EamaxPlayerColors.green, size: 20),
                ),
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: GestureDetector(
                onTap: () => _showStreamInfo(src),
                behavior: HitTestBehavior.opaque,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Row(
                      children: [
                        Flexible(
                          child: Text(
                            src.title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: EamaxPlayerTheme.body(14, color: Colors.white, weight: FontWeight.w700),
                          ),
                        ),
                        const SizedBox(width: 6),
                        const EamaxGreenBadge('● LIVE'),
                      ],
                    ),
                    Text(
                      src.subtitle,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: EamaxPlayerTheme.body(10.5, color: Colors.white.withValues(alpha: 0.6)),
                    ),
                  ],
                ),
              ),
            ),
            const SizedBox(width: 6),
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (isWide) ...[
                  _circleBtn(Icons.info_outline_rounded, () => _showStreamInfo(src)),
                  const SizedBox(width: 4),
                ],
                _circleBtn(
                  _isPortrait ? Icons.screen_lock_landscape_rounded : Icons.screen_lock_portrait_rounded,
                  _toggleOrientation,
                ),
                if (isWide) ...[
                  const SizedBox(width: 4),
                  _circleBtn(Icons.zoom_in_rounded, _cycleZoom),
                  const SizedBox(width: 4),
                  _circleBtn(
                    _isFullscreen ? Icons.fullscreen_exit_rounded : Icons.fullscreen_rounded,
                    _toggleFullscreen,
                  ),
                ],
                const SizedBox(width: 4),
                _circleBtn(Icons.refresh_rounded, _startBuffer),
                const SizedBox(width: 4),
                _circleBtn(_isLocked ? Icons.lock_rounded : Icons.lock_open_rounded, _toggleLock),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _centerTransport() {
    return Center(
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          GestureDetector(
            onTap: () => _switchChannelDelta(-1),
            child: Container(
              width: 48,
              height: 48,
              decoration: BoxDecoration(
                color: Colors.white.withValues(alpha: 0.12),
                shape: BoxShape.circle,
              ),
              child: const Icon(Icons.skip_previous_rounded, color: Colors.white, size: 28),
            ),
          ),
          const SizedBox(width: 18),
          GestureDetector(
            onTap: () => _seekRelative(-10),
            child: Container(
              width: 52,
              height: 52,
              decoration: BoxDecoration(
                color: Colors.white.withValues(alpha: 0.12),
                shape: BoxShape.circle,
              ),
              child: const Icon(Icons.replay_10_rounded, color: Colors.white, size: 30),
            ),
          ),
          const SizedBox(width: 18),
          GestureDetector(
            onTap: () async {
              if (_playing) {
                _userPaused = true;
                await _streamController.pause();
              } else {
                _userPaused = false;
                await _streamController.play();
              }
              _scheduleHide();
            },
            child: Container(
              width: 76,
              height: 76,
              decoration: BoxDecoration(
                color: EamaxPlayerColors.green,
                shape: BoxShape.circle,
                boxShadow: [
                  BoxShadow(
                    color: EamaxPlayerColors.green.withValues(alpha: 0.4),
                    blurRadius: 16,
                    spreadRadius: 2,
                  ),
                ],
              ),
              child: Icon(
                _playing ? Icons.pause_rounded : Icons.play_arrow_rounded,
                color: Colors.white,
                size: 44,
              ),
            ),
          ),
          const SizedBox(width: 18),
          GestureDetector(
            onTap: () => _seekRelative(10),
            child: Container(
              width: 52,
              height: 52,
              decoration: BoxDecoration(
                color: Colors.white.withValues(alpha: 0.12),
                shape: BoxShape.circle,
              ),
              child: const Icon(Icons.forward_10_rounded, color: Colors.white, size: 30),
            ),
          ),
          const SizedBox(width: 18),
          GestureDetector(
            onTap: () => _switchChannelDelta(1),
            child: Container(
              width: 48,
              height: 48,
              decoration: BoxDecoration(
                color: Colors.white.withValues(alpha: 0.12),
                shape: BoxShape.circle,
              ),
              child: const Icon(Icons.skip_next_rounded, color: Colors.white, size: 28),
            ),
          ),
        ],
      ),
    );
  }

  Widget _bottomBar(EamaxPlaybackSource src) {
    return Align(
      alignment: Alignment.bottomCenter,
      child: Padding(
        padding: EdgeInsets.fromLTRB(20, 0, 20, MediaQuery.of(context).padding.bottom + 14),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Row(
              children: [
                GestureDetector(
                  onTap: () async {
                    if (_playing) {
                      _userPaused = true;
                      await _streamController.pause();
                    } else {
                      _userPaused = false;
                      await _streamController.play();
                    }
                    _scheduleHide();
                  },
                  child: Icon(
                    _playing ? Icons.pause_rounded : Icons.play_arrow_rounded,
                    color: Colors.white,
                    size: 26,
                  ),
                ),
                const SizedBox(width: 14),
                GestureDetector(
                  onTap: () => _switchChannelDelta(1),
                  child: const Icon(Icons.skip_next_rounded, color: Colors.white70, size: 24),
                ),
                const SizedBox(width: 14),
                GestureDetector(
                  onTap: _toggleMute,
                  child: Icon(
                    _isMuted ? Icons.volume_off_rounded : Icons.volume_up_rounded,
                    color: _isMuted ? Colors.redAccent : Colors.white70,
                    size: 22,
                  ),
                ),
                if (!src.isChannel && _duration > 0 && !src.url.toLowerCase().contains('.m3u8')) ...[
                  const SizedBox(width: 14),
                  Text(
                    _fmt(_position),
                    style: EamaxPlayerTheme.body(11.5, color: Colors.white, weight: FontWeight.w700),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: SliderTheme(
                      data: SliderThemeData(
                        trackHeight: 5,
                        activeTrackColor: EamaxPlayerColors.green,
                        inactiveTrackColor: Colors.white.withValues(alpha: 0.22),
                        thumbColor: Colors.white,
                        overlayShape: SliderComponentShape.noOverlay,
                        thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 6),
                      ),
                      child: Slider(
                        value: _duration > 0 ? _position.clamp(0, _duration) : 0,
                        max: _duration > 0 ? _duration : 1,
                        onChanged: _duration > 0
                            ? (value) {
                                setState(() => _position = value);
                                _streamController.seek(value);
                              }
                            : null,
                      ),
                    ),
                  ),
                  const SizedBox(width: 10),
                  Text(
                    _fmt(_duration),
                    style: EamaxPlayerTheme.body(
                      11.5,
                      color: Colors.white.withValues(alpha: 0.6),
                      weight: FontWeight.w700,
                    ),
                  ),
                ],
              ],
            ),
            const SizedBox(height: 10),
            SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: Row(
                children: [
                  _tool(
                    _isPortrait ? Icons.screen_lock_landscape_rounded : Icons.screen_lock_portrait_rounded,
                    _isPortrait ? 'Mlalo' : 'Wima',
                    _toggleOrientation,
                  ),
                  _tool(Icons.zoom_in_rounded, 'Zoom · ${_zoomLevel}x', _cycleZoom),
                  _tool(
                    Icons.fullscreen_rounded,
                    _isFullscreen ? 'Toka Kamili' : 'Full Screen',
                    _toggleFullscreen,
                  ),
                  _tool(Icons.replay_10_rounded, '-10s', () => _seekRelative(-10)),
                  _tool(Icons.forward_10_rounded, '+10s', () => _seekRelative(10)),
                  _tool(Icons.speed_rounded, '${_playbackSpeed}x', _toggleSpeed),
                  _tool(
                    Icons.translate_rounded,
                    'Lugha · ${_langLabels[_lang] ?? 'Kiswahili'}',
                    _openLanguagePicker,
                  ),
                  _tool(Icons.high_quality_rounded, 'Ubora · $_quality', _openQualityPicker),
                  _tool(
                    Icons.fit_screen_rounded,
                    _fitMode == 'tanua' ? 'Tanua' : 'Kamili',
                    () => _setFit(_fitMode == 'tanua' ? 'kamili' : 'tanua'),
                  ),
                  if (widget.allChannels.isNotEmpty)
                    _tool(
                      Icons.live_tv_rounded,
                      src.isChannel ? 'Badili Kituo' : 'Vituo',
                      _openSwitcher,
                      accent: true,
                    ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _tool(IconData icon, String label, VoidCallback onTap, {bool accent = false}) {
    return Padding(
      padding: const EdgeInsets.only(right: 9),
      child: GestureDetector(
        onTap: onTap,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 9),
          decoration: BoxDecoration(
            color: accent ? EamaxPlayerColors.green : Colors.white.withValues(alpha: 0.14),
            borderRadius: BorderRadius.circular(13),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(icon, color: Colors.white, size: 16),
              const SizedBox(width: 6),
              Text(
                label,
                style: EamaxPlayerTheme.body(11.5, color: Colors.white, weight: FontWeight.w700),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _errorOverlay() {
    return Center(
      child: Container(
        constraints: const BoxConstraints(maxWidth: 430),
        margin: const EdgeInsets.all(24),
        padding: const EdgeInsets.all(20),
        decoration: BoxDecoration(
          color: const Color(0xE61A2740),
          borderRadius: BorderRadius.circular(20),
          border: Border.all(color: Colors.white24),
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Icon(Icons.error_outline_rounded, color: Colors.white, size: 42),
            const SizedBox(height: 10),
            Text(
              'Video haikuweza kuchezwa',
              style: EamaxPlayerTheme.body(16, color: Colors.white, weight: FontWeight.w800),
            ),
            const SizedBox(height: 6),
            Text(
              _playerError ?? '',
              maxLines: 3,
              overflow: TextOverflow.ellipsis,
              textAlign: TextAlign.center,
              style: EamaxPlayerTheme.body(11.5, color: Colors.white70),
            ),
            const SizedBox(height: 14),
            TextButton.icon(
              onPressed: _startBuffer,
              icon: const Icon(Icons.refresh_rounded, color: EamaxPlayerColors.green),
              label: Text(
                'Jaribu tena',
                style: EamaxPlayerTheme.body(13, color: Colors.white, weight: FontWeight.w700),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _circleBtn(IconData icon, VoidCallback onTap) {
    return GestureDetector(
      onTap: onTap,
      child: Container(
        width: 38,
        height: 38,
        decoration: BoxDecoration(
          color: Colors.white.withValues(alpha: 0.14),
          borderRadius: BorderRadius.circular(12),
        ),
        child: Icon(icon, color: Colors.white, size: 20),
      ),
    );
  }
}

/// In-player live channel switcher sheet for EaMax Player.
class EamaxChannelSwitcherSheet extends StatefulWidget {
  final List<ChannelUi> channels;
  final int? currentChannelId;
  final bool isPremium;
  final bool channelsPremiumOnly;
  final ValueChanged<ChannelUi> onSelectChannel;

  const EamaxChannelSwitcherSheet({
    super.key,
    required this.channels,
    required this.currentChannelId,
    required this.isPremium,
    required this.channelsPremiumOnly,
    required this.onSelectChannel,
  });

  static Future<void> show(
    BuildContext context, {
    required List<ChannelUi> channels,
    required int? currentChannelId,
    required bool isPremium,
    required bool channelsPremiumOnly,
    required ValueChanged<ChannelUi> onSelectChannel,
  }) {
    return showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      barrierColor: const Color(0xFF06122A).withValues(alpha: 0.55),
      builder: (_) => EamaxChannelSwitcherSheet(
        channels: channels,
        currentChannelId: currentChannelId,
        isPremium: isPremium,
        channelsPremiumOnly: channelsPremiumOnly,
        onSelectChannel: onSelectChannel,
      ),
    );
  }

  @override
  State<EamaxChannelSwitcherSheet> createState() => _EamaxChannelSwitcherSheetState();
}

class _EamaxChannelSwitcherSheetState extends State<EamaxChannelSwitcherSheet> {
  String _cat = 'all';

  static const _cats = <(String, String, IconData)>[
    ('all', 'Zote', Icons.grid_view_rounded),
    ('free', 'Bure', Icons.live_tv_rounded),
    ('football', 'Mpira', Icons.sports_soccer_rounded),
    ('tamthilia', 'Tamthilia', Icons.theater_comedy_rounded),
    ('movies', 'Filamu', Icons.movie_rounded),
    ('habari', 'Habari', Icons.newspaper_rounded),
    ('katuni', 'Katuni', Icons.animation_rounded),
    ('wanyama', 'Wanyama', Icons.pets_rounded),
    ('sayansi', 'Sayansi', Icons.science_rounded),
  ];

  bool _matchesCategory(ChannelUi c) {
    if (_cat == 'all') return true;
    if (_cat == 'free') return channelIsFreeForCatalog(c, widget.channelsPremiumOnly);
    final raw = (c.category ?? '').trim().toLowerCase();
    if (_cat == 'football') return raw == 'football' || raw == 'mpira';
    return raw == _cat;
  }

  @override
  Widget build(BuildContext context) {
    final all = widget.channels;
    ChannelUi? current;
    if (widget.currentChannelId != null) {
      for (final c in all) {
        if (c.id == widget.currentChannelId) {
          current = c;
          break;
        }
      }
    }
    final list = all.where(_matchesCategory).toList();

    return Container(
      constraints: BoxConstraints(maxHeight: MediaQuery.of(context).size.height * 0.78),
      padding: const EdgeInsets.only(top: 10, bottom: 16),
      decoration: const BoxDecoration(
        color: EamaxPlayerColors.bg,
        borderRadius: BorderRadius.vertical(top: Radius.circular(28)),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            width: 42,
            height: 5,
            margin: const EdgeInsets.only(bottom: 12),
            decoration: BoxDecoration(
              color: EamaxPlayerColors.navyMid.withValues(alpha: 0.45),
              borderRadius: BorderRadius.circular(3),
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(22, 0, 22, 12),
            child: Row(
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text('Badili Kituo', style: EamaxPlayerTheme.heading(19)),
                      Text(
                        '${all.length} vituo vya moja kwa moja',
                        style: EamaxPlayerTheme.body(11, color: EamaxPlayerColors.textHint, weight: FontWeight.w700),
                      ),
                    ],
                  ),
                ),
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 6),
                  decoration: BoxDecoration(
                    color: EamaxPlayerColors.green.withValues(alpha: 0.10),
                    borderRadius: BorderRadius.circular(11),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const EamaxPulseDot(size: 7),
                      const SizedBox(width: 6),
                      Text('LIVE', style: EamaxPlayerTheme.body(11, color: EamaxPlayerColors.green, weight: FontWeight.w800)),
                    ],
                  ),
                ),
              ],
            ),
          ),
          if (current != null)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
              child: Container(
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: EamaxPlayerColors.section,
                  borderRadius: BorderRadius.circular(20),
                ),
                child: Row(
                  children: [
                    _preview(current),
                    const SizedBox(width: 13),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            'UNATAZAMA SASA',
                            style: EamaxPlayerTheme.body(10, color: EamaxPlayerColors.green, weight: FontWeight.w800),
                          ),
                          const SizedBox(height: 2),
                          Text(
                            current.name,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: EamaxPlayerTheme.body(15, color: EamaxPlayerColors.textPrimary, weight: FontWeight.w800),
                          ),
                          Row(
                            children: [
                              const Icon(Icons.tv_rounded, size: 14, color: EamaxPlayerColors.textHint),
                              const SizedBox(width: 4),
                              Expanded(
                                child: Text(
                                  RemoteConfigService.categoryLabel(current.category ?? 'Live TV'),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: EamaxPlayerTheme.body(11.5, color: EamaxPlayerColors.textHint),
                                ),
                              ),
                            ],
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ),
          SizedBox(
            height: 38,
            child: ListView.separated(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.symmetric(horizontal: 16),
              itemCount: _cats.length,
              separatorBuilder: (_, _) => const SizedBox(width: 8),
              itemBuilder: (_, i) {
                final cat = _cats[i];
                final active = cat.$1 == _cat;
                final color = active ? Colors.white : EamaxPlayerColors.textSecondary;
                return GestureDetector(
                  onTap: () => setState(() => _cat = cat.$1),
                  child: Container(
                    padding: const EdgeInsets.symmetric(horizontal: 13),
                    alignment: Alignment.center,
                    decoration: BoxDecoration(
                      gradient: active
                          ? const LinearGradient(colors: [EamaxPlayerColors.navy, EamaxPlayerColors.navyMid])
                          : null,
                      color: active ? null : EamaxPlayerColors.section,
                      borderRadius: BorderRadius.circular(13),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(cat.$3, size: 15, color: color),
                        const SizedBox(width: 5),
                        Text(cat.$2, style: EamaxPlayerTheme.body(12, color: color, weight: FontWeight.w700)),
                      ],
                    ),
                  ),
                );
              },
            ),
          ),
          const SizedBox(height: 10),
          Flexible(
            child: ListView.separated(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              shrinkWrap: true,
              itemCount: list.length,
              separatorBuilder: (_, _) => const SizedBox(height: 9),
              itemBuilder: (_, i) => _channelRow(context, list[i]),
            ),
          ),
        ],
      ),
    );
  }

  Widget _preview(ChannelUi c) {
    return SizedBox(
      width: 96,
      height: 58,
      child: Stack(
        children: [
          EamaxChannelArt(
            channel: c,
            width: 96,
            height: 58,
            borderRadius: BorderRadius.circular(14),
          ),
          const Positioned(top: 6, left: 6, child: EamaxGreenBadge('● LIVE')),
          const Positioned(bottom: 6, right: 7, child: EamaxEqualizer(color: Colors.white, height: 13)),
        ],
      ),
    );
  }

  Widget _channelRow(BuildContext context, ChannelUi c) {
    final isCurrent = widget.currentChannelId == c.id;
    final isFree = channelIsFreeForCatalog(c, widget.channelsPremiumOnly);
    final locked = !isFree && !widget.isPremium;

    return GestureDetector(
      onTap: () {
        Navigator.of(context).pop();
        widget.onSelectChannel(c);
      },
      child: Container(
        padding: const EdgeInsets.all(10),
        decoration: BoxDecoration(
          color: isCurrent ? EamaxPlayerColors.green.withValues(alpha: 0.07) : EamaxPlayerColors.section,
          borderRadius: BorderRadius.circular(18),
          border: Border.all(
            color: isCurrent ? EamaxPlayerColors.green.withValues(alpha: 0.35) : Colors.transparent,
            width: 1.5,
          ),
        ),
        child: Row(
          children: [
            SizedBox(
              width: 78,
              height: 52,
              child: EamaxChannelArt(
                channel: c,
                width: 78,
                height: 52,
                borderRadius: BorderRadius.circular(13),
              ),
            ),
            const SizedBox(width: 13),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Row(
                    children: [
                      Flexible(
                        child: Text(
                          c.name,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: EamaxPlayerTheme.body(14.5, color: EamaxPlayerColors.textPrimary, weight: FontWeight.w700),
                        ),
                      ),
                      if (!isFree) ...[
                        const SizedBox(width: 7),
                        EamaxPremiumBadge(isPremium: widget.isPremium),
                      ],
                    ],
                  ),
                  const SizedBox(height: 2),
                  Text(
                    RemoteConfigService.categoryLabel(c.category ?? 'Live TV'),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: EamaxPlayerTheme.body(11.5, color: EamaxPlayerColors.textHint),
                  ),
                ],
              ),
            ),
            const SizedBox(width: 8),
            if (isCurrent)
              const EamaxEqualizer(height: 16)
            else if (locked)
              Container(
                width: 34,
                height: 34,
                decoration: BoxDecoration(
                  color: EamaxPlayerColors.navy,
                  borderRadius: BorderRadius.circular(11),
                ),
                child: const Icon(Icons.lock_rounded, color: Colors.white, size: 16),
              )
            else
              Container(
                width: 34,
                height: 34,
                decoration: BoxDecoration(
                  color: EamaxPlayerColors.section,
                  borderRadius: BorderRadius.circular(11),
                  boxShadow: EamaxPlayerColors.shadow(blur: 16, y: 8, opacity: 0.3),
                ),
                child: const Icon(Icons.play_arrow_rounded, color: EamaxPlayerColors.green, size: 20),
              ),
          ],
        ),
      ),
    );
  }
}

/// Audio language picker — Kiswahili / English.
class EamaxLanguagePickerSheet extends StatelessWidget {
  final List<String> languages;
  final String selected;

  const EamaxLanguagePickerSheet({
    super.key,
    required this.languages,
    required this.selected,
  });

  static const _labels = <String, String>{
    'sw': 'Kiswahili',
    'en': 'English',
  };

  static Future<String?> show(
    BuildContext context, {
    required List<String> languages,
    required String selected,
  }) {
    return showModalBottomSheet<String>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      barrierColor: const Color(0xFF06122A).withValues(alpha: 0.55),
      builder: (_) => EamaxLanguagePickerSheet(languages: languages, selected: selected),
    );
  }

  @override
  Widget build(BuildContext context) {
    final maxHeight = MediaQuery.sizeOf(context).height * 0.72;
    return SafeArea(
      child: Align(
        alignment: Alignment.bottomCenter,
        child: ConstrainedBox(
          constraints: BoxConstraints(maxHeight: maxHeight),
          child: Container(
            width: double.infinity,
            padding: EdgeInsets.fromLTRB(20, 10, 20, 16 + MediaQuery.paddingOf(context).bottom),
            decoration: const BoxDecoration(
              color: EamaxPlayerColors.bg,
              borderRadius: BorderRadius.vertical(top: Radius.circular(28)),
            ),
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Center(
                    child: Container(
                      width: 42,
                      height: 5,
                      margin: const EdgeInsets.only(bottom: 14),
                      decoration: BoxDecoration(
                        color: EamaxPlayerColors.navyMid.withValues(alpha: 0.45),
                        borderRadius: BorderRadius.circular(3),
                      ),
                    ),
                  ),
                  Text('Badili Lugha', style: EamaxPlayerTheme.heading(19)),
                  const SizedBox(height: 4),
                  Text(
                    'Kiswahili au English pekee',
                    style: EamaxPlayerTheme.body(12, color: EamaxPlayerColors.textHint, weight: FontWeight.w600),
                  ),
                  const SizedBox(height: 16),
                  ...languages.map((code) {
                    final active = code == selected;
                    final label = _labels[code] ?? code.toUpperCase();
                    return Padding(
                      padding: const EdgeInsets.only(bottom: 10),
                      child: Material(
                        color: Colors.transparent,
                        child: InkWell(
                          onTap: () => Navigator.of(context).pop(code),
                          borderRadius: BorderRadius.circular(16),
                          child: Container(
                            width: double.infinity,
                            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
                            decoration: BoxDecoration(
                              color: active
                                  ? EamaxPlayerColors.green.withValues(alpha: 0.10)
                                  : EamaxPlayerColors.section,
                              borderRadius: BorderRadius.circular(16),
                              border: Border.all(
                                color: active
                                    ? EamaxPlayerColors.green.withValues(alpha: 0.45)
                                    : Colors.transparent,
                                width: 1.5,
                              ),
                            ),
                            child: Row(
                              children: [
                                Icon(
                                  Icons.translate_rounded,
                                  color: active ? EamaxPlayerColors.green : EamaxPlayerColors.navyMid,
                                  size: 22,
                                ),
                                const SizedBox(width: 12),
                                Expanded(
                                  child: Text(
                                    label,
                                    style: EamaxPlayerTheme.body(15, color: EamaxPlayerColors.textPrimary, weight: FontWeight.w700),
                                  ),
                                ),
                                if (active)
                                  const Icon(Icons.check_circle_rounded, color: EamaxPlayerColors.green, size: 22)
                                else
                                  Icon(
                                    Icons.circle_outlined,
                                    color: EamaxPlayerColors.textHint.withValues(alpha: 0.5),
                                    size: 22,
                                  ),
                              ],
                            ),
                          ),
                        ),
                      ),
                    );
                  }),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Stream quality picker for EaMax Player.
class EamaxQualityPickerSheet extends StatelessWidget {
  final List<String> qualities;
  final String selected;

  const EamaxQualityPickerSheet({
    super.key,
    required this.qualities,
    required this.selected,
  });

  static Future<String?> show(
    BuildContext context, {
    required List<String> qualities,
    required String selected,
  }) {
    return showModalBottomSheet<String>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      barrierColor: const Color(0xFF06122A).withValues(alpha: 0.55),
      builder: (_) => EamaxQualityPickerSheet(qualities: qualities, selected: selected),
    );
  }

  @override
  Widget build(BuildContext context) {
    final maxHeight = MediaQuery.sizeOf(context).height * 0.72;
    return SafeArea(
      child: Align(
        alignment: Alignment.bottomCenter,
        child: ConstrainedBox(
          constraints: BoxConstraints(maxHeight: maxHeight),
          child: Container(
            width: double.infinity,
            padding: EdgeInsets.fromLTRB(20, 10, 20, 16 + MediaQuery.paddingOf(context).bottom),
            decoration: const BoxDecoration(
              color: EamaxPlayerColors.bg,
              borderRadius: BorderRadius.vertical(top: Radius.circular(28)),
            ),
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Center(
                    child: Container(
                      width: 42,
                      height: 5,
                      margin: const EdgeInsets.only(bottom: 14),
                      decoration: BoxDecoration(
                        color: EamaxPlayerColors.navyMid.withValues(alpha: 0.45),
                        borderRadius: BorderRadius.circular(3),
                      ),
                    ),
                  ),
                  Text('Badili Ubora', style: EamaxPlayerTheme.heading(19)),
                  const SizedBox(height: 4),
                  Text(
                    '360p ndiyo chaguo-msingi. Inacheza bila kuruka ubora. Badilisha tu ukitaka.',
                    style: EamaxPlayerTheme.body(12, color: EamaxPlayerColors.textHint, weight: FontWeight.w600),
                  ),
                  const SizedBox(height: 16),
                  ...qualities.map((q) {
                    final active = q == selected;
                    final isDefault = q == '360p';
                    return Padding(
                      padding: const EdgeInsets.only(bottom: 10),
                      child: Material(
                        color: Colors.transparent,
                        child: InkWell(
                          onTap: () => Navigator.of(context).pop(q),
                          borderRadius: BorderRadius.circular(16),
                          child: Container(
                            width: double.infinity,
                            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
                            decoration: BoxDecoration(
                              color: active
                                  ? EamaxPlayerColors.green.withValues(alpha: 0.10)
                                  : EamaxPlayerColors.section,
                              borderRadius: BorderRadius.circular(16),
                              border: Border.all(
                                color: active
                                    ? EamaxPlayerColors.green.withValues(alpha: 0.45)
                                    : Colors.transparent,
                                width: 1.5,
                              ),
                            ),
                            child: Row(
                              children: [
                                Icon(
                                  Icons.high_quality_rounded,
                                  color: active ? EamaxPlayerColors.green : EamaxPlayerColors.navyMid,
                                  size: 22,
                                ),
                                const SizedBox(width: 12),
                                Expanded(
                                  child: Row(
                                    children: [
                                      Text(
                                        q,
                                        style: EamaxPlayerTheme.body(15, color: EamaxPlayerColors.textPrimary, weight: FontWeight.w700),
                                      ),
                                      if (isDefault) ...[
                                        const SizedBox(width: 8),
                                        Text(
                                          'chaguo-msingi',
                                          style: EamaxPlayerTheme.body(11, color: EamaxPlayerColors.textHint, weight: FontWeight.w600),
                                        ),
                                      ],
                                    ],
                                  ),
                                ),
                                if (active)
                                  const Icon(Icons.check_circle_rounded, color: EamaxPlayerColors.green, size: 22)
                                else
                                  Icon(
                                    Icons.circle_outlined,
                                    color: EamaxPlayerColors.textHint.withValues(alpha: 0.5),
                                    size: 22,
                                  ),
                              ],
                            ),
                          ),
                        ),
                      ),
                    );
                  }),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
