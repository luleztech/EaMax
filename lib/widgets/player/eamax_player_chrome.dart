import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter/material.dart';

import '../../models/channel_ui.dart';
import '../../player/eamax_player_theme.dart';

class EamaxGreenBadge extends StatelessWidget {
  final String text;
  final Color color;
  final Color textColor;
  final IconData? icon;

  const EamaxGreenBadge(
    this.text, {
    super.key,
    this.color = EamaxPlayerColors.green,
    this.textColor = Colors.white,
    this.icon,
  });

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      decoration: BoxDecoration(color: color, borderRadius: BorderRadius.circular(8)),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (icon != null) ...[
            Icon(icon, size: 11, color: textColor),
            const SizedBox(width: 3),
          ],
          Text(
            text,
            style: EamaxPlayerTheme.body(9.5, color: textColor, weight: FontWeight.w800),
          ),
        ],
      ),
    );
  }
}

class EamaxPremiumBadge extends StatelessWidget {
  final bool isPremium;

  const EamaxPremiumBadge({super.key, required this.isPremium});

  @override
  Widget build(BuildContext context) {
    if (isPremium) {
      return const EamaxGreenBadge('Imelipiwa', icon: Icons.verified_rounded);
    }
    return const EamaxGreenBadge('MALIPO');
  }
}

class EamaxPulseDot extends StatefulWidget {
  final Color color;
  final double size;

  const EamaxPulseDot({super.key, this.color = EamaxPlayerColors.green, this.size = 8});

  @override
  State<EamaxPulseDot> createState() => _EamaxPulseDotState();
}

class _EamaxPulseDotState extends State<EamaxPulseDot> with SingleTickerProviderStateMixin {
  late final AnimationController _c =
      AnimationController(vsync: this, duration: const Duration(milliseconds: 1100))
        ..repeat(reverse: true);

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return FadeTransition(
      opacity: Tween(begin: 0.5, end: 1.0).animate(_c),
      child: ScaleTransition(
        scale: Tween(begin: 0.85, end: 1.15).animate(_c),
        child: Container(
          width: widget.size,
          height: widget.size,
          decoration: BoxDecoration(color: widget.color, shape: BoxShape.circle),
        ),
      ),
    );
  }
}

class EamaxEqualizer extends StatefulWidget {
  final Color color;
  final double height;

  const EamaxEqualizer({super.key, this.color = EamaxPlayerColors.green, this.height = 16});

  @override
  State<EamaxEqualizer> createState() => _EamaxEqualizerState();
}

class _EamaxEqualizerState extends State<EamaxEqualizer> with TickerProviderStateMixin {
  late final List<AnimationController> _cs = List.generate(
    3,
    (i) => AnimationController(vsync: this, duration: const Duration(milliseconds: 800))
      ..repeat(reverse: true)
      ..value = i * 0.25,
  );

  @override
  void dispose() {
    for (final c in _cs) {
      c.dispose();
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.end,
      children: List.generate(3, (i) {
        return Padding(
          padding: const EdgeInsets.symmetric(horizontal: 1.2),
          child: AnimatedBuilder(
            animation: _cs[i],
            builder: (_, _) => Container(
              width: 3.2,
              height: widget.height * (0.35 + 0.65 * _cs[i].value),
              decoration: BoxDecoration(
                color: widget.color,
                borderRadius: BorderRadius.circular(2),
              ),
            ),
          ),
        );
      }),
    );
  }
}

class EamaxChannelArt extends StatelessWidget {
  final ChannelUi channel;
  final double? width;
  final double? height;
  final BorderRadius borderRadius;
  final BoxFit fit;

  const EamaxChannelArt({
    super.key,
    required this.channel,
    this.width,
    this.height,
    this.borderRadius = BorderRadius.zero,
    this.fit = BoxFit.cover,
  });

  @override
  Widget build(BuildContext context) {
    const gradient = LinearGradient(
      colors: [EamaxPlayerColors.navy, EamaxPlayerColors.navyMid],
      begin: Alignment.topLeft,
      end: Alignment.bottomRight,
    );
    final resolvedUrl = (channel.thumbnailUrl ?? '').trim();
    return ClipRRect(
      borderRadius: borderRadius,
      child: SizedBox(
        width: width,
        height: height,
        child: resolvedUrl.isEmpty
            ? DecoratedBox(
                decoration: const BoxDecoration(gradient: gradient),
                child: Center(
                  child: Text(
                    channel.name.isEmpty
                        ? '?'
                        : channel.name.substring(0, channel.name.length.clamp(0, 2)).toUpperCase(),
                    style: EamaxPlayerTheme.body(16, color: Colors.white, weight: FontWeight.w800),
                  ),
                ),
              )
            : CachedNetworkImage(
                imageUrl: resolvedUrl,
                width: width,
                height: height,
                fit: fit,
                fadeInDuration: const Duration(milliseconds: 250),
                placeholder: (_, _) => const DecoratedBox(decoration: BoxDecoration(gradient: gradient)),
                errorWidget: (_, _, _) => const DecoratedBox(
                  decoration: BoxDecoration(gradient: gradient),
                  child: Center(
                    child: Icon(Icons.tv_rounded, color: Colors.white70),
                  ),
                ),
              ),
      ),
    );
  }
}
