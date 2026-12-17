import 'dart:math' as math;
import 'dart:ui';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:share_plus/share_plus.dart';

import '../models/radio_station.dart';
import '../services/radio_player_controller.dart';
import '../theme/app_theme.dart';
import '../theme/app_typography.dart';
import 'safe_network_image.dart';
import 'template_ui.dart';

/// Height of the floating mini-player bar (used to pad scrollable screens when active).
const double kRadioMiniPlayerHeight = 76.0;

/// Animated 4-bar live audio equalizer shown on active radio stations.
class RadioEqualizerBars extends StatefulWidget {
  const RadioEqualizerBars({
    super.key,
    required this.active,
    this.color = Tpl.lime400,
    this.height = 16,
    this.barCount = 4,
  });

  final bool active;
  final Color color;
  final double height;
  final int barCount;

  @override
  State<RadioEqualizerBars> createState() => _RadioEqualizerBarsState();
}

class _RadioEqualizerBarsState extends State<RadioEqualizerBars>
    with SingleTickerProviderStateMixin {
  late final AnimationController _ctrl;

  @override
  void initState() {
    super.initState();
    _ctrl = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 950),
    );
    if (widget.active) _ctrl.repeat();
  }

  @override
  void didUpdateWidget(covariant RadioEqualizerBars oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.active && !_ctrl.isAnimating) {
      _ctrl.repeat();
    } else if (!widget.active && _ctrl.isAnimating) {
      _ctrl.stop();
    }
  }

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: _ctrl,
      builder: (_, _) {
        final t = _ctrl.value * 2 * math.pi;
        return SizedBox(
          height: widget.height,
          child: Row(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.end,
            children: List.generate(widget.barCount, (i) {
              final wave = widget.active
                  ? 0.25 + 0.75 * ((math.sin(t * (1.2 + i * 0.35) + i * 1.4) + 1) / 2)
                  : 0.28 + (i.isEven ? 0.14 : 0.0);
              return Container(
                width: 3,
                height: (widget.height * wave).clamp(3.0, widget.height),
                margin: EdgeInsets.only(right: i == widget.barCount - 1 ? 0 : 2.5),
                decoration: BoxDecoration(
                  color: widget.color,
                  borderRadius: BorderRadius.circular(99),
                ),
              );
            }),
          ),
        );
      },
    );
  }
}

/// Crisp rounded station logo with graceful fallback.
class RadioStationArtwork extends StatelessWidget {
  const RadioStationArtwork({
    super.key,
    required this.station,
    this.size = 54,
    this.radius = 14,
    this.highlighted = false,
  });

  final RadioStation station;
  final double size;
  final double radius;
  final bool highlighted;

  String _initials(String name) {
    final parts = name.trim().split(RegExp(r'\s+')).where((p) => p.isNotEmpty).toList();
    if (parts.isEmpty) return 'FM';
    if (parts.length == 1) {
      return parts.first.substring(0, math.min(2, parts.first.length)).toUpperCase();
    }
    return '${parts[0][0]}${parts[1][0]}'.toUpperCase();
  }

  @override
  Widget build(BuildContext context) {
    final url = SafeNetworkImage.sanitize(station.logoUrl);
    final accent = station.accentColor;

    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(radius),
        color: Tpl.slate800,
        border: Border.all(
          color: highlighted ? Tpl.lime400 : Tpl.hairline(0.08),
          width: highlighted ? 1.8 : 1,
        ),
        boxShadow: highlighted
            ? [
                BoxShadow(
                  color: Tpl.lime400.withValues(alpha: 0.26),
                  blurRadius: 14,
                  offset: const Offset(0, 4),
                ),
              ]
            : null,
      ),
      clipBehavior: Clip.antiAlias,
      child: url.isNotEmpty
          ? ColoredBox(
              color: Colors.white.withValues(alpha: 0.96),
              child: SafeNetworkImage(
                imageUrl: url,
                width: size,
                height: size,
                fit: BoxFit.cover,
                placeholderColor: Tpl.slate800,
                errorWidget: (_, _, _) => _fallback(accent),
              ),
            )
          : _fallback(accent),
    );
  }

  Widget _fallback(Color accent) {
    return Container(
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [
            accent.withValues(alpha: 0.35),
            Tpl.slate900,
          ],
        ),
      ),
      alignment: Alignment.center,
      child: Text(
        _initials(station.name),
        style: manrope(size * 0.30, weight: FontWeight.w800, color: Colors.white),
      ),
    );
  }
}

