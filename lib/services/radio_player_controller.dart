import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/radio_station.dart';
import 'tanzania_radio_service.dart';

enum RadioPlaybackStatus { idle, buffering, playing, paused, error }

/// App-wide controller for Tanzania live radio streaming, favorites,
/// recently played history, sleep timer, and native Media3 audio bridge.
class RadioPlayerController extends ChangeNotifier {
  RadioPlayerController._() {
    _listenNativeEvents();
    unawaited(_hydrateLocalState());
  }

  static final RadioPlayerController instance = RadioPlayerController._();

  static const _methodChannel = MethodChannel('com.eamax/radio_player');
  static const _eventChannel = EventChannel('com.eamax/radio_player/events');
  static const _favoritesPrefsKey = 'eamax_radio_favorites_v1';
  static const _recentsPrefsKey = 'eamax_radio_recents_v1';

  StreamSubscription<dynamic>? _eventSub;
  Timer? _sleepTimer;

  List<RadioStation> _stations = const [];
  bool _loadingCatalog = false;
  bool _catalogLoadedOnce = false;
  String? _catalogError;

  RadioStation? _currentStation;
  List<RadioStation> _queue = const [];
  RadioPlaybackStatus _status = RadioPlaybackStatus.idle;
  String _nowPlaying = '';
  int _bitrateKbps = 0;
  String _errorMessage = '';
  double _volume = 1.0;
  bool _muted = false;

  Set<String> _favoriteIds = <String>{};
  List<String> _recentIds = <String>[];
  Duration? _sleepRemaining;

  List<RadioStation> get stations => _stations;
  bool get loadingCatalog => _loadingCatalog;
  bool get catalogLoadedOnce => _catalogLoadedOnce;
  String? get catalogError => _catalogError;

  RadioStation? get currentStation => _currentStation;
  RadioPlaybackStatus get status => _status;
  bool get isPlaying => _status == RadioPlaybackStatus.playing;
  bool get isBuffering => _status == RadioPlaybackStatus.buffering;
  bool get isPaused => _status == RadioPlaybackStatus.paused;
  bool get hasActiveStation => _currentStation != null && _status != RadioPlaybackStatus.idle;
  String get nowPlaying => _nowPlaying;
  int get bitrateKbps => _bitrateKbps;
  String get errorMessage => _errorMessage;
  double get volume => _volume;
  bool get muted => _muted;
  Set<String> get favoriteIds => _favoriteIds;
  Duration? get sleepRemaining => _sleepRemaining;

  bool isFavorite(String stationId) => _favoriteIds.contains(stationId);

  List<RadioStation> get favoriteStations {
    if (_favoriteIds.isEmpty) return const [];
    return _stations.where((s) => _favoriteIds.contains(s.id)).toList();
  }

  List<RadioStation> get recentStations {
    if (_recentIds.isEmpty || _stations.isEmpty) return const [];
    final byId = {for (final s in _stations) s.id: s};
    return [
      for (final id in _recentIds)
        if (byId.containsKey(id)) byId[id]!,
    ];
  }

