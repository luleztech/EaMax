import 'dart:async';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../models/radio_station.dart';
import '../services/radio_player_controller.dart';
import '../theme/app_theme.dart';
import '../theme/app_typography.dart';
import '../widgets/pro_shimmer.dart';
import '../widgets/radio_player_widgets.dart';
import '../widgets/template_ui.dart';

/// Free Tanzania FM & Online Radios tab sourced from https://radio-tanzania.com/.
/// 100% free for every user — zero paywall, zero points required.
class RadiosTab extends StatefulWidget {
  const RadiosTab({
    super.key,
    required this.bottomPad,
    this.isActive = false,
  });

  final double bottomPad;
  final bool isActive;

  @override
  State<RadiosTab> createState() => _RadiosTabState();
}

class _RadioCategoryDef {
  const _RadioCategoryDef(this.key, this.label, this.icon);
  final String key;
  final String label;
  final IconData icon;
}

const _categories = <_RadioCategoryDef>[
  _RadioCategoryDef('all', 'Zote', Icons.radio_rounded),
  _RadioCategoryDef('favorites', 'Pendwa', Icons.favorite_rounded),
  _RadioCategoryDef('muziki', 'Muziki & Hits', Icons.music_note_rounded),
  _RadioCategoryDef('habari', 'Habari', Icons.newspaper_rounded),
  _RadioCategoryDef('michezo', 'Michezo', Icons.sports_soccer_rounded),
  _RadioCategoryDef('dini', 'Injili', Icons.church_rounded),
  _RadioCategoryDef('kiislamu', 'Kiislamu', Icons.mosque_rounded),
];

class _RadiosTabState extends State<RadiosTab> {
  final _searchCtrl = TextEditingController();
  final _searchFocus = FocusNode();

