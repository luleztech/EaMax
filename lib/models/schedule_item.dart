import 'package:flutter/material.dart';

/// TV schedule & live football match row — matches `/api/schedule` and `/api/schedule/live`.
class ScheduleItem {
  final String id;
  final String time;
  final String ampm;
  final String title;
  final String subtitle;
  final IconData icon;
  final bool live;
  final List<Color> gradient;
  final String channel;
  final int? channelId;
  final String imageUrl;
  final String? team1;
  final String? team2;

  /// Calendar date in Tanzania (EAT) wall-clock numbers from the API.
  final DateTime? date;

  // Live football / scoreboard metadata (nullable backing fields keep hot-reload safe)
  final String? _source;
  final String? _league;
  final String? _leagueGroup;
  final int? _leaguePriority;
  final String? _leagueLogo;
  final String? _homeLogo;
  final String? _awayLogo;
  final int? homeScore;
  final int? awayScore;
  final String? _matchStatus;
  final String? _matchMinute;
  final String? _venue;
  final bool? _isTanzania;

  String get source => _source ?? 'admin';
  String get league => _league ?? '';
  String get leagueGroup => _leagueGroup ?? 'featured';
  int get leaguePriority => _leaguePriority ?? 50;
  String get leagueLogo => _leagueLogo ?? '';
  String get homeLogo => _homeLogo ?? '';
  String get awayLogo => _awayLogo ?? '';
  String get matchStatus => _matchStatus ?? (live ? 'live' : 'upcoming');
  String get matchMinute => _matchMinute ?? '';
  String get venue => _venue ?? '';
  bool get isTanzania => _isTanzania ?? false;

  const ScheduleItem({
    required this.id,
    required this.time,
    required this.ampm,
    required this.title,
    required this.subtitle,
    required this.icon,
    required this.live,
    required this.gradient,
    this.channel = '',
    this.channelId,
    this.imageUrl = '',
    this.team1,
    this.team2,
    this.date,
    String source = 'admin',
    String league = '',
    String leagueGroup = 'featured',
    int leaguePriority = 50,
    String leagueLogo = '',
    String homeLogo = '',
    String awayLogo = '',
    this.homeScore,
    this.awayScore,
    String matchStatus = 'upcoming',
    String matchMinute = '',
    String venue = '',
    bool isTanzania = false,
  })  : _source = source,
        _league = league,
        _leagueGroup = leagueGroup,
        _leaguePriority = leaguePriority,
        _leagueLogo = leagueLogo,
        _homeLogo = homeLogo,
        _awayLogo = awayLogo,
        _matchStatus = matchStatus,
        _matchMinute = matchMinute,
        _venue = venue,
        _isTanzania = isTanzania;

  bool get isMatch => (team1?.isNotEmpty ?? false) && (team2?.isNotEmpty ?? false);
  bool get isFromLiveFeed => source == 'live_feed';
  bool get isFinished => matchStatus == 'finished';
  bool get isLiveNow {
    if (isFinished) return false;
    if (isFromLiveFeed || source == 'admin_enriched') {
      return matchStatus == 'live' || live;
    }
    if (!live) return false;
    // Ignore stale manual DB items from past days that still have live=true.
    final d = date;
    if (d == null) return true;
    final eat = DateTime.now().toUtc().add(const Duration(hours: 3));
    final nowWall = DateTime(eat.year, eat.month, eat.day, eat.hour, eat.minute);
    return nowWall.difference(d).inHours.abs() <= 14;
  }
  bool get hasScore => homeScore != null && awayScore != null;

  String get kickoffFormatted {
    final d = date;
    if (d == null) return time;
    return '${d.hour.toString().padLeft(2, '0')}:${d.minute.toString().padLeft(2, '0')}';
  }

  /// True when EAT wall-clock has reached (or passed) the event start.
  bool get hasStarted {
    if (isFinished) return false;
    if (isLiveNow) return true;
    final d = date;
    if (d == null) return live;
    final utc = DateTime.now().toUtc();
    final eat = utc.add(const Duration(hours: 3));
    final nowWall = DateTime(eat.year, eat.month, eat.day, eat.hour, eat.minute);
    final eventWall = DateTime(d.year, d.month, d.day, d.hour, d.minute);
    return !nowWall.isBefore(eventWall);
  }

  bool get isClickableLive => isLiveNow || (!isFromLiveFeed && hasStarted);

  static String periodLabel(DateTime dt) {
    final h = dt.hour;
    if (h >= 5 && h < 12) return 'asubuhi';
    if (h >= 12 && h < 16) return 'mchana';
    if (h >= 16 && h < 19) return 'jioni';
    return 'usiku';
  }

  static IconData iconFromKey(String? key) {
    switch ((key ?? '').trim()) {
      case 'sports_soccer_rounded':
      case 'sports_soccer':
      case 'soccer':
        return Icons.sports_soccer_rounded;
      case 'movie_rounded':
      case 'movie':
        return Icons.movie_rounded;
      case 'sports_basketball_rounded':
        return Icons.sports_basketball_rounded;
      case 'newspaper_rounded':
      case 'newspaper':
        return Icons.newspaper_rounded;
      case 'music_note_rounded':
        return Icons.music_note_rounded;
      case 'live_tv_rounded':
      case 'live_tv':
      default:
        return Icons.live_tv_rounded;
    }
  }

