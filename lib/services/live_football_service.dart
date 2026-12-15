import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

/// Direct live-score & multi-day fixture fetcher (fallback when the backend
/// `/api/schedule/live` endpoint is unavailable or has no live-feed rows).
///
/// Covers CAF, East Africa, Europe top leagues & cups, and World leagues
/// with real-time scores, match minute, and official team/league crest icons.
class LiveFootballFallbackService {
  static const _timeout = Duration(seconds: 6);
  static const _eatOffset = Duration(hours: 3);
  static const _daysWindow = 6; // Today + next 6 days = 7 days

  static List<Map<String, dynamic>> _cache = const [];
  static DateTime? _cachedAt;
  static bool _hasLive = false;
  static Future<List<Map<String, dynamic>>>? _inFlight;

  static const _leagues = <_LeagueDef>[
    // East Africa / Tanzania priority
    _LeagueDef('ken.1', 'FKF Premier League', 'tanzania', 16, ['#15803D', '#052E16']),
    _LeagueDef('uga.1', 'Uganda Premier League', 'tanzania', 18, ['#CA8A04', '#713F12']),

    // CAF & Africa
    _LeagueDef('caf.champions', 'CAF Champions League', 'caf', 20, ['#D97706', '#78350F']),
    _LeagueDef('caf.confed', 'CAF Confederation Cup', 'caf', 22, ['#EA580C', '#7C2D12']),
    _LeagueDef('caf.nations', 'AFCON', 'caf', 24, ['#16A34A', '#166534']),
    _LeagueDef('caf.nations_qual', 'AFCON Qualifiers', 'caf', 26, ['#15803D', '#14532D']),
    _LeagueDef('fifa.worldq.caf', 'World Cup Qualifiers (CAF)', 'caf', 28, ['#059669', '#064E3B']),
    _LeagueDef('rsa.1', 'Betway Premiership', 'caf', 32, ['#0D9488', '#134E4A']),

    // Europe Elite
    _LeagueDef('uefa.champions', 'UEFA Champions League', 'europe', 40, ['#2563EB', '#1E3A8A']),
    _LeagueDef('eng.1', 'Premier League', 'europe', 42, ['#7C3AED', '#4C1D95']),
    _LeagueDef('esp.1', 'La Liga', 'europe', 44, ['#E8002D', '#7F1D1D']),
    _LeagueDef('ita.1', 'Serie A', 'europe', 46, ['#0284C7', '#0C4A6E']),
    _LeagueDef('ger.1', 'Bundesliga', 'europe', 48, ['#DC2626', '#7F1D1D']),
    _LeagueDef('fra.1', 'Ligue 1', 'europe', 50, ['#1D4ED8', '#1E3A8A']),
    _LeagueDef('uefa.europa', 'UEFA Europa League', 'europe', 52, ['#F97316', '#9A3412']),
    _LeagueDef('uefa.europa.conf', 'UEFA Conference League', 'europe', 54, ['#10B981', '#065F46']),
    _LeagueDef('eng.fa', 'FA Cup', 'europe', 56, ['#B91C1C', '#450A0A']),
    _LeagueDef('eng.league_cup', 'Carabao Cup', 'europe', 58, ['#0F766E', '#134E4A']),
    _LeagueDef('esp.copa_del_rey', 'Copa del Rey', 'europe', 60, ['#C2410C', '#7C2D12']),
    _LeagueDef('uefa.nations', 'UEFA Nations League', 'europe', 62, ['#1D4A82', '#2C6DB5']),
    _LeagueDef('por.1', 'Primeira Liga', 'europe', 64, ['#059669', '#064E3B']),
    _LeagueDef('ned.1', 'Eredivisie', 'europe', 66, ['#EA580C', '#7C2D12']),

    // World / Other Top Leagues
    _LeagueDef('fifa.world', 'FIFA World Cup', 'world', 70, ['#D97706', '#78350F']),
    _LeagueDef('fifa.friendly', 'International Friendly', 'world', 72, ['#2563EB', '#1E3A8A']),
    _LeagueDef('ksa.1', 'Saudi Pro League', 'world', 74, ['#16A34A', '#14532D']),
    _LeagueDef('usa.1', 'MLS', 'world', 76, ['#1D4A82', '#0F172A']),
    _LeagueDef('bra.1', 'Brasileirão', 'world', 78, ['#CA8A04', '#713F12']),
  ];