  String _category = 'all';
  String _city = 'all';
  bool _gridMode = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      unawaited(RadioPlayerController.instance.ensureCatalogLoaded());
    });
  }

  @override
  void didUpdateWidget(covariant RadiosTab oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!oldWidget.isActive && widget.isActive) {
      unawaited(RadioPlayerController.instance.ensureCatalogLoaded());
    }
  }

  @override
  void dispose() {
    _searchCtrl.dispose();
    _searchFocus.dispose();
    super.dispose();
  }

  List<(String city, int count)> _topCities(List<RadioStation> all) {
    final counts = <String, int>{};
    for (final s in all) {
      final c = s.city.trim();
      if (c.isEmpty || c.toLowerCase() == 'tanzania') continue;
      counts[c] = (counts[c] ?? 0) + 1;
    }
    final sorted = counts.entries.toList()..sort((a, b) => b.value.compareTo(a.value));
    return sorted.take(14).map((e) => (e.key, e.value)).toList();
  }

  List<RadioStation> _filteredStations(RadioPlayerController ctrl) {
    var list = ctrl.stations;
    if (_category == 'favorites') {
      list = list.where((s) => ctrl.isFavorite(s.id)).toList();
    } else if (_category != 'all') {
      list = list
          .where((s) => s.category == _category || s.genres.contains(_category))
          .toList();
    }

    if (_city != 'all') {
      final target = _city.toLowerCase();
      list = list.where((s) => s.city.toLowerCase() == target).toList();
    }

    final q = _searchCtrl.text.trim().toLowerCase();
    if (q.isNotEmpty) {
      list = list.where((s) {
        return s.name.toLowerCase().contains(q) ||
            s.city.toLowerCase().contains(q) ||
            s.frequency.toLowerCase().contains(q) ||
            s.meta.toLowerCase().contains(q) ||
            s.categoryLabel.toLowerCase().contains(q);
      }).toList();
    }
    return list;
  }

  @override
  Widget build(BuildContext context) {
    final ctrl = context.watch<RadioPlayerController>();
    final allStations = ctrl.stations;
    final filtered = _filteredStations(ctrl);
    final cities = _topCities(allStations);
    final featured = allStations.where((s) => s.featured).take(14).toList();
    final recents = ctrl.recentStations;
    final searching = _searchCtrl.text.trim().isNotEmpty;
    final showHomeBlocks = !searching && _category == 'all' && _city == 'all';
    final isLoading = allStations.isEmpty && ctrl.loadingCatalog;

    return ColoredBox(
      color: Tpl.slate950,
      child: RefreshIndicator(
        color: Tpl.lime400,
        backgroundColor: Tpl.slate900,
        onRefresh: () => ctrl.ensureCatalogLoaded(forceRefresh: true),
        child: CustomScrollView(
          physics: const AlwaysScrollableScrollPhysics(),
          keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
          slivers: [
            // ── Header ───────────────────────────────────────────────
            SliverToBoxAdapter(
              child: TplPageHeader(
                eyebrow: 'Live FM · Bure 100%',
                title: 'Radios',
                subtitle: allStations.isNotEmpty
                    ? '${allStations.length} vituo vya redio Tanzania · Sikiliza bure bila malipo'
                    : 'Vituo vyote vya redio Tanzania · Sikiliza bure',
                trailing: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    TplPressable(
                      onTap: () => setState(() => _gridMode = !_gridMode),
                      pressedScale: 0.94,
                      child: Container(
                        width: 44,
                        height: 44,
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          color: _gridMode ? Tpl.slate800 : Tpl.slate900,
                          border: Border.all(color: Tpl.hairline(0.06)),
                        ),
                        alignment: Alignment.center,
                        child: Icon(
                          _gridMode ? Icons.view_list_rounded : Icons.grid_view_rounded,
                          color: _gridMode ? Tpl.lime400 : Tpl.slate300,
                          size: 20,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),

            // ── Search bar ───────────────────────────────────────────
            SliverToBoxAdapter(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(16, 16, 16, 0),
                child: Container(
                  height: 48,
                  padding: const EdgeInsets.symmetric(horizontal: 14),
                  decoration: BoxDecoration(
                    color: Tpl.slate900,
                    borderRadius: BorderRadius.circular(16),
                    border: Border.all(color: Tpl.hairline(0.08)),
                  ),
                  child: Row(
                    children: [
                      const TplIcon(TplIconName.search, size: 18, color: Tpl.slate500),
                      const SizedBox(width: 11),
                      Expanded(
                        child: TextField(
                          controller: _searchCtrl,
                          focusNode: _searchFocus,
                          onChanged: (_) => setState(() {}),
                          textInputAction: TextInputAction.search,
                          style: manrope(14, weight: FontWeight.w600, color: Colors.white),
                          decoration: InputDecoration(
                            isCollapsed: true,
                            border: InputBorder.none,
                            hintText: 'Tafuta redio, mji au FM (mf. Clouds, Arusha, 88.5)…',
                            hintStyle: manrope(13.5, weight: FontWeight.w500, color: Tpl.slate500),
                          ),
                        ),
                      ),
                      if (searching)
                        GestureDetector(
                          onTap: () {
                            _searchCtrl.clear();
                            _searchFocus.unfocus();
                            setState(() {});
                          },
                          child: const Padding(
                            padding: EdgeInsets.all(4),
                            child: Icon(Icons.close_rounded, color: Tpl.slate400, size: 18),
                          ),
                        ),
                    ],
                  ),
                ),
              ),
            ),

            // ── Free listener badge ──────────────────────────────────
            if (showHomeBlocks)
              SliverToBoxAdapter(
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
                  child: Container(
                    padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 10),
                    decoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(14),
                      gradient: LinearGradient(
                        colors: [
                          Tpl.lime400.withValues(alpha: 0.14),
                          const Color(0xFF0EA5E9).withValues(alpha: 0.08),
                        ],
                      ),
                      border: Border.all(color: Tpl.lime400.withValues(alpha: 0.28)),
                    ),
                    child: Row(
                      children: [
                        Container(
                          width: 30,
                          height: 30,
                          decoration: BoxDecoration(
                            color: Tpl.lime400.withValues(alpha: 0.2),
                            shape: BoxShape.circle,
                          ),
                          alignment: Alignment.center,
                          child: const Icon(Icons.headphones_rounded, color: Tpl.lime400, size: 16),
                        ),
                        const SizedBox(width: 10),
                        Expanded(
                          child: Text(
                            'Redio zote za Tanzania ni BURE — gusa kituo chochote kusikiliza moja kwa moja.',
                            style: manrope(12, weight: FontWeight.w700, color: Tpl.slate300, height: 1.3),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),

            // ── Recently Played ──────────────────────────────────────
            if (showHomeBlocks && recents.isNotEmpty) ...[
              SliverToBoxAdapter(
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(16, 20, 16, 10),
                  child: Text(
                    'Ulizosikiliza hivi karibuni',
                    style: manrope(16, weight: FontWeight.w800, color: Colors.white),
                  ),
                ),
              ),
              SliverToBoxAdapter(
                child: SizedBox(
                  height: 86,
                  child: ListView.separated(
                    scrollDirection: Axis.horizontal,
                    padding: const EdgeInsets.symmetric(horizontal: 16),
                    itemCount: recents.length,
                    separatorBuilder: (_, _) => const SizedBox(width: 10),
                    itemBuilder: (_, i) => _RecentStationChip(
                      station: recents[i],
                      ctrl: ctrl,
                      queue: recents,
                    ),
                  ),
                ),
              ),
            ],

            // ── Popular Tanzania Stations Carousel ───────────────────
            if (showHomeBlocks && featured.isNotEmpty) ...[
              SliverToBoxAdapter(
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(16, 22, 16, 12),
                  child: Row(
                    children: [
                      const Icon(Icons.local_fire_department_rounded, color: Tpl.lime400, size: 18),
                      const SizedBox(width: 6),
                      Expanded(
                        child: Text(
                          'Zinazopendwa Tanzania',
                          style: manrope(17, weight: FontWeight.w800, color: Colors.white),
                        ),
                      ),
                      Text(
                        'LIVE FM',
                        style: manrope(11, weight: FontWeight.w800, color: Tpl.lime400, letterSpacing: 0.9),
                      ),
                    ],
                  ),
                ),
              ),
              SliverToBoxAdapter(
                child: SizedBox(
                  height: 172,
                  child: ListView.separated(
                    scrollDirection: Axis.horizontal,
                    padding: const EdgeInsets.symmetric(horizontal: 16),
                    itemCount: featured.length,
                    separatorBuilder: (_, _) => const SizedBox(width: 12),
                    itemBuilder: (_, i) => _FeaturedRadioCard(
                      station: featured[i],
                      ctrl: ctrl,
                      queue: featured,
                    ),
                  ),
                ),
              ),
            ],

            // ── Category Filter Pills ────────────────────────────────
            SliverToBoxAdapter(
              child: Padding(
                padding: const EdgeInsets.only(top: 20),
                child: SizedBox(
                  height: 38,
                  child: ListView.separated(
                    scrollDirection: Axis.horizontal,
                    padding: const EdgeInsets.symmetric(horizontal: 16),
                    itemCount: _categories.length,
                    separatorBuilder: (_, _) => const SizedBox(width: 8),
                    itemBuilder: (_, i) {
                      final cat = _categories[i];
                      final active = _category == cat.key;
                      final favCount = cat.key == 'favorites' ? ctrl.favoriteIds.length : 0;
                      return GestureDetector(
                        onTap: () => setState(() => _category = cat.key),
                        child: AnimatedContainer(
                          duration: const Duration(milliseconds: 160),
                          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
                          decoration: BoxDecoration(
                            color: active ? Tpl.lime400 : Tpl.slate900,
                            borderRadius: BorderRadius.circular(999),
                            border: Border.all(
                              color: active ? Tpl.lime400 : Tpl.hairline(0.06),
                            ),
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(
                                cat.icon,
                                size: 14,
                                color: active
                                    ? Tpl.slate950
                                    : (cat.key == 'favorites' && favCount > 0
                                        ? const Color(0xFFF43F5E)
                                        : Tpl.slate400),
                              ),
                              const SizedBox(width: 6),
                              Text(
                                favCount > 0 ? '${cat.label} ($favCount)' : cat.label,
                                style: manrope(
                                  12,
                                  weight: FontWeight.w700,
                                  color: active ? Tpl.slate950 : Tpl.slate300,
                                ),
                              ),
                            ],
                          ),
                        ),
                      );
                    },
                  ),
                ),
              ),
            ),

            // ── City Filter Row ──────────────────────────────────────
            if (cities.isNotEmpty)
              SliverToBoxAdapter(
                child: Padding(
                  padding: const EdgeInsets.only(top: 10),
                  child: SizedBox(
                    height: 32,
                    child: ListView.separated(
                      scrollDirection: Axis.horizontal,
                      padding: const EdgeInsets.symmetric(horizontal: 16),
                      itemCount: cities.length + 1,
                      separatorBuilder: (_, _) => const SizedBox(width: 7),
                      itemBuilder: (_, i) {
                        final isAll = i == 0;
                        final key = isAll ? 'all' : cities[i - 1].$1;
                        final label = isAll
                            ? 'Miji yote'
                            : '${cities[i - 1].$1} (${cities[i - 1].$2})';
                        final active = _city == key;
                        return GestureDetector(
                          onTap: () => setState(() => _city = key),
                          child: AnimatedContainer(
                            duration: const Duration(milliseconds: 150),
                            padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 5),
                            decoration: BoxDecoration(
                              color: active ? Tpl.slate800 : Colors.transparent,
                              borderRadius: BorderRadius.circular(999),
                              border: Border.all(
                                color: active
                                    ? Tpl.lime400.withValues(alpha: 0.6)
                                    : Tpl.hairline(0.08),
                              ),
                            ),
                            child: Center(
                              child: Text(
                                label,
                                style: manrope(
                                  11.5,
                                  weight: active ? FontWeight.w700 : FontWeight.w600,
                                  color: active ? Tpl.lime400 : Tpl.slate400,
                                ),
                              ),
                            ),
                          ),
                        );
                      },
                    ),
                  ),
                ),
              ),

            // ── Station count bar ────────────────────────────────────
            SliverToBoxAdapter(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(16, 18, 16, 12),
                child: Row(
                  children: [
                    Text(
                      isLoading
                          ? 'Inapakia vituo vya redio…'
                          : '${filtered.length} vituo vya redio',
                      style: manrope(13.5, weight: FontWeight.w700, color: Tpl.slate400),
                    ),
                    const Spacer(),
                    if (_category != 'all' || _city != 'all' || searching)
                      GestureDetector(
                        onTap: () {
                          _searchCtrl.clear();
                          setState(() {
                            _category = 'all';
                            _city = 'all';
                          });
                        },
                        child: Text(
                          'Ondoa vichujio',
                          style: manrope(12, weight: FontWeight.w700, color: Tpl.lime400),
                        ),
                      ),
                  ],
                ),
              ),
            ),

            // ── Stations Loading / Empty / Grid or List ──────────────
            if (isLoading)
              SliverPadding(
                padding: const EdgeInsets.symmetric(horizontal: 16),
                sliver: SliverList(
                  delegate: SliverChildBuilderDelegate(
                    (_, _) => const Padding(
                      padding: EdgeInsets.only(bottom: 10),
                      child: ShimmerBox(height: 76, radius: 18),
                    ),
                    childCount: 8,
                  ),
                ),
              )
            else if (filtered.isEmpty)
              SliverToBoxAdapter(
                child: Padding(
                  padding: const EdgeInsets.symmetric(vertical: 48, horizontal: 24),
                  child: Column(
                    children: [
                      Icon(
                        _category == 'favorites'
                            ? Icons.favorite_border_rounded
                            : Icons.radio_outlined,
                        size: 44,
                        color: Tpl.slate700,
                      ),
                      const SizedBox(height: 12),
                      Text(
                        _category == 'favorites'
                            ? 'Bado hujaweka redio pendwa'
                            : 'Hakuna kituo cha redio kilichopatikana',
                        textAlign: TextAlign.center,
                        style: manrope(14.5, weight: FontWeight.w700, color: Tpl.slate300),
                      ),
                      const SizedBox(height: 6),
                      Text(
                        _category == 'favorites'
                            ? 'Gusa alama ya moyo kwenye redio yoyote kuihifadhi hapa.'
                            : 'Jaribu kutafuta jina lingine au ondoa vichujio.',
                        textAlign: TextAlign.center,
                        style: manrope(12.5, color: Tpl.slate500),
                      ),
                    ],
                  ),
                ),
              )
            else if (_gridMode)
              SliverPadding(
                padding: const EdgeInsets.symmetric(horizontal: 16),
                sliver: SliverGrid(
                  gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
                    crossAxisCount: 2,
                    mainAxisSpacing: 12,
                    crossAxisSpacing: 12,
                    mainAxisExtent: 176,
                  ),
                  delegate: SliverChildBuilderDelegate(
                    (context, i) => _GridRadioCard(
                      station: filtered[i],
                      ctrl: ctrl,
                      queue: filtered,
                    ),
                    childCount: filtered.length,
                  ),
                ),
              )
            else
              SliverPadding(
                padding: const EdgeInsets.symmetric(horizontal: 16),
                sliver: SliverList(
                  delegate: SliverChildBuilderDelegate(
                    (context, i) => Padding(
                      padding: const EdgeInsets.only(bottom: 10),
                      child: _RadioStationTile(
                        station: filtered[i],
                        ctrl: ctrl,
                        queue: filtered,
                      ),
                    ),
                    childCount: filtered.length,
                  ),
                ),
              ),

            SliverToBoxAdapter(
              child: SizedBox(height: 28 + widget.bottomPad),
            ),
          ],
        ),
      ),
    );
  }
}

