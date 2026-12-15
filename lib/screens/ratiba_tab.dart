import 'dart:async';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../config/api.dart';
import '../models/channel_ui.dart';
import '../models/schedule_item.dart';
import '../services/ratiba_reminders.dart';
import '../theme/app_theme.dart';
import '../theme/app_typography.dart';
import '../widgets/pro_shimmer.dart';
import '../widgets/safe_network_image.dart';
import '../widgets/template_ui.dart';

/// Pro Ratiba (Schedule & Live Scoreboard) tab:
/// - Live matches with real-time scores, match minute, and auto-refresh
/// - Multi-day calendar (Leo, Kesho, + upcoming future days)
/// - Regional priority & league filters (Tanzania, CAF, Ulaya, Ligi Nyingine)
/// - Grouped by league + admin linked-channel playback + bell reminders
class RatibaTab extends StatefulWidget {
  const RatibaTab({
    super.key,
    required this.schedule,
    required this.channels,
    required this.initialLoading,
    required this.refreshing,
    required this.bottomPad,
    required this.onRefresh,
    required this.isPremium,
    required this.channelsPremiumOnly,
    required this.onOpenChannel,
    required this.onRequirePremium,
    this.isActive = false,
    this.onOpenFootballChannels,
    this.onScheduleUpdated,
  });

  final List<ScheduleItem> schedule;
  final List<ChannelUi> channels;
  final bool initialLoading;
  final bool refreshing;
  final double bottomPad;
  final Future<void> Function() onRefresh;
  final bool isPremium;
  final bool channelsPremiumOnly;
  final void Function(ChannelUi channel) onOpenChannel;
  final VoidCallback onRequirePremium;
  final bool isActive;
  final VoidCallback? onOpenFootballChannels;
  final ValueChanged<List<ScheduleItem>>? onScheduleUpdated;

  @override
  State<RatibaTab> createState() => _RatibaTabState();
}

class _RegionFilter {
  const _RegionFilter(this.key, this.label, this.icon);
  final String key;
  final String label;
  final IconData icon;
}

const _regionFilters = [
  _RegionFilter('all', 'Zote', Icons.public_rounded),
  _RegionFilter('live', 'LIVE', Icons.sensors_rounded),
  _RegionFilter('tanzania', 'Tanzania', Icons.flag_rounded),
  _RegionFilter('caf', 'CAF', Icons.emoji_events_rounded),
  _RegionFilter('europe', 'Ulaya', Icons.star_rounded),
  _RegionFilter('world', 'Nyingine', Icons.sports_soccer_rounded),
];

class _RatibaTabState extends State<RatibaTab> with SingleTickerProviderStateMixin {
  DateTime? _activeDay;
  String? _region = 'all';
  final _dayScrollCtrl = ScrollController();
  bool _didAutoPick = false;
  bool _remindersReady = false;
  bool? _polling = false;
  Timer? _livePollTimer;
  AnimationController? _pulseCtrl;

  String get _activeRegion => _region ?? 'all';

