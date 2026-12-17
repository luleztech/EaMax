import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:provider/provider.dart';
import '../config/api.dart';
import '../config/payment_helpers.dart';
import '../models/carousel_slide.dart';
import '../models/channel_playback.dart';
import '../models/channel_ui.dart';
import '../models/schedule_item.dart';
import '../player/eamax_playback_source.dart';
import '../services/player_playback_service.dart';
import '../widgets/player/eamax_web_player.dart';
import '../screens/plans_tab.dart';
import '../screens/profile_screen.dart';
import '../screens/radios_tab.dart';
import '../screens/settings_screen.dart';
import '../services/home_data_cache.dart';
import '../services/ratiba_reminders.dart';
import '../services/remote_config_service.dart';
import '../services/user_id.dart';
import '../theme/app_theme.dart';
import '../widgets/channel_card.dart';
import '../widgets/channel_unavailable_modal.dart';
import '../screens/ratiba_tab.dart';
import 'home_tabs.dart';
import 'template_tabs.dart';

class _Genre {
  const _Genre(this.name, this.key, this.iconStr, this.color);
  final String name;
  final String key;
  final String iconStr;
  final Color color;
}

const _movieGenres = [
  _Genre('Tamthilia', 'tamthilia', 'movie', Color(0xFFEC4899)),
  _Genre('Filamu', 'movies', 'movie', Color(0xFF3B82F6)),
  _Genre('Wanyama', 'wanyama', 'movie', Color(0xFF10B981)),
  _Genre('Katuni', 'katuni', 'movie', Color(0xFFF59E0B)),
  _Genre('Sayansi', 'sayansi', 'movie', Color(0xFF8B5CF6)),
];

const _homeLoadTimeout = Duration(seconds: 30);
const _homeRequestTimeout = Duration(seconds: 30);
const _homeReloadDebounce = Duration(seconds: 25);

int _colorByte(double component) =>
    (component * 255).round().clamp(0, 255).toInt();

String _hexColor(Color c) =>
    '#${_colorByte(c.r).toRadixString(16).padLeft(2, '0')}${_colorByte(c.g).toRadixString(16).padLeft(2, '0')}${_colorByte(c.b).toRadixString(16).padLeft(2, '0')}';

Color _parseHex(String? s, Color fallback) {
  if (s == null || s.isEmpty) return fallback;
  var x = s.replaceFirst('#', '');
  if (x.length == 6) x = 'FF$x';
  try {
    return Color(int.parse(x, radix: 16));
  } catch (_) {
    return fallback;
  }
}

class CombinedHome extends StatefulWidget {
  const CombinedHome({
    super.key,
    required this.isPremium,
    this.subscriptionEndDate,
    required this.channelsPremiumOnly,
    required this.userPoints,
    required this.onWatchAd,
    required this.onPointsRefresh,
    required this.onPaymentSuccess,
    required this.onPaymentsActiveChange,
    required this.syncPremiumSetting,
    this.externalTabIndex = 0,
    this.onRefreshingChange,
  });

  final int externalTabIndex;
  final bool isPremium;
  final DateTime? subscriptionEndDate;
  final bool channelsPremiumOnly;
  final int userPoints;
  final VoidCallback onWatchAd;
  final Future<void> Function() onPointsRefresh;
  final PremiumUnlockCallback onPaymentSuccess;
  final void Function(bool active) onPaymentsActiveChange;
  /// Refetch channels-premium-only mode (must run when connectivity returns; cached in parent).
  final Future<void> Function() syncPremiumSetting;
  final ValueChanged<bool>? onRefreshingChange;

  @override
  State<CombinedHome> createState() => CombinedHomeState();
}

class CombinedHomeState extends State<CombinedHome> with SingleTickerProviderStateMixin {
  late final AnimationController _glowCtrl;

  String _homeCategory = 'all';
  String _channelsCategory = 'all';
  List<CarouselSlide> _carousel = [];
  List<ChannelUi>? _orderedChannels;
  List<ChannelUi> _football = [];
  Map<String, List<ChannelUi>> _byCat = {
    for (final g in _movieGenres) g.key: [],
    'habari': [],
  };

  List<ScheduleItem> _schedule = [];
  bool _refreshing = false;
  bool _initialLoading = true;
  bool _channelsLoadFailed = false;
  DateTime? _lastRemoteReload;

  bool _unlockOpen = false;
  bool _insufficientOpen = false;
  ChannelUi? _selectedChannel;
  int _localPoints = 0;
  int? _loadingChannelId;
  // Cache getChannel() results for 5 minutes so repeated taps on the same channel
  // are instant without a network round-trip.
  final Map<int, Map<String, dynamic>> _channelDataCache = {};
  final Map<int, DateTime> _channelDataCacheTime = {};
  final Map<int, ChannelPlaybackBundle> _playbackCache = {};
  final Map<int, DateTime> _playbackCacheTime = {};

