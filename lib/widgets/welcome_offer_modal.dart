import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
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

enum _ParticleKind { blossom, petal, foilConfetti, ribbon, sparkle }

class _LiveParticle {
  _LiveParticle({
    required this.x,
    required this.y,
    required this.vx,
    required this.vy,
    required this.gravity,
    required this.drag,
    required this.terminalVy,
    required this.size,
    required this.depth,
    required this.color,
    required this.accentColor,
    required this.kind,
    required this.rotZ,
    required this.spinZ,
    required this.tiltX,
    required this.spinX,
    required this.tiltY,
    required this.spinY,
    required this.swayPhase,
    required this.swayFreq,
    required this.swayAmp,
    required this.maxLife,
    required this.foreground,
  });

  double x;
  double y;
  double vx;
  double vy;
  final double gravity;
  final double drag;
  final double terminalVy;
  final double size;
  final double depth; // 0.65..1.35 parallax & visual scale
  final Color color;
  final Color accentColor;
  final _ParticleKind kind;
  double rotZ;
  final double spinZ;
  double tiltX;
  final double spinX;
  double tiltY;
  final double spinY;
  final double swayPhase;
  final double swayFreq;
  final double swayAmp;
  final double maxLife;
  final bool foreground;
  double age = 0;

  bool get isDead => age >= maxLife;
}

class _Shockwave {
  _Shockwave({
    required this.x,
    required this.y,
    required this.maxRadius,
    required this.color,
    required this.duration,
  });

  final double x;
  final double y;
  final double maxRadius;
  final Color color;
  final double duration;
  double age = 0;

  bool get isDead => age >= duration;
}

/// Real-time 60/120fps physics simulation for realistic flower petals, blossoms,
/// metallic 3D-tumbling confetti, serpentine ribbons, and glow shockwaves.
class _CelebrationEngine extends ChangeNotifier {
  final math.Random _rng = math.Random();
  final List<_LiveParticle> particles = [];
  final List<_Shockwave> shockwaves = [];

  Size viewport = Size.zero;
  double _elapsed = 0;
  double _ambientAccumulator = 0;
  bool _cannonWaveFired = false;
  bool _topBloomFired = false;
  bool _initialBurstFired = false;

  static const _flowerColors = [
    (Color(0xFFFF5E8A), Color(0xFFFFB3C6)), // rose pink
    (Color(0xFFFFB703), Color(0xFFFFEA8A)), // marigold gold
    (Color(0xFFF472B6), Color(0xFFFCE7F3)), // sakura blush
    (Color(0xFFFB7185), Color(0xFFFFE4E6)), // coral blossom
    (Color(0xFFA78BFA), Color(0xFFEDE9FE)), // lavender bloom
    (Color(0xFFFF8C42), Color(0xFFFFD8A8)), // sunset hibiscus
  ];

  static const _foilColors = [
    (Color(0xFFFDE047), Color(0xFFCA8A04)), // gold foil
    (Color(0xFF34D399), Color(0xFF059669)), // emerald foil
    (Color(0xFF38BDF8), Color(0xFF0284C7)), // sky foil
    (Color(0xFFFB7185), Color(0xFFE11D48)), // ruby foil
    (Color(0xFFC084FC), Color(0xFF7C3AED)), // amethyst foil
    (Color(0xFF2DD4BF), Color(0xFF0D9488)), // teal foil
  ];

  void setViewport(Size size) {
    if (size.isEmpty) return;
    viewport = size;
    if (!_initialBurstFired) {
      _initialBurstFired = true;
      burstAt(
        Offset(size.width * 0.5, size.height * 0.43),
        count: 72,
        power: 1.0,
        withShockwave: true,
      );
    }
  }

  void burstAt(
    Offset origin, {
    int count = 42,
    double power = 0.85,
    bool withShockwave = true,
  }) {
    if (withShockwave) {
      shockwaves.add(_Shockwave(
        x: origin.dx,
        y: origin.dy,
        maxRadius: 210 * power,
        color: const Color(0xFFFBBF24),
        duration: 0.72,
      ));
      shockwaves.add(_Shockwave(
        x: origin.dx,
        y: origin.dy,
        maxRadius: 155 * power,
        color: const Color(0xFFF472B6),
        duration: 0.56,
      ));
    }

    for (var i = 0; i < count; i++) {
      final angle = (_rng.nextDouble() * math.pi * 2);
      // Slight upward bias so explosion blossoms upward before floating down
      final speed = (180 + _rng.nextDouble() * 520) * power;
      final vx = math.cos(angle) * speed;
      final vy = math.sin(angle) * speed - (220 * power);
      _spawnParticle(
        origin: origin,
        vx: vx,
        vy: vy,
        foreground: _rng.nextDouble() < 0.72,
      );
    }
  }