  static List<Color> gradientFromJson(List<dynamic>? raw, {int index = 0}) {
    const fallbacks = [
      [Color(0xFFE8002D), Color(0xFF7F1D1D)],
      [Color(0xFF16A34A), Color(0xFF14532D)],
      [Color(0xFF2563EB), Color(0xFF1E3A8A)],
      [Color(0xFFF59E0B), Color(0xFF92400E)],
      [Color(0xFF7C3AED), Color(0xFF4C1D95)],
      [Color(0xFF1D4A82), Color(0xFF2C6DB5)],
    ];
    if (raw == null || raw.length < 2) {
      return fallbacks[index % fallbacks.length];
    }
    Color parse(dynamic v, Color fb) {
      final s = v?.toString().trim() ?? '';
      if (s.isEmpty) return fb;
      final hex = s.startsWith('#') ? s.substring(1) : s;
      if (hex.length != 6) return fb;
      try {
        return Color(int.parse(hex, radix: 16) + 0xFF000000);
      } catch (_) {
        return fb;
      }
    }

    final fb = fallbacks[index % fallbacks.length];
    return [parse(raw[0], fb[0]), parse(raw[1], fb[1])];
  }

  static int? _parseScore(dynamic v) {
    if (v == null) return null;
    if (v is int) return v;
    if (v is num) return v.toInt();
    return int.tryParse(v.toString().trim());
  }

  factory ScheduleItem.fromJson(Map<String, dynamic> json, {int index = 0}) {
    DateTime? dt;
    final kickoffUtcRaw = (json['kickoffUtc'] ?? '').toString().trim();
    if (kickoffUtcRaw.isNotEmpty) {
      try {
        final utc = DateTime.parse(kickoffUtcRaw).toUtc();
        final eat = utc.add(const Duration(hours: 3));
        dt = DateTime(eat.year, eat.month, eat.day, eat.hour, eat.minute);
      } catch (_) {
        dt = null;
      }
    }

    if (dt == null) {
      final rawDt = (json['dateTime'] ?? json['match_time'] ?? json['date'] ?? '').toString();
      try {
        if (rawDt.isNotEmpty) {
          final m = RegExp(r'^(\d{4})-(\d{2})-(\d{2})[T\s](\d{2}):(\d{2})').firstMatch(rawDt);
          if (m != null) {
            dt = DateTime(
              int.parse(m.group(1)!),
              int.parse(m.group(2)!),
              int.parse(m.group(3)!),
              int.parse(m.group(4)!),
              int.parse(m.group(5)!),
            );
          } else {
            dt = DateTime.parse(rawDt);
          }
        }
      } catch (_) {
        dt = null;
      }
    }

    final team1 = (json['team1'] ?? '').toString().trim();
    final team2 = (json['team2'] ?? '').toString().trim();
    var title = (json['title'] ?? '').toString().trim();
    if (title.isEmpty && team1.isNotEmpty && team2.isNotEmpty) {
      title = '$team1 vs $team2';
    }
    if (title.isEmpty) {
      title = (json['league'] ?? 'Mechi').toString();
    }

    final league = (json['league'] ?? '').toString().trim();
    var subtitle = (json['subtitle'] ?? '').toString().trim();
    if (subtitle.isEmpty) {
      subtitle = league;
    }
    final channel = (json['channel'] ?? json['channel_name'] ?? '').toString().trim();
    final displaySubtitle = [
      if (subtitle.isNotEmpty) subtitle,
      if (channel.isNotEmpty) channel,
    ].join(' · ');

    final channelIdRaw = json['channelId'] ?? json['channel_id'];
    final channelId = channelIdRaw == null ? null : int.tryParse(channelIdRaw.toString());
    final imageUrl = (json['imageUrl'] ?? json['image_url'] ?? '').toString().trim();
    final isLiveBool = json['live'] == true || json['is_live'] == true;
    final statusRaw = (json['matchStatus'] ?? '').toString().trim().toLowerCase();
    final matchStatus = statusRaw.isNotEmpty
        ? statusRaw
        : (isLiveBool ? 'live' : 'upcoming');

    return ScheduleItem(
      id: (json['id'] ?? '$title-${dt?.toIso8601String() ?? index}').toString(),
      time: dt != null ? '${dt.hour}' : '—',
      ampm: dt != null ? periodLabel(dt) : '',
      title: title,
      subtitle: displaySubtitle,
      icon: iconFromKey(json['icon']?.toString()),
      live: isLiveBool,
      gradient: gradientFromJson(json['gradient'] as List<dynamic>?, index: index),
      channel: channel,
      channelId: channelId,
      imageUrl: imageUrl,
      team1: team1.isEmpty ? null : team1,
      team2: team2.isEmpty ? null : team2,
      date: dt,
      source: (json['source'] ?? 'admin').toString().trim(),
      league: league.isNotEmpty ? league : subtitle,
      leagueGroup: (json['leagueGroup'] ?? 'featured').toString().trim().toLowerCase(),
      leaguePriority: (json['leaguePriority'] as num?)?.toInt() ?? 50,
      leagueLogo: (json['leagueLogo'] ?? '').toString().trim(),
      homeLogo: (json['homeLogo'] ?? '').toString().trim(),
      awayLogo: (json['awayLogo'] ?? '').toString().trim(),
      homeScore: _parseScore(json['homeScore']),
      awayScore: _parseScore(json['awayScore']),
      matchStatus: matchStatus,
      matchMinute: (json['matchMinute'] ?? '').toString().trim(),
      venue: (json['venue'] ?? '').toString().trim(),
      isTanzania: json['isTanzania'] == true,
    );
  }
}
