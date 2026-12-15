import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../theme/app_typography.dart';

/// Server-returned Welcome Offer grant shown on first app open.
class WelcomeOfferGrant {
  final String badgeText;
  final String title;
  final String message;
  final String buttonText;
  final int durationMinutes;
  final bool showConfetti;
  final DateTime? expiresAt;

  const WelcomeOfferGrant({
    required this.badgeText,
    required this.title,
    required this.message,
    required this.buttonText,
    required this.durationMinutes,
    required this.showConfetti,
    this.expiresAt,
  });

  factory WelcomeOfferGrant.fromJson(Map<String, dynamic> json) {
    final mins = (json['durationMinutes'] as num?)?.toInt() ?? 60;
    final expRaw = json['expiresAt']?.toString();
    return WelcomeOfferGrant(
      badgeText: (json['badgeText'] ?? 'ZAWADI YA KARIBU').toString().trim(),
      title: (json['title'] ?? 'Karibu EaMax! 🎉').toString().trim(),
      message: (json['message'] ?? 'Umezawadiwa muda wa lisaa 1 kutazama chaneli zote bure')
          .toString()
          .trim(),
      buttonText: (json['buttonText'] ?? 'Anza Kutazama Bure').toString().trim(),
      durationMinutes: mins > 0 ? mins : 60,
      showConfetti: json['showConfetti'] != false,
      expiresAt: expRaw != null && expRaw.isNotEmpty ? DateTime.tryParse(expRaw)?.toLocal() : null,
    );
  }

  /// Friendly Swahili duration badge (e.g. "LISAA 1 BURE", "DAKIKA 30 BURE", "MASAA 2 BURE").
  String get swahiliDurationBadge {
    if (durationMinutes == 60) return 'LISAA 1 BURE';
    if (durationMinutes < 60) return 'DAKIKA $durationMinutes BURE';
    if (durationMinutes % 1440 == 0) {
      final days = durationMinutes ~/ 1440;
      return days == 1 ? 'SIKU 1 BURE' : 'SIKU $days BURE';
    }
    if (durationMinutes % 60 == 0) {
      final hrs = durationMinutes ~/ 60;
      return hrs == 1 ? 'LISAA 1 BURE' : 'MASAA $hrs BURE';
    }
    final hrs = durationMinutes ~/ 60;
    final rem = durationMinutes % 60;
    return 'MASAA $hrs NA DAKIKA $rem BURE';
  }
}

enum _ParticleKind { flower, confetti, star, ring }

class _CelebrationParticle {
  _CelebrationParticle({
    required this.originX,
    required this.originY,
    required this.vx,
    required this.vy,
    required this.size,
    required this.color,
    required this.kind,
    required this.rotation,
    required this.spinSpeed,
    required this.delay,
    required this.swayAmp,
    required this.swayFreq,
  });

  final double originX; // normalized 0..1
  final double originY; // normalized 0..1
  final double vx;
  final double vy;
  final double size;
  final Color color;
  final _ParticleKind kind;
  final double rotation;
  final double spinSpeed;
  final double delay; // seconds
  final double swayAmp;
  final double swayFreq;
}

/// Full-screen celebratory Welcome Offer modal with explosive flower petals,
/// confetti cannons, pulsing gift emblem, and live free-time countdown.
class WelcomeOfferModal extends StatefulWidget {
  const WelcomeOfferModal({
    super.key,
    required this.offer,
    required this.onDismiss,
  });

  final WelcomeOfferGrant offer;
  final VoidCallback onDismiss;

  @override
  State<WelcomeOfferModal> createState() => _WelcomeOfferModalState();
}