  Future<void> _hydrateLocalState() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final favs = prefs.getStringList(_favoritesPrefsKey) ?? const [];
      final recs = prefs.getStringList(_recentsPrefsKey) ?? const [];
      _favoriteIds = favs.toSet();
      _recentIds = List<String>.from(recs);
    } catch (_) {}

    final cached = await TanzaniaRadioService.loadCached();
    if (cached.isNotEmpty) {
      _stations = cached;
      _catalogLoadedOnce = true;
    }
    notifyListeners();
  }

  /// Ensures all Tanzania radio stations are loaded (uses cache immediately, then syncs).
  Future<void> ensureCatalogLoaded({bool forceRefresh = false}) async {
    if (!forceRefresh && _stations.length > 20 && _catalogLoadedOnce) return;
    if (_loadingCatalog) return;

    _loadingCatalog = true;
    _catalogError = null;
    notifyListeners();

    try {
      final fresh = await TanzaniaRadioService.fetchStations(forceRefresh: forceRefresh);
      if (fresh.isNotEmpty) {
        _stations = fresh;
        _catalogLoadedOnce = true;
        _catalogError = null;
      }
    } catch (e) {
      _catalogError = 'Imeshindwa kupakia vituo vya redio';
      debugPrint('[RadioPlayerController] catalog load failed: $e');
    } finally {
      _loadingCatalog = false;
      notifyListeners();
    }
  }

  void _listenNativeEvents() {
    if (kIsWeb) return;
    try {
      _eventSub = _eventChannel.receiveBroadcastStream().listen(
        (dynamic raw) {
          if (raw is! Map) return;
          final stateStr = (raw['state'] ?? '').toString().toLowerCase();
          final stationId = (raw['stationId'] ?? '').toString();
          final nowPlaying = (raw['nowPlaying'] ?? '').toString().trim();
          final error = (raw['error'] ?? '').toString().trim();
          final bitrate = (raw['bitrateKbps'] as num?)?.toInt() ?? 0;

          if (_currentStation != null &&
              stationId.isNotEmpty &&
              stationId != _currentStation!.id) {
            return;
          }

          final nextStatus = switch (stateStr) {
            'playing' => RadioPlaybackStatus.playing,
            'buffering' => RadioPlaybackStatus.buffering,
            'paused' => RadioPlaybackStatus.paused,
            'error' => RadioPlaybackStatus.error,
            _ => RadioPlaybackStatus.idle,
          };

          var changed = false;
          if (_status != nextStatus) {
            _status = nextStatus;
            changed = true;
          }
          if (nowPlaying != _nowPlaying) {
            _nowPlaying = nowPlaying;
            changed = true;
          }
          if (bitrate != _bitrateKbps) {
            _bitrateKbps = bitrate;
            changed = true;
          }
          if (error != _errorMessage) {
            _errorMessage = error;
            changed = true;
          }
          if (changed) notifyListeners();
        },
        onError: (_) {},
      );
    } catch (_) {}
  }

  Future<void> playStation(RadioStation station, {List<RadioStation>? queue}) async {
    if (queue != null && queue.isNotEmpty) {
      _queue = List<RadioStation>.from(queue);
    } else if (_queue.isEmpty && _stations.isNotEmpty) {
      _queue = List<RadioStation>.from(_stations);
    }

    // Tapping the currently active station toggles play/pause.
    if (_currentStation?.id == station.id) {
      if (_status == RadioPlaybackStatus.playing) {
        await pause();
        return;
      }
      if (_status == RadioPlaybackStatus.paused) {
        await resume();
        return;
      }
    }

    _currentStation = station;
    _status = RadioPlaybackStatus.buffering;
    _nowPlaying = '';
    _bitrateKbps = 0;
    _errorMessage = '';
    _recordRecent(station.id);
    notifyListeners();

    if (kIsWeb) {
      _status = RadioPlaybackStatus.error;
      _errorMessage = 'Redio inapatikana kwenye app ya simu (Android).';
      notifyListeners();
      return;
    }

    try {
      await _methodChannel.invokeMethod<bool>('play', {
        'url': station.streamUrl,
        'stationId': station.id,
        'title': station.name,
      });
    } on MissingPluginException {
      _status = RadioPlaybackStatus.error;
      _errorMessage = 'Kicheza redio hakijawashwa kwenye kifaa hiki.';
      notifyListeners();
    } catch (_) {
      _status = RadioPlaybackStatus.error;
      _errorMessage = 'Imeshindwa kuunganisha kituo hiki. Jaribu tena.';
      notifyListeners();
    }
  }

  Future<void> pause() async {
    if (_currentStation == null) return;
    _status = RadioPlaybackStatus.paused;
    notifyListeners();
    if (kIsWeb) return;
    try {
      await _methodChannel.invokeMethod<bool>('pause');
    } catch (_) {}
  }

  Future<void> resume() async {
    final st = _currentStation;
    if (st == null) return;
    _status = RadioPlaybackStatus.buffering;
    _errorMessage = '';
    notifyListeners();
    if (kIsWeb) return;
    try {
      await _methodChannel.invokeMethod<bool>('resume');
    } catch (_) {
      await playStation(st);
    }
  }

  Future<void> togglePlayPause() async {
    if (_currentStation == null) return;
    if (_status == RadioPlaybackStatus.playing || _status == RadioPlaybackStatus.buffering) {
      await pause();
    } else if (_status == RadioPlaybackStatus.error) {
      final st = _currentStation!;
      _currentStation = null;
      await playStation(st);
    } else {
      await resume();
    }
  }

  Future<void> stop() async {
    cancelSleepTimer();
    _currentStation = null;
    _status = RadioPlaybackStatus.idle;
    _nowPlaying = '';
    _bitrateKbps = 0;
    _errorMessage = '';
    notifyListeners();
    if (kIsWeb) return;
    try {
      await _methodChannel.invokeMethod<bool>('stop');
    } catch (_) {}
  }

  /// Automatically pauses radio whenever a user opens a live TV channel.
  Future<void> pauseForExternalPlayback() async {
    if (_status == RadioPlaybackStatus.playing || _status == RadioPlaybackStatus.buffering) {
      await pause();
    }
  }

  Future<void> nextStation() async {
    final list = _queue.isNotEmpty ? _queue : _stations;
    if (list.isEmpty) return;
    final cur = _currentStation;
    if (cur == null) {
      await playStation(list.first, queue: list);
      return;
    }
    final idx = list.indexWhere((s) => s.id == cur.id);
    final next = list[(idx + 1) % list.length];
    await playStation(next, queue: list);
  }

  Future<void> previousStation() async {
    final list = _queue.isNotEmpty ? _queue : _stations;
    if (list.isEmpty) return;
    final cur = _currentStation;
    if (cur == null) {
      await playStation(list.first, queue: list);
      return;
    }
    final idx = list.indexWhere((s) => s.id == cur.id);
    final prevIdx = idx <= 0 ? list.length - 1 : idx - 1;
    await playStation(list[prevIdx], queue: list);
  }

  Future<void> toggleMute() async {
    _muted = !_muted;
    final target = _muted ? 0.0 : (_volume > 0.05 ? _volume : 1.0);
    notifyListeners();
    if (kIsWeb) return;
    try {
      await _methodChannel.invokeMethod<bool>('setVolume', {'volume': target});
    } catch (_) {}
  }

  Future<void> setVolume(double value) async {
    _volume = value.clamp(0.0, 1.0);
    _muted = _volume <= 0.001;
    notifyListeners();
    if (kIsWeb) return;
    try {
      await _methodChannel.invokeMethod<bool>('setVolume', {'volume': _volume});
    } catch (_) {}
  }

  Future<void> toggleFavorite(RadioStation station) async {
    final next = Set<String>.from(_favoriteIds);
    if (!next.add(station.id)) {
      next.remove(station.id);
    }
    _favoriteIds = next;
    notifyListeners();
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setStringList(_favoritesPrefsKey, _favoriteIds.toList());
    } catch (_) {}
  }

  void _recordRecent(String stationId) {
    final next = [stationId, ..._recentIds.where((id) => id != stationId)];
    if (next.length > 12) next.removeRange(12, next.length);
    _recentIds = next;
    unawaited(() async {
      try {
        final prefs = await SharedPreferences.getInstance();
        await prefs.setStringList(_recentsPrefsKey, _recentIds);
      } catch (_) {}
    }());
  }

  void setSleepTimer(Duration? duration) {
    _sleepTimer?.cancel();
    _sleepTimer = null;
    if (duration == null || duration.inSeconds <= 0) {
      _sleepRemaining = null;
      notifyListeners();
      return;
    }
    _sleepRemaining = duration;
    notifyListeners();
    _sleepTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      final rem = _sleepRemaining;
      if (rem == null || rem.inSeconds <= 1) {
        unawaited(stop());
      } else {
        _sleepRemaining = Duration(seconds: rem.inSeconds - 1);
        notifyListeners();
      }
    });
  }

  void cancelSleepTimer() {
    _sleepTimer?.cancel();
    _sleepTimer = null;
    if (_sleepRemaining != null) {
      _sleepRemaining = null;
      notifyListeners();
    }
  }

  @override
  void dispose() {
    _sleepTimer?.cancel();
    _eventSub?.cancel();
    super.dispose();
  }
}