  void fireSideCannons() {
    if (viewport.isEmpty) return;
    final w = viewport.width;
    final h = viewport.height;

    // Left cannon aiming up-right
    final leftOrigin = Offset(w * 0.04, h * 0.72);
    for (var i = 0; i < 32; i++) {
      final deg = -72 + _rng.nextDouble() * 44; // -72° .. -28°
      final rad = deg * math.pi / 180;
      final speed = 460 + _rng.nextDouble() * 420;
      _spawnParticle(
        origin: leftOrigin,
        vx: math.cos(rad) * speed,
        vy: math.sin(rad) * speed,
        foreground: _rng.nextDouble() < 0.78,
      );
    }

    // Right cannon aiming up-left
    final rightOrigin = Offset(w * 0.96, h * 0.72);
    for (var i = 0; i < 32; i++) {
      final deg = -152 + _rng.nextDouble() * 44; // -152° .. -108°
      final rad = deg * math.pi / 180;
      final speed = 460 + _rng.nextDouble() * 420;
      _spawnParticle(
        origin: rightOrigin,
        vx: math.cos(rad) * speed,
        vy: math.sin(rad) * speed,
        foreground: _rng.nextDouble() < 0.78,
      );
    }

    shockwaves.add(_Shockwave(
      x: leftOrigin.dx,
      y: leftOrigin.dy,
      maxRadius: 120,
      color: const Color(0xFF34D399),
      duration: 0.55,
    ));
    shockwaves.add(_Shockwave(
      x: rightOrigin.dx,
      y: rightOrigin.dy,
      maxRadius: 120,
      color: const Color(0xFFFBBF24),
      duration: 0.55,
    ));
  }

  void _spawnAmbientPetal() {
    if (viewport.isEmpty || particles.length > 190) return;
    final x = _rng.nextDouble() * viewport.width;
    final isFlower = _rng.nextDouble() < 0.65;
    final pair = isFlower
        ? _flowerColors[_rng.nextInt(_flowerColors.length)]
        : _foilColors[_rng.nextInt(_foilColors.length)];
    final depth = 0.65 + _rng.nextDouble() * 0.65;

    particles.add(_LiveParticle(
      x: x,
      y: -24,
      vx: (_rng.nextDouble() - 0.5) * 28,
      vy: 35 + _rng.nextDouble() * 55,
      gravity: 95 + _rng.nextDouble() * 65,
      drag: 1.4,
      terminalVy: 62 + _rng.nextDouble() * 55,
      size: (isFlower ? (9 + _rng.nextDouble() * 8) : (6 + _rng.nextDouble() * 5)) * depth,
      depth: depth,
      color: pair.$1,
      accentColor: pair.$2,
      kind: isFlower
          ? (_rng.nextBool() ? _ParticleKind.petal : _ParticleKind.blossom)
          : (_rng.nextBool() ? _ParticleKind.sparkle : _ParticleKind.foilConfetti),
      rotZ: _rng.nextDouble() * math.pi * 2,
      spinZ: (_rng.nextDouble() - 0.5) * 2.6,
      tiltX: _rng.nextDouble() * math.pi * 2,
      spinX: (_rng.nextDouble() - 0.5) * 3.8,
      tiltY: _rng.nextDouble() * math.pi * 2,
      spinY: (_rng.nextDouble() - 0.5) * 3.2,
      swayPhase: _rng.nextDouble() * math.pi * 2,
      swayFreq: 1.4 + _rng.nextDouble() * 1.8,
      swayAmp: 24 + _rng.nextDouble() * 34,
      maxLife: 7.5 + _rng.nextDouble() * 3.5,
      foreground: depth > 0.98,
    ));
  }