  static final _tzRx = RegExp(
    r'\b(simba|young africans|yanga|azam|singida|coastal union|namungo|tabora united|kagera sugar|jkt tanzania|kmc|dodoma jiji|mashujaa|fountain gate|pamba jiji|tanzania|taifa stars|nbc premier|ligi kuu)\b',
    caseSensitive: false,
  );

  static String _pad2(int n) => n.toString().padLeft(2, '0');

  static String _toEatYmd(DateTime utc) {
    final e = utc.add(_eatOffset);
    return '${e.year}${_pad2(e.month)}${_pad2(e.day)}';
  }

  static String _toEatIso(DateTime utc) {
    final e = utc.add(_eatOffset);
    return '${e.year}-${_pad2(e.month)}-${_pad2(e.day)}'
        'T${_pad2(e.hour)}:${_pad2(e.minute)}:${_pad2(e.second)}+03:00';
  }

  static Future<Map<String, dynamic>?> _getJson(String url) async {
    try {
      final res = await http
          .get(Uri.parse(url), headers: const {'Accept': 'application/json'})
          .timeout(_timeout);
      if (res.statusCode < 200 || res.statusCode >= 300) return null;
      final decoded = jsonDecode(res.body);
      return decoded is Map<String, dynamic> ? decoded : null;
    } catch (_) {
      return null;
    }
  }