class _RecentStationChip extends StatelessWidget {
  const _RecentStationChip({
    required this.station,
    required this.ctrl,
    required this.queue,
  });

  final RadioStation station;
  final RadioPlayerController ctrl;
  final List<RadioStation> queue;

  @override
  Widget build(BuildContext context) {
    final isCurrent = ctrl.currentStation?.id == station.id;
    final isPlaying = isCurrent && ctrl.isPlaying;

    return TplPressable(
      onTap: () => ctrl.playStation(station, queue: queue),
      child: Container(
        width: 190,
        padding: const EdgeInsets.all(10),
        decoration: BoxDecoration(
          color: Tpl.slate900,
          borderRadius: BorderRadius.circular(18),
          border: Border.all(
            color: isCurrent ? Tpl.lime400.withValues(alpha: 0.55) : Tpl.hairline(0.06),
          ),
        ),
        child: Row(
          children: [
            RadioStationArtwork(
              station: station,
              size: 56,
              radius: 13,
              highlighted: isPlaying,
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    station.name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: manrope(13, weight: FontWeight.w800, color: Colors.white),
                  ),
                  const SizedBox(height: 3),
                  Text(
                    station.shortFreq,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: manrope(11, weight: FontWeight.w700, color: Tpl.lime400),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    station.city,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: manrope(11, color: Tpl.slate400),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _FeaturedRadioCard extends StatelessWidget {
  const _FeaturedRadioCard({
    required this.station,
    required this.ctrl,
    required this.queue,
  });

  final RadioStation station;
  final RadioPlayerController ctrl;
  final List<RadioStation> queue;

  @override
  Widget build(BuildContext context) {
    final isCurrent = ctrl.currentStation?.id == station.id;
    final isPlaying = isCurrent && ctrl.isPlaying;
    final isBuffering = isCurrent && ctrl.isBuffering;
    final accent = station.accentColor;

    return TplPressable(
      onTap: () => ctrl.playStation(station, queue: queue),
      child: Container(
        width: 146,
        padding: const EdgeInsets.all(12),
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(20),
          gradient: LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            colors: [
              accent.withValues(alpha: isCurrent ? 0.28 : 0.14),
              Tpl.slate900,
            ],
          ),
          border: Border.all(
            color: isCurrent ? Tpl.lime400.withValues(alpha: 0.7) : Tpl.hairline(0.08),
          ),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                RadioStationArtwork(
                  station: station,
                  size: 62,
                  radius: 15,
                  highlighted: isPlaying,
                ),
                const Spacer(),
                Container(
                  width: 32,
                  height: 32,
                  decoration: BoxDecoration(
                    color: isCurrent ? Tpl.lime400 : Tpl.slate800,
                    shape: BoxShape.circle,
                  ),
                  alignment: Alignment.center,
                  child: isBuffering
                      ? const SizedBox(
                          width: 14,
                          height: 14,
                          child: CircularProgressIndicator(strokeWidth: 2, color: Tpl.slate950),
                        )
                      : isPlaying
                          ? const RadioEqualizerBars(
                              active: true,
                              color: Tpl.slate950,
                              height: 12,
                              barCount: 3,
                            )
                          : Icon(
                              Icons.play_arrow_rounded,
                              color: isCurrent ? Tpl.slate950 : Colors.white,
                              size: 19,
                            ),
                ),
              ],
            ),
            const Spacer(),
            if (station.frequency.isNotEmpty)
              Container(
                margin: const EdgeInsets.only(bottom: 5),
                padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                decoration: BoxDecoration(
                  color: Tpl.slate950.withValues(alpha: 0.65),
                  borderRadius: BorderRadius.circular(99),
                ),
                child: Text(
                  station.frequency,
                  style: manrope(10, weight: FontWeight.w800, color: Tpl.lime400),
                ),
              ),
            Text(
              station.name,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: manrope(13.5, weight: FontWeight.w800, color: Colors.white),
            ),
            const SizedBox(height: 2),
            Text(
              station.city,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: manrope(11.5, weight: FontWeight.w600, color: Tpl.slate400),
            ),
          ],
        ),
      ),
    );
  }
}

class _GridRadioCard extends StatelessWidget {
  const _GridRadioCard({
    required this.station,
    required this.ctrl,
    required this.queue,
  });

  final RadioStation station;
  final RadioPlayerController ctrl;
  final List<RadioStation> queue;

  @override
  Widget build(BuildContext context) {
    final isCurrent = ctrl.currentStation?.id == station.id;
    final isPlaying = isCurrent && ctrl.isPlaying;
    final isBuffering = isCurrent && ctrl.isBuffering;
    final isFav = ctrl.isFavorite(station.id);

    return TplPressable(
      onTap: () => ctrl.playStation(station, queue: queue),
      child: Container(
        padding: const EdgeInsets.all(12),
        decoration: BoxDecoration(
          color: Tpl.slate900,
          borderRadius: BorderRadius.circular(18),
          border: Border.all(
            color: isCurrent ? Tpl.lime400.withValues(alpha: 0.65) : Tpl.hairline(0.06),
          ),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                RadioStationArtwork(
                  station: station,
                  size: 62,
                  radius: 14,
                  highlighted: isPlaying,
                ),
                const Spacer(),
                GestureDetector(
                  onTap: () => ctrl.toggleFavorite(station),
                  child: Padding(
                    padding: const EdgeInsets.all(4),
                    child: Icon(
                      isFav ? Icons.favorite_rounded : Icons.favorite_border_rounded,
                      color: isFav ? const Color(0xFFF43F5E) : Tpl.slate500,
                      size: 19,
                    ),
                  ),
                ),
              ],
            ),
            const Spacer(),
            Text(
              station.name,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: manrope(13.5, weight: FontWeight.w800, color: Colors.white),
            ),
            const SizedBox(height: 3),
            Text(
              station.displaySubtitle,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: manrope(11.5, color: Tpl.slate400),
            ),
            const SizedBox(height: 8),
            Row(
              children: [
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                  decoration: BoxDecoration(
                    color: station.accentColor.withValues(alpha: 0.14),
                    borderRadius: BorderRadius.circular(99),
                  ),
                  child: Text(
                    station.categoryLabel,
                    style: manrope(10, weight: FontWeight.w700, color: station.accentColor),
                  ),
                ),
                const Spacer(),
                if (isBuffering)
                  const SizedBox(
                    width: 14,
                    height: 14,
                    child: CircularProgressIndicator(strokeWidth: 2, color: Tpl.lime400),
                  )
                else if (isPlaying)
                  const RadioEqualizerBars(active: true, height: 13, barCount: 3)
                else
                  const Icon(Icons.play_circle_fill_rounded, color: Tpl.lime400, size: 22),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

class _RadioStationTile extends StatelessWidget {
  const _RadioStationTile({
    required this.station,
    required this.ctrl,
    required this.queue,
  });

  final RadioStation station;
  final RadioPlayerController ctrl;
  final List<RadioStation> queue;

  @override
  Widget build(BuildContext context) {
    final isCurrent = ctrl.currentStation?.id == station.id;
    final isPlaying = isCurrent && ctrl.isPlaying;
    final isBuffering = isCurrent && ctrl.isBuffering;
    final isFav = ctrl.isFavorite(station.id);

    return TplPressable(
      onTap: () => ctrl.playStation(station, queue: queue),
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 180),
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        decoration: BoxDecoration(
          color: isCurrent ? Tpl.slate800.withValues(alpha: 0.85) : Tpl.slate900,
          borderRadius: BorderRadius.circular(18),
          border: Border.all(
            color: isCurrent ? Tpl.lime400.withValues(alpha: 0.55) : Tpl.hairline(0.06),
          ),
        ),
        child: Row(
          children: [
            RadioStationArtwork(
              station: station,
              size: 54,
              radius: 14,
              highlighted: isPlaying,
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          station.name,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: manrope(
                            14.5,
                            weight: FontWeight.w800,
                            color: isCurrent ? Tpl.lime400 : Colors.white,
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 4),
                  Row(
                    children: [
                      Flexible(
                        child: Text(
                          isPlaying && ctrl.nowPlaying.isNotEmpty
                              ? ctrl.nowPlaying
                              : station.displaySubtitle,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: manrope(
                            12,
                            weight: FontWeight.w600,
                            color: isPlaying && ctrl.nowPlaying.isNotEmpty
                                ? Tpl.lime300
                                : Tpl.slate400,
                          ),
                        ),
                      ),
                      const SizedBox(width: 6),
                      Container(
                        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1.5),
                        decoration: BoxDecoration(
                          color: station.accentColor.withValues(alpha: 0.14),
                          borderRadius: BorderRadius.circular(99),
                        ),
                        child: Text(
                          station.categoryLabel,
                          style: manrope(9.5, weight: FontWeight.w700, color: station.accentColor),
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            ),
            const SizedBox(width: 4),
            IconButton(
              tooltip: isFav ? 'Ondoa kwenye pendwa' : 'Weka kwenye pendwa',
              visualDensity: VisualDensity.compact,
              onPressed: () => ctrl.toggleFavorite(station),
              icon: Icon(
                isFav ? Icons.favorite_rounded : Icons.favorite_border_rounded,
                color: isFav ? const Color(0xFFF43F5E) : Tpl.slate500,
                size: 20,
              ),
            ),
            const SizedBox(width: 2),
            Container(
              width: 38,
              height: 38,
              decoration: BoxDecoration(
                color: isCurrent ? Tpl.lime400 : Tpl.slate800,
                shape: BoxShape.circle,
              ),
              alignment: Alignment.center,
              child: isBuffering
                  ? const SizedBox(
                      width: 17,
                      height: 17,
                      child: CircularProgressIndicator(strokeWidth: 2.2, color: Tpl.slate950),
                    )
                  : isPlaying
                      ? const RadioEqualizerBars(
                          active: true,
                          color: Tpl.slate950,
                          height: 14,
                          barCount: 3,
                        )
                      : Icon(
                          Icons.play_arrow_rounded,
                          color: isCurrent ? Tpl.slate950 : Colors.white,
                          size: 22,
                        ),
            ),
          ],
        ),
      ),
    );
  }
}