  void _spawnParticle({
    required Offset origin,
    required double vx,
    required double vy,
    required bool foreground,
  }) {
    if (particles.length > 230) return;
    final roll = _rng.nextDouble();
    final _ParticleKind kind;
    if (roll < 0.24) {
      kind = _ParticleKind.blossom;
    } else if (roll < 0.50) {
      kind = _ParticleKind.petal;
    } else if (roll < 0.78) {
      kind = _ParticleKind.foilConfetti;
    } else if (roll < 0.90) {
      kind = _ParticleKind.ribbon;
    } else {
      kind = _ParticleKind.sparkle;
    }

    final isFloral = kind == _ParticleKind.blossom || kind == _ParticleKind.petal;
    final pair = isFloral
        ? _flowerColors[_rng.nextInt(_flowerColors.length)]
        : _foilColors[_rng.nextInt(_foilColors.length)];
    final depth = foreground ? (0.95 + _rng.nextDouble() * 0.4) : (0.62 + _rng.nextDouble() * 0.3);
    final baseSize = switch (kind) {
      _ParticleKind.blossom => 11.5 + _rng.nextDouble() * 8.5,
      _ParticleKind.petal => 9.0 + _rng.nextDouble() * 7.0,
      _ParticleKind.foilConfetti => 7.5 + _rng.nextDouble() * 6.0,
      _ParticleKind.ribbon => 12.0 + _rng.nextDouble() * 7.0,
      _ParticleKind.sparkle => 7.0 + _rng.nextDouble() * 6.0,
    };

    // Light petals have higher drag and lower terminal velocity -> realistic float!
    final drag = isFloral ? (2.2 + _rng.nextDouble() * 1.2) : (1.7 + _rng.nextDouble() * 1.1);
    final terminalVy = isFloral ? (78 + _rng.nextDouble() * 60) : (115 + _rng.nextDouble() * 85);

    particles.add(_LiveParticle(
      x: origin.dx + (_rng.nextDouble() - 0.5) * 18,
      y: origin.dy + (_rng.nextDouble() - 0.5) * 18,
      vx: vx,
      vy: vy,
      gravity: isFloral ? (260 + _rng.nextDouble() * 140) : (340 + _rng.nextDouble() * 180),
      drag: drag,
      terminalVy: terminalVy,
      size: baseSize * depth,
      depth: depth,
      color: pair.$1,
      accentColor: pair.$2,
      kind: kind,
      rotZ: _rng.nextDouble() * math.pi * 2,
      spinZ: (_rng.nextDouble() - 0.5) * (isFloral ? 3.8 : 6.5),
      tiltX: _rng.nextDouble() * math.pi * 2,
      spinX: (_rng.nextDouble() - 0.5) * (isFloral ? 4.5 : 8.5),
      tiltY: _rng.nextDouble() * math.pi * 2,
      spinY: (_rng.nextDouble() - 0.5) * (isFloral ? 4.0 : 7.5),
      swayPhase: _rng.nextDouble() * math.pi * 2,
      swayFreq: 1.8 + _rng.nextDouble() * 2.4,
      swayAmp: isFloral ? (28 + _rng.nextDouble() * 38) : (16 + _rng.nextDouble() * 26),
      maxLife: 4.2 + _rng.nextDouble() * 3.0,
      foreground: foreground,
    ));
  }