  @override
  void initState() {
    super.initState();
    _localPoints = widget.userPoints;
    _glowCtrl = AnimationController(vsync: this, duration: const Duration(seconds: 10))..repeat();
    RemoteConfigService.configVersion.addListener(_onRemoteConfigChanged);
    unawaited(_hydrateFromCache());
    _loadAll();
    getOrCreateUserId();
    onRatibaNotificationOpen = _onRatibaNotificationOpen;
    WidgetsBinding.instance.addPostFrameCallback((_) => _enforceTabAvailability());
  }

  void _onRatibaNotificationOpen(int? scheduleId, int? channelId) {
    ChannelUi? ch;
    if (channelId != null) {
      for (final c in _allChannels()) {
        if (c.id == channelId) {
          ch = c;
          break;
        }
      }
    }
    if (ch == null && scheduleId != null) {
      for (final s in _schedule) {
        if (s.id == scheduleId.toString()) {
          if (s.channelId != null) {
            for (final c in _allChannels()) {
              if (c.id == s.channelId) {
                ch = c;
                break;
              }
            }
          }
          break;
        }
      }
    }
    if (ch == null) {
      if (mounted) context.read<AppNav>().setTab(AppNav.ratiba);
      return;
    }
    unawaited(_openChannel(ch));
  }

  void _onRemoteConfigChanged() {
    if (!mounted) return;
    _playbackCache.clear();
    _playbackCacheTime.clear();
    _channelDataCache.clear();
    _channelDataCacheTime.clear();
    _enforceTabAvailability();
    unawaited(_loadChannels());
    setState(() {});
  }

  void _enforceTabAvailability() {
    final nav = context.read<AppNav>();
    final tab = nav.currentTab;
    if ((tab == AppNav.ratiba && !RemoteConfigService.ratibaTabEnabled) ||
        (tab == AppNav.plans && !RemoteConfigService.paymentsEnabled)) {
      nav.setTab(AppNav.home);
    }
  }