  static Map<String, dynamic>? _parseEvent(
    Map<String, dynamic> ev,
    _LeagueDef lg,
    String leagueLogo,
  ) {
    final comps = ev['competitions'];
    if (comps is! List || comps.isEmpty || comps.first is! Map) return null;
    final comp = Map<String, dynamic>.from(comps.first as Map);
    final competitors = comp['competitors'];
    if (competitors is! List || competitors.length < 2) return null;

    Map<String, dynamic>? home;
    Map<String, dynamic>? away;
    for (final raw in competitors) {
      if (raw is! Map) continue;
      final m = Map<String, dynamic>.from(raw);
      if (m['homeAway'] == 'home') home = m;
      if (m['homeAway'] == 'away') away = m;
    }
    home ??= Map<String, dynamic>.from(competitors[0] as Map);
    away ??= Map<String, dynamic>.from(competitors[1] as Map);

    final homeTeam = home['team'] is Map ? Map<String, dynamic>.from(home['team'] as Map) : const <String, dynamic>{};
    final awayTeam = away['team'] is Map ? Map<String, dynamic>.from(away['team'] as Map) : const <String, dynamic>{};

    final team1 = (homeTeam['shortDisplayName'] ?? homeTeam['displayName'] ?? homeTeam['name'] ?? '').toString().trim();
    final team2 = (awayTeam['shortDisplayName'] ?? awayTeam['displayName'] ?? awayTeam['name'] ?? '').toString().trim();
    if (team1.isEmpty || team2.isEmpty) return null;

    final rawDate = (comp['date'] ?? ev['date'] ?? '').toString().trim();
    final dtUtc = DateTime.tryParse(rawDate)?.toUtc();
    if (dtUtc == null) return null;

    final statusObj = (comp['status'] ?? ev['status']) is Map
        ? Map<String, dynamic>.from((comp['status'] ?? ev['status']) as Map)
        : const <String, dynamic>{};
    final typeObj = statusObj['type'] is Map
        ? Map<String, dynamic>.from(statusObj['type'] as Map)
        : const <String, dynamic>{};

    final state = (typeObj['state'] ?? '').toString().toLowerCase();
    final completed = typeObj['completed'] == true;
    final shortDetail = (typeObj['shortDetail'] ?? '').toString().trim();
    final detail = (typeObj['detail'] ?? '').toString().trim();
    final statusName = (typeObj['name'] ?? '').toString().toUpperCase();
    final displayClock = (statusObj['displayClock'] ?? '').toString().trim();

    var matchStatus = 'upcoming';
    var live = false;
    var matchMinute = '';

    if (state == 'in') {
      matchStatus = 'live';
      live = true;
      if (statusName.contains('HALFTIME') || shortDetail.toUpperCase() == 'HT') {
        matchMinute = 'HT';
      } else if (RegExp(r"^\d+(\+\d+)?'$").hasMatch(shortDetail)) {
        matchMinute = shortDetail;
      } else if (displayClock.isNotEmpty) {
        final mins = int.tryParse(displayClock.split(':').first);
        matchMinute = mins != null ? "$mins'" : (shortDetail.isNotEmpty ? shortDetail : 'LIVE');
      } else {
        matchMinute = shortDetail.isNotEmpty ? shortDetail : 'LIVE';
      }
    } else if (state == 'post' || completed) {
      matchStatus = 'finished';
      if (detail.toLowerCase().contains('pen')) {
        matchMinute = 'PEN';
      } else if (detail.toLowerCase().contains('extra') || shortDetail.toUpperCase().contains('AET')) {
        matchMinute = 'AET';
      } else {
        matchMinute = 'FT';
      }
    } else if (detail.toLowerCase().contains('postponed')) {
      matchStatus = 'postponed';
      matchMinute = 'PPD';
    }

    int? parseScore(dynamic v) {
      if (v == null) return null;
      if (v is int) return v;
      if (v is num) return v.toInt();
      return int.tryParse(v.toString().trim());
    }

    String extractLogo(Map<String, dynamic> t) {
      final direct = (t['logo'] ?? '').toString().trim();
      if (direct.isNotEmpty) return direct;
      final logos = t['logos'];
      if (logos is List && logos.isNotEmpty && logos.first is Map) {
        return ((logos.first as Map)['href'] ?? '').toString().trim();
      }
      return '';
    }

    final showScores = matchStatus == 'live' || matchStatus == 'finished';
    final homeLogo = extractLogo(homeTeam);
    final awayLogo = extractLogo(awayTeam);
    final venue = comp['venue'] is Map ? ((comp['venue'] as Map)['fullName'] ?? '').toString().trim() : '';

    final tzBoost = _tzRx.hasMatch('$team1 $team2 ${lg.name}');
    final effectiveGroup = tzBoost && lg.group != 'caf' ? 'tanzania' : lg.group;
    final effectivePriority = tzBoost ? (lg.priority < 12 ? lg.priority : 12) : lg.priority;

    return <String, dynamic>{
      'id': 'live-espn-${ev['id']}',
      'source': 'live_feed',
      'dateTime': _toEatIso(dtUtc),
      'kickoffUtc': dtUtc.toIso8601String(),
      'title': '$team1 vs $team2',
      'subtitle': lg.name,
      'league': lg.name,
      'leagueGroup': effectiveGroup,
      'leaguePriority': effectivePriority,
      'isTanzania': tzBoost,
      'leagueLogo': leagueLogo,
      'channel': '',
      'channelId': null,
      'imageUrl': leagueLogo.isNotEmpty ? leagueLogo : homeLogo,
      'team1': team1,
      'team2': team2,
      'homeLogo': homeLogo,
      'awayLogo': awayLogo,
      'homeScore': showScores ? parseScore(home['score']) : null,
      'awayScore': showScores ? parseScore(away['score']) : null,
      'matchStatus': matchStatus,
      'matchMinute': matchMinute,
      'venue': venue,
      'icon': 'sports_soccer_rounded',
      'live': live,
      'active': true,
      'gradient': lg.gradient,
    };
  }

  static Future<List<Map<String, dynamic>>> fetchFixtures({bool forceRefresh = false}) async {
    final now = DateTime.now();
    final ttl = _hasLive ? const Duration(seconds: 45) : const Duration(minutes: 3);
    if (!forceRefresh &&
        _cache.isNotEmpty &&
        _cachedAt != null &&
        now.difference(_cachedAt!) < ttl) {
      return _cache;
    }
    if (_inFlight != null) return _inFlight!;

    final future = _fetchAllFresh();
    _inFlight = future;
    try {
      return await future;
    } finally {
      if (identical(_inFlight, future)) _inFlight = null;
    }
  }