  /// Advance simulation by [dt] seconds. Returns true if secondary cannon fired.
  bool step(double dt) {
    final safeDt = dt.clamp(0.001, 0.033);
    _elapsed += safeDt;
    var firedCannon = false;

    if (!_cannonWaveFired && _elapsed >= 0.42 && !viewport.isEmpty) {
      _cannonWaveFired = true;
      fireSideCannons();
      firedCannon = true;
    }

    if (!_topBloomFired && _elapsed >= 0.95 && !viewport.isEmpty) {
      _topBloomFired = true;
      burstAt(
        Offset(viewport.width * 0.5, viewport.height * 0.14),
        count: 30,
        power: 0.72,
        withShockwave: false,
      );
    }

    // Gentle continuous ambient petals floating down smoothly (zero loop-reset jump!)
    if (_elapsed > 0.7) {
      _ambientAccumulator += safeDt;
      if (_ambientAccumulator >= 0.14) {
        _ambientAccumulator = 0;
        _spawnAmbientPetal();
      }
    }

    // Update shockwaves
    for (var i = shockwaves.length - 1; i >= 0; i--) {
      final s = shockwaves[i];
      s.age += safeDt;
      if (s.isDead) shockwaves.removeAt(i);
    }

    // Update particles with real exponential air resistance + terminal velocity + flutter
    final hBound = viewport.isEmpty ? 1200.0 : viewport.height + 60;
    for (var i = particles.length - 1; i >= 0; i--) {
      final p = particles[i];
      p.age += safeDt;

      // Exponential aerodynamic drag
      final damping = math.exp(-p.drag * safeDt);
      p.vx *= damping;
      if (p.vy < p.terminalVy) {
        p.vy = math.min(p.terminalVy, p.vy + p.gravity * safeDt);
      } else {
        p.vy = p.terminalVy + (p.vy - p.terminalVy) * damping;
      }

      // Gentle horizontal wind flutter once initial burst slows down
      final flutterBlend = (p.age / 0.65).clamp(0.0, 1.0);
      final flutterVx = math.cos(p.age * p.swayFreq + p.swayPhase) * p.swayAmp * flutterBlend;

      p.x += (p.vx + flutterVx) * safeDt;
      p.y += p.vy * safeDt;

      // 3D tumble angles slow slightly as velocity settles
      final spinScale = 0.55 + 0.45 * (1.0 - flutterBlend * 0.4);
      p.rotZ += p.spinZ * spinScale * safeDt;
      p.tiltX += p.spinX * spinScale * safeDt;
      p.tiltY += p.spinY * spinScale * safeDt;

      if (p.isDead || p.y > hBound) {
        particles.removeAt(i);
      }
    }

    notifyListeners();
    return firedCannon;
  }
}

