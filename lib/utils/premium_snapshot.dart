/// Parses premium fields from `/api/payments/status` or `/api/users/:id` payloads.
class PremiumSnapshot {
  const PremiumSnapshot({required this.isPremium, this.expiresAt});

  final bool isPremium;
  final DateTime? expiresAt;

  /// Expiry date is authoritative; tolerates slight device clock skew only while
  /// the server still confirms `apiPremium == true`, and revokes cleanly once
  /// both server and expiry time agree the subscription has ended.
  static bool resolveActive({
    required bool blocked,
    required bool apiPremium,
    DateTime? expiresAt,
    DateTime? now,
  }) {
    if (blocked) return false;
    final clock = now ?? DateTime.now();
    // Allow small clock skew only when server still says active.
    const skew = Duration(minutes: 15);

    if (expiresAt != null) {
      if (expiresAt.isAfter(clock)) {
        return true;
      }
      if (apiPremium && expiresAt.isAfter(clock.subtract(skew))) {
        return true;
      }
      return false;
    }

    return apiPremium;
  }

  static PremiumSnapshot? fromDynamic(Object? data) {
    if (data is! Map) return null;
    final map = Map<String, dynamic>.from(data);
    final blocked = map['blocked'] == true;
    final apiPremium = map['isPremium'] == true ||
        map['is_premium'] == true ||
        map['isPremium'] == 1 ||
        map['is_premium'] == 1 ||
        map['isPremium']?.toString().toLowerCase() == 'true' ||
        map['is_premium']?.toString().toLowerCase() == 'true';
    final endRaw = map['subscriptionEndDate'] ??
        map['premiumExpiresAt'] ??
        map['premium_expires_at'];
    DateTime? expires;
    if (endRaw != null && endRaw.toString().isNotEmpty) {
      expires = DateTime.tryParse(endRaw.toString())?.toLocal();
    }
    final premium = resolveActive(
      blocked: blocked,
      apiPremium: apiPremium,
      expiresAt: expires,
    );
    return PremiumSnapshot(isPremium: premium, expiresAt: expires);
  }
}