/// Persistent floating mini-player bar rendered above the bottom navigation bar.
class RadioMiniPlayer extends StatelessWidget {
  const RadioMiniPlayer({super.key});

  @override
  Widget build(BuildContext context) {
    final ctrl = context.watch<RadioPlayerController>();
    final station = ctrl.currentStation;
    if (station == null || ctrl.status == RadioPlaybackStatus.idle) {
      return const SizedBox.shrink();
    }

    final isPlaying = ctrl.isPlaying;
    final isBuffering = ctrl.isBuffering;
    final isError = ctrl.status == RadioPlaybackStatus.error;

    final subtitle = isError
        ? (ctrl.errorMessage.isNotEmpty ? ctrl.errorMessage : 'Imeshindwa kucheza')
        : isBuffering
            ? 'Inaunganisha ${station.shortFreq}…'
            : (ctrl.nowPlaying.isNotEmpty ? ctrl.nowPlaying : station.displaySubtitle);

    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 0, 12, 8),
      child: GestureDetector(
        onTap: () => showRadioStudioSheet(context),
        child: ClipRRect(
          borderRadius: BorderRadius.circular(20),
          child: BackdropFilter(
            filter: ImageFilter.blur(sigmaX: 20, sigmaY: 20),
            child: Container(
              height: 66,
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
              decoration: BoxDecoration(
                color: Tpl.slate900.withValues(alpha: 0.94),
                borderRadius: BorderRadius.circular(20),
                border: Border.all(
                  color: isError
                      ? Tpl.red400.withValues(alpha: 0.5)
                      : (isPlaying
                          ? Tpl.lime400.withValues(alpha: 0.45)
                          : Tpl.hairline(0.10)),
                ),
                boxShadow: [
                  BoxShadow(
                    color: Colors.black.withValues(alpha: 0.45),
                    blurRadius: 18,
                    offset: const Offset(0, 8),
                  ),
                ],
              ),
              child: Row(
                children: [
                  RadioStationArtwork(
                    station: station,
                    size: 48,
                    radius: 12,
                    highlighted: isPlaying,
                  ),
                  const SizedBox(width: 11),
                  Expanded(
                    child: Column(
                      mainAxisAlignment: MainAxisAlignment.center,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            if (isPlaying) ...[
                              const RadioEqualizerBars(active: true, height: 11, barCount: 3),
                              const SizedBox(width: 6),
                            ],
                            Expanded(
                              child: Text(
                                station.name,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: manrope(13.5, weight: FontWeight.w800, color: Colors.white),
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 2),
                        Text(
                          subtitle,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: manrope(
                            11.5,
                            weight: FontWeight.w600,
                            color: isError
                                ? Tpl.red400
                                : (isPlaying ? Tpl.lime400 : Tpl.slate400),
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 4),
                  IconButton(
                    tooltip: 'Kituo kinachofuata',
                    visualDensity: VisualDensity.compact,
                    onPressed: ctrl.nextStation,
                    icon: const Icon(Icons.skip_next_rounded, color: Tpl.slate300, size: 22),
                  ),
                  GestureDetector(
                    onTap: ctrl.togglePlayPause,
                    child: Container(
                      width: 40,
                      height: 40,
                      decoration: BoxDecoration(
                        color: Tpl.lime400,
                        shape: BoxShape.circle,
                        boxShadow: [
                          BoxShadow(
                            color: Tpl.lime400.withValues(alpha: 0.3),
                            blurRadius: 10,
                          ),
                        ],
                      ),
                      alignment: Alignment.center,
                      child: isBuffering
                          ? const SizedBox(
                              width: 18,
                              height: 18,
                              child: CircularProgressIndicator(
                                strokeWidth: 2.3,
                                color: Tpl.slate950,
                              ),
                            )
                          : Icon(
                              isPlaying
                                  ? Icons.pause_rounded
                                  : (isError ? Icons.refresh_rounded : Icons.play_arrow_rounded),
                              color: Tpl.slate950,
                              size: 24,
                            ),
                    ),
                  ),
                  const SizedBox(width: 2),
                  IconButton(
                    tooltip: 'Funga redio',
                    visualDensity: VisualDensity.compact,
                    onPressed: ctrl.stop,
                    icon: const Icon(Icons.close_rounded, color: Tpl.slate400, size: 20),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Opens the full expandable Studio Radio Player modal sheet.
Future<void> showRadioStudioSheet(BuildContext context) {
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    backgroundColor: Colors.transparent,
    builder: (_) => const RadioStudioSheet(),
  );
}

class RadioStudioSheet extends StatelessWidget {
  const RadioStudioSheet({super.key});

  String _formatDuration(Duration d) {
    final mins = d.inMinutes.toString().padLeft(2, '0');
    final secs = (d.inSeconds % 60).toString().padLeft(2, '0');
    return '$mins:$secs';
  }

  void _openSleepTimerPicker(BuildContext context, RadioPlayerController ctrl) {
    const presets = <(String, Duration?)>[
      ('Zima timer', null),
      ('Dakika 15', Duration(minutes: 15)),
      ('Dakika 30', Duration(minutes: 30)),
      ('Dakika 45', Duration(minutes: 45)),
      ('Saa 1 (Dakika 60)', Duration(minutes: 60)),
    ];
    showModalBottomSheet<void>(
      context: context,
      backgroundColor: Tpl.slate900,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
      ),
      builder: (ctx) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(20, 14, 20, 20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Center(
                child: Container(
                  width: 38,
                  height: 4,
                  decoration: BoxDecoration(
                    color: Tpl.slate700,
                    borderRadius: BorderRadius.circular(99),
                  ),
                ),
              ),
              const SizedBox(height: 16),
              Text(
                'Sleep Timer (Kuzima Redio)',
                style: manrope(17, weight: FontWeight.w800, color: Colors.white),
              ),
              const SizedBox(height: 4),
              Text(
                'Redio itajizima yenyewe muda ukiisha',
                style: manrope(12.5, color: Tpl.slate400),
              ),
              const SizedBox(height: 14),
              for (final p in presets)
                ListTile(
                  contentPadding: const EdgeInsets.symmetric(horizontal: 6),
                  leading: Icon(
                    p.$2 == null ? Icons.timer_off_rounded : Icons.bedtime_rounded,
                    color: p.$2 == null ? Tpl.slate400 : Tpl.lime400,
                  ),
                  title: Text(
                    p.$1,
                    style: manrope(14.5, weight: FontWeight.w700, color: Colors.white),
                  ),
                  onTap: () {
                    ctrl.setSleepTimer(p.$2);
                    Navigator.of(ctx).pop();
                  },
                ),
            ],
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final ctrl = context.watch<RadioPlayerController>();
    final station = ctrl.currentStation;
    if (station == null) {
      return const SizedBox.shrink();
    }

    final isPlaying = ctrl.isPlaying;
    final isBuffering = ctrl.isBuffering;
    final isError = ctrl.status == RadioPlaybackStatus.error;
    final isFav = ctrl.isFavorite(station.id);
    final accent = station.accentColor;
    final sleepRem = ctrl.sleepRemaining;

    return Container(
      decoration: BoxDecoration(
        color: Tpl.slate950,
        borderRadius: const BorderRadius.vertical(top: Radius.circular(28)),
        border: Border(top: BorderSide(color: Tpl.hairline(0.10))),
        gradient: RadialGradient(
          center: const Alignment(0, -0.55),
          radius: 1.05,
          colors: [
            accent.withValues(alpha: 0.22),
            Tpl.slate950,
          ],
        ),
      ),
      child: SingleChildScrollView(
        padding: EdgeInsets.fromLTRB(
          22,
          12,
          22,
          MediaQuery.paddingOf(context).bottom + 24,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            // Drag handle
            Container(
              width: 42,
              height: 4,
              decoration: BoxDecoration(
                color: Tpl.slate700,
                borderRadius: BorderRadius.circular(99),
              ),
            ),
            const SizedBox(height: 16),

            // Top action bar
            Row(
              children: [
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                  decoration: BoxDecoration(
                    color: Tpl.lime400.withValues(alpha: 0.14),
                    borderRadius: BorderRadius.circular(999),
                    border: Border.all(color: Tpl.lime400.withValues(alpha: 0.35)),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Container(
                        width: 7,
                        height: 7,
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          color: isError ? Tpl.red400 : Tpl.lime400,
                        ),
                      ),
                      const SizedBox(width: 6),
                      Text(
                        isError ? 'OFFLINE' : 'LIVE FM · BURE',
                        style: manrope(10.5, weight: FontWeight.w800, color: Tpl.lime400, letterSpacing: 0.8),
                      ),
                    ],
                  ),
                ),
                const Spacer(),
                if (sleepRem != null)
                  GestureDetector(
                    onTap: () => _openSleepTimerPicker(context, ctrl),
                    child: Container(
                      margin: const EdgeInsets.only(right: 8),
                      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                      decoration: BoxDecoration(
                        color: Tpl.slate800,
                        borderRadius: BorderRadius.circular(999),
                        border: Border.all(color: Tpl.lime400.withValues(alpha: 0.4)),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          const Icon(Icons.bedtime_rounded, size: 14, color: Tpl.lime400),
                          const SizedBox(width: 5),
                          Text(
                            _formatDuration(sleepRem),
                            style: manrope(11.5, weight: FontWeight.w800, color: Colors.white),
                          ),
                        ],
                      ),
                    ),
                  )
                else
                  IconButton(
                    tooltip: 'Sleep Timer',
                    onPressed: () => _openSleepTimerPicker(context, ctrl),
                    icon: const Icon(Icons.bedtime_outlined, color: Tpl.slate300, size: 22),
                  ),
                IconButton(
                  tooltip: 'Shiriki kituo',
                  onPressed: () {
                    final link = station.pageUrl.isNotEmpty
                        ? station.pageUrl
                        : 'https://radio-tanzania.com/';
                    SharePlus.instance.share(
                      ShareParams(
                        text: 'Sikiliza ${station.name} (${station.displaySubtitle}) BURE kupitia EaMax! $link',
                      ),
                    );
                  },
                  icon: const Icon(Icons.share_rounded, color: Tpl.slate300, size: 21),
                ),
                IconButton(
                  tooltip: 'Shusha chini',
                  onPressed: () => Navigator.of(context).pop(),
                  icon: const Icon(Icons.keyboard_arrow_down_rounded, color: Tpl.slate300, size: 28),
                ),
              ],
            ),

            const SizedBox(height: 22),

            // Station artwork centerpiece
            Stack(
              alignment: Alignment.center,
              children: [
                AnimatedContainer(
                  duration: const Duration(milliseconds: 350),
                  width: isPlaying ? 204 : 186,
                  height: isPlaying ? 204 : 186,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: (isPlaying ? Tpl.lime400 : accent).withValues(alpha: 0.08),
                    border: Border.all(
                      color: (isPlaying ? Tpl.lime400 : accent).withValues(alpha: 0.22),
                    ),
                  ),
                ),
                RadioStationArtwork(
                  station: station,
                  size: 158,
                  radius: 32,
                  highlighted: isPlaying,
                ),
                if (station.frequency.isNotEmpty)
                  Positioned(
                    bottom: 6,
                    child: Container(
                      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
                      decoration: BoxDecoration(
                        color: Tpl.slate950.withValues(alpha: 0.92),
                        borderRadius: BorderRadius.circular(999),
                        border: Border.all(color: Tpl.lime400.withValues(alpha: 0.55)),
                      ),
                      child: Text(
                        station.frequency,
                        style: manrope(11.5, weight: FontWeight.w800, color: Tpl.lime400),
                      ),
                    ),
                  ),
              ],
            ),

            const SizedBox(height: 22),

            // Station title + city + category
            Text(
              station.name,
              textAlign: TextAlign.center,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: manrope(24, weight: FontWeight.w800, color: Colors.white, height: 1.2),
            ),
            const SizedBox(height: 6),
            Text(
              '${station.displaySubtitle} · ${station.categoryLabel}',
              textAlign: TextAlign.center,
              style: manrope(13.5, weight: FontWeight.w600, color: Tpl.slate400),
            ),

            const SizedBox(height: 16),

            // Live Now-Playing / Status pill
            Container(
              width: double.infinity,
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 11),
              decoration: BoxDecoration(
                color: Tpl.slate900,
                borderRadius: BorderRadius.circular(16),
                border: Border.all(
                  color: isError ? Tpl.red400.withValues(alpha: 0.45) : Tpl.hairline(0.08),
                ),
              ),
              child: Row(
                children: [
                  if (isPlaying)
                    const RadioEqualizerBars(active: true, height: 18, barCount: 4)
                  else if (isBuffering)
                    const SizedBox(
                      width: 16,
                      height: 16,
                      child: CircularProgressIndicator(strokeWidth: 2, color: Tpl.lime400),
                    )
                  else
                    Icon(
                      isError ? Icons.wifi_off_rounded : Icons.radio_rounded,
                      color: isError ? Tpl.red400 : Tpl.slate400,
                      size: 18,
                    ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          isError
                              ? 'Tatizo la muunganisho'
                              : isBuffering
                                  ? 'Inaunganisha matangazo ya moja kwa moja…'
                                  : (ctrl.nowPlaying.isNotEmpty
                                      ? ctrl.nowPlaying
                                      : 'Matangazo ya Moja kwa Moja · Tanzania'),
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: manrope(
                            13,
                            weight: FontWeight.w700,
                            color: isError ? Tpl.red400 : Colors.white,
                          ),
                        ),
                        if (isError && ctrl.errorMessage.isNotEmpty) ...[
                          const SizedBox(height: 2),
                          Text(
                            ctrl.errorMessage,
                            style: manrope(11.5, color: Tpl.slate400),
                          ),
                        ] else if (ctrl.bitrateKbps > 0 && isPlaying) ...[
                          const SizedBox(height: 2),
                          Text(
                            'HD Audio · ${ctrl.bitrateKbps} kbps · Bure 100%',
                            style: manrope(11, weight: FontWeight.w600, color: Tpl.lime400),
                          ),
                        ],
                      ],
                    ),
                  ),
                ],
              ),
            ),

            const SizedBox(height: 26),

            // Transport controls
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceEvenly,
              children: [
                IconButton(
                  tooltip: isFav ? 'Ondoa kwenye pendwa' : 'Weka kwenye pendwa',
                  onPressed: () => ctrl.toggleFavorite(station),
                  icon: Icon(
                    isFav ? Icons.favorite_rounded : Icons.favorite_border_rounded,
                    color: isFav ? const Color(0xFFF43F5E) : Tpl.slate300,
                    size: 26,
                  ),
                ),
                TplPressable(
                  onTap: ctrl.previousStation,
                  child: Container(
                    width: 48,
                    height: 48,
                    decoration: BoxDecoration(
                      color: Tpl.slate900,
                      shape: BoxShape.circle,
                      border: Border.all(color: Tpl.hairline(0.08)),
                    ),
                    alignment: Alignment.center,
                    child: const Icon(Icons.skip_previous_rounded, color: Colors.white, size: 28),
                  ),
                ),
                TplPressable(
                  onTap: ctrl.togglePlayPause,
                  pressedScale: 0.94,
                  child: Container(
                    width: 74,
                    height: 74,
                    decoration: BoxDecoration(
                      color: Tpl.lime400,
                      shape: BoxShape.circle,
                      boxShadow: [
                        BoxShadow(
                          color: Tpl.lime400.withValues(alpha: 0.35),
                          blurRadius: 24,
                          offset: const Offset(0, 8),
                        ),
                      ],
                    ),
                    alignment: Alignment.center,
                    child: isBuffering
                        ? const SizedBox(
                            width: 28,
                            height: 28,
                            child: CircularProgressIndicator(
                              strokeWidth: 3,
                              color: Tpl.slate950,
                            ),
                          )
                        : Icon(
                            isPlaying
                                ? Icons.pause_rounded
                                : (isError ? Icons.refresh_rounded : Icons.play_arrow_rounded),
                            color: Tpl.slate950,
                            size: 38,
                          ),
                  ),
                ),
                TplPressable(
                  onTap: ctrl.nextStation,
                  child: Container(
                    width: 48,
                    height: 48,
                    decoration: BoxDecoration(
                      color: Tpl.slate900,
                      shape: BoxShape.circle,
                      border: Border.all(color: Tpl.hairline(0.08)),
                    ),
                    alignment: Alignment.center,
                    child: const Icon(Icons.skip_next_rounded, color: Colors.white, size: 28),
                  ),
                ),
                IconButton(
                  tooltip: ctrl.muted ? 'Washa sauti' : 'Zima sauti',
                  onPressed: ctrl.toggleMute,
                  icon: Icon(
                    ctrl.muted ? Icons.volume_off_rounded : Icons.volume_up_rounded,
                    color: ctrl.muted ? Tpl.red400 : Tpl.slate300,
                    size: 25,
                  ),
                ),
              ],
            ),

            const SizedBox(height: 18),

            // Volume slider
            Row(
              children: [
                const Icon(Icons.volume_down_rounded, color: Tpl.slate500, size: 18),
                Expanded(
                  child: SliderTheme(
                    data: SliderTheme.of(context).copyWith(
                      activeTrackColor: Tpl.lime400,
                      inactiveTrackColor: Tpl.slate800,
                      thumbColor: Colors.white,
                      overlayColor: Tpl.lime400.withValues(alpha: 0.16),
                      trackHeight: 3.5,
                      thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 7),
                    ),
                    child: Slider(
                      value: ctrl.muted ? 0.0 : ctrl.volume,
                      onChanged: ctrl.setVolume,
                    ),
                  ),
                ),
                const Icon(Icons.volume_up_rounded, color: Tpl.slate500, size: 18),
              ],
            ),
          ],
        ),
      ),
    );
  }
}