/// Full-screen celebratory Welcome Offer modal with realistic 60/120fps physics
/// flower blossoms, drifting petals, 3D metallic confetti, tap-to-pop bursts,
/// sweeping light sheen, and live free-time countdown.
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
  late final AnimationController _entryCtrl;
  late final AnimationController _ambientCtrl;
  late final _CelebrationEngine _engine;
  Ticker? _ticker;
  Duration _lastTick = Duration.zero;
  Timer? _countdownTimer;
  Duration _remaining = Duration.zero;
  bool _closing = false;

  @override
  void initState() {
    super.initState();
    unawaited(HapticFeedback.heavyImpact());

    _engine = _CelebrationEngine();

    _entryCtrl = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 900),
      reverseDuration: const Duration(milliseconds: 240),
    )..forward();

    _ambientCtrl = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 3600),
    )..repeat();

    if (widget.offer.showConfetti) {
      _ticker = createTicker(_onTick)..start();
    }

    _syncRemaining();
    _countdownTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted) setState(_syncRemaining);
    });
  }

  void _onTick(Duration elapsed) {
    final dt = _lastTick == Duration.zero
        ? 0.016
        : (elapsed - _lastTick).inMicroseconds / 1000000.0;
    _lastTick = elapsed;
    final cannonFired = _engine.step(dt);
    if (cannonFired) {
      unawaited(HapticFeedback.mediumImpact());
    }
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

  Future<void> _handleDismiss() async {
    if (_closing) return;
    _closing = true;
    unawaited(HapticFeedback.lightImpact());
    try {
      await _entryCtrl.reverse();
    } catch (_) {}
    if (mounted) widget.onDismiss();
  }

  void _popAt(Offset globalPos) {
    if (!widget.offer.showConfetti) return;
    final box = context.findRenderObject() as RenderBox?;
    if (box == null) return;
    final local = box.globalToLocal(globalPos);
    unawaited(HapticFeedback.selectionClick());
    _engine.burstAt(local, count: 24, power: 0.72, withShockwave: true);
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
    _ticker?.dispose();
    _countdownTimer?.cancel();
    _entryCtrl.dispose();
    _ambientCtrl.dispose();
    _engine.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final offer = widget.offer;
    final size = MediaQuery.sizeOf(context);
    if (offer.showConfetti && !size.isEmpty) {
      _engine.setViewport(size);
    }

    final backdropFade = CurvedAnimation(
      parent: _entryCtrl,
      curve: const Interval(0.0, 0.45, curve: Curves.easeOutCubic),
    );
    final cardFade = CurvedAnimation(
      parent: _entryCtrl,
      curve: const Interval(0.08, 0.60, curve: Curves.easeOutCubic),
    );
    final cardScale = Tween<double>(begin: 0.84, end: 1.0).animate(
      CurvedAnimation(
        parent: _entryCtrl,
        curve: const Interval(0.06, 0.72, curve: Curves.easeOutBack),
      ),
    );
    final cardSlide = Tween<Offset>(begin: const Offset(0, 0.06), end: Offset.zero).animate(
      CurvedAnimation(
        parent: _entryCtrl,
        curve: const Interval(0.06, 0.65, curve: Curves.easeOutCubic),
      ),
    );
    final contentFade = CurvedAnimation(
      parent: _entryCtrl,
      curve: const Interval(0.28, 0.90, curve: Curves.easeOutCubic),
    );

    return Material(
      color: Colors.transparent,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTapDown: (d) => _popAt(d.globalPosition),
        child: Stack(
          fit: StackFit.expand,
          children: [
            // Smooth radial glassmorphic backdrop
            FadeTransition(
              opacity: backdropFade,
              child: BackdropFilter(
                filter: ui.ImageFilter.blur(sigmaX: 10, sigmaY: 10),
                child: Container(
                  decoration: BoxDecoration(
                    gradient: RadialGradient(
                      center: const Alignment(0, -0.18),
                      radius: 1.18,
                      colors: [
                        const Color(0xFF1E1B4B).withValues(alpha: 0.82),
                        const Color(0xFF030712).withValues(alpha: 0.92),
                      ],
                    ),
                  ),
                ),
              ),
            ),

            // Depth Layer 1 (behind card): soft drifting blossoms & shockwaves
            if (offer.showConfetti)
              Positioned.fill(
                child: RepaintBoundary(
                  child: IgnorePointer(
                    child: CustomPaint(
                      painter: _CelebrationCanvasPainter(
                        engine: _engine,
                        foregroundLayer: false,
                      ),
                    ),
                  ),
                ),
              ),

            // Center Celebration Card
            Center(
              child: SingleChildScrollView(
                padding: const EdgeInsets.symmetric(horizontal: 22, vertical: 28),
                child: SlideTransition(
                  position: cardSlide,
                  child: ScaleTransition(
                    scale: cardScale,
                    child: FadeTransition(
                      opacity: cardFade,
                      child: Container(
                        constraints: const BoxConstraints(maxWidth: 380),
                        decoration: BoxDecoration(
                          borderRadius: BorderRadius.circular(30),
                          gradient: const LinearGradient(
                            begin: Alignment.topLeft,
                            end: Alignment.bottomRight,
                            colors: [
                              Color(0xFF15253E),
                              Color(0xFF0C1526),
                              Color(0xFF0F172A),
                            ],
                          ),
                          border: Border.all(
                            color: const Color(0xFFFBBF24).withValues(alpha: 0.52),
                            width: 1.4,
                          ),
                          boxShadow: [
                            BoxShadow(
                              color: const Color(0xFFF59E0B).withValues(alpha: 0.24),
                              blurRadius: 42,
                              spreadRadius: 1,
                              offset: const Offset(0, 14),
                            ),
                            BoxShadow(
                              color: const Color(0xFF10B981).withValues(alpha: 0.16),
                              blurRadius: 28,
                              offset: const Offset(0, -4),
                            ),
                          ],
                        ),
                        child: ClipRRect(
                          borderRadius: BorderRadius.circular(29),
                          child: Stack(
                            children: [
                              // Warm ambient top glow
                              Positioned(
                                top: -54,
                                left: 24,
                                right: 24,
                                child: Container(
                                  height: 120,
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
                                            color: const Color(0xFFF59E0B).withValues(alpha: 0.32),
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

                                    // Breathing emblem with smooth rotating sunburst halo (tap to pop!)
                                    GestureDetector(
                                      onTapDown: (d) => _popAt(d.globalPosition),
                                      child: SizedBox(
                                        width: 112,
                                        height: 112,
                                        child: AnimatedBuilder(
                                          animation: _ambientCtrl,
                                          builder: (_, child) {
                                            final t = _ambientCtrl.value;
                                            final breath = 1.0 + math.sin(t * math.pi * 2) * 0.045;
                                            return Stack(
                                              alignment: Alignment.center,
                                              children: [
                                                Transform.rotate(
                                                  angle: t * math.pi * 2,
                                                  child: CustomPaint(
                                                    size: const Size(112, 112),
                                                    painter: _SunburstHaloPainter(),
                                                  ),
                                                ),
                                                Transform.scale(scale: breath, child: child),
                                              ],
                                            );
                                          },
                                          child: Container(
                                            width: 82,
                                            height: 82,
                                            decoration: BoxDecoration(
                                              shape: BoxShape.circle,
                                              gradient: const LinearGradient(
                                                begin: Alignment.topLeft,
                                                end: Alignment.bottomRight,
                                                colors: [
                                                  Color(0xFFFEF08A),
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
                                            child: const Text('🎉', style: TextStyle(fontSize: 40)),
                                          ),
                                        ),
                                      ),
                                    ),
                                    const SizedBox(height: 12),

                                    FadeTransition(
                                      opacity: contentFade,
                                      child: Column(
                                        mainAxisSize: MainAxisSize.min,
                                        children: [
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
                                              color: Colors.white.withValues(alpha: 0.94),
                                              height: 1.42,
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

                                          // Primary glowing CTA button with smooth sweeping light sheen
                                          _shimmerCtaButton(offer.buttonText),
                                        ],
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
              ),
            ),

            // Depth Layer 2 (foreground): crisp 3D flowers, petals, metallic confetti & ribbons
            if (offer.showConfetti)
              Positioned.fill(
                child: RepaintBoundary(
                  child: IgnorePointer(
                    child: CustomPaint(
                      painter: _CelebrationCanvasPainter(
                        engine: _engine,
                        foregroundLayer: true,
                      ),
                    ),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }

  Widget _shimmerCtaButton(String label) {
    return SizedBox(
      width: double.infinity,
      height: 54,
      child: ClipRRect(
        borderRadius: BorderRadius.circular(16),
        child: Stack(
          fit: StackFit.expand,
          children: [
            DecoratedBox(
              decoration: BoxDecoration(
                gradient: const LinearGradient(
                  colors: [Color(0xFF10B981), Color(0xFF059669)],
                ),
                boxShadow: [
                  BoxShadow(
                    color: const Color(0xFF10B981).withValues(alpha: 0.42),
                    blurRadius: 18,
                    offset: const Offset(0, 8),
                  ),
                ],
              ),
            ),
            // Smooth metallic light sweep across CTA button
            AnimatedBuilder(
              animation: _ambientCtrl,
              builder: (_, _) {
                final sweep = (_ambientCtrl.value * 2.4) - 0.7;
                return IgnorePointer(
                  child: FractionallySizedBox(
                    widthFactor: 0.42,
                    alignment: Alignment(sweep * 2 - 1, 0),
                    child: Transform(
                      transform: Matrix4.skewX(-0.35),
                      child: DecoratedBox(
                        decoration: BoxDecoration(
                          gradient: LinearGradient(
                            colors: [
                              Colors.white.withValues(alpha: 0.0),
                              Colors.white.withValues(alpha: 0.24),
                              Colors.white.withValues(alpha: 0.0),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
                );
              },
            ),
            Material(
              color: Colors.transparent,
              child: InkWell(
                onTap: _handleDismiss,
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    const Icon(Icons.play_arrow_rounded, color: Colors.white, size: 23),
                    const SizedBox(width: 6),
                    Text(
                      label,
                      style: rajdhani(16.5, weight: FontWeight.w800).copyWith(
                        color: Colors.white,
                        letterSpacing: 0.3,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _perk(IconData icon, String label) {
    return Expanded(
      child: Container(
        padding: const EdgeInsets.symmetric(vertical: 9, horizontal: 6),
        decoration: BoxDecoration(
          color: Colors.white.withValues(alpha: 0.055),
          borderRadius: BorderRadius.circular(13),
          border: Border.all(color: Colors.white.withValues(alpha: 0.10)),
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
                color: Colors.white.withValues(alpha: 0.90),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _SunburstHaloPainter extends CustomPainter {
  @override
  void paint(Canvas canvas, Size size) {
    final center = Offset(size.width / 2, size.height / 2);
    final outer = size.width * 0.5;
    final inner = size.width * 0.34;
    const rays = 12;
    final paint = Paint()..style = PaintingStyle.fill;

    for (var i = 0; i < rays; i++) {
      final a = (i * 2 * math.pi) / rays;
      final spread = math.pi / rays * 0.45;
      final path = Path()
        ..moveTo(center.dx + math.cos(a - spread) * inner, center.dy + math.sin(a - spread) * inner)
        ..lineTo(center.dx + math.cos(a) * outer, center.dy + math.sin(a) * outer)
        ..lineTo(center.dx + math.cos(a + spread) * inner, center.dy + math.sin(a + spread) * inner)
        ..close();
      paint.color = (i.isEven ? const Color(0xFFFDE047) : const Color(0xFFF472B6))
          .withValues(alpha: 0.22);
      canvas.drawPath(path, paint);
    }
  }

  @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) => false;
}

class _CelebrationCanvasPainter extends CustomPainter {
  _CelebrationCanvasPainter({
    required this.engine,
    required this.foregroundLayer,
  }) : super(repaint: engine);

  final _CelebrationEngine engine;
  final bool foregroundLayer;

  @override
  void paint(Canvas canvas, Size size) {
    // Draw expanding shockwave rings on background layer
    if (!foregroundLayer) {
      for (final s in engine.shockwaves) {
        final p = (s.age / s.duration).clamp(0.0, 1.0);
        final eased = Curves.easeOutCubic.transform(p);
        final radius = s.maxRadius * eased;
        final alpha = (1.0 - p) * (1.0 - p) * 0.55;
        final paint = Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = (1.0 - eased) * 5.0 + 1.0
          ..color = s.color.withValues(alpha: alpha);
        canvas.drawCircle(Offset(s.x, s.y), radius, paint);
      }
    }

    for (final p in engine.particles) {
      if (p.foreground != foregroundLayer) continue;

      final progress = (p.age / p.maxLife).clamp(0.0, 1.0);
      // Smooth fade-in (first 80ms) and silky fade-out (last 28% of life)
      final fadeIn = (p.age / 0.08).clamp(0.0, 1.0);
      final fadeOut = progress > 0.72 ? ((1.0 - progress) / 0.28).clamp(0.0, 1.0) : 1.0;
      final layerAlpha = foregroundLayer ? 1.0 : 0.62;
      final alpha = (fadeIn * fadeOut * layerAlpha).clamp(0.0, 1.0);
      if (alpha <= 0.01) continue;

      // 3D tumble foreshortening + metallic highlight sheen
      final cosX = math.cos(p.tiltX);
      final cosY = math.cos(p.tiltY);
      final scaleY = cosX.abs().clamp(0.22, 1.0);
      final scaleX = cosY.abs().clamp(0.32, 1.0);
      final sheen = ((1.0 - (cosX * cosY).abs())).clamp(0.0, 1.0);
      final shaded = Color.lerp(p.color, p.accentColor, sheen * 0.65)!;

      canvas.save();
      canvas.translate(p.x, p.y);
      canvas.rotate(p.rotZ);

      switch (p.kind) {
        case _ParticleKind.blossom:
          canvas.scale(0.65 + 0.35 * scaleX, 0.65 + 0.35 * scaleY);
          _drawRealisticBlossom(canvas, p.size * 0.56, shaded, p.accentColor, alpha);
          break;
        case _ParticleKind.petal:
          canvas.scale(scaleX, scaleY);
          _drawRealisticPetal(canvas, p.size * 0.62, shaded, p.accentColor, alpha);
          break;
        case _ParticleKind.foilConfetti:
          canvas.scale(scaleX, scaleY);
          _drawFoilConfetti(canvas, p.size, shaded, alpha, sheen);
          break;
        case _ParticleKind.ribbon:
          canvas.scale(1.0, 0.55 + 0.45 * scaleY);
          _drawSerpentineRibbon(canvas, p.size, shaded, alpha, p.age * 7 + p.swayPhase);
          break;
        case _ParticleKind.sparkle:
          final twinkle = 0.6 + 0.4 * math.sin(p.age * 11 + p.swayPhase);
          _drawSparkle(canvas, p.size * 0.68 * twinkle, p.accentColor, alpha);
          break;
      }

      canvas.restore();
    }
  }

  /// Layered 5-petal organic flower blossom with shaded inner petals & golden pollen center.
  void _drawRealisticBlossom(
    Canvas canvas,
    double r,
    Color baseColor,
    Color tipColor,
    double alpha,
  ) {
    const petals = 5;
    final outerPaint = Paint()..style = PaintingStyle.fill;
    final innerPaint = Paint()
      ..style = PaintingStyle.fill
      ..color = tipColor.withValues(alpha: alpha * 0.55);

    for (var i = 0; i < petals; i++) {
      final a = (i * 2 * math.pi) / petals;
      canvas.save();
      canvas.rotate(a);

      // Teardrop organic petal shape
      final petalPath = Path()
        ..moveTo(0, 0)
        ..cubicTo(-r * 0.52, -r * 0.35, -r * 0.46, -r * 1.05, 0, -r * 1.12)
        ..cubicTo(r * 0.46, -r * 1.05, r * 0.52, -r * 0.35, 0, 0)
        ..close();

      outerPaint.color = baseColor.withValues(alpha: alpha);
      canvas.drawPath(petalPath, outerPaint);

      // Inner soft petal highlight
      final hlPath = Path()
        ..moveTo(0, -r * 0.14)
        ..cubicTo(-r * 0.24, -r * 0.34, -r * 0.22, -r * 0.72, 0, -r * 0.80)
        ..cubicTo(r * 0.22, -r * 0.72, r * 0.24, -r * 0.34, 0, -r * 0.14)
        ..close();
      canvas.drawPath(hlPath, innerPaint);

      canvas.restore();
    }

    // Warm golden flower heart
    canvas.drawCircle(
      Offset.zero,
      r * 0.28,
      Paint()..color = const Color(0xFFFEF08A).withValues(alpha: alpha),
    );
    canvas.drawCircle(
      Offset.zero,
      r * 0.14,
      Paint()..color = const Color(0xFFF59E0B).withValues(alpha: alpha),
    );
  }

  /// Single curved rose / cherry-blossom petal fluttering in the air.
  void _drawRealisticPetal(
    Canvas canvas,
    double r,
    Color baseColor,
    Color tipColor,
    double alpha,
  ) {
    final path = Path()
      ..moveTo(0, r * 0.75)
      ..cubicTo(-r * 0.75, r * 0.25, -r * 0.65, -r * 0.72, 0, -r * 0.92)
      ..cubicTo(r * 0.68, -r * 0.68, r * 0.72, r * 0.28, 0, r * 0.75)
      ..close();

    final paint = Paint()
      ..shader = ui.Gradient.linear(
        Offset(0, -r),
        Offset(0, r),
        [tipColor.withValues(alpha: alpha), baseColor.withValues(alpha: alpha)],
      );
    canvas.drawPath(path, paint);
  }

  /// Metallic foil confetti piece with bright specular reflection when turning toward light.
  void _drawFoilConfetti(Canvas canvas, double size, Color color, double alpha, double sheen) {
    final rect = Rect.fromCenter(center: Offset.zero, width: size, height: size * 0.56);
    final rr = RRect.fromRectAndRadius(rect, const Radius.circular(2.2));
    canvas.drawRRect(rr, Paint()..color = color.withValues(alpha: alpha));
    if (sheen > 0.35) {
      canvas.drawRRect(
        rr,
        Paint()..color = Colors.white.withValues(alpha: alpha * (sheen - 0.35) * 0.85),
      );
    }
  }

  /// Curly party streamer ribbon waving smoothly in flight.
  void _drawSerpentineRibbon(
    Canvas canvas,
    double len,
    Color color,
    double alpha,
    double wavePhase,
  ) {
    final amp = len * 0.24 * math.sin(wavePhase);
    final path = Path()
      ..moveTo(-len * 0.5, 0)
      ..cubicTo(-len * 0.18, amp, len * 0.18, -amp, len * 0.5, 0);
    final paint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2.6
      ..strokeCap = StrokeCap.round
      ..color = color.withValues(alpha: alpha);
    canvas.drawPath(path, paint);
  }

  void _drawSparkle(Canvas canvas, double r, Color color, double alpha) {
    final path = Path()
      ..moveTo(0, -r)
      ..quadraticBezierTo(0, 0, r, 0)
      ..quadraticBezierTo(0, 0, 0, r)
      ..quadraticBezierTo(0, 0, -r, 0)
      ..quadraticBezierTo(0, 0, 0, -r)
      ..close();
    canvas.drawPath(path, Paint()..color = color.withValues(alpha: alpha));
    canvas.drawCircle(
      Offset.zero,
      r * 0.25,
      Paint()..color = Colors.white.withValues(alpha: alpha * 0.9),
    );
  }

  @override
  bool shouldRepaint(covariant _CelebrationCanvasPainter oldDelegate) => false;
}