  void _showFeatureDisabledSnack(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(message), behavior: SnackBarBehavior.floating),
    );
  }

  Future<void> _hydrateFromCache() async {
    final rows = await HomeDataCache.loadChannels();
    final carouselRows = await HomeDataCache.loadCarousel();
    final cachedMatches = await HomeDataCache.loadMatches();
    if (!mounted) return;

    setState(() {
      if (rows != null && rows.isNotEmpty) {
        _applyChannelRows(rows);
      }
      if (carouselRows != null && carouselRows.isNotEmpty) {
        _carousel = _mapSlides(
          carouselRows,
          const [Color(0xFF14532D), Color(0xFF111827), Color(0xFF000000)],
        );
      }
      if (cachedMatches != null && cachedMatches.isNotEmpty) {
        _schedule = [
          for (var i = 0; i < cachedMatches.length; i++)
            if (cachedMatches[i] is Map)
              ScheduleItem.fromJson(Map<String, dynamic>.from(cachedMatches[i] as Map), index: i),
        ];
      }
      // Only cached channels dismiss the loading state — carousel alone must not
      // end shimmer before the channel list fetch completes.
      if (rows != null && rows.isNotEmpty) {
        _initialLoading = false;
      }
    });
  }

  @override
  void dispose() {
    if (identical(onRatibaNotificationOpen, _onRatibaNotificationOpen)) {
      onRatibaNotificationOpen = null;
    }
    RemoteConfigService.configVersion.removeListener(_onRemoteConfigChanged);
    _glowCtrl.dispose();
    super.dispose();
  }

  List<ChannelUi> _allChannels() {
    final ordered = _orderedChannels;
    if (ordered != null && ordered.isNotEmpty) return ordered;
    return [
      ..._football,
      ..._byCat.values.expand((list) => list),
    ];
  }

  @override
  void didUpdateWidget(covariant CombinedHome oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.userPoints != widget.userPoints) {
      _localPoints = widget.userPoints;
    }
  }

  void openPaymentsTab() {
    if (!RemoteConfigService.paymentsEnabled) {
      _showFeatureDisabledSnack('Malipo yamezimwa kwa muda. Jaribu tena baadaye.');
      return;
    }
    context.read<AppNav>().setTab(AppNav.plans);
  }

  void _viewAllChannels(String category) {
    setState(() => _channelsCategory = category);
    context.read<AppNav>().setTab(AppNav.channels);
  }

  bool _lockedForViewer(ChannelUi ch) => channelLockedForViewer(
        ch,
        isPremium: widget.isPremium,
        channelsPremiumOnly: widget.channelsPremiumOnly,
      );

  bool _freeInCatalog(ChannelUi ch) => ch.isFreeForCatalog(widget.channelsPremiumOnly);

  Future<void> _loadAll() async {
    if (mounted) setState(() => _channelsLoadFailed = false);
    try {
      unawaited(widget.syncPremiumSetting().catchError((_) {}));
      // Channels first — carousel/matches must not starve or timeout the catalog fetch.
      await _loadChannels();
      if (!mounted) return;
      await Future.wait([
        _loadSlides().catchError((_) {}),
        _loadMatches().catchError((_) {}),
      ]).timeout(_homeLoadTimeout, onTimeout: () => <void>[]);
    } finally {
      if (mounted) setState(() => _initialLoading = false);
    }
  }

  List<CarouselSlide> _mapSlides(List<dynamic> data, List<Color> defGrad) {
    if (data.isEmpty) return [];
    return data.map((slide) {
      final m = Map<String, dynamic>.from(slide as Map);
      return CarouselSlide(
        title: m['title']?.toString(),
        subtitle: m['subtitle']?.toString(),
        badge: m['badge']?.toString(),
        imageUrl: m['image_url']?.toString(),
        videoUrl: m['video_url']?.toString(),
        id: (m['id'] as num?)?.toInt(),
        gradient: [
          _parseHex(m['gradient_start']?.toString(), defGrad[0]),
          _parseHex(m['gradient_mid']?.toString(), defGrad[1]),
          _parseHex(m['gradient_end']?.toString(), defGrad[2]),
        ],
        info: m['info_text'] != null
            ? [CarouselInfoLine(text: m['info_text'].toString())]
            : [],
      );
    }).toList();
  }

  Future<void> _loadSlides() async {
    final football = await settingsApi.getCarouselSlides(
      'football',
      timeout: _homeRequestTimeout,
    );
    final movies = await settingsApi.getCarouselSlides(
      'movies',
      timeout: _homeRequestTimeout,
    );
    if (!mounted) return;
    final slides = [
      ..._mapSlides(football, const [Color(0xFF14532D), Color(0xFF111827), Color(0xFF000000)]),
      ..._mapSlides(movies, const [Color(0xFF581C87), Color(0xFF111827), Color(0xFF000000)]),
    ];
    setState(() => _carousel = slides);
    if (slides.isNotEmpty) {
      unawaited(HomeDataCache.saveCarousel(
        slides
            .map((s) => {
                  'title': s.title,
                  'subtitle': s.subtitle,
                  'badge': s.badge,
                  'image_url': s.imageUrl,
                  'video_url': s.videoUrl,
                  'id': s.id,
                  'gradient_start': _hexColor(s.gradient[0]),
                  'gradient_mid': _hexColor(s.gradient[1]),
                  'gradient_end': _hexColor(s.gradient[2]),
                  'info_text': s.info.isNotEmpty ? s.info.first.text : null,
                })
            .toList(),
      ));
    }
  }

  int _channelSortKey(Map<String, dynamic> ch) {
    final raw = ch['sort_order'] ?? ch['sortOrder'] ?? ch['id'];
    if (raw is num) return raw.toInt();
    return int.tryParse('$raw') ?? (ch['id'] as num?)?.toInt() ?? 0;
  }

  int? _parseChannelId(dynamic idRaw) {
    if (idRaw is num) return idRaw.toInt();
    return int.tryParse('$idRaw');
  }

  void _applyChannelRows(List<Map<String, dynamic>> rows) {
    final sortedRows = List<Map<String, dynamic>>.from(rows)
      ..sort((a, b) {
        final c = _channelSortKey(a).compareTo(_channelSortKey(b));
        if (c != 0) return c;
        return ((a['id'] as num?) ?? 0).compareTo((b['id'] as num?) ?? 0);
      });

    final ordered = <ChannelUi>[];
    final football = <ChannelUi>[];
    final cat = {
      for (final g in _movieGenres) g.key: <ChannelUi>[],
    };
    cat['habari'] = [];

    for (final ch in sortedRows) {
      if (ch['is_active'] == false) continue;
      final id = _parseChannelId(ch['id']);
      if (id == null) continue;
      var category = (ch['category']?.toString() ?? '').toLowerCase();
      if (category == 'mpira') category = 'football';
      final pr = ch['pointsRequired'] ?? ch['points_required'];
      final points = pr is num ? pr.toInt() : int.tryParse('$pr') ?? 0;
      final unlock = ch['unlockToFree'] == true || ch['unlock_to_free'] == true;
      final mapped = ChannelUi(
        id: id,
        name: ch['name']?.toString() ?? '',
        streamUrl: ch['stream_url']?.toString(),
        thumbnailUrl: ch['thumbnail_url']?.toString(),
        thumbnailEmoji: ch['thumbnail_emoji']?.toString(),
        color: ch['color']?.toString() ?? '#22c55e',
        category: category,
        pointsRequired: points,
        unlockToFree: unlock,
        isLive: ch['is_active'] != false,
        icon: category == 'football' ? 'soccer' : (category == 'movies' ? 'movie' : 'television'),
        apiRow: Map<String, dynamic>.from(ch),
      );
      ordered.add(mapped);
      if (category == 'football') {
        football.add(mapped);
      } else if (cat.containsKey(category)) {
        cat[category]!.add(mapped);
      } else {
        cat['habari']!.add(mapped);
      }
    }

    _orderedChannels = ordered;
    _football = football;
    _byCat = cat;
  }

  Future<void> _loadChannels() async {
    try {
      final all = await channelsApi.getChannels(timeout: _homeRequestTimeout);
      if (!mounted) return;
      if (all.isEmpty) {
        setState(() => _channelsLoadFailed = _allChannels().isEmpty);
        return;
      }
      final rows = all.map((raw) => Map<String, dynamic>.from(raw as Map)).toList()
        ..sort((a, b) {
          final c = _channelSortKey(a).compareTo(_channelSortKey(b));
          if (c != 0) return c;
          return ((a['id'] as num?) ?? 0).compareTo((b['id'] as num?) ?? 0);
        });

      setState(() {
        _applyChannelRows(rows);
        _channelsLoadFailed = false;
      });
      unawaited(HomeDataCache.saveChannels(rows));
      // Prefetch ClearKey/license so the next tap opens with zero wait.
      unawaited(_warmPlaybackCaches());
    } catch (_) {
      if (mounted) {
        setState(() => _channelsLoadFailed = _allChannels().isEmpty);
      }
    }
  }

  Future<void> _loadMatches() async {
    final raw = await scheduleApi.getSchedule();
    if (!mounted) return;
    final parsed = <ScheduleItem>[
      for (var i = 0; i < raw.length; i++)
        if (raw[i] is Map)
          ScheduleItem.fromJson(Map<String, dynamic>.from(raw[i] as Map), index: i),
    ];
    setState(() => _schedule = parsed);
    if (raw.isNotEmpty) unawaited(HomeDataCache.saveMatches(raw));
    unawaited(resyncRatibaReminders(parsed));
  }

  /// Syncs admin channel mode + carousel + channels + matches (same as pull-to-refresh).
  void _setRefreshing(bool value) {
    if (_refreshing == value) return;
    setState(() => _refreshing = value);
    widget.onRefreshingChange?.call(value);
  }

  /// Syncs admin channel mode + carousel + channels + matches (same as pull-to-refresh).
  Future<void> reloadRemoteData({bool force = false}) async {
    final now = DateTime.now();
    if (!force &&
        _lastRemoteReload != null &&
        now.difference(_lastRemoteReload!) < _homeReloadDebounce) {
      return;
    }
    _lastRemoteReload = now;
    _setRefreshing(true);
    _channelDataCache.clear();
    _channelDataCacheTime.clear();
    _playbackCache.clear();
    _playbackCacheTime.clear();
    if (mounted) setState(() => _channelsLoadFailed = false);
    try {
      unawaited(widget.syncPremiumSetting().catchError((_) {}));
      await _loadChannels();
      if (!mounted) return;
      await Future.wait([
        _loadSlides().catchError((_) {}),
        _loadMatches().catchError((_) {}),
      ]).timeout(_homeLoadTimeout, onTimeout: () => <void>[]);
    } finally {
      if (mounted) _setRefreshing(false);
    }
  }

  Future<void> _onRefresh() => reloadRemoteData(force: true);

  Future<void> _refreshPoints() async {
    final uid = await getStoredUserId();
    if (uid == null) return;
    try {
      final u = await userApi.getUser(uid);
      if (!mounted) return;
      setState(() => _localPoints = (u['points'] as num?)?.toInt() ?? 0);
    } catch (_) {}
  }

  /// Resolves a channel for the in-player channel switcher without leaving EaMax Player.
  Future<EamaxPlaybackSource?> _resolveChannelForSwitcher(ChannelUi ch) async {
    if (_isChannelDisabledByEmergency(ch.id)) return null;
    final warmPlayback = _playbackCache[ch.id];
    final warmAge = _playbackCacheTime[ch.id];
    if (warmPlayback != null &&
        warmPlayback.streams.isNotEmpty &&
        warmAge != null &&
        DateTime.now().difference(warmAge) < _channelCacheTtl) {
      final stream = warmPlayback.primary!;
      final backups = warmPlayback.streams.length > 1
          ? warmPlayback.streams.sublist(1)
          : const <PlaybackStream>[];
      return EamaxPlaybackSource.fromChannelUi(
        ch,
        channelData: warmPlayback.channelDataForStream(stream),
        fallbackStreams: backups,
        playbackEngineOverride: warmPlayback.effectiveEngine,
      );
    }

    final cachedData = _isCacheValid(ch.id) ? _channelDataCache[ch.id] : null;
    final quickData = cachedData ?? ch.apiRow;
    final quickUrl = _channelExternalUrl(ch, quickData);
    if (quickUrl.isNotEmpty) {
      unawaited(_prefetchPlaybackBundle(ch));
      return EamaxPlaybackSource.fromChannelUi(
        ch,
        channelData: quickData,
        playbackEngineOverride: _playbackEngineFromData(quickData),
      );
    }

    final playback = await _resolveChannelPlayback(ch);
    if (playback != null && playback.streams.isNotEmpty) {
      final stream = playback.primary!;
      final channelData = playback.channelDataForStream(stream);
      final backups = playback.streams.length > 1
          ? playback.streams.sublist(1)
          : const <PlaybackStream>[];
      _playbackCache[ch.id] = playback;
      _playbackCacheTime[ch.id] = DateTime.now();
      _channelDataCache[ch.id] = Map<String, dynamic>.from(channelData);
      _channelDataCacheTime[ch.id] = DateTime.now();
      return EamaxPlaybackSource.fromChannelUi(
        ch,
        channelData: channelData,
        fallbackStreams: backups,
        playbackEngineOverride: playback.effectiveEngine,
      );
    }

    final legacy = await _legacyChannelData(ch);
    final legacyUrl = _channelExternalUrl(ch, legacy);
    if (legacyUrl.isNotEmpty) {
      final data = legacy ?? ch.apiRow;
      return EamaxPlaybackSource.fromChannelUi(
        ch,
        channelData: data,
        playbackEngineOverride: _playbackEngineFromData(data),
      );
    }
    return null;
  }

  /// Opens playback inside EaMax Player.
  Future<void> _openVideoPlayback({
    required String url,
    String? channelName,
    String? subtitle,
    int? channelId,
    String? imageUrl,
    Map<String, dynamic>? channelData,
    List<PlaybackStream>? fallbackStreams,
    String? playbackEngineOverride,
    ChannelPlaybackBundle? playbackBundle,
  }) async {
    final effectiveUrl = playbackBundle?.primary?.url ?? url;
    final effectiveData = playbackBundle?.primary != null
        ? playbackBundle!.channelDataForStream(playbackBundle.primary!)
        : channelData;
    final effectiveBackups = playbackBundle != null && playbackBundle.streams.length > 1
        ? playbackBundle.streams.sublist(1)
        : fallbackStreams;
    final effectiveEngine = playbackBundle?.effectiveEngine ?? playbackEngineOverride;

    await PlayerPlaybackService.open(
      context: context,
      url: effectiveUrl,
      channelName: channelName,
      subtitle: subtitle,
      channelId: channelId,
      imageUrl: imageUrl,
      channelData: effectiveData,
      fallbackStreams: effectiveBackups,
      playbackEngineOverride: effectiveEngine,
      allChannels: _allChannels(),
      isPremium: widget.isPremium,
      channelsPremiumOnly: widget.channelsPremiumOnly,
      onOpenPayments: openPaymentsTab,
      onResolveChannel: _resolveChannelForSwitcher,
    );
  }

  String? _playbackEngineFromData(Map<String, dynamic>? data) {
    if (data == null) return null;
    final raw = data['effectiveEngine'] ??
        data['effective_engine'] ??
        data['playbackEngine'] ??
        data['playback_engine'];
    if (raw == null) return null;
    final e = raw.toString().trim();
    if (e.isEmpty || e == 'default' || e == 'global') return null;
    return e;
  }

  String _channelExternalUrl(ChannelUi ch, Map<String, dynamic>? channelData) {
    final rawUrl = channelData?['streamUrl'] ?? channelData?['stream_url'];
    final url = rawUrl != null && '$rawUrl'.trim().isNotEmpty
        ? '$rawUrl'.trim()
        : ch.streamUrl?.trim();
    return url ?? '';
  }

  String _extractAudioLanguage(Map<String, dynamic>? channelData) {
    final policy = RemoteConfigService.playerConfig;
    final fallback = policy.defaultLanguage == 'en' ? 'en' : 'sw';
    if (channelData == null) return fallback;
    final raw = channelData['audioLanguage'] ?? channelData['audio_language'];
    final lang = raw?.toString().trim().toLowerCase() ?? '';
    if (lang.isEmpty || lang == 'auto' || lang == 'default') return fallback;
    if (lang == 'sw' || lang == 'en') return lang;
    if (lang.startsWith('en')) return 'en';
    return fallback;
  }

  static const Duration _channelCacheTtl = Duration(minutes: 5);

  bool _isChannelDisabledByEmergency(int channelId) {
    final disabled =
        RemoteConfigService.cached?.emergency.disabledChannelIds ?? const [];
    return disabled.contains(channelId);
  }

  Future<ChannelPlaybackBundle?> _resolveChannelPlayback(ChannelUi ch) async {
    if (_isChannelDisabledByEmergency(ch.id)) return null;

    try {
      final playback = await channelsApi.getChannelPlayback(ch.id);
      if (playback.streams.isEmpty) return null;
      return playback;
    } catch (_) {
      return null;
    }
  }

  Future<Map<String, dynamic>?> _legacyChannelData(ChannelUi ch) async {
    if (_isCacheValid(ch.id) && _channelDataCache[ch.id] != null) {
      return Map<String, dynamic>.from(_channelDataCache[ch.id]!);
    }
    try {
      final data = await channelsApi.getChannel(ch.id);
      _channelDataCache[ch.id] = Map<String, dynamic>.from(data);
      _channelDataCacheTime[ch.id] = DateTime.now();
      return Map<String, dynamic>.from(data);
    } catch (_) {
      return null;
    }
  }

  Future<void> _prefetchPlaybackBundle(ChannelUi ch) async {
    if (_isChannelDisabledByEmergency(ch.id)) return;
    try {
      final playback = await _resolveChannelPlayback(ch);
      if (playback == null || playback.streams.isEmpty) return;
      final stream = playback.primary!;
      final channelData = playback.channelDataForStream(stream);
      _playbackCache[ch.id] = playback;
      _playbackCacheTime[ch.id] = DateTime.now();
      _channelDataCache[ch.id] = Map<String, dynamic>.from(channelData);
      _channelDataCacheTime[ch.id] = DateTime.now();
    } catch (_) {
      // Non-fatal — instant open already used list URL.
    }
  }

  /// True when list/cache still lacks ClearKey/license for a proxied/embed URL.
  bool _needsFreshPlaybackBundle(Map<String, dynamic>? data, String url) {
    final ck = (data?['drmClearKey'] ?? data?['drm_clear_key'] ?? '')
        .toString()
        .trim();
    if (ck.isNotEmpty) return false;
    final license =
        (data?['licenseUrl'] ?? data?['license_url'] ?? '').toString().trim();
    if (license.isNotEmpty) return false;
    final ul = url.toLowerCase();
    if (ul.contains('/api/channels/') && ul.contains('/play.')) return true;
    if (ul.contains('.php') || ul.contains('/embed')) return true;
    return false;
  }

  /// Background: fill ClearKey/license caches and warm TCP+TLS sockets while the user browses home.
  Future<void> _warmPlaybackCaches() async {
    unawaited(EamaxPlayerController.prewarmNative());
    final channels = _allChannels();
    final warmUrls = <String>[];
    final seenHosts = <String>{};
    for (final ch in channels) {
      final data = _isCacheValid(ch.id) ? _channelDataCache[ch.id] : ch.apiRow;
      final url = _channelExternalUrl(ch, data);
      if (url.isEmpty) continue;
      final host = Uri.tryParse(url.split('|').first)?.host.toLowerCase() ?? '';
      if (host.isNotEmpty && seenHosts.add(host)) {
        warmUrls.add(url);
        if (warmUrls.length >= 6) break;
      }
    }
    if (warmUrls.isNotEmpty) {
      unawaited(EamaxPlayerController.preconnectManyNative(warmUrls));
    }

    for (final ch in channels) {
      if (!mounted) return;
      final data = _isCacheValid(ch.id) ? _channelDataCache[ch.id] : ch.apiRow;
      final url = _channelExternalUrl(ch, data);
      if (url.isEmpty) continue;
      if (!_needsFreshPlaybackBundle(data, url)) continue;
      await _prefetchPlaybackBundle(ch);
      await Future<void>.delayed(const Duration(milliseconds: 40));
    }
  }

  /// Open the native player immediately — never await /playback on the tap path.
  /// Catalog (and background warm) should already carry ClearKey/license.
  Future<void> _instantOpenFromList(ChannelUi ch) async {
    final cachedData = _isCacheValid(ch.id) ? _channelDataCache[ch.id] : null;
    final quickData = cachedData ?? ch.apiRow;
    final quickUrl = _channelExternalUrl(ch, quickData);
    if (quickUrl.isEmpty) return;

    // Prefer a warm /playback cache when present (ClearKey already resolved).
    final warmPlayback = _playbackCache[ch.id];
    final warmAge = _playbackCacheTime[ch.id];
    if (warmPlayback != null &&
        warmPlayback.streams.isNotEmpty &&
        warmAge != null &&
        DateTime.now().difference(warmAge) < _channelCacheTtl) {
      final stream = warmPlayback.primary!;
      final channelData = warmPlayback.channelDataForStream(stream);
      await _openVideoPlayback(
        url: stream.url,
        channelName: ch.name,
        subtitle: RemoteConfigService.categoryLabel(ch.category ?? 'Live TV'),
        channelId: ch.id,
        imageUrl: ch.thumbnailUrl,
        channelData: channelData,
        playbackBundle: warmPlayback,
        playbackEngineOverride: _playbackEngineFromData(channelData),
      );
      return;
    }

    final channelData = quickData != null
        ? Map<String, dynamic>.from(quickData)
        : (ch.apiRow != null
            ? Map<String, dynamic>.from(ch.apiRow!)
            : <String, dynamic>{});

    await _openVideoPlayback(
      url: quickUrl,
      channelName: ch.name,
      subtitle: RemoteConfigService.categoryLabel(ch.category ?? 'Live TV'),
      channelId: ch.id,
      imageUrl: ch.thumbnailUrl,
      channelData: channelData,
      playbackEngineOverride: _playbackEngineFromData(channelData),
    );
    unawaited(_prefetchPlaybackBundle(ch));
  }

  Future<void> _launchChannelPlayback(ChannelUi ch) async {
    final cachedData = _isCacheValid(ch.id) ? _channelDataCache[ch.id] : null;
    final quickUrl = _channelExternalUrl(ch, cachedData ?? ch.apiRow);
    if (quickUrl.isNotEmpty) {
      await _instantOpenFromList(ch);
      return;
    }

    final playback = await _resolveChannelPlayback(ch);
    if (playback != null && playback.streams.isNotEmpty) {
      final stream = playback.primary!;
      final channelData = playback.channelDataForStream(stream);
      final enriched = ChannelPlaybackBundle(
        channelId: playback.channelId,
        name: playback.name,
        streams: playback.streams,
        playbackEngine: playback.playbackEngine,
        effectiveEngine: playback.effectiveEngine,
        audioLanguage: _extractAudioLanguage(channelData),
        streamType: playback.streamType,
        playerConfig: playback.playerConfig,
      );
      _channelDataCache[ch.id] = Map<String, dynamic>.from(channelData);
      _channelDataCacheTime[ch.id] = DateTime.now();
      await _openVideoPlayback(
        url: stream.url,
        channelName: ch.name,
        subtitle: RemoteConfigService.categoryLabel(ch.category ?? 'Live TV'),
        channelId: ch.id,
        imageUrl: ch.thumbnailUrl,
        channelData: channelData,
        playbackBundle: enriched,
      );
      return;
    }

    final legacy = await _legacyChannelData(ch);
    final legacyUrl = _channelExternalUrl(ch, legacy);
    if (legacyUrl.isNotEmpty && mounted) {
      final channelData = legacy ?? ch.apiRow;
      await _openVideoPlayback(
        url: legacyUrl,
        channelName: ch.name,
        subtitle: RemoteConfigService.categoryLabel(ch.category ?? 'Live TV'),
        channelId: ch.id,
        imageUrl: ch.thumbnailUrl,
        channelData: channelData,
        playbackEngineOverride: _playbackEngineFromData(channelData),
      );
      return;
    }

    if (mounted) await showChannelUnavailableModal(context);
  }

  bool _isCacheValid(int channelId) {
    final t = _channelDataCacheTime[channelId];
    return t != null && DateTime.now().difference(t) < _channelCacheTtl;
  }

  Future<void> _openChannel(ChannelUi ch) async {
    if (!RemoteConfigService.channelsEnabled) {
      _showFeatureDisabledSnack('Channels zimezimwa kwa muda. Jaribu tena baadaye.');
      return;
    }
    final canPlay = widget.isPremium ||
        (widget.channelsPremiumOnly ? ch.unlockToFree : ch.pointsRequired == 0);
    if (canPlay) {
      if (_isChannelDisabledByEmergency(ch.id)) {
        if (mounted) await showChannelUnavailableModal(context);
        return;
      }

      final quickUrl = _channelExternalUrl(ch, ch.apiRow);
      if (quickUrl.isNotEmpty) {
        try {
          await _instantOpenFromList(ch);
        } catch (_) {
          if (mounted) await showChannelUnavailableModal(context);
        }
        return;
      }

      setState(() => _loadingChannelId = ch.id);
      try {
        await _launchChannelPlayback(ch);
      } catch (_) {
        if (mounted) await showChannelUnavailableModal(context);
      } finally {
        if (mounted) setState(() => _loadingChannelId = null);
      }
      return;
    }
    if (RemoteConfigService.paymentsEnabled && mounted) {
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(SnackBar(content: Text('${ch.name} ni Premium. Lipia ili kutazama.')));
    }
    openPaymentsTab();
  }

  Future<void> _unlockFromModal() async {
    final ch = _selectedChannel;
    if (ch == null) return;
    final uid = await getOrCreateUserId();
    if (uid == null) return;
    try {
      await userApi.unlockChannel(uid, ch.id);
      await _refreshPoints();
      await widget.onPointsRefresh();
      setState(() {
        _unlockOpen = false;
        _selectedChannel = null;
      });
      setState(() => _loadingChannelId = ch.id);
      try {
        await _launchChannelPlayback(ch);
      } catch (_) {
        if (mounted) await showChannelUnavailableModal(context);
      } finally {
        if (mounted) setState(() => _loadingChannelId = null);
      }
    } catch (_) {
      setState(() {
        _unlockOpen = false;
        _insufficientOpen = true;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final tab = AppNav.normalizeTab(widget.externalTabIndex);
    // Scaffold.extendBody folds the bottom nav height into this inset.
    final bottomPad = MediaQuery.paddingOf(context).bottom;
    final channels = _allChannels();
    final channelsTab = tab == AppNav.home || tab == AppNav.channels;

    SchedulerBinding.instance.addPostFrameCallback((_) {
      widget.onPaymentsActiveChange(tab == AppNav.plans);
    });

    return Stack(
      fit: StackFit.expand,
      children: [
        const Positioned.fill(child: ColoredBox(color: Tpl.slate950)),
        if (!RemoteConfigService.channelsEnabled && channelsTab)
          _FeatureDisabledOverlay(
            title: 'Channels hazipatikani',
            message: 'Channels zimezimwa kwa muda na msimamizi.',
          )
        else
        Builder(
          builder: (context) {
            return Column(
              children: [
                Expanded(
                  child: MediaQuery.removePadding(
                    context: context,
                    removeTop: false,
                    child: IndexedStack(
                index: tab,
                children: [
                  TplHomeTab(
                    initialLoading: _initialLoading,
                    refreshing: _refreshing,
                    channelsLoadFailed: _channelsLoadFailed,
                    carousel: _carousel,
                    allChannels: channels,
                    category: _homeCategory,
                    onCategory: (k) => setState(() => _homeCategory = k),
                    onViewAll: _viewAllChannels,
                    lockedFor: _lockedForViewer,
                    isFree: _freeInCatalog,
                    onChannel: (ch) => unawaited(_openChannel(ch)),
                    onRefresh: _onRefresh,
                    bottomPad: bottomPad,
                    loadingChannelId: _loadingChannelId,
                  ),
                  RatibaTab(
                    schedule: _schedule,
                    channels: _allChannels(),
                    initialLoading: _initialLoading,
                    refreshing: _refreshing,
                    bottomPad: bottomPad,
                    onRefresh: _onRefresh,
                    isPremium: widget.isPremium,
                    channelsPremiumOnly: widget.channelsPremiumOnly,
                    onOpenChannel: (ch) => unawaited(_openChannel(ch)),
                    onRequirePremium: openPaymentsTab,
                    isActive: tab == AppNav.ratiba,
                    onOpenFootballChannels: () => _viewAllChannels('football'),
                    onScheduleUpdated: (items) {
                      if (mounted) setState(() => _schedule = items);
                    },
                  ),
                  ProfileScreen(
                    bottomPadding: bottomPad,
                    isActive: tab == AppNav.profile,
                    userPoints: widget.userPoints,
                    isPremium: widget.isPremium,
                    subscriptionEndDate: widget.subscriptionEndDate,
                    onWatchAd: widget.onWatchAd,
                    onPointsRefresh: widget.onPointsRefresh,
                    onOpenPayments: openPaymentsTab,
                    onPaymentSuccess: widget.onPaymentSuccess,
                    onOpenSettings: () {
                      Navigator.of(context).push<void>(
                        MaterialPageRoute(builder: (_) => const SettingsScreen()),
                      );
                    },
                  ),
                  TplChannelsTab(
                    initialLoading: _initialLoading,
                    refreshing: _refreshing,
                    channelsLoadFailed: _channelsLoadFailed,
                    allChannels: channels,
                    category: _channelsCategory,
                    onCategory: (k) => setState(() => _channelsCategory = k),
                    lockedFor: _lockedForViewer,
                    isFree: _freeInCatalog,
                    onChannel: (ch) => unawaited(_openChannel(ch)),
                    onRefresh: _onRefresh,
                    bottomPad: bottomPad,
                    loadingChannelId: _loadingChannelId,
                  ),
                  PlansTab(
                    isPremium: widget.isPremium,
                    subscriptionEndDate: widget.subscriptionEndDate,
                    onPaymentSuccess: widget.onPaymentSuccess,
                    onFinished: () => context.read<AppNav>().setTab(AppNav.home),
                    bottomPad: bottomPad,
                    isActive: tab == AppNav.plans,
                  ),
                  RadiosTab(
                    bottomPad: bottomPad,
                    isActive: tab == AppNav.radios,
                  ),
                ],
                    ),
                  ),
                ),
              ],
            );
          },
        ),
        if (_unlockOpen && _selectedChannel != null)
          UnlockChannelOverlay(
            channelName: _selectedChannel!.name,
            pointsRequired: _selectedChannel!.pointsRequired,
            currentPoints: _localPoints,
            channelsPremiumOnly: widget.channelsPremiumOnly,
            onClose: () => setState(() {
              _unlockOpen = false;
              _selectedChannel = null;
            }),
            onUnlock: _unlockFromModal,
            onWatchAd: () {
              setState(() {
                _unlockOpen = false;
              });
              widget.onWatchAd();
            },
            onPremium: () {
              setState(() => _unlockOpen = false);
              openPaymentsTab();
            },
          ),
        if (_insufficientOpen && _selectedChannel != null)
          InsufficientPointsOverlay(
            channelName: _selectedChannel!.name,
            pointsRequired: _selectedChannel!.pointsRequired,
            userPoints: _localPoints,
            channelsPremiumOnly: widget.channelsPremiumOnly,
            onClose: () => setState(() {
              _insufficientOpen = false;
              _selectedChannel = null;
            }),
            onWatchAd: widget.onWatchAd,
            onPremium: () {
              setState(() => _insufficientOpen = false);
              openPaymentsTab();
            },
            onPointsUpdated: () async {
              await _refreshPoints();
              await widget.onPointsRefresh();
              return _localPoints;
            },
          ),
      ],
    );
  }
}

class _FeatureDisabledOverlay extends StatelessWidget {
  const _FeatureDisabledOverlay({required this.title, required this.message});

  final String title;
  final String message;

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(32),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            const Icon(Icons.tv_off_outlined, size: 56, color: Color(0xFF6B7280)),
            const SizedBox(height: 16),
            Text(title, textAlign: TextAlign.center, style: const TextStyle(fontSize: 20, fontWeight: FontWeight.w800, color: Colors.white)),
            const SizedBox(height: 8),
            Text(message, textAlign: TextAlign.center, style: const TextStyle(fontSize: 14, color: Color(0xFF9CA3AF))),
          ],
        ),
      ),
    );
  }
}
