import 'dart:async';
import 'dart:math' as math;

import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:url_launcher/url_launcher.dart';

import '../config/api.dart';
import '../config/payment_helpers.dart';
import '../models/api_exceptions.dart';
import '../models/promotion.dart';
import '../services/payment_pending_session.dart';
import '../services/promotion_service.dart';
import '../services/user_id.dart';
import '../theme/app_theme.dart';
import '../theme/app_typography.dart';
import '../utils/api_error_message.dart';

class PromotionPopupOverlay extends StatefulWidget {
  const PromotionPopupOverlay({
    super.key,
    required this.promotion,
    required this.onDismiss,
    this.onPaymentSuccess,
    this.onOfferClaimed,
    this.onOfferClosed,
  });

  final Promotion promotion;
  /// Called when the user skips/closes the popup without claiming.
  final VoidCallback onDismiss;
  /// Called after discount payment is confirmed and premium is unlocked.
  final PremiumUnlockCallback? onPaymentSuccess;
  /// Called immediately after a FREE offer is claimed on the server.
  final PremiumUnlockCallback? onOfferClaimed;
  /// Called when the offer expires or reaches 0 remaining claims.
  final VoidCallback? onOfferClosed;

  @override
  State<PromotionPopupOverlay> createState() => _PromotionPopupOverlayState();
}

