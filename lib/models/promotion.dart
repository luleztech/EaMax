class Promotion {
  const Promotion({
    required this.id,
    required this.title,
    required this.description,
    this.imageUrl,
    required this.buttonText,
    this.buttonUrl,
    required this.type,
    required this.priority,
    required this.showMode,
    required this.backgroundStyle,
    this.offerKind = 'discount',
    this.offerOriginalAmountTsh,
    this.offerAmountTsh,
    this.offerPeriodDays,
    this.offerDurationValue,
    this.offerDurationUnit = 'days',
    this.offerCountdownMinutes,
    this.offerEndsAt,
    this.offerMaxClaims,
    this.offerClaimsCount = 0,
    this.offerRemainingClaims,
  });

  final int id;
  final String title;
  final String description;
  final String? imageUrl;
  final String buttonText;
  final String? buttonUrl;
  final String type;
  final int priority;
  final String showMode;
  final String backgroundStyle;

  /// `'free'` (instant free channel access) or `'discount'` (discounted package price).
  final String offerKind;
  final int? offerOriginalAmountTsh;
  final int? offerAmountTsh;
  final int? offerPeriodDays;
  final int? offerDurationValue;
  final String offerDurationUnit;
  final int? offerCountdownMinutes;
  final DateTime? offerEndsAt;
  final int? offerMaxClaims;
  final int offerClaimsCount;
  final int? offerRemainingClaims;

  static String _normalizeType(String? raw) {
    final t = (raw ?? 'ujumbe').toLowerCase();
    switch (t) {
      case 'image':
        return 'picha';
      case 'text':
        return 'ujumbe';
      case 'announcement':
      case 'force_update':
        return 'tangazo';
      default:
        return t;
    }
  }

  static int? _asInt(dynamic v) {
    if (v == null) return null;
    if (v is num) return v.toInt();
    return int.tryParse(v.toString());
  }

  factory Promotion.fromJson(Map<String, dynamic> json) {
    final idRaw = json['id'];
    DateTime? ends;
    final endsRaw = json['offerEndsAt'] ?? json['offer_ends_at'];
    if (endsRaw != null) {
      ends = DateTime.tryParse(endsRaw.toString());
    }
    final kindRaw = (json['offerKind'] ?? json['offer_kind'] ?? 'discount').toString().trim().toLowerCase();
    final kind = kindRaw == 'free' ? 'free' : 'discount';
    final periodDays = _asInt(json['offerPeriodDays'] ?? json['offer_period_days']);
    final durVal = _asInt(json['offerDurationValue'] ?? json['offer_duration_value']) ?? periodDays;
    final durUnit = (json['offerDurationUnit'] ?? json['offer_duration_unit'] ?? 'days')
        .toString()
        .trim()
        .toLowerCase();
    final maxClaims = _asInt(json['offerMaxClaims'] ?? json['offer_max_claims']);
    final claimsCount = _asInt(json['offerClaimsCount'] ?? json['offer_claims_count']) ?? 0;
    final remRaw = _asInt(json['offerRemainingClaims'] ?? json['offer_remaining_claims']);
    final remaining = remRaw ??
        (maxClaims != null && maxClaims > 0
            ? (maxClaims - claimsCount).clamp(0, maxClaims)
            : null);

    return Promotion(
      id: idRaw is num ? idRaw.toInt() : int.tryParse('$idRaw') ?? 0,
      title: json['title']?.toString() ?? '',
      description: json['description']?.toString() ?? '',
      imageUrl: json['imageUrl']?.toString() ?? json['image_url']?.toString(),
      buttonText: json['buttonText']?.toString() ?? json['button_text']?.toString() ?? '',
      buttonUrl: json['buttonUrl']?.toString() ?? json['button_url']?.toString(),
      type: _normalizeType(json['type']?.toString()),
      priority: (json['priority'] as num?)?.toInt() ?? 3,
      showMode: json['showMode']?.toString() ?? json['show_mode']?.toString() ?? 'daily',
      backgroundStyle: json['backgroundStyle']?.toString() ??
          json['background_style']?.toString() ??
          'dark_glass',
      offerKind: kind,
      offerOriginalAmountTsh:
          _asInt(json['offerOriginalAmountTsh'] ?? json['offer_original_amount_tsh']),
      offerAmountTsh: _asInt(json['offerAmountTsh'] ?? json['offer_amount_tsh']),
      offerPeriodDays: periodDays,
      offerDurationValue: durVal,
      offerDurationUnit: durUnit.isEmpty ? 'days' : durUnit,
      offerCountdownMinutes:
          _asInt(json['offerCountdownMinutes'] ?? json['offer_countdown_minutes']),
      offerEndsAt: ends,
      offerMaxClaims: maxClaims != null && maxClaims > 0 ? maxClaims : null,
      offerClaimsCount: claimsCount < 0 ? 0 : claimsCount,
      offerRemainingClaims: remaining,
    );
  }

  bool get isPicha => type == 'picha';
  bool get isUjumbe => type == 'ujumbe';
  bool get isTangazo => type == 'tangazo';
  bool get isOfa => type == 'ofa';

  bool get isFreeOffer => isOfa && offerKind == 'free';
  bool get isDiscountOffer => isOfa && !isFreeOffer;

  bool get hasQuotaLimit => offerMaxClaims != null && offerMaxClaims! > 0;

  int? get remainingClaims {
    if (!hasQuotaLimit) return null;
    if (offerRemainingClaims != null) return offerRemainingClaims!.clamp(0, offerMaxClaims!);
    return (offerMaxClaims! - offerClaimsCount).clamp(0, offerMaxClaims!);
  }

  bool get isExhausted => hasQuotaLimit && (remainingClaims ?? 0) <= 0;

  bool get isExpiredNow => offerEndsAt != null && !offerEndsAt!.isAfter(DateTime.now());

  bool get isOfferStillOpen => isOfa && !isExhausted && !isExpiredNow;

  bool get hasDiscountComparison =>
      isDiscountOffer &&
      offerOriginalAmountTsh != null &&
      offerAmountTsh != null &&
      offerOriginalAmountTsh! > offerAmountTsh!;

  int get discountPercent {
    if (!hasDiscountComparison) return 0;
    return (((offerOriginalAmountTsh! - offerAmountTsh!) / offerOriginalAmountTsh!) * 100)
        .round()
        .clamp(1, 99);
  }

  bool get hasImage => isPicha && (imageUrl?.isNotEmpty ?? false);

  bool get hasExternalLink {
    final url = buttonUrl?.trim();
    return url != null && url.isNotEmpty;
  }

  bool get showLinkButton => hasExternalLink && !isOfa;

  String get periodLabelSw {
    final v = offerDurationValue ?? offerPeriodDays ?? 7;
    switch (offerDurationUnit) {
      case 'minutes':
        return v == 1 ? 'dakika 1' : 'dakika $v';
      case 'hours':
        return v == 1 ? 'saa 1' : 'masaa $v';
      case 'weeks':
        return v == 1 ? 'wiki 1' : 'wiki $v';
      case 'months':
        return v == 1 ? 'mwezi 1' : 'miezi $v';
      case 'days':
      default:
        if (v == 1) return 'siku 1';
        if (v == 7) return 'wiki moja';
        if (v == 30) return 'mwezi mmoja';
        if (v % 7 == 0 && v < 60) return 'wiki ${v ~/ 7}';
        return 'siku $v';
    }
  }
}
