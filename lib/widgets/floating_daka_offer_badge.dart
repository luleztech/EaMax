import 'dart:async';

import 'package:flutter/material.dart';

import '../models/promotion.dart';
import '../theme/app_theme.dart';
import '../theme/app_typography.dart';

/// Single solid-color pro floating "Daka Ofa" badge shown to free & expired users
/// who skipped an active offer popup. Auto-hides on expiry or when remaining hits 0.
class FloatingDakaOfferBadge extends StatefulWidget {
  const FloatingDakaOfferBadge({
    super.key,
    required this.offer,
    required this.onTap,
    required this.onExpired,
  });

  final Promotion offer;
  final VoidCallback onTap;
  final VoidCallback onExpired;

  @override
  State<FloatingDakaOfferBadge> createState() => _FloatingDakaOfferBadgeState();
}

class _FloatingDakaOfferBadgeState extends State<FloatingDakaOfferBadge>
    with SingleTickerProviderStateMixin {
  late final AnimationController _pulseCtrl;
  Timer? _timer;
  Duration? _remaining;
  bool _expiredNotified = false;

  @override
  void initState() {
    super.initState();
    _pulseCtrl = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 1600),
    )..repeat(reverse: true);
    _syncCountdown();
  }

  @override
  void didUpdateWidget(covariant FloatingDakaOfferBadge oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.offer.id != widget.offer.id ||
        oldWidget.offer.offerEndsAt != widget.offer.offerEndsAt) {
      _expiredNotified = false;
      _syncCountdown();
    }
  }

  void _syncCountdown() {
    _timer?.cancel();
    _timer = null;
    final ends = widget.offer.offerEndsAt;
    if (ends == null) {
      _remaining = null;
      return;
    }
    void tick() {
      final left = ends.difference(DateTime.now());
      if (!mounted) return;
      if (left.isNegative || left.inSeconds <= 0) {
        setState(() => _remaining = Duration.zero);
        _timer?.cancel();
        if (!_expiredNotified) {
          _expiredNotified = true;
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (mounted) widget.onExpired();
          });
        }
        return;
      }
      setState(() => _remaining = left);
    }

    tick();
    _timer = Timer.periodic(const Duration(seconds: 1), (_) => tick());
  }

  @override
  void dispose() {
    _timer?.cancel();
    _pulseCtrl.dispose();
    super.dispose();
  }

  String _compactCountdown(Duration d) {
    String p2(int n) => n.toString().padLeft(2, '0');
    if (d.inDays > 0) {
      return '${d.inDays}d ${p2(d.inHours % 24)}h:${p2(d.inMinutes % 60)}m';
    }
    if (d.inHours > 0) {
      return '${p2(d.inHours)}:${p2(d.inMinutes % 60)}:${p2(d.inSeconds % 60)}';
    }
    return '${p2(d.inMinutes)}:${p2(d.inSeconds % 60)}';
  }

  @override
  Widget build(BuildContext context) {
    final offer = widget.offer;
    if (!offer.isOfferStillOpen) return const SizedBox.shrink();

    final isFree = offer.isFreeOffer;
    final parts = <String>[];
    if (_remaining != null && _remaining!.inSeconds > 0) {
      parts.add(_compactCountdown(_remaining!));
    } else if (isFree) {
      parts.add(offer.periodLabelSw);
    } else if (offer.discountPercent > 0) {
      parts.add('-${offer.discountPercent}%');
    }
    if (offer.hasQuotaLimit && offer.remainingClaims != null) {
      parts.add('${offer.remainingClaims} zimebaki');
    }
    final subLine = parts.isNotEmpty ? parts.join(' · ') : 'Gusa kudaka';

    return AnimatedBuilder(
      animation: _pulseCtrl,
      builder: (context, child) {
        final v = _pulseCtrl.value;
        return Container(
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(999),
            boxShadow: [
              BoxShadow(
                color: Tpl.lime400.withValues(alpha: 0.16 + v * 0.16),
                blurRadius: 14 + v * 6,
                offset: const Offset(0, 4),
              ),
              BoxShadow(
                color: Colors.black.withValues(alpha: 0.5),
                blurRadius: 14,
                offset: const Offset(0, 6),
              ),
            ],
          ),
          child: child,
        );
      },
      child: Material(
        color: Tpl.slate900,
        borderRadius: BorderRadius.circular(999),
        child: InkWell(
          onTap: widget.onTap,
          borderRadius: BorderRadius.circular(999),
          child: Container(
            padding: const EdgeInsets.fromLTRB(7, 7, 14, 7),
            decoration: BoxDecoration(
              color: Tpl.slate900,
              borderRadius: BorderRadius.circular(999),
              border: Border.all(
                color: Tpl.lime400.withValues(alpha: 0.7),
                width: 1.3,
              ),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Container(
                  width: 34,
                  height: 34,
                  decoration: const BoxDecoration(
                    color: Tpl.lime400,
                    shape: BoxShape.circle,
                  ),
                  alignment: Alignment.center,
                  child: Icon(
                    isFree ? Icons.card_giftcard_rounded : Icons.local_offer_rounded,
                    color: Tpl.slate950,
                    size: 18,
                  ),
                ),
                const SizedBox(width: 9),
                Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          'Daka Ofa',
                          style: manrope(
                            13.5,
                            weight: FontWeight.w800,
                            color: Colors.white,
                            height: 1.1,
                          ),
                        ),
                        const SizedBox(width: 5),
                        Container(
                          padding: const EdgeInsets.symmetric(horizontal: 5.5, vertical: 1.5),
                          decoration: BoxDecoration(
                            color: Tpl.lime400,
                            borderRadius: BorderRadius.circular(999),
                          ),
                          child: Text(
                            isFree
                                ? 'BURE'
                                : (offer.discountPercent > 0
                                    ? '-${offer.discountPercent}%'
                                    : 'OFA'),
                            style: manrope(8.5, weight: FontWeight.w800, color: Tpl.slate950),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 2),
                    Text(
                      subLine,
                      style: manrope(
                        10.5,
                        weight: FontWeight.w700,
                        color: Tpl.lime300,
                        height: 1.1,
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