  static Future<List<Map<String, dynamic>>> _fetchAllFresh() async {
    try {
      final nowUtc = DateTime.now().toUtc();
      final todayYmd = _toEatYmd(nowUtc);
      final endYmd = _toEatYmd(nowUtc.add(const Duration(days: _daysWindow)));

      final leagueIdMap = <String, _MappedLeague>{};
      final allItems = <Map<String, dynamic>>[];

      // Fetch curated leagues in parallel
      final batches = await Future.wait(
        _leagues.map((lg) => _fetchLeague(lg, todayYmd, endYmd, leagueIdMap)),
      );
      for (final b in batches) {
        allItems.addAll(b);
      }

      // Catch-all live scoreboard for today (catches extra live cup/league games)
      final allToday = await _getJson(
        'https://site.api.espn.com/apis/site/v2/sports/soccer/all/scoreboard?dates=$todayYmd&limit=100',
      );
      if (allToday != null && allToday['events'] is List) {
        for (final raw in allToday['events'] as List) {
          if (raw is! Map) continue;
          final ev = Map<String, dynamic>.from(raw);
          final uid = (ev['uid'] ?? '').toString();
          final m = RegExp(r'~l:(\d+)~').firstMatch(uid);
          final lid = m?.group(1);
          final mapped = lid != null ? leagueIdMap[lid] : null;

          final statusState = ((ev['status'] as Map?)?['type'] as Map?)?['state']?.toString().toLowerCase() ?? '';
          if (mapped == null && statusState != 'in') continue;

          final def = mapped?.def ??
              const _LeagueDef('live', 'Live Football', 'world', 82, ['#1D4A82', '#2C6DB5']);
          final parsed = _parseEvent(ev, def, mapped?.logo ?? '');
          if (parsed != null) allItems.add(parsed);
        }
      }

      // Deduplicate by event id / team pair
      final deduped = <String, Map<String, dynamic>>{};
      for (final item in allItems) {
        final key = (item['id'] ?? '').toString();
        final existing = deduped[key];
        if (existing == null ||
            (item['live'] == true && existing['live'] != true) ||
            ((item['leaguePriority'] as int? ?? 50) < (existing['leaguePriority'] as int? ?? 50))) {
          deduped[key] = item;
        }
      }

      final result = deduped.values.toList();
      if (result.isNotEmpty) {
        _cache = result;
        _cachedAt = DateTime.now();
        _hasLive = result.any((x) => x['live'] == true);
      }
      return result.isNotEmpty ? result : _cache;
    } catch (e) {
      debugPrint('[LiveFootballFallback] fetch error: $e');
      return _cache;
    }
  }

  static Future<List<Map<String, dynamic>>> _fetchLeague(
    _LeagueDef lg,
    String todayYmd,
    String endYmd,
    Map<String, _MappedLeague> leagueIdMap,
  ) async {
    final base = 'https://site.api.espn.com/apis/site/v2/sports/soccer/${lg.slug}/scoreboard';
    final data = await _getJson(base);
    if (data == null) return const [];

    String leagueLogo = '';
    final leaguesList = data['leagues'];
    List<dynamic> calendar = const [];
    if (leaguesList is List && leaguesList.isNotEmpty && leaguesList.first is Map) {
      final info = Map<String, dynamic>.from(leaguesList.first as Map);
      final logos = info['logos'];
      if (logos is List && logos.isNotEmpty && logos.first is Map) {
        leagueLogo = ((logos.first as Map)['href'] ?? '').toString().trim();
      }
      final lid = info['id']?.toString();
      if (lid != null && lid.isNotEmpty) {
        leagueIdMap[lid] = _MappedLeague(lg, leagueLogo);
      }
      if (info['calendar'] is List) {
        calendar = info['calendar'] as List;
      }
    }

    final rawEvents = <Map<String, dynamic>>[];
    if (data['events'] is List) {
      for (final e in data['events'] as List) {
        if (e is Map) rawEvents.add(Map<String, dynamic>.from(e));
      }
    }

    final targetDays = <String>[];
    for (final entry in calendar) {
      final raw = entry is String
          ? entry
          : (entry is Map ? (entry['startDate'] ?? entry['value'] ?? '').toString() : '');
      if (raw.length < 10) continue;
      final ymd = raw.substring(0, 10).replaceAll('-', '');
      if (ymd.length == 8 && ymd.compareTo(todayYmd) >= 0 && ymd.compareTo(endYmd) <= 0) {
        if (!targetDays.contains(ymd)) targetDays.add(ymd);
      }
    }

    final datesToFetch = targetDays.take(4).toList();
    if (!datesToFetch.contains(todayYmd)) datesToFetch.insert(0, todayYmd);

    final dayPayloads = await Future.wait(
      datesToFetch.map((d) => _getJson('$base?dates=$d&limit=50')),
    );
    for (final p in dayPayloads) {
      if (p != null && p['events'] is List) {
        for (final e in p['events'] as List) {
          if (e is Map) rawEvents.add(Map<String, dynamic>.from(e));
        }
      }
    }

    final seen = <String>{};
    final out = <Map<String, dynamic>>[];
    for (final ev in rawEvents) {
      final id = (ev['id'] ?? '').toString();
      if (id.isEmpty || !seen.add(id)) continue;
      final parsed = _parseEvent(ev, lg, leagueLogo);
      if (parsed == null) continue;
      final evYmd = (parsed['dateTime'] ?? '').toString().substring(0, 10).replaceAll('-', '');
      if (parsed['live'] != true &&
          (evYmd.compareTo(todayYmd) < 0 || evYmd.compareTo(endYmd) > 0)) {
        continue;
      }
      out.add(parsed);
    }
    return out;
  }