class _PromotionPopupOverlayState extends State<PromotionPopupOverlay>
    with SingleTickerProviderStateMixin {
  late final AnimationController _enterCtrl;
  late final Animation<double> _fade;
  late final Animation<double> _scale;
  bool _closing = false;
  bool _viewReported = false;
  Timer? _countdownTimer;
  Duration? _remaining;
  bool _offerExpired = false;
  bool _submittingOffer = false;

  static const _tzPrefixes = [
    '061', '062', '063', '065', '066', '067', '068', '069',
    '071', '074', '075', '076', '077', '078', '079',
  ];

  @override
  void initState() {
    super.initState();
    _enterCtrl = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 240),
    );
    _fade = CurvedAnimation(parent: _enterCtrl, curve: Curves.easeOut);
    _scale = Tween<double>(begin: 0.92, end: 1).animate(
      CurvedAnimation(parent: _enterCtrl, curve: Curves.easeOutCubic),
    );
    _enterCtrl.forward();
    _reportViewOnce();
    _startCountdownIfNeeded();
  }

  void _startCountdownIfNeeded() {
    final p = widget.promotion;
    if (!p.isOfa) return;
    if (p.isExhausted) {
      _offerExpired = true;
      WidgetsBinding.instance.addPostFrameCallback((_) => _autoCloseOffer());
      return;
    }
    final ends = p.offerEndsAt;
    if (ends == null) {
      unawaited(_startLocalCountdown());
      return;
    }
    _attachCountdownTo(ends);
  }

  void _attachCountdownTo(DateTime ends) {
    void tick() {
      final left = ends.difference(DateTime.now());
      if (!mounted) return;
      if (left.isNegative || left.inSeconds <= 0) {
        _countdownTimer?.cancel();
        setState(() {
          _remaining = Duration.zero;
          _offerExpired = true;
        });
        unawaited(_autoCloseOffer());
        return;
      }
      setState(() {
        _remaining = left;
        _offerExpired = false;
      });
    }

    tick();
    _countdownTimer = Timer.periodic(const Duration(seconds: 1), (_) => tick());
  }

  Future<void> _startLocalCountdown() async {
    final localEnds = await promotionService.localOfaEndsAt(widget.promotion);
    final mins = widget.promotion.offerCountdownMinutes ?? 0;
    final ends = localEnds ??
        (mins > 0 ? DateTime.now().add(Duration(minutes: mins)) : null);
    if (ends == null || !mounted) return;
    _attachCountdownTo(ends);
  }

  Future<void> _autoCloseOffer() async {
    if (_closing || _submittingOffer) return;
    _closing = true;
    await _enterCtrl.reverse();
    if (!mounted) return;
    if (widget.onOfferClosed != null) {
      widget.onOfferClosed!();
    } else {
      widget.onDismiss();
    }
  }

  Future<void> _reportViewOnce() async {
    if (_viewReported) return;
    _viewReported = true;
    await promotionService.reportView(widget.promotion.id);
    await promotionService.markShown(widget.promotion);
  }

  @override
  void dispose() {
    _countdownTimer?.cancel();
    _enterCtrl.dispose();
    super.dispose();
  }

  Future<void> _close() async {
    if (_closing || _submittingOffer) return;
    _closing = true;
    await promotionService.reportClose(widget.promotion.id);
    await _enterCtrl.reverse();
    if (mounted) widget.onDismiss();
  }

  Future<void> _onLinkTap() async {
    await promotionService.reportClick(widget.promotion.id);
    final url = widget.promotion.buttonUrl?.trim();
    if (url != null && url.isNotEmpty) {
      final uri = Uri.tryParse(url);
      if (uri != null && await canLaunchUrl(uri)) {
        await launchUrl(uri, mode: LaunchMode.externalApplication);
      }
    }
    await _close();
  }

  String _normalizePhone(String raw) {
    var s = raw.replaceAll(RegExp(r'\s+'), '');
    if (s.startsWith('+255')) {
      s = '0${s.substring(4)}';
    } else if (s.startsWith('255') && s.length >= 12) {
      s = '0${s.substring(3)}';
    }
    if (RegExp(r'^[1-9]\d{8}$').hasMatch(s)) {
      s = '0$s';
    }
    return s;
  }

  bool _phoneValid(String raw) {
    final clean = _normalizePhone(raw);
    if (!RegExp(r'^0\d{8,9}$').hasMatch(clean)) return false;
    return _tzPrefixes.any((p) => clean.startsWith(p));
  }

  Future<void> _claimFreeOffer() async {
    final p = widget.promotion;
    if (_offerExpired || _submittingOffer) return;

    setState(() => _submittingOffer = true);
    try {
      final res = await promotionService.claimFreeOffer(p.id);
      if (!mounted) return;
      if (res.ok && res.claimed) {
        if (widget.onOfferClaimed != null) {
          await widget.onOfferClaimed!(userPayload: res.userPayload);
        } else {
          await widget.onPaymentSuccess?.call(userPayload: res.userPayload);
        }
        if (!mounted) return;
        await showDialog<void>(
          context: context,
          barrierDismissible: false,
          builder: (ctx) => AlertDialog(
            backgroundColor: Tpl.slate900,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(24),
              side: BorderSide(color: Tpl.hairline(0.10)),
            ),
            contentPadding: const EdgeInsets.fromLTRB(22, 24, 22, 20),
            content: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Container(
                  width: 58,
                  height: 58,
                  decoration: const BoxDecoration(
                    shape: BoxShape.circle,
                    color: Tpl.lime400,
                  ),
                  alignment: Alignment.center,
                  child: const Icon(Icons.check_rounded, color: Tpl.slate950, size: 32),
                ),
                const SizedBox(height: 16),
                Text(
                  'Hongera! Umedaka Ofa',
                  textAlign: TextAlign.center,
                  style: manrope(20, weight: FontWeight.w800, color: Colors.white),
                ),
                const SizedBox(height: 8),
                Text(
                  'Chaneli zote za EaMax zimefunguliwa BURE kwa ${p.periodLabelSw}.',
                  textAlign: TextAlign.center,
                  style: manrope(13.5, color: Tpl.slate300, height: 1.45),
                ),
                const SizedBox(height: 20),
                SizedBox(
                  width: double.infinity,
                  child: FilledButton(
                    style: FilledButton.styleFrom(
                      backgroundColor: Tpl.lime400,
                      foregroundColor: Tpl.slate950,
                      padding: const EdgeInsets.symmetric(vertical: 14),
                      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
                    ),
                    onPressed: () => Navigator.of(ctx).pop(),
                    child: Text(
                      'Anza Kutazama',
                      style: manrope(14.5, weight: FontWeight.w800, color: Tpl.slate950),
                    ),
                  ),
                ),
              ],
            ),
          ),
        );
        if (!mounted) return;
        _closing = true;
        await _enterCtrl.reverse();
        if (!mounted) return;
        if (widget.onOfferClosed != null) {
          widget.onOfferClosed!();
        } else {
          widget.onDismiss();
        }
        return;
      }

      _showSnack(res.error ?? 'Imeshindwa kudaka ofa. Jaribu tena.');
      if (res.closed || res.alreadyClaimed) {
        await _autoCloseOffer();
      }
    } finally {
      if (mounted) setState(() => _submittingOffer = false);
    }
  }

  Future<void> _pokeaDiscountOfa() async {
    final p = widget.promotion;
    if (_offerExpired || p.offerAmountTsh == null || p.offerAmountTsh! <= 0) return;

    final phoneCtrl = TextEditingController();
    final formKey = GlobalKey<FormState>();

    final confirmed = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) {
        return AlertDialog(
          backgroundColor: Tpl.slate900,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(22),
            side: BorderSide(color: Tpl.hairline(0.1)),
          ),
          title: Text(
            'Lipa Tsh ${_formatAmount(p.offerAmountTsh!)}',
            style: manrope(18, weight: FontWeight.w800, color: Colors.white),
          ),
          content: Form(
            key: formKey,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  'Ingiza nambari ya simu (M-Pesa, Airtel Money, Mixx by Yas au HaloPesa) kufungua chaneli zote kwa ${p.periodLabelSw}.',
                  style: manrope(12.5, color: Tpl.slate400, height: 1.4),
                ),
                const SizedBox(height: 14),
                TextFormField(
                  controller: phoneCtrl,
                  keyboardType: TextInputType.phone,
                  inputFormatters: [FilteringTextInputFormatter.digitsOnly],
                  style: manrope(15, weight: FontWeight.w700, color: Colors.white),
                  decoration: InputDecoration(
                    filled: true,
                    fillColor: Tpl.slate950,
                    hintText: '0712345678',
                    hintStyle: manrope(14, color: Tpl.slate500),
                    prefixIcon: const Icon(Icons.phone_android_rounded, color: Tpl.lime400, size: 20),
                    border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(14),
                      borderSide: BorderSide(color: Tpl.hairline(0.12)),
                    ),
                    enabledBorder: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(14),
                      borderSide: BorderSide(color: Tpl.hairline(0.12)),
                    ),
                    focusedBorder: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(14),
                      borderSide: const BorderSide(color: Tpl.lime400),
                    ),
                  ),
                  validator: (v) {
                    if (!_phoneValid(v ?? '')) {
                      return 'Andika nambari sahihi (mf. 0712345678)';
                    }
                    return null;
                  },
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: Text('Ghairi', style: manrope(13.5, weight: FontWeight.w700, color: Tpl.slate400)),
            ),
            FilledButton(
              style: FilledButton.styleFrom(
                backgroundColor: Tpl.lime400,
                foregroundColor: Tpl.slate950,
                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
              ),
              onPressed: () {
                if (formKey.currentState?.validate() != true) return;
                Navigator.pop(ctx, true);
              },
              child: Text('Tuma Ombi', style: manrope(13.5, weight: FontWeight.w800, color: Tpl.slate950)),
            ),
          ],
        );
      },
    );

    if (confirmed != true || !mounted) return;

    await promotionService.reportClick(p.id);

    final uid = await getOrCreateUserId();
    if (uid == null || uid.isEmpty) {
      _showSnack('Fungua wasifu kwanza, kisha jaribu tena.');
      return;
    }

    setState(() => _submittingOffer = true);
    try {
      await PaymentPendingSession.resetForNewCheckout();
      final result = await paymentsApi.startOfferPayment(
        externalId: uid,
        promotionId: p.id,
        amount: p.offerAmountTsh!,
        phone: _normalizePhone(phoneCtrl.text),
        email: '$uid@eamax.app',
        name: uid,
      );
      final orderId = (result['orderId']?.toString() ?? '').trim();
      if (orderId.isNotEmpty) {
        final prefs = await SharedPreferences.getInstance();
        await prefs.setString('pendingPaymentOrderId', orderId);
        await PaymentPendingSession.save(
          orderId: orderId,
          phone: _normalizePhone(phoneCtrl.text),
          bundle: 'promo_${p.id}',
          amount: p.offerAmountTsh!,
          promotionId: p.id,
        );
      }
      if (orderId.isEmpty) {
        _showSnack(mapPaymentStartError(
          Exception((result['message']?.toString() ?? '').trim().isNotEmpty
              ? result['message'].toString()
              : 'Hatukuweza kutuma ombi kwenye simu. Jaribu tena.'),
        ));
        return;
      }
      if (!mounted) return;
      await showDialog<void>(
        context: context,
        builder: (ctx) => AlertDialog(
          backgroundColor: Tpl.slate900,
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(22)),
          title: Text(
            'Ingiza PIN ya Malipo',
            style: manrope(18, weight: FontWeight.w800, color: Colors.white),
          ),
          content: Text(
            'Angalia simu yako na uingize PIN ya malipo ya Tsh ${_formatAmount(p.offerAmountTsh!)}. '
            'Chaneli zote zitafunguliwa moja kwa moja kwa ${p.periodLabelSw}.',
            style: manrope(13.5, color: Tpl.slate300, height: 1.45),
          ),
          actions: [
            FilledButton(
              style: FilledButton.styleFrom(
                backgroundColor: Tpl.lime400,
                foregroundColor: Tpl.slate950,
              ),
              onPressed: () => Navigator.pop(ctx),
              child: Text('Sawa', style: manrope(14, weight: FontWeight.w800, color: Tpl.slate950)),
            ),
          ],
        ),
      );
      await _close();
    } on ApiRateLimitedException catch (e) {
      _showSnack(userFacingApiError(e));
    } catch (e) {
      final msg = userFacingApiError(e);
      _showSnack(msg);
      final lower = msg.toLowerCase();
      if (lower.contains('zimejaa') || lower.contains('umekwisha') || lower.contains('imefungwa')) {
        await _autoCloseOffer();
      }
    } finally {
      if (mounted) setState(() => _submittingOffer = false);
    }
  }

  void _showSnack(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(msg), behavior: SnackBarBehavior.floating),
    );
  }

  String _formatAmount(int n) =>
      n.toString().replaceAllMapped(RegExp(r'(\d)(?=(\d{3})+(?!\d))'), (m) => '${m[1]},');

  Widget _buildCountdownStrip() {
    final r = _remaining;
    if (r == null) return const SizedBox.shrink();
    final days = r.inDays;
    final hours = r.inHours % 24;
    final mins = r.inMinutes % 60;
    final secs = r.inSeconds % 60;
    String p2(int n) => n.toString().padLeft(2, '0');

    final units = <(String, String)>[
      if (days > 0) (p2(days), 'SIKU'),
      if (days > 0 || hours > 0) (p2(hours), 'SAA'),
      (p2(mins), 'DAK'),
      (p2(secs), 'SEK'),
    ];

    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
      decoration: BoxDecoration(
        color: Tpl.slate950,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: Tpl.hairline(0.08)),
      ),
      child: Row(
        children: [
          const Icon(Icons.schedule_rounded, size: 16, color: Tpl.lime400),
          const SizedBox(width: 8),
          Text(
            'Muda uliobaki',
            style: manrope(12, weight: FontWeight.w700, color: Tpl.slate400),
          ),
          const Spacer(),
          Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              for (var i = 0; i < units.length; i++) ...[
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
                  decoration: BoxDecoration(
                    color: Tpl.slate900,
                    borderRadius: BorderRadius.circular(9),
                    border: Border.all(color: Tpl.hairline(0.08)),
                  ),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        units[i].$1,
                        style: manrope(14, weight: FontWeight.w800, color: Colors.white, height: 1.05),
                      ),
                      Text(
                        units[i].$2,
                        style: manrope(8, weight: FontWeight.w700, color: Tpl.lime400, letterSpacing: 0.6),
                      ),
                    ],
                  ),
                ),
                if (i < units.length - 1)
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 3),
                    child: Text(':', style: manrope(13, weight: FontWeight.w800, color: Tpl.slate500)),
                  ),
              ],
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildQuotaStrip(Promotion p) {
    if (!p.hasQuotaLimit || p.remainingClaims == null) return const SizedBox.shrink();
    final max = p.offerMaxClaims!;
    final rem = p.remainingClaims!;
    final ratio = (rem / max).clamp(0.0, 1.0);
    final urgent = ratio <= 0.25;
    final barColor = urgent ? const Color(0xFFF97316) : Tpl.lime400;

    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 11),
      decoration: BoxDecoration(
        color: Tpl.slate950,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: Tpl.hairline(0.08)),
      ),
      child: Column(
        children: [
          Row(
            children: [
              Icon(
                urgent ? Icons.local_fire_department_rounded : Icons.groups_rounded,
                size: 16,
                color: barColor,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  'Zimebaki nafasi $rem kati ya $max',
                  style: manrope(12, weight: FontWeight.w700, color: Colors.white),
                ),
              ),
              Text(
                '${(ratio * 100).round()}%',
                style: manrope(11.5, weight: FontWeight.w800, color: barColor),
              ),
            ],
          ),
          const SizedBox(height: 8),
          ClipRRect(
            borderRadius: BorderRadius.circular(99),
            child: LinearProgressIndicator(
              value: ratio,
              minHeight: 5,
              backgroundColor: Tpl.slate800,
              valueColor: AlwaysStoppedAnimation<Color>(barColor),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildProOfferModal(Promotion p) {
    final isFree = p.isFreeOffer;
    final savings = p.hasDiscountComparison
        ? p.offerOriginalAmountTsh! - p.offerAmountTsh!
        : 0;
    final ctaLabel = isFree
        ? 'Daka Ofa Bure'
        : (p.offerAmountTsh != null
            ? 'Lipa Tsh ${_formatAmount(p.offerAmountTsh!)} Sasa'
            : 'Daka Ofa Sasa');

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // Top header bar: status pill + close button
        Row(
          children: [
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
              decoration: BoxDecoration(
                color: Tpl.lime400.withValues(alpha: 0.14),
                borderRadius: BorderRadius.circular(999),
                border: Border.all(color: Tpl.lime400.withValues(alpha: 0.4)),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    isFree ? Icons.card_giftcard_rounded : Icons.local_offer_rounded,
                    size: 13,
                    color: Tpl.lime400,
                  ),
                  const SizedBox(width: 6),
                  Text(
                    isFree
                        ? 'OFA YA BURE'
                        : (p.discountPercent > 0
                            ? 'PUNGUZO -${p.discountPercent}%'
                            : 'OFA MAALUM'),
                    style: manrope(10.5, weight: FontWeight.w800, color: Tpl.lime400, letterSpacing: 0.8),
                  ),
                ],
              ),
            ),
            const Spacer(),
            _CloseCircleButton(
              onTap: _close,
              enabled: !_submittingOffer,
            ),
          ],
        ),

        const SizedBox(height: 16),

        // Dynamic Title & Optional Description
        Text(
          p.title,
          style: manrope(22, weight: FontWeight.w800, color: Colors.white, height: 1.2),
        ),
        if (p.description.isNotEmpty) ...[
          const SizedBox(height: 6),
          Text(
            p.description,
            style: manrope(13.5, color: Tpl.slate400, height: 1.45),
          ),
        ],

        const SizedBox(height: 16),

        // Dynamic Hero Value Surface (single solid dark surface)
        Container(
          padding: const EdgeInsets.all(16),
          decoration: BoxDecoration(
            color: Tpl.slate950,
            borderRadius: BorderRadius.circular(18),
            border: Border.all(color: Tpl.lime400.withValues(alpha: 0.3)),
          ),
          child: isFree
              ? Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.baseline,
                      textBaseline: TextBaseline.alphabetic,
                      children: [
                        Text(
                          'BURE',
                          style: manrope(28, weight: FontWeight.w800, color: Tpl.lime400, height: 1.05),
                        ),
                        const SizedBox(width: 8),
                        Container(
                          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                          decoration: BoxDecoration(
                            color: Tpl.slate800,
                            borderRadius: BorderRadius.circular(999),
                          ),
                          child: Text(
                            p.periodLabelSw.toUpperCase(),
                            style: manrope(10.5, weight: FontWeight.w800, color: Colors.white),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 6),
                    Text(
                      'Tazama chaneli zote za Premium bila malipo yoyote.',
                      style: manrope(13, weight: FontWeight.w600, color: Tpl.slate300, height: 1.35),
                    ),
                  ],
                )
              : Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    if (p.hasDiscountComparison) ...[
                      Row(
                        children: [
                          Text(
                            'Badala ya ',
                            style: manrope(12.5, weight: FontWeight.w600, color: Tpl.slate400),
                          ),
                          Text(
                            'Tsh ${_formatAmount(p.offerOriginalAmountTsh!)}',
                            style: manrope(14, weight: FontWeight.w700, color: Tpl.slate400).copyWith(
                              decoration: TextDecoration.lineThrough,
                              decorationColor: Tpl.red400,
                              decorationThickness: 2,
                            ),
                          ),
                          const Spacer(),
                          Container(
                            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                            decoration: BoxDecoration(
                              color: Tpl.lime400,
                              borderRadius: BorderRadius.circular(999),
                            ),
                            child: Text(
                              'Okoa Tsh ${_formatAmount(savings)}',
                              style: manrope(10, weight: FontWeight.w800, color: Tpl.slate950),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 8),
                    ],
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.baseline,
                      textBaseline: TextBaseline.alphabetic,
                      children: [
                        if (p.offerAmountTsh != null)
                          Text(
                            'Tsh ${_formatAmount(p.offerAmountTsh!)}',
                            style: manrope(28, weight: FontWeight.w800, color: Colors.white, height: 1.05),
                          ),
                        const SizedBox(width: 8),
                        Text(
                          '/ ${p.periodLabelSw}',
                          style: manrope(13.5, weight: FontWeight.w700, color: Tpl.lime400),
                        ),
                      ],
                    ),
                    const SizedBox(height: 6),
                    Text(
                      'Fungua chaneli zote za mpira, sinema na habari kwa ${p.periodLabelSw}.',
                      style: manrope(12.5, color: Tpl.slate400, height: 1.35),
                    ),
                  ],
                ),
        ),

        // Dynamic Countdown Strip
        if (_remaining != null) ...[
          const SizedBox(height: 10),
          _buildCountdownStrip(),
        ],

        // Dynamic Quota Strip
        if (p.hasQuotaLimit) ...[
          const SizedBox(height: 10),
          _buildQuotaStrip(p),
        ],

        const SizedBox(height: 18),

        // Single solid pro CTA button
        SizedBox(
          width: double.infinity,
          child: FilledButton(
            onPressed: _offerExpired || _submittingOffer
                ? null
                : (isFree ? _claimFreeOffer : _pokeaDiscountOfa),
            style: FilledButton.styleFrom(
              backgroundColor: Tpl.lime400,
              foregroundColor: Tpl.slate950,
              disabledBackgroundColor: Tpl.slate800,
              padding: const EdgeInsets.symmetric(vertical: 15),
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
              elevation: 0,
            ),
            child: _submittingOffer
                ? const SizedBox(
                    width: 20,
                    height: 20,
                    child: CircularProgressIndicator(strokeWidth: 2.4, color: Tpl.slate950),
                  )
                : Text(
                    ctaLabel,
                    style: manrope(15, weight: FontWeight.w800, color: Tpl.slate950),
                  ),
          ),
        ),

        const SizedBox(height: 6),

        // Subtle skip action (hands off to floating Daka Ofa badge)
        TextButton(
          onPressed: _submittingOffer ? null : _close,
          child: Text(
            'Baadaye',
            style: manrope(13, weight: FontWeight.w700, color: Tpl.slate400),
          ),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final p = widget.promotion;
    final screen = MediaQuery.sizeOf(context);
    final imagePromo = p.hasImage && p.isPicha;
    final maxW = imagePromo
        ? screen.width - 24
        : math.min(screen.width - 28, 396.0);
    final maxImageH = screen.height * 0.78;

    return Material(
      type: MaterialType.transparency,
      child: FadeTransition(
        opacity: _fade,
        child: GestureDetector(
          onTap: _close,
          behavior: HitTestBehavior.opaque,
          child: Container(
            color: const Color(0xCC020617),
            alignment: Alignment.center,
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 28),
            child: GestureDetector(
              onTap: () {},
              child: ScaleTransition(
                scale: _scale,
                child: Container(
                  constraints: BoxConstraints(maxWidth: maxW),
                  decoration: BoxDecoration(
                    color: Tpl.slate900,
                    borderRadius: BorderRadius.circular(26),
                    border: Border.all(
                      color: p.isOfa
                          ? Tpl.lime400.withValues(alpha: 0.28)
                          : Tpl.hairline(0.10),
                      width: 1.2,
                    ),
                    boxShadow: [
                      BoxShadow(
                        color: Colors.black.withValues(alpha: 0.65),
                        blurRadius: 34,
                        offset: const Offset(0, 18),
                      ),
                    ],
                  ),
                  clipBehavior: Clip.antiAlias,
                  child: SingleChildScrollView(
                    child: p.isOfa
                        ? Padding(
                            padding: const EdgeInsets.fromLTRB(20, 18, 20, 12),
                            child: _buildProOfferModal(p),
                          )
                        : Stack(
                            children: [
                              Column(
                                mainAxisSize: MainAxisSize.min,
                                crossAxisAlignment: CrossAxisAlignment.stretch,
                                children: [
                                  if (p.hasImage)
                                    _PromotionFullImage(
                                      url: p.imageUrl!,
                                      maxWidth: maxW,
                                      maxHeight: maxImageH,
                                    ),
                                  Padding(
                                    padding: EdgeInsets.fromLTRB(
                                      20,
                                      p.hasImage ? 16 : 46,
                                      20,
                                      20,
                                    ),
                                    child: Column(
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        Text(
                                          p.title,
                                          textAlign: TextAlign.center,
                                          style: manrope(20, weight: FontWeight.w800, color: Colors.white),
                                        ),
                                        if (p.description.isNotEmpty) ...[
                                          const SizedBox(height: 10),
                                          Text(
                                            p.description,
                                            textAlign: TextAlign.center,
                                            style: manrope(14, color: Tpl.slate300, height: 1.45),
                                          ),
                                        ],
                                        if (p.showLinkButton) ...[
                                          const SizedBox(height: 20),
                                          SizedBox(
                                            width: double.infinity,
                                            child: FilledButton(
                                              onPressed: _onLinkTap,
                                              style: FilledButton.styleFrom(
                                                backgroundColor: Tpl.lime400,
                                                foregroundColor: Tpl.slate950,
                                                padding: const EdgeInsets.symmetric(vertical: 14),
                                                shape: RoundedRectangleBorder(
                                                  borderRadius: BorderRadius.circular(14),
                                                ),
                                              ),
                                              child: Text(
                                                p.buttonText.isNotEmpty ? p.buttonText : 'Fungua',
                                                style: manrope(14.5, weight: FontWeight.w800, color: Tpl.slate950),
                                              ),
                                            ),
                                          ),
                                        ],
                                      ],
                                    ),
                                  ),
                                ],
                              ),
                              Positioned(
                                top: 10,
                                right: 10,
                                child: _CloseCircleButton(
                                  onTap: _close,
                                  enabled: !_submittingOffer,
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
    );
  }
}

/// Shows the full image at natural aspect ratio (no crop), up to [maxWidth] × [maxHeight].
class _PromotionFullImage extends StatelessWidget {
  const _PromotionFullImage({
    required this.url,
    required this.maxWidth,
    required this.maxHeight,
  });

  final String url;
  final double maxWidth;
  final double maxHeight;

  @override
  Widget build(BuildContext context) {
    return ConstrainedBox(
      constraints: BoxConstraints(
        maxWidth: maxWidth,
        maxHeight: maxHeight,
      ),
      child: CachedNetworkImage(
        imageUrl: url,
        width: maxWidth,
        fit: BoxFit.contain,
        fadeInDuration: const Duration(milliseconds: 280),
        placeholder: (_, _) => SizedBox(
          width: maxWidth,
          height: math.min(maxHeight * 0.35, 160),
          child: const Center(
            child: CircularProgressIndicator(strokeWidth: 2, color: Tpl.lime400),
          ),
        ),
        errorWidget: (_, _, _) => SizedBox(
          width: maxWidth,
          height: 120,
          child: const Icon(
            Icons.broken_image_outlined,
            size: 48,
            color: Tpl.slate500,
          ),
        ),
      ),
    );
  }
}

class _CloseCircleButton extends StatelessWidget {
  const _CloseCircleButton({required this.onTap, required this.enabled});

  final VoidCallback onTap;
  final bool enabled;

  @override
  Widget build(BuildContext context) {
    return Material(
      color: Tpl.slate800,
      shape: const CircleBorder(),
      child: InkWell(
        customBorder: const CircleBorder(),
        onTap: enabled ? onTap : null,
        child: const SizedBox(
          width: 34,
          height: 34,
          child: Icon(Icons.close_rounded, color: Tpl.slate300, size: 19),
        ),
      ),
    );
  }
}