  AnimationController _ensurePulseCtrl() {
    return _pulseCtrl ??= AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 1100),
    )..repeat(reverse: true);
  }

  static const _weekdayShort = [
    'Jpili', 'Jtatu', 'Jnn', 'Jtano', 'Alh', 'Iju', 'Jmosi',
  ];

  static const _monthShort = [
    'Jan', 'Feb', 'Mac', 'Apr', 'Mei', 'Jun',
    'Jul', 'Ago', 'Sep', 'Okt', 'Nov', 'Des',
  ];

  DateTime get _eatNow => DateTime.now().toUtc().add(const Duration(hours: 3));

  DateTime _dateOnly(DateTime d) => DateTime(d.year, d.month, d.day);

  bool _sameDay(DateTime a, DateTime b) =>
      a.year == b.year && a.month == b.month && a.day == b.day;

  @override
  void initState() {
    super.initState();
    _ensurePulseCtrl();
    _bootReminders();
    _syncLivePolling();
  }

  Future<void> _bootReminders() async {
    await loadRatibaReminderIds();
    await resyncRatibaReminders(widget.schedule);
    if (mounted) setState(() => _remindersReady = true);
  }

  void _syncLivePolling() {
    _livePollTimer?.cancel();
    _livePollTimer = null;
    if (!widget.isActive) return;
    _livePollTimer = Timer.periodic(const Duration(seconds: 45), (_) {
      unawaited(_pollLiveScores());
    });
  }

  Future<void> _pollLiveScores() async {
    if ((_polling ?? false) || !mounted || !widget.isActive) return;
    _polling = true;
    try {
      final raw = await scheduleApi.getLiveSchedule();
      if (!mounted || raw.isEmpty) return;
      final parsed = <ScheduleItem>[
        for (var i = 0; i < raw.length; i++)
          if (raw[i] is Map)
            ScheduleItem.fromJson(Map<String, dynamic>.from(raw[i] as Map), index: i),
      ];
      if (parsed.isNotEmpty) {
        widget.onScheduleUpdated?.call(parsed);
      }
    } catch (_) {
      // Silent background refresh
    } finally {
      _polling = false;
    }
  }

  @override
  void didUpdateWidget(covariant RatibaTab oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.schedule != widget.schedule) {
      resyncRatibaReminders(widget.schedule);
    }
    if (oldWidget.isActive != widget.isActive) {
      _syncLivePolling();
      if (widget.isActive) {
        unawaited(_pollLiveScores());
      }
    }
  }

  @override
  void dispose() {
    _livePollTimer?.cancel();
    _pulseCtrl?.dispose();
    _dayScrollCtrl.dispose();
    super.dispose();
  }

  bool _matchesRegion(ScheduleItem item, String region) {
    switch (region) {
      case 'all':
        return true;
      case 'live':
        return item.isLiveNow;
      case 'tanzania':
        return item.isTanzania || item.leagueGroup == 'tanzania';
      case 'caf':
        return item.leagueGroup == 'caf';
      case 'europe':
        return item.leagueGroup == 'europe';
      case 'world':
        return item.leagueGroup == 'world' ||
            (item.leagueGroup != 'tanzania' &&
                item.leagueGroup != 'caf' &&
                item.leagueGroup != 'europe');
      default:
        return true;
    }
  }

  List<DateTime> _buildDaysList(List<ScheduleItem> schedule) {
    final today = _dateOnly(_eatNow);
    final dates = <DateTime>{
      for (var i = 0; i < 7; i++) today.add(Duration(days: i)),
    };
    for (final s in schedule) {
      final raw = s.date;
      if (raw == null) continue;
      final d = _dateOnly(raw);
      if (!d.isBefore(today)) dates.add(d);
    }
    final sorted = dates.toList()..sort();
    return sorted;
  }

  List<ScheduleItem> _itemsForSelection(List<ScheduleItem> schedule, DateTime? day) {
    final region = _activeRegion;
    final filtered = schedule.where((s) {
      if (!_matchesRegion(s, region)) return false;
      if (region == 'live') return s.isLiveNow;
      if (day == null) return true;
      final raw = s.date;
      if (raw == null) return _sameDay(_dateOnly(_eatNow), day);
      return _sameDay(raw, day);
    }).toList();

    int statusRank(ScheduleItem m) {
      if (m.isLiveNow) return 0;
      if (!m.isFinished) return 1;
      return 2;
    }

    filtered.sort((a, b) {
      final sr = statusRank(a).compareTo(statusRank(b));
      if (sr != 0) return sr;
      final pr = a.leaguePriority.compareTo(b.leaguePriority);
      if (pr != 0) return pr;
      final da = a.date ?? DateTime(2100);
      final db = b.date ?? DateTime(2100);
      return da.compareTo(db);
    });
    return filtered;
  }

  String _dayLabel(DateTime day) {
    final today = _dateOnly(_eatNow);
    if (_sameDay(day, today)) return 'Leo';
    if (_sameDay(day, today.add(const Duration(days: 1)))) return 'Kesho';
    return _weekdayShort[day.weekday % 7];
  }

  String _eventDateLabel(DateTime? dt) {
    if (dt == null) return '';
    return '${dt.day} ${_monthShort[dt.month - 1]}';
  }

  void _pickDefaultDayIfNeeded(List<DateTime> days) {
    if (days.isEmpty) return;
    if (_activeDay != null && days.any((d) => _sameDay(d, _activeDay!))) return;
    final today = _dateOnly(_eatNow);
    final todayIdx = days.indexWhere((d) => _sameDay(d, today));
    final next = todayIdx >= 0 ? days[todayIdx] : days.first;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      setState(() => _activeDay = next);
      _scrollToActiveDay(days);
    });
  }

  void _scrollToActiveDay(List<DateTime> days) {
    if (_didAutoPick || _activeDay == null || !_dayScrollCtrl.hasClients) return;
    final idx = days.indexWhere((d) => _sameDay(d, _activeDay!));
    _didAutoPick = true;
    if (idx <= 0) return;
    final offset = (idx * 74.0).clamp(0.0, _dayScrollCtrl.position.maxScrollExtent);
    _dayScrollCtrl.animateTo(
      offset,
      duration: const Duration(milliseconds: 380),
      curve: Curves.easeOutCubic,
    );
  }

  ChannelUi? _resolveChannel(ScheduleItem item) {
    if (item.channelId != null) {
      for (final c in widget.channels) {
        if (c.id == item.channelId) return c;
      }
    }
    final name = item.channel.trim().toLowerCase();
    if (name.isEmpty) return null;
    for (final c in widget.channels) {
      if (c.name.trim().toLowerCase() == name) return c;
    }
    return null;
  }

  bool _channelLocked(ChannelUi ch) {
    if (widget.isPremium) return false;
    if (channelIsFreeForCatalog(ch, widget.channelsPremiumOnly)) return false;
    if (widget.channelsPremiumOnly) return true;
    return ch.pointsRequired > 0;
  }

  void _toast(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(msg), behavior: SnackBarBehavior.floating),
    );
  }

  void _onItemTap(ScheduleItem item) {
    if (item.isFinished) {
      _toast('Mechi imeisha · ${item.team1 ?? item.title} ${item.homeScore ?? ''} - ${item.awayScore ?? ''} ${item.team2 ?? ''}'.trim());
      return;
    }

    final ch = _resolveChannel(item);
    if (ch != null) {
      if (!item.isClickableLive) {
        _toast('Bado haijaanza · itakuwa LIVE saa ${item.kickoffFormatted}');
        return;
      }
      if (_channelLocked(ch)) {
        widget.onRequirePremium();
        return;
      }
      widget.onOpenChannel(ch);
      return;
    }

    // Live football match from feed -> jump straight to Football channels so user can watch!
    if (item.isLiveNow && widget.onOpenFootballChannels != null) {
      widget.onOpenFootballChannels!();
      return;
    }

    if (!item.isClickableLive) {
      _toast('Mechi inaanza saa ${item.kickoffFormatted} · Gusa kengele kukumbushwa');
      return;
    }

    if (widget.onOpenFootballChannels != null) {
      widget.onOpenFootballChannels!();
    } else {
      _toast('Chagua channel ya mpira kutazama LIVE');
    }
  }

  Future<void> _onBellTap(ScheduleItem item) async {
    final on = await toggleRatibaReminder(item);
    if (!mounted) return;
    setState(() {});
    _toast(on
        ? 'Utajulishwa wakati mechi itakapoanza'
        : 'Arifa ya mechi imezimwa');
  }

  @override
  Widget build(BuildContext context) {
    final t = context.watch<ThemeController>().colors;
    final schedule = widget.schedule;
    final days = _buildDaysList(schedule);
    _pickDefaultDayIfNeeded(days);

    final activeDay = _activeDay ?? (days.isEmpty ? null : days.first);
    final liveMatches = schedule.where((s) => s.isLiveNow).toList()
      ..sort((a, b) => a.leaguePriority.compareTo(b.leaguePriority));
    final visibleItems = _itemsForSelection(schedule, activeDay);
    final loading = (widget.initialLoading || widget.refreshing) && schedule.isEmpty;

    // Group visible items by league while preserving sorted order
    final grouped = <String, List<ScheduleItem>>{};
    for (final item in visibleItems) {
      final key = item.league.isNotEmpty
          ? item.league
          : (item.isMatch ? 'Mechi Nyingine' : 'Vipindi vya TV');
      grouped.putIfAbsent(key, () => []).add(item);
    }

    return ColoredBox(
      color: t.bg1,
      child: RefreshIndicator(
        color: t.accent,
        onRefresh: () async {
          await widget.onRefresh();
          await _pollLiveScores();
        },
        child: ListView(
          physics: const AlwaysScrollableScrollPhysics(),
          padding: EdgeInsets.only(bottom: widget.bottomPad + 12),
          children: [
            TplPageHeader(
              eyebrow: 'Live Scores & Ratiba',
              title: 'Ratiba',
              subtitle: liveMatches.isNotEmpty
                  ? '${liveMatches.length} mechi zinaendelea LIVE · Tanzania, CAF & Ulaya'
                  : 'Tanzania, CAF, Ulaya na ligi bora zijazo',
            ),
            const SizedBox(height: 14),

            // ── Live Now Spotlight Strip ──────────────────────────────
            if (liveMatches.isNotEmpty) ...[
              _liveSpotlightSection(liveMatches, t),
              const SizedBox(height: 16),
            ],

            // ── Region / League Priority Filters ─────────────────────
            SizedBox(
              height: 40,
              child: ListView.separated(
                scrollDirection: Axis.horizontal,
                padding: const EdgeInsets.symmetric(horizontal: 16),
                itemCount: _regionFilters.length,
                separatorBuilder: (_, _) => const SizedBox(width: 8),
                itemBuilder: (_, i) {
                  final f = _regionFilters[i];
                  final count = schedule.where((s) {
                    if (f.key == 'live') return s.isLiveNow;
                    if (!_matchesRegion(s, f.key)) return false;
                    if (activeDay == null) return true;
                    return s.date == null || _sameDay(s.date!, activeDay);
                  }).length;
                  return _regionChip(f, count, t);
                },
              ),
            ),
            const SizedBox(height: 14),

            // ── Multi-Day Calendar Strip (Leo, Kesho, + Upcoming Days) ─
            if (_activeRegion != 'live' && days.isNotEmpty) ...[
              SizedBox(
                height: 78,
                child: ListView.separated(
                  controller: _dayScrollCtrl,
                  scrollDirection: Axis.horizontal,
                  padding: const EdgeInsets.symmetric(horizontal: 16),
                  itemCount: days.length,
                  separatorBuilder: (_, _) => const SizedBox(width: 9),
                  itemBuilder: (_, i) {
                    final d = days[i];
                    final dayList = schedule.where((s) {
                      if (!_matchesRegion(s, _activeRegion)) return false;
                      return s.date != null && _sameDay(s.date!, d);
                    }).toList();
                    final hasLive = dayList.any((s) => s.isLiveNow);
                    return _dayChip(d, dayList.length, hasLive, t);
                  },
                ),
              ),
              const SizedBox(height: 16),
            ],

            // ── Content ──────────────────────────────────────────────
            if (loading)
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16),
                child: Column(
                  children: List.generate(
                    5,
                    (_) => const Padding(
                      padding: EdgeInsets.only(bottom: 12),
                      child: ShimmerBox(height: 112, radius: 18),
                    ),
                  ),
                ),
              )
            else if (visibleItems.isEmpty)
              _emptyState(t)
            else
              ...grouped.entries.map((entry) => _leagueGroupBlock(entry.key, entry.value, t)),
          ],
        ),
      ),
    );
  }

  Widget _liveSpotlightSection(List<ScheduleItem> liveMatches, AppThemeColors t) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16),
          child: Row(
            children: [
              AnimatedBuilder(
                animation: _ensurePulseCtrl(),
                builder: (_, _) {
                  final v = _pulseCtrl?.value ?? 0.5;
                  return Container(
                    width: 9,
                    height: 9,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      color: const Color(0xFFEF4444),
                      boxShadow: [
                        BoxShadow(
                          color: const Color(0xFFEF4444).withValues(alpha: 0.35 + v * 0.55),
                          blurRadius: 8 + v * 6,
                          spreadRadius: 1,
                        ),
                      ],
                    ),
                  );
                },
              ),
              const SizedBox(width: 8),
              Text(
                'ZINAENDELEA LIVE SASA',
                style: orbitron(11, weight: FontWeight.w800).copyWith(
                  color: const Color(0xFFF87171),
                  letterSpacing: 1.1,
                ),
              ),
              const Spacer(),
              GestureDetector(
                onTap: () => setState(() => _region = 'live'),
                child: Text(
                  'Zote (${liveMatches.length})',
                  style: rajdhani(12.5, weight: FontWeight.w700).copyWith(color: t.accent),
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 10),
        SizedBox(
          height: 124,
          child: ListView.separated(
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.symmetric(horizontal: 16),
            itemCount: liveMatches.length.clamp(0, 12),
            separatorBuilder: (_, _) => const SizedBox(width: 10),
            itemBuilder: (_, i) => _liveMiniCard(liveMatches[i], t),
          ),
        ),
      ],
    );
  }

  Widget _liveMiniCard(ScheduleItem item, AppThemeColors t) {
    final minute = item.matchMinute.isNotEmpty ? item.matchMinute : 'LIVE';
    return GestureDetector(
      onTap: () => _onItemTap(item),
      child: Container(
        width: 224,
        padding: const EdgeInsets.all(12),
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(18),
          gradient: LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            colors: [
              item.gradient.first.withValues(alpha: 0.24),
              t.card,
              t.bg2.withValues(alpha: 0.85),
            ],
          ),
          border: Border.all(color: const Color(0xFFEF4444).withValues(alpha: 0.45)),
          boxShadow: [
            BoxShadow(
              color: const Color(0xFFEF4444).withValues(alpha: 0.12),
              blurRadius: 14,
              offset: const Offset(0, 6),
            ),
          ],
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text(
                    item.league.isNotEmpty ? item.league : 'LIVE',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: rajdhani(11, weight: FontWeight.w700).copyWith(color: t.text2),
                  ),
                ),
                const SizedBox(width: 6),
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                  decoration: BoxDecoration(
                    color: const Color(0xFFEF4444),
                    borderRadius: BorderRadius.circular(999),
                  ),
                  child: Text(
                    minute,
                    style: orbitron(8.5, weight: FontWeight.w900).copyWith(color: Colors.white),
                  ),
                ),
              ],
            ),
            const Spacer(),
            Row(
              children: [
                _teamBadge(item.team1 ?? 'H', item.homeLogo, size: 26, t: t),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    item.team1 ?? item.title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: rajdhani(13, weight: FontWeight.w700).copyWith(color: t.text),
                  ),
                ),
                Text(
                  item.homeScore != null ? '${item.homeScore}' : '-',
                  style: orbitron(14, weight: FontWeight.w900).copyWith(color: Colors.white),
                ),
              ],
            ),
            const SizedBox(height: 6),
            Row(
              children: [
                _teamBadge(item.team2 ?? 'A', item.awayLogo, size: 26, t: t),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    item.team2 ?? '',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: rajdhani(13, weight: FontWeight.w700).copyWith(color: t.text),
                  ),
                ),
                Text(
                  item.awayScore != null ? '${item.awayScore}' : '-',
                  style: orbitron(14, weight: FontWeight.w900).copyWith(color: Colors.white),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _regionChip(_RegionFilter f, int count, AppThemeColors t) {
    final active = _activeRegion == f.key;
    final isLiveChip = f.key == 'live';
    final accentColor = isLiveChip ? const Color(0xFFEF4444) : t.accent;

    return GestureDetector(
      onTap: () => setState(() => _region = f.key),
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 200),
        padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 8),
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(999),
          color: active ? accentColor : t.card,
          border: Border.all(
            color: active
                ? accentColor
                : (isLiveChip && count > 0
                    ? const Color(0xFFEF4444).withValues(alpha: 0.5)
                    : t.border.withValues(alpha: 0.7)),
          ),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              f.icon,
              size: 14,
              color: active ? Colors.white : (isLiveChip && count > 0 ? const Color(0xFFF87171) : t.text2),
            ),
            const SizedBox(width: 6),
            Text(
              f.label,
              style: rajdhani(12.5, weight: FontWeight.w700).copyWith(
                color: active ? Colors.white : t.text,
              ),
            ),
            if (count > 0) ...[
              const SizedBox(width: 6),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
                decoration: BoxDecoration(
                  color: active ? Colors.black.withValues(alpha: 0.25) : t.bg1,
                  borderRadius: BorderRadius.circular(999),
                ),
                child: Text(
                  '$count',
                  style: orbitron(9, weight: FontWeight.w800).copyWith(
                    color: active ? Colors.white : (isLiveChip ? const Color(0xFFF87171) : t.text2),
                  ),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _dayChip(DateTime day, int count, bool hasLive, AppThemeColors t) {
    final active = _activeDay != null && _sameDay(day, _activeDay!);
    return GestureDetector(
      onTap: () => setState(() => _activeDay = day),
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 220),
        width: 66,
        padding: const EdgeInsets.symmetric(vertical: 8, horizontal: 6),
        alignment: Alignment.center,
        decoration: BoxDecoration(
          gradient: active
              ? LinearGradient(colors: [t.accent, Color.lerp(t.accent, Colors.black, 0.35)!])
              : null,
          color: active ? null : t.card,
          borderRadius: BorderRadius.circular(18),
          border: Border.all(
            color: active ? t.accent.withValues(alpha: 0.6) : t.border.withValues(alpha: 0.65),
          ),
          boxShadow: active
              ? [
                  BoxShadow(
                    color: t.accent.withValues(alpha: 0.28),
                    blurRadius: 14,
                    offset: const Offset(0, 6),
                  ),
                ]
              : null,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              _dayLabel(day),
              maxLines: 1,
              style: rajdhani(11, weight: FontWeight.w700).copyWith(
                color: active ? Colors.white.withValues(alpha: 0.85) : t.text2,
              ),
            ),
            const SizedBox(height: 1),
            Text(
              '${day.day}'.padLeft(2, '0'),
              style: orbitron(17, weight: FontWeight.w800).copyWith(
                color: active ? Colors.white : t.text,
              ),
            ),
            const SizedBox(height: 3),
            Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                if (hasLive) ...[
                  Container(
                    width: 6,
                    height: 6,
                    decoration: const BoxDecoration(
                      color: Color(0xFFEF4444),
                      shape: BoxShape.circle,
                    ),
                  ),
                  const SizedBox(width: 4),
                ],
                Text(
                  count > 0 ? '$count' : '·',
                  style: rajdhani(10, weight: FontWeight.w700).copyWith(
                    color: active ? Colors.white.withValues(alpha: 0.9) : t.text2,
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _leagueGroupBlock(String leagueName, List<ScheduleItem> items, AppThemeColors t) {
    final first = items.first;
    final logoUrl = SafeNetworkImage.sanitize(first.leagueLogo);
    final groupBadge = _regionBadgeLabel(first);

    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.only(bottom: 10, left: 2, right: 2),
            child: Row(
              children: [
                Container(
                  width: 26,
                  height: 26,
                  decoration: BoxDecoration(
                    borderRadius: BorderRadius.circular(8),
                    gradient: LinearGradient(colors: first.gradient),
                  ),
                  clipBehavior: Clip.antiAlias,
                  alignment: Alignment.center,
                  child: logoUrl.isNotEmpty
                      ? SafeNetworkImage(
                          imageUrl: logoUrl,
                          width: 20,
                          height: 20,
                          fit: BoxFit.contain,
                          errorWidget: (_, _, _) => Icon(first.icon, size: 14, color: Colors.white),
                        )
                      : Icon(first.icon, size: 14, color: Colors.white),
                ),
                const SizedBox(width: 9),
                Expanded(
                  child: Text(
                    leagueName,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: rajdhani(14.5, weight: FontWeight.w800).copyWith(color: t.text),
                  ),
                ),
                if (groupBadge != null) ...[
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                    decoration: BoxDecoration(
                      color: first.gradient.first.withValues(alpha: 0.16),
                      borderRadius: BorderRadius.circular(999),
                      border: Border.all(color: first.gradient.first.withValues(alpha: 0.35)),
                    ),
                    child: Text(
                      groupBadge,
                      style: rajdhani(10.5, weight: FontWeight.w800).copyWith(
                        color: first.gradient.first,
                      ),
                    ),
                  ),
                  const SizedBox(width: 6),
                ],
                Text(
                  '${items.length}',
                  style: orbitron(10, weight: FontWeight.w700).copyWith(color: t.text2),
                ),
              ],
            ),
          ),
          ...items.map((item) => Padding(
                padding: const EdgeInsets.only(bottom: 10),
                child: item.isMatch
                    ? _footballMatchCard(item, t)
                    : _programCard(item, t),
              )),
        ],
      ),
    );
  }

  String? _regionBadgeLabel(ScheduleItem item) {
    if (item.isTanzania || item.leagueGroup == 'tanzania') return 'TZ';
    if (item.leagueGroup == 'caf') return 'CAF';
    if (item.leagueGroup == 'europe') return 'ULAYA';
    return null;
  }

  Widget _footballMatchCard(ScheduleItem item, AppThemeColors t) {
    final live = item.isLiveNow;
    final finished = item.isFinished;
    final reminded = _remindersReady && isRatibaReminded(item.id);
    final linkedChannel = _resolveChannel(item);
    final lockedPreview = linkedChannel != null && _channelLocked(linkedChannel);
    final minuteLabel = item.matchMinute.isNotEmpty ? item.matchMinute : (live ? 'LIVE' : 'FT');

    return Material(
      color: Colors.transparent,
      child: InkWell(
        onTap: () => _onItemTap(item),
        borderRadius: BorderRadius.circular(18),
        child: Ink(
          padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(18),
            border: Border.all(
              color: live
                  ? const Color(0xFFEF4444).withValues(alpha: 0.5)
                  : t.border.withValues(alpha: 0.65),
            ),
            gradient: LinearGradient(
              begin: Alignment.topLeft,
              end: Alignment.bottomRight,
              colors: live
                  ? [
                      const Color(0xFFEF4444).withValues(alpha: 0.12),
                      t.card,
                      t.bg2.withValues(alpha: 0.65),
                    ]
                  : [
                      t.card,
                      t.card.withValues(alpha: 0.94),
                      t.bg2.withValues(alpha: 0.4),
                    ],
            ),
          ),
          child: Column(
            children: [
              // Top meta row: status + time + bell
              Row(
                children: [
                  if (live)
                    Container(
                      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                      decoration: BoxDecoration(
                        color: const Color(0xFFEF4444),
                        borderRadius: BorderRadius.circular(999),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Container(
                            width: 6,
                            height: 6,
                            decoration: const BoxDecoration(
                              color: Colors.white,
                              shape: BoxShape.circle,
                            ),
                          ),
                          const SizedBox(width: 5),
                          Text(
                            'LIVE · $minuteLabel',
                            style: orbitron(8.5, weight: FontWeight.w900).copyWith(color: Colors.white),
                          ),
                        ],
                      ),
                    )
                  else if (finished)
                    Container(
                      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                      decoration: BoxDecoration(
                        color: t.bg1,
                        borderRadius: BorderRadius.circular(999),
                        border: Border.all(color: t.border),
                      ),
                      child: Text(
                        minuteLabel,
                        style: orbitron(8.5, weight: FontWeight.w800).copyWith(color: t.text2),
                      ),
                    )
                  else
                    Container(
                      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                      decoration: BoxDecoration(
                        color: t.bg1,
                        borderRadius: BorderRadius.circular(999),
                        border: Border.all(color: t.border),
                      ),
                      child: Text(
                        '${_eventDateLabel(item.date)} · ${item.kickoffFormatted} EAT',
                        style: rajdhani(11, weight: FontWeight.w700).copyWith(color: t.text2),
                      ),
                    ),
                  const SizedBox(width: 8),
                  if (item.venue.isNotEmpty)
                    Expanded(
                      child: Text(
                        item.venue,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: rajdhani(11, weight: FontWeight.w600).copyWith(color: t.text2),
                      ),
                    )
                  else
                    const Spacer(),
                  if (!live && !finished)
                    GestureDetector(
                      onTap: () => _onBellTap(item),
                      child: Container(
                        width: 34,
                        height: 34,
                        decoration: BoxDecoration(
                          color: reminded ? t.free : t.bg1,
                          borderRadius: BorderRadius.circular(11),
                          border: Border.all(color: reminded ? t.free : t.border),
                        ),
                        child: Icon(
                          reminded
                              ? Icons.notifications_active_rounded
                              : Icons.notifications_none_rounded,
                          size: 16,
                          color: reminded ? Colors.white : t.text2,
                        ),
                      ),
                    ),
                ],
              ),
              const SizedBox(height: 12),

              // 3-Column Scoreboard Row
              Row(
                children: [
                  Expanded(
                    child: Column(
                      children: [
                        _teamBadge(item.team1 ?? 'H', item.homeLogo, size: 46, t: t),
                        const SizedBox(height: 7),
                        Text(
                          item.team1 ?? '',
                          maxLines: 2,
                          textAlign: TextAlign.center,
                          overflow: TextOverflow.ellipsis,
                          style: rajdhani(13, weight: FontWeight.w700).copyWith(
                            color: t.text,
                            height: 1.15,
                          ),
                        ),
                      ],
                    ),
                  ),
                  SizedBox(
                    width: 86,
                    child: Column(
                      children: [
                        if (item.hasScore)
                          Container(
                            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                            decoration: BoxDecoration(
                              color: live
                                  ? const Color(0xFFEF4444).withValues(alpha: 0.16)
                                  : t.bg1,
                              borderRadius: BorderRadius.circular(12),
                              border: Border.all(
                                color: live
                                    ? const Color(0xFFEF4444).withValues(alpha: 0.45)
                                    : t.border,
                              ),
                            ),
                            child: Text(
                              '${item.homeScore} - ${item.awayScore}',
                              textAlign: TextAlign.center,
                              style: orbitron(18, weight: FontWeight.w900).copyWith(
                                color: live ? Colors.white : t.text,
                              ),
                            ),
                          )
                        else ...[
                          Text(
                            item.kickoffFormatted,
                            style: orbitron(16, weight: FontWeight.w800).copyWith(color: t.accent),
                          ),
                          const SizedBox(height: 2),
                          Text(
                            item.ampm.isNotEmpty ? item.ampm : 'VS',
                            style: rajdhani(11, weight: FontWeight.w700).copyWith(color: t.text2),
                          ),
                        ],
                      ],
                    ),
                  ),
                  Expanded(
                    child: Column(
                      children: [
                        _teamBadge(item.team2 ?? 'A', item.awayLogo, size: 46, t: t),
                        const SizedBox(height: 7),
                        Text(
                          item.team2 ?? '',
                          maxLines: 2,
                          textAlign: TextAlign.center,
                          overflow: TextOverflow.ellipsis,
                          style: rajdhani(13, weight: FontWeight.w700).copyWith(
                            color: t.text,
                            height: 1.15,
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),

              // Action footer for live or channel-linked matches
              if (linkedChannel != null || live) ...[
                const SizedBox(height: 11),
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
                  decoration: BoxDecoration(
                    color: live ? t.accent.withValues(alpha: 0.14) : t.bg1,
                    borderRadius: BorderRadius.circular(12),
                    border: Border.all(
                      color: live ? t.accent.withValues(alpha: 0.35) : t.border.withValues(alpha: 0.6),
                    ),
                  ),
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      Icon(
                        live ? Icons.play_circle_fill_rounded : Icons.live_tv_rounded,
                        size: 16,
                        color: live ? t.accent : t.text2,
                      ),
                      const SizedBox(width: 6),
                      Flexible(
                        child: Text(
                          linkedChannel != null
                              ? (live
                                  ? 'Tazama LIVE · ${linkedChannel.name}${lockedPreview ? ' (PREMIUM)' : ''}'
                                  : 'Chaneli: ${linkedChannel.name}')
                              : 'Tazama LIVE kwenye Chaneli za Mpira',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: rajdhani(12, weight: FontWeight.w700).copyWith(
                            color: live ? t.accent : t.text2,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  Widget _teamBadge(String teamName, String logoUrl, {required double size, required AppThemeColors t}) {
    final clean = SafeNetworkImage.sanitize(logoUrl);
    final initials = teamName
        .split(RegExp(r'\s+'))
        .where((w) => w.isNotEmpty)
        .take(2)
        .map((w) => w[0].toUpperCase())
        .join();
    final hue = (teamName.hashCode.abs() % 360).toDouble();
    final shieldColor = HSLColor.fromAHSL(1.0, hue, 0.58, 0.36).toColor();

    Widget fallbackShield() => Container(
          width: size,
          height: size,
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            gradient: LinearGradient(
              begin: Alignment.topLeft,
              end: Alignment.bottomRight,
              colors: [shieldColor, Color.lerp(shieldColor, Colors.black, 0.4)!],
            ),
            border: Border.all(color: Colors.white.withValues(alpha: 0.22)),
          ),
          alignment: Alignment.center,
          child: Text(
            initials.isEmpty ? '⚽' : initials,
            style: orbitron(size * 0.27, weight: FontWeight.w800).copyWith(color: Colors.white),
          ),
        );

    if (clean.isEmpty) return fallbackShield();

    return Container(
      width: size,
      height: size,
      padding: EdgeInsets.all(size * 0.11),
      decoration: BoxDecoration(
        color: Colors.white.withValues(alpha: 0.94),
        shape: BoxShape.circle,
        border: Border.all(color: t.border.withValues(alpha: 0.55)),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: 0.25),
            blurRadius: 8,
            offset: const Offset(0, 3),
          ),
        ],
      ),
      alignment: Alignment.center,
      child: SafeNetworkImage(
        imageUrl: clean,
        width: size * 0.78,
        height: size * 0.78,
        fit: BoxFit.contain,
        placeholderColor: Colors.transparent,
        placeholder: (_, _) => fallbackShield(),
        errorWidget: (_, _, _) => fallbackShield(),
      ),
    );
  }

  Widget _programCard(ScheduleItem item, AppThemeColors t) {
    final reminded = _remindersReady && isRatibaReminded(item.id);
    final live = item.isClickableLive;
    final linked = _resolveChannel(item);
    final lockedPreview = linked != null && _channelLocked(linked);

    return Material(
      color: Colors.transparent,
      child: InkWell(
        onTap: () => _onItemTap(item),
        borderRadius: BorderRadius.circular(18),
        child: Ink(
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(18),
            border: Border.all(
              color: live ? t.accent.withValues(alpha: 0.45) : t.border.withValues(alpha: 0.65),
            ),
            color: t.card,
          ),
          child: Row(
            children: [
              _thumb(item, t),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Flexible(
                          child: Text(
                            item.title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: rajdhani(14, weight: FontWeight.w700).copyWith(color: t.text),
                          ),
                        ),
                        const SizedBox(width: 7),
                        Container(
                          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                          decoration: BoxDecoration(
                            color: live ? t.free : t.bg1,
                            borderRadius: BorderRadius.circular(6),
                            border: live ? null : Border.all(color: t.border),
                          ),
                          child: Text(
                            live ? 'LIVE' : item.kickoffFormatted,
                            style: orbitron(8, weight: FontWeight.w900).copyWith(
                              color: live ? Colors.white : t.text2,
                            ),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 3),
                    Text(
                      [
                        if (_eventDateLabel(item.date).isNotEmpty) _eventDateLabel(item.date),
                        if (item.subtitle.isNotEmpty) item.subtitle,
                        if (lockedPreview) 'PREMIUM',
                      ].join(' · '),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: rajdhani(11.5, weight: FontWeight.w600).copyWith(color: t.text2),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              GestureDetector(
                onTap: () => _onBellTap(item),
                child: Container(
                  width: 40,
                  height: 40,
                  decoration: BoxDecoration(
                    color: reminded ? t.free : t.bg1,
                    borderRadius: BorderRadius.circular(12),
                    border: Border.all(color: reminded ? t.free : t.border),
                  ),
                  child: Icon(
                    reminded ? Icons.notifications_active_rounded : Icons.notifications_none_rounded,
                    color: reminded ? Colors.white : t.text2,
                    size: 18,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _emptyState(AppThemeColors t) {
    final msg = _activeRegion == 'live'
        ? 'Hakuna mechi inayoendelea LIVE kwa sasa'
        : 'Hakuna mechi kwenye chaguo hili siku hii';
    return Padding(
      padding: const EdgeInsets.fromLTRB(24, 36, 24, 24),
      child: Column(
        children: [
          Container(
            width: 58,
            height: 58,
            decoration: BoxDecoration(
              color: t.card,
              shape: BoxShape.circle,
              border: Border.all(color: t.border),
            ),
            child: Icon(Icons.sports_soccer_rounded, color: t.text2, size: 28),
          ),
          const SizedBox(height: 14),
          Text(
            msg,
            textAlign: TextAlign.center,
            style: rajdhani(14, weight: FontWeight.w700).copyWith(color: t.text),
          ),
          const SizedBox(height: 6),
          Text(
            'Chagua siku nyingine au gusa "Zote" kuona mechi za ligi zote',
            textAlign: TextAlign.center,
            style: rajdhani(12, weight: FontWeight.w600).copyWith(color: t.text2),
          ),
          if (_activeRegion != 'all') ...[
            const SizedBox(height: 14),
            FilledButton.tonal(
              onPressed: () => setState(() => _region = 'all'),
              child: const Text('Onyesha Mechi Zote'),
            ),
          ],
        ],
      ),
    );
  }

  Widget _thumb(ScheduleItem item, AppThemeColors t) {
    final poster = SafeNetworkImage.sanitize(item.imageUrl);
    final channelLogo = SafeNetworkImage.sanitize(_resolveChannel(item)?.thumbnailUrl ?? '');
    final url = poster.isNotEmpty ? poster : channelLogo;

    return ClipRRect(
      borderRadius: BorderRadius.circular(14),
      child: SizedBox(
        width: 58,
        height: 58,
        child: url.isEmpty
            ? _iconThumb(item)
            : SafeNetworkImage(
                imageUrl: url,
                width: 58,
                height: 58,
                fit: BoxFit.cover,
                placeholderColor: item.gradient.first,
                errorWidget: (_, _, _) => _iconThumb(item),
              ),
      ),
    );
  }

  Widget _iconThumb(ScheduleItem item) {
    return Container(
      decoration: BoxDecoration(gradient: LinearGradient(colors: item.gradient)),
      child: Icon(item.icon, color: Colors.white, size: 22),
    );
  }
}