class _WelcomeOfferModalState extends State<WelcomeOfferModal>
    with TickerProviderStateMixin {
  late final AnimationController _cardCtrl;
  late final AnimationController _confettiCtrl;
  late final AnimationController _pulseCtrl;
  late final List<_CelebrationParticle> _particles;
  Timer? _countdownTimer;
  Duration _remaining = Duration.zero;

  static const _palette = [
    Color(0xFFFB7185), // rose flower
    Color(0xFFFBBF24), // marigold gold
    Color(0xFF34D399), // emerald
    Color(0xFFA78BFA), // violet blossom
    Color(0xFF38BDF8), // sky blue
    Color(0xFFF472B6), // pink petal
    Color(0xFFFDE047), // sunny yellow
    Color(0xFF2DD4BF), // teal
  ];

  @override
  void initState() {
    super.initState();
    unawaited(HapticFeedback.heavyImpact());

    _cardCtrl = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 680),
    )..forward();

    _confettiCtrl = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 5200),
    );
    if (widget.offer.showConfetti) {
      _confettiCtrl.repeat();
    }

    _pulseCtrl = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 1600),
    )..repeat(reverse: true);

    _particles = _generateParticles();
    _syncRemaining();
    _countdownTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted) setState(_syncRemaining);
    });
  }

  void _syncRemaining() {
    final exp = widget.offer.expiresAt;
    if (exp == null) {
      _remaining = Duration(minutes: widget.offer.durationMinutes);
      return;
    }
    final diff = exp.difference(DateTime.now());
    _remaining = diff.isNegative ? Duration.zero : diff;
  }

  List<_CelebrationParticle> _generateParticles() {
    final rng = math.Random(42);
    final list = <_CelebrationParticle>[];

    // Wave 1: Explosive center flower + confetti burst
    for (var i = 0; i < 64; i++) {
      final angle = rng.nextDouble() * math.pi * 2;
      final speed = 180 + rng.nextDouble() * 440;
      final kind = i % 3 == 0
          ? _ParticleKind.flower
          : (i % 5 == 0
              ? _ParticleKind.star
              : (i % 7 == 0 ? _ParticleKind.ring : _ParticleKind.confetti));
      list.add(_CelebrationParticle(
        originX: 0.5,
        originY: 0.42,
        vx: math.cos(angle) * speed,
        vy: math.sin(angle) * speed - 190,
        size: kind == _ParticleKind.flower
            ? (11 + rng.nextDouble() * 9)
            : (7 + rng.nextDouble() * 7),
        color: _palette[i % _palette.length],
        kind: kind,
        rotation: rng.nextDouble() * math.pi * 2,
        spinSpeed: (rng.nextDouble() - 0.5) * 9,
        delay: rng.nextDouble() * 0.25,
        swayAmp: 12 + rng.nextDouble() * 24,
        swayFreq: 2 + rng.nextDouble() * 3,
      ));
    }

    // Wave 2: Left & right top celebration cannons (delayed)
    for (var i = 0; i < 36; i++) {
      final fromLeft = i.isEven;
      final angle = fromLeft
          ? (-0.35 + rng.nextDouble() * 0.9)
          : (math.pi - 0.55 + rng.nextDouble() * 0.9);
      final speed = 220 + rng.nextDouble() * 360;
      final kind = i % 2 == 0 ? _ParticleKind.flower : _ParticleKind.confetti;
      list.add(_CelebrationParticle(
        originX: fromLeft ? 0.08 : 0.92,
        originY: 0.16,
        vx: math.cos(angle) * speed,
        vy: math.sin(angle) * speed - 120,
        size: kind == _ParticleKind.flower
            ? (10 + rng.nextDouble() * 8)
            : (6 + rng.nextDouble() * 6),
        color: _palette[(i + 3) % _palette.length],
        kind: kind,
        rotation: rng.nextDouble() * math.pi * 2,
        spinSpeed: (rng.nextDouble() - 0.5) * 8,
        delay: 0.65 + rng.nextDouble() * 0.6,
        swayAmp: 14 + rng.nextDouble() * 20,
        swayFreq: 2 + rng.nextDouble() * 2.5,
      ));
    }

    return list;
  }

  String _formatRemaining(Duration d) {
    final hrs = d.inHours;
    final mins = d.inMinutes.remainder(60).toString().padLeft(2, '0');
    final secs = d.inSeconds.remainder(60).toString().padLeft(2, '0');
    if (hrs > 0) {
      return '${hrs.toString().padLeft(2, '0')}:$mins:$secs';
    }
    return '$mins:$secs';
  }

  @override
  void dispose() {
    _countdownTimer?.cancel();
    _cardCtrl.dispose();
    _confettiCtrl.dispose();
    _pulseCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final offer = widget.offer;
    final scaleAnim = CurvedAnimation(parent: _cardCtrl, curve: Curves.easeOutBack);
    final fadeAnim = CurvedAnimation(parent: _cardCtrl, curve: Curves.easeOut);

    return Material(
      color: Colors.transparent,
      child: Stack(
        fit: StackFit.expand,
        children: [
          // Dimmed festive backdrop
          FadeTransition(
            opacity: fadeAnim,
            child: Container(
              decoration: BoxDecoration(
                gradient: RadialGradient(
                  center: const Alignment(0, -0.15),
                  radius: 1.15,
                  colors: [
                    const Color(0xFF1E1B4B).withValues(alpha: 0.90),
                    const Color(0xFF030712).withValues(alpha: 0.95),
                  ],
                ),
              ),
            ),
          ),

          // Center card
          Center(
            child: SingleChildScrollView(
              padding: const EdgeInsets.symmetric(horizontal: 22, vertical: 28),
              child: ScaleTransition(
                scale: scaleAnim,
                child: FadeTransition(
                  opacity: fadeAnim,
                  child: Container(
                    constraints: const BoxConstraints(maxWidth: 380),
                    decoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(28),
                      gradient: const LinearGradient(
                        begin: Alignment.topLeft,
                        end: Alignment.bottomRight,
                        colors: [
                          Color(0xFF132238),
                          Color(0xFF0C1424),
                          Color(0xFF111827),
                        ],
                      ),
                      border: Border.all(
                        color: const Color(0xFFFBBF24).withValues(alpha: 0.55),
                        width: 1.5,
                      ),
                      boxShadow: [
                        BoxShadow(
                          color: const Color(0xFFF59E0B).withValues(alpha: 0.25),
                          blurRadius: 36,
                          spreadRadius: 2,
                          offset: const Offset(0, 12),
                        ),
                        BoxShadow(
                          color: const Color(0xFF10B981).withValues(alpha: 0.16),
                          blurRadius: 24,
                          offset: const Offset(0, -4),
                        ),
                      ],
                    ),
                    child: Stack(
                      children: [
                        // Subtle top shimmer highlight
                        Positioned(
                          top: -40,
                          left: 40,
                          right: 40,
                          child: Container(
                            height: 90,
                            decoration: BoxDecoration(
                              shape: BoxShape.circle,
                              gradient: RadialGradient(
                                colors: [
                                  const Color(0xFFFBBF24).withValues(alpha: 0.22),
                                  Colors.transparent,
                                ],
                              ),
                            ),
                          ),
                        ),
                        Padding(
                          padding: const EdgeInsets.fromLTRB(24, 26, 24, 24),
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              // Top badge pill
                              Container(
                                padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 5),
                                decoration: BoxDecoration(
                                  borderRadius: BorderRadius.circular(999),
                                  gradient: const LinearGradient(
                                    colors: [Color(0xFFF59E0B), Color(0xFFEC4899)],
                                  ),
                                  boxShadow: [
                                    BoxShadow(
                                      color: const Color(0xFFF59E0B).withValues(alpha: 0.35),
                                      blurRadius: 12,
                                      offset: const Offset(0, 4),
                                    ),
                                  ],
                                ),
                                child: Text(
                                  offer.badgeText.toUpperCase(),
                                  style: orbitron(9.5, weight: FontWeight.w900).copyWith(
                                    color: Colors.white,
                                    letterSpacing: 1.2,
                                  ),
                                ),
                              ),
                              const SizedBox(height: 18),

                              // Animated pulsing flower / gift emblem
                              AnimatedBuilder(
                                animation: _pulseCtrl,
                                builder: (_, child) {
                                  final s = 0.96 + _pulseCtrl.value * 0.08;
                                  return Transform.scale(scale: s, child: child);
                                },
                                child: Container(
                                  width: 86,
                                  height: 86,
                                  decoration: BoxDecoration(
                                    shape: BoxShape.circle,
                                    gradient: const LinearGradient(
                                      begin: Alignment.topLeft,
                                      end: Alignment.bottomRight,
                                      colors: [
                                        Color(0xFFFDE047),
                                        Color(0xFFF59E0B),
                                        Color(0xFFEC4899),
                                      ],
                                    ),
                                    boxShadow: [
                                      BoxShadow(
                                        color: const Color(0xFFFBBF24).withValues(alpha: 0.45),
                                        blurRadius: 24,
                                        spreadRadius: 2,
                                      ),
                                    ],
                                  ),
                                  alignment: Alignment.center,
                                  child: const Text('🎉', style: TextStyle(fontSize: 42)),
                                ),
                              ),
                              const SizedBox(height: 16),

                              // Title
                              Text(
                                offer.title,
                                textAlign: TextAlign.center,
                                style: rajdhani(24, weight: FontWeight.w800).copyWith(
                                  color: Colors.white,
                                  height: 1.15,
                                ),
                              ),
                              const SizedBox(height: 12),

                              // Duration + Live active timer pill
                              Container(
                                padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
                                decoration: BoxDecoration(
                                  color: const Color(0xFF10B981).withValues(alpha: 0.16),
                                  borderRadius: BorderRadius.circular(14),
                                  border: Border.all(
                                    color: const Color(0xFF34D399).withValues(alpha: 0.45),
                                  ),
                                ),
                                child: Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    const Icon(
                                      Icons.timer_outlined,
                                      size: 16,
                                      color: Color(0xFF34D399),
                                    ),
                                    const SizedBox(width: 7),
                                    Text(
                                      offer.swahiliDurationBadge,
                                      style: orbitron(10.5, weight: FontWeight.w900).copyWith(
                                        color: const Color(0xFF34D399),
                                      ),
                                    ),
                                    if (_remaining.inSeconds > 0) ...[
                                      const SizedBox(width: 8),
                                      Container(
                                        padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                                        decoration: BoxDecoration(
                                          color: Colors.black.withValues(alpha: 0.35),
                                          borderRadius: BorderRadius.circular(8),
                                        ),
                                        child: Text(
                                          _formatRemaining(_remaining),
                                          style: orbitron(10, weight: FontWeight.w800).copyWith(
                                            color: Colors.white,
                                          ),
                                        ),
                                      ),
                                    ],
                                  ],
                                ),
                              ),
                              const SizedBox(height: 14),

                              // Customizable Swahili message
                              Text(
                                offer.message,
                                textAlign: TextAlign.center,
                                style: rajdhani(16, weight: FontWeight.w600).copyWith(
                                  color: Colors.white.withValues(alpha: 0.92),
                                  height: 1.4,
                                ),
                              ),
                              const SizedBox(height: 18),

                              // Feature perks row
                              Row(
                                children: [
                                  _perk(Icons.live_tv_rounded, 'Chaneli Zote'),
                                  const SizedBox(width: 8),
                                  _perk(Icons.hd_rounded, 'Ubora HD'),
                                  const SizedBox(width: 8),
                                  _perk(Icons.lock_open_rounded, 'Wazi Sasa'),
                                ],
                              ),
                              const SizedBox(height: 22),

                              // Primary CTA button
                              SizedBox(
                                width: double.infinity,
                                height: 52,
                                child: DecoratedBox(
                                  decoration: BoxDecoration(
                                    borderRadius: BorderRadius.circular(16),
                                    gradient: const LinearGradient(
                                      colors: [Color(0xFF10B981), Color(0xFF059669)],
                                    ),
                                    boxShadow: [
                                      BoxShadow(
                                        color: const Color(0xFF10B981).withValues(alpha: 0.4),
                                        blurRadius: 18,
                                        offset: const Offset(0, 8),
                                      ),
                                    ],
                                  ),
                                  child: ElevatedButton(
                                    style: ElevatedButton.styleFrom(
                                      backgroundColor: Colors.transparent,
                                      shadowColor: Colors.transparent,
                                      shape: RoundedRectangleBorder(
                                        borderRadius: BorderRadius.circular(16),
                                      ),
                                    ),
                                    onPressed: () {
                                      unawaited(HapticFeedback.lightImpact());
                                      widget.onDismiss();
                                    },
                                    child: Row(
                                      mainAxisAlignment: MainAxisAlignment.center,
                                      children: [
                                        const Icon(Icons.play_arrow_rounded, color: Colors.white, size: 22),
                                        const SizedBox(width: 6),
                                        Text(
                                          offer.buttonText,
                                          style: rajdhani(16, weight: FontWeight.w800).copyWith(
                                            color: Colors.white,
                                            letterSpacing: 0.3,
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),

          // Foreground blowing-up flowers & confetti overlay (non-blocking touches)
          if (offer.showConfetti)
            IgnorePointer(
              child: AnimatedBuilder(
                animation: _confettiCtrl,
                builder: (_, _) => CustomPaint(
                  painter: _FlowerConfettiPainter(
                    particles: _particles,
                    elapsedSeconds: _confettiCtrl.value * 5.2,
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }

  Widget _perk(IconData icon, String label) {
    return Expanded(
      child: Container(
        padding: const EdgeInsets.symmetric(vertical: 8, horizontal: 6),
        decoration: BoxDecoration(
          color: Colors.white.withValues(alpha: 0.05),
          borderRadius: BorderRadius.circular(12),
          border: Border.all(color: Colors.white.withValues(alpha: 0.1)),
        ),
        child: Column(
          children: [
            Icon(icon, size: 17, color: const Color(0xFFFBBF24)),
            const SizedBox(height: 4),
            Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: rajdhani(11, weight: FontWeight.w700).copyWith(
                color: Colors.white.withValues(alpha: 0.88),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _FlowerConfettiPainter extends CustomPainter {
  _FlowerConfettiPainter({
    required this.particles,
    required this.elapsedSeconds,
  });

  final List<_CelebrationParticle> particles;
  final double elapsedSeconds;

  @override
  void paint(Canvas canvas, Size size) {
    const gravity = 460.0;
    const drag = 0.88;

    for (final p in particles) {
      final t = elapsedSeconds - p.delay;
      if (t <= 0) continue;

      final life = (1.0 - (t / 4.2)).clamp(0.0, 1.0);
      if (life <= 0.02) continue;

      // Smooth exponential drag + gravity + gentle flower flutter
      final damp = (1.0 - math.exp(-t * 1.4 * drag)) / (1.4 * drag);
      final x = p.originX * size.width +
          p.vx * damp +
          math.sin(t * p.swayFreq + p.rotation) * p.swayAmp;
      final y = p.originY * size.height + p.vy * damp + 0.5 * gravity * t * t * 0.45;

      if (y > size.height + 40 || x < -40 || x > size.width + 40) continue;

      final alpha = (life < 0.25 ? (life / 0.25) : 1.0).clamp(0.0, 1.0);
      final paint = Paint()
        ..color = p.color.withValues(alpha: alpha)
        ..style = PaintingStyle.fill;

      canvas.save();
      canvas.translate(x, y);
      canvas.rotate(p.rotation + p.spinSpeed * t);

      switch (p.kind) {
        case _ParticleKind.flower:
          _drawFlower(canvas, p.size * 0.55, paint, alpha);
          break;
        case _ParticleKind.star:
          _drawSparkle(canvas, p.size * 0.65, paint);
          break;
        case _ParticleKind.ring:
          paint
            ..style = PaintingStyle.stroke
            ..strokeWidth = 2.0;
          canvas.drawCircle(Offset.zero, p.size * 0.45, paint);
          break;
        case _ParticleKind.confetti:
          final rect = Rect.fromCenter(
            center: Offset.zero,
            width: p.size,
            height: p.size * 0.52,
          );
          canvas.drawRRect(RRect.fromRectAndRadius(rect, const Radius.circular(2)), paint);
          break;
      }
      canvas.restore();
    }
  }

  void _drawFlower(Canvas canvas, double r, Paint petalPaint, double alpha) {
    // 5-petal blossom with warm golden center
    const petals = 5;
    for (var i = 0; i < petals; i++) {
      final a = (i * 2 * math.pi) / petals;
      final cx = math.cos(a) * r * 0.62;
      final cy = math.sin(a) * r * 0.62;
      canvas.drawCircle(Offset(cx, cy), r * 0.48, petalPaint);
    }
    final centerPaint = Paint()
      ..color = const Color(0xFFFEF08A).withValues(alpha: alpha);
    canvas.drawCircle(Offset.zero, r * 0.34, centerPaint);
  }

  void _drawSparkle(Canvas canvas, double r, Paint paint) {
    final path = Path()
      ..moveTo(0, -r)
      ..quadraticBezierTo(0, 0, r, 0)
      ..quadraticBezierTo(0, 0, 0, r)
      ..quadraticBezierTo(0, 0, -r, 0)
      ..quadraticBezierTo(0, 0, 0, -r)
      ..close();
    canvas.drawPath(path, paint);
  }

  @override
  bool shouldRepaint(covariant _FlowerConfettiPainter oldDelegate) =>
      oldDelegate.elapsedSeconds != elapsedSeconds;
}
