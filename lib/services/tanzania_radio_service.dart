import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

import '../config/api.dart';
import '../models/radio_station.dart';

/// Fetches and caches all Tanzania FM & online radio stations from
/// https://radio-tanzania.com/ (via EaMax backend `/api/radios` with direct
/// scraping fallback so all 220+ stations work immediately on any build).
class TanzaniaRadioService {
  static const _cacheKey = 'eamax_tz_radios_cache_v1';
  static const _cacheTtl = Duration(hours: 12);
  static const _sourceBase = 'https://radio-tanzania.com';
  static const _httpTimeout = Duration(seconds: 12);
  static const _maxPages = 8;

  static const _headers = <String, String>{
    'User-Agent':
        'Mozilla/5.0 (Linux; Android 14; Pixel 8) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/125.0.0.0 Mobile Safari/537.36',
    'Accept': 'text/html,application/xhtml+xml,application/json',
  };

  static List<RadioStation> _memoryCache = const [];
  static DateTime? _memoryCachedAt;
  static Future<List<RadioStation>>? _inFlight;

  /// Top popular Tanzania stations used as instant zero-latency seed if both
  /// cache and network are unavailable on first launch.
  static const List<RadioStation> seedStations = [
    RadioStation(
      id: '35938',
      name: 'Clouds FM',
      streamUrl: 'http://eu6.fastcast4u.com:5306/;',
      logoUrl: 'https://cdn.radoxo.com/images/tanzania/clouds-fm.webp',
      city: 'Dar es Salaam',
      frequency: '88.5 FM',
      meta: 'Dar es Salaam · 88.5 FM',
      pageUrl: 'https://radio-tanzania.com/311-clouds-fm.html',
      category: 'muziki',
      genres: ['muziki', 'habari'],
      rank: 1,
      featured: true,
    ),
    RadioStation(
      id: '35936',
      name: 'East Africa Radio',
      streamUrl: 'https://eatv.radioca.st/stream',
      logoUrl: 'https://cdn.radoxo.com/images/tanzania/east-africa-radio.webp',
      city: 'Dar es Salaam',
      frequency: '88.1 FM',
      meta: 'Dar es Salaam · 88.1 FM',
      pageUrl: 'https://radio-tanzania.com/307-east-africa-radio.html',
      category: 'muziki',
      genres: ['muziki', 'habari'],
      rank: 2,
      featured: true,
    ),
    RadioStation(
      id: '36062',
      name: 'Radio Free Africa',
      streamUrl: 'https://s3.radio.co/s8df0149e0/listen',
      logoUrl: 'https://cdn.radoxo.com/images/tanzania/radio-free-africa.webp',
      city: 'Dar es Salaam',
      frequency: '89.3 FM',
      meta: 'Dar es Salaam · 89.3 FM',
      pageUrl: 'https://radio-tanzania.com/566-radio-free-africa.html',
      category: 'habari',
      genres: ['habari', 'muziki'],
      rank: 3,
      featured: true,
    ),
    RadioStation(
      id: '35943',
      name: 'RadioOne',
      streamUrl: 'https://radioonetanzania.radioca.st/stream',
      logoUrl: 'https://cdn.radoxo.com/images/tanzania/radio-one.webp',
      city: 'Dar es Salaam',
      frequency: '89.7 FM',
      meta: 'Dar es Salaam · 89.7 FM',
      pageUrl: 'https://radio-tanzania.com/317-radioone.html',
      category: 'habari',
      genres: ['habari', 'michezo'],
      rank: 4,
      featured: true,
    ),
    RadioStation(
      id: '35953',
      name: 'Wasafi FM',
      streamUrl: 'https://radio.wasafimedia.co.tz/wasafi',
      logoUrl: 'https://cdn.radoxo.com/images/tanzania/wasafi-fm.webp',
      city: 'Dar es Salaam',
      frequency: '88.9 FM',
      meta: 'Dar es Salaam · 88.9 FM',
      pageUrl: 'https://radio-tanzania.com/336-wasafi-fm.html',
      category: 'muziki',
      genres: ['muziki', 'michezo'],
      rank: 5,
      featured: true,
    ),
    RadioStation(
      id: '61018',
      name: 'TBC Taifa',
      streamUrl: 'https://a7.asurahosting.com/listen/tbc_taifa/radio.mp3',
      logoUrl: 'https://cdn.radoxo.com/images/tanzania/tbc-taifa.webp',
      city: 'Dar es Salaam',
      frequency: '94.6 FM',
      meta: 'Dar es Salaam · 94.6 FM',
      pageUrl: 'https://radio-tanzania.com/61018-tbc-taifa.html',
      category: 'habari',
      genres: ['habari', 'michezo'],
      rank: 6,
      featured: true,
    ),
    RadioStation(
      id: '36037',
      name: 'Bongo FM',
      streamUrl: 'https://a7.asurahosting.com/listen/bongo_fm/radio.mp3',
      logoUrl: 'https://cdn.radoxo.com/images/tanzania/tbc-bongo-fm.webp',
      city: 'Dar es Salaam',
      frequency: '90.0 FM',
      meta: 'Dar es Salaam · 90.0 FM',
      pageUrl: 'https://radio-tanzania.com/519-bongo-fm.html',
      category: 'muziki',
      genres: ['muziki'],
      rank: 7,
      featured: true,
    ),
    RadioStation(
      id: '35935',
      name: 'Radio Maria Tanzania',
      streamUrl: 'https://dreamsiteradiocp2.com/proxy/rmtanzania2?mp=/stream',
      logoUrl: 'https://cdn.radoxo.com/images/tanzania/radio-maria.webp',
      city: 'Dar es Salaam',
      frequency: '89.1 FM',
      meta: 'Dar es Salaam · 89.1 FM',
      pageUrl: 'https://radio-tanzania.com/306-radio-maria.html',
      category: 'dini',
      genres: ['dini'],
      rank: 8,
      featured: true,
    ),
    RadioStation(
      id: '36065',
      name: 'UFM Radio',
      streamUrl: 'https://stream.zeno.fm/6n5d3a3un0hvv',
      logoUrl: 'https://cdn.radoxo.com/images/tanzania/ufm-radio.webp',
      city: 'Dar es Salaam',
      frequency: '107.3 FM',
      meta: 'Dar es Salaam · 107.3 FM',
      pageUrl: 'https://radio-tanzania.com/572-ufm-radio.html',
      category: 'habari',
      genres: ['habari', 'muziki'],
      rank: 9,
      featured: true,
    ),
    RadioStation(
      id: '35955',
      name: 'Jembe FM',
      streamUrl: 'https://cast3.asurahosting.com/proxy/jembemed/stream',
      logoUrl: 'https://cdn.radoxo.com/images/tanzania/jembe-fm.webp',
      city: 'Mwanza',
      frequency: '93.7 FM',
      meta: 'Mwanza · 93.7 FM',
      pageUrl: 'https://radio-tanzania.com/344-jembe-fm.html',
      category: 'muziki',
      genres: ['muziki', 'michezo'],
      rank: 10,
      featured: true,
    ),
  ];