  /// Merge server admin schedule rows with live fixtures when the server
  /// did not already include `live_feed` rows.
  static List<dynamic> mergeWithServerSchedule(
    List<dynamic> serverRows,
    List<Map<String, dynamic>> liveRows,
  ) {
    if (liveRows.isEmpty) return serverRows;

    String norm(String? s) => (s ?? '')
        .toLowerCase()
        .replaceAll(RegExp(r'\b(fc|sc|cf|ac|afc|club|united|utd|city)\b'), ' ')
        .replaceAll(RegExp(r'[^a-z0-9]+'), ' ')
        .trim();

    final usedLive = <String>{};
    final merged = <dynamic>[];

    for (final raw in serverRows) {
      if (raw is! Map) continue;
      final item = Map<String, dynamic>.from(raw);
      final day = (item['dateTime'] ?? '').toString().length >= 10
          ? (item['dateTime'] ?? '').toString().substring(0, 10)
          : '';
      final t1 = norm((item['team1'] ?? '').toString());
      final t2 = norm((item['team2'] ?? '').toString());

      Map<String, dynamic>? match;
      if (t1.isNotEmpty && t2.isNotEmpty) {
        for (final lv in liveRows) {
          final lid = (lv['id'] ?? '').toString();
          if (usedLive.contains(lid)) continue;
          final lvDay = (lv['dateTime'] ?? '').toString().substring(0, 10);
          if (day.isNotEmpty && day != lvDay) continue;
          final l1 = norm((lv['team1'] ?? '').toString());
          final l2 = norm((lv['team2'] ?? '').toString());
          if ((l1.contains(t1) || t1.contains(l1)) && (l2.contains(t2) || t2.contains(l2))) {
            match = lv;
            usedLive.add(lid);
            break;
          }
        }
      }

      if (match != null) {
        merged.add(<String, dynamic>{
          ...item,
          'source': 'admin_enriched',
          'league': match['league'],
          'leagueGroup': match['leagueGroup'],
          'leaguePriority': 5,
          'leagueLogo': match['leagueLogo'],
          'homeLogo': match['homeLogo'],
          'awayLogo': match['awayLogo'],
          'homeScore': match['homeScore'],
          'awayScore': match['awayScore'],
          'matchStatus': match['matchStatus'],
          'matchMinute': match['matchMinute'],
          'venue': match['venue'],
          'isTanzania': match['isTanzania'],
          'live': item['live'] == true || match['live'] == true,
        });
      } else {
        merged.add(item);
      }
    }

    for (final lv in liveRows) {
      if (!usedLive.contains((lv['id'] ?? '').toString())) {
        merged.add(lv);
      }
    }
    return merged;
  }
}

class _LeagueDef {
  const _LeagueDef(this.slug, this.name, this.group, this.priority, this.gradient);
  final String slug;
  final String name;
  final String group;
  final int priority;
  final List<String> gradient;
}

class _MappedLeague {
  const _MappedLeague(this.def, this.logo);
  final _LeagueDef def;
  final String logo;
}