  /// Loads persisted radio stations from disk for instant cold-start painting.
  static Future<List<RadioStation>> loadCached() async {
    if (_memoryCache.isNotEmpty) return _memoryCache;
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_cacheKey);
      if (raw == null || raw.isEmpty) return const [];
      final decoded = jsonDecode(raw);
      if (decoded is! Map<String, dynamic>) return const [];
      final list = decoded['stations'];
      if (list is! List || list.isEmpty) return const [];
      final stations = <RadioStation>[];
      for (var i = 0; i < list.length; i++) {
        if (list[i] is Map) {
          final st = RadioStation.fromJson(
            Map<String, dynamic>.from(list[i] as Map),
            fallbackRank: i + 1,
          );
          if (st.id.isNotEmpty && st.streamUrl.isNotEmpty) {
            stations.add(st);
          }
        }
      }
      if (stations.isNotEmpty) {
        _memoryCache = stations;
        final savedAt = DateTime.tryParse(decoded['savedAt']?.toString() ?? '');
        _memoryCachedAt = savedAt;
      }
      return stations;
    } catch (_) {
      return const [];
    }
  }

  static Future<void> _saveCache(List<RadioStation> stations) async {
    if (stations.isEmpty) return;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(
        _cacheKey,
        jsonEncode({
          'savedAt': DateTime.now().toIso8601String(),
          'stations': stations.map((s) => s.toJson()).toList(),
        }),
      );
    } catch (_) {}
  }

  /// Fetches the full Tanzania radio directory (220+ stations).
  static Future<List<RadioStation>> fetchStations({bool forceRefresh = false}) async {
    if (!forceRefresh &&
        _memoryCache.length > 20 &&
        _memoryCachedAt != null &&
        DateTime.now().difference(_memoryCachedAt!) < _cacheTtl) {
      return _memoryCache;
    }

    if (_inFlight != null) return _inFlight!;

    final future = _fetchFresh(forceRefresh: forceRefresh);
    _inFlight = future;
    try {
      return await future;
    } finally {
      if (identical(_inFlight, future)) _inFlight = null;
    }
  }

  static Future<List<RadioStation>> _fetchFresh({required bool forceRefresh}) async {
    // 1. Try EaMax backend `/api/radios` first (fast, single JSON response, pre-tagged genres).
    try {
      final serverStations = await radiosApi.getStations(forceRefresh: forceRefresh);
      if (serverStations.length >= 20) {
        _memoryCache = serverStations;
        _memoryCachedAt = DateTime.now();
        await _saveCache(serverStations);
        return serverStations;
      }
    } catch (e) {
      debugPrint('[TanzaniaRadioService] backend /api/radios fallback: $e');
    }

    // 2. Direct fallback from https://radio-tanzania.com/stations?page=1..N (works even before backend deploy).
    try {
      final directStations = await _scrapeDirectFromRadioTanzania();
      if (directStations.isNotEmpty) {
        _memoryCache = directStations;
        _memoryCachedAt = DateTime.now();
        await _saveCache(directStations);
        return directStations;
      }
    } catch (e) {
      debugPrint('[TanzaniaRadioService] direct radio-tanzania.com fetch failed: $e');
    }

    if (_memoryCache.isNotEmpty) return _memoryCache;
    final cached = await loadCached();
    if (cached.isNotEmpty) return cached;
    return seedStations;
  }

  static Future<String> _fetchHtml(String url) async {
    try {
      final res = await http.get(Uri.parse(url), headers: _headers).timeout(_httpTimeout);
      if (res.statusCode >= 200 && res.statusCode < 300) {
        return res.body;
      }
    } catch (_) {}
    return '';
  }

  static Future<List<RadioStation>> _scrapeDirectFromRadioTanzania() async {
    final firstBatchUrls = [
      for (var p = 1; p <= 6; p++)
        p == 1 ? '$_sourceBase/stations' : '$_sourceBase/stations?page=$p',
    ];
    final htmlPages = await Future.wait(firstBatchUrls.map(_fetchHtml));

    final seen = <String>{};
    final out = <RadioStation>[];

    int absorb(String html) {
      if (html.isEmpty) return 0;
      final parsed = parseStationsFromHtml(html, startRank: out.length + 1);
      var added = 0;
      for (final st in parsed) {
        if (seen.add(st.id)) {
          out.add(st);
          added++;
        }
      }
      return added;
    }

    var lastAdded = 0;
    for (final html in htmlPages) {
      lastAdded = absorb(html);
    }

    // Continue if radio-tanzania.com grows beyond 6 pages.
    if (lastAdded > 0) {
      for (var p = 7; p <= _maxPages; p++) {
        final html = await _fetchHtml('$_sourceBase/stations?page=$p');
        if (absorb(html) == 0) break;
      }
    }

    return out;
  }

  static String _decodeEntities(String raw) => raw
      .replaceAll('&amp;', '&')
      .replaceAll('&#039;', "'")
      .replaceAll('&apos;', "'")
      .replaceAll('&quot;', '"')
      .replaceAll('&lt;', '<')
      .replaceAll('&gt;', '>')
      .replaceAll('&middot;', '·')
      .replaceAll('&#183;', '·')
      .trim();

  static (String city, String frequency) _parseMeta(String meta) {
    final cleaned = _decodeEntities(meta);
    if (cleaned.isEmpty) return ('Tanzania', '');
    final parts = cleaned
        .split(RegExp(r'[·•|]'))
        .map((p) => p.trim())
        .where((p) => p.isNotEmpty)
        .toList();
    var city = '';
    var frequency = '';
    for (final p in parts) {
      if (RegExp(r'\b(fm|am|khz|mhz)\b', caseSensitive: false).hasMatch(p) ||
          RegExp(r'^\d+(\.\d+)?$').hasMatch(p)) {
        frequency = p;
      } else if (city.isEmpty) {
        city = p;
      }
    }
    return (city.isNotEmpty ? city : 'Tanzania', frequency);
  }

  static String inferCategory(String name) {
    final n = name.toLowerCase();
    if (RegExp(
      r"\b(quran|qur'an|islam|imaan|al-huda|alhuda|kheri|nuru|iqra|qiblaten|sauti ya quran|mufti)\b",
      caseSensitive: false,
    ).hasMatch(n)) {
      return 'kiislamu';
    }
    if (RegExp(
      r'\b(maria|injili|gospel|christ|bible|shalom|upendo|wapo|adventist|morning star|neema|tumaini|baraka|mungu|kanisa|praise|worship|bethel|elshadai|hosanna|safina|catholic|lutheran|faraja|habari njema|sauti ya matumaini|kweli)\b',
      caseSensitive: false,
    ).hasMatch(n)) {
      return 'dini';
    }
    if (RegExp(
      r'\b(sport|michezo|soka|goal|efm|e-fm|wasafi|clouds|crown)\b',
      caseSensitive: false,
    ).hasMatch(n)) {
      return 'michezo';
    }
    if (RegExp(
      r'\b(tbc|habari|news|radio one|radioone|radio free africa|capital|times|ufm|bbc|dw|voa|zbc|dodoma|parliament|bunge)\b',
      caseSensitive: false,
    ).hasMatch(n)) {
      return 'habari';
    }
    return 'muziki';
  }

  /// Parses `data-stream-url` station cards from a `radio-tanzania.com` HTML page.
  @visibleForTesting
  static List<RadioStation> parseStationsFromHtml(String html, {int startRank = 1}) {
    final tagRegex = RegExp(r'<[^>]+data-stream-url="([^"]*)"[^>]*>', caseSensitive: false);
    final results = <RadioStation>[];
    var rank = startRank;

    for (final m in tagRegex.allMatches(html)) {
      final tag = m.group(0) ?? '';
      String attr(String key) {
        final am = RegExp('$key="([^"]*)"', caseSensitive: false).firstMatch(tag);
        return _decodeEntities(am?.group(1) ?? '');
      }

      final streamUrl = attr('data-stream-url');
      final id = attr('data-id').isNotEmpty ? attr('data-id') : attr('data-station-id');
      final name = attr('data-title');
      if (id.isEmpty || name.isEmpty || streamUrl.isEmpty) continue;

      final logoUrl = attr('data-logo');
      final meta = attr('data-meta');
      final pageUrl = attr('data-href');
      final streamId = attr('data-stream-id');
      final (city, frequency) = _parseMeta(meta);
      final category = inferCategory(name);

      results.add(
        RadioStation(
          id: id,
          name: name,
          streamUrl: streamUrl,
          streamId: streamId,
          logoUrl: logoUrl,
          city: city,
          frequency: frequency,
          meta: meta.isNotEmpty ? meta : [city, frequency].where((s) => s.isNotEmpty).join(' · '),
          pageUrl: pageUrl,
          category: category,
          genres: [category],
          rank: rank,
          featured: rank <= 16,
        ),
      );
      rank++;
    }
    return results;
  }
}
