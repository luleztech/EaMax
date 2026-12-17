import 'package:flutter_test/flutter_test.dart';

import 'package:eamax_flutter/models/promotion.dart';

void main() {
  test('parses discount package offer with strikethrough savings, quota, and countdown', () {
    final futureEnd = DateTime.now().add(const Duration(hours: 12)).toIso8601String();
    final promo = Promotion.fromJson({
      'id': 42,
      'title': 'Ofa ya Wikiendi',
      'description': 'Lipa kidogo tazama mpira wote!',
      'type': 'ofa',
      'priority': 1,
      'showMode': 'every_launch',
      'backgroundStyle': 'gold',
      'offerKind': 'discount',
      'offerOriginalAmountTsh': 5000,
      'offerAmountTsh': 2500,
      'offerDurationValue': 2,
      'offerDurationUnit': 'weeks',
      'offerEndsAt': futureEnd,
      'offerMaxClaims': 200,
      'offerClaimsCount': 58,
      'offerRemainingClaims': 142,
    });

    expect(promo.isOfa, isTrue);
    expect(promo.isDiscountOffer, isTrue);
    expect(promo.isFreeOffer, isFalse);
    expect(promo.hasDiscountComparison, isTrue);
    expect(promo.discountPercent, 50);
    expect(promo.periodLabelSw, 'wiki 2');
    expect(promo.hasQuotaLimit, isTrue);
    expect(promo.remainingClaims, 142);
    expect(promo.isExhausted, isFalse);
    expect(promo.isExpiredNow, isFalse);
    expect(promo.isOfferStillOpen, isTrue);
  });

  test('parses free channel claim offer across minutes/hours/days/weeks/months and auto-closes at 0 or expiry', () {
    final futureEnd = DateTime.now().add(const Duration(hours: 3)).toIso8601String();
    final pastEnd = DateTime.now().subtract(const Duration(minutes: 5)).toIso8601String();

    final freeHours = Promotion.fromJson({
      'id': 50,
      'title': 'Masaa 3 Bure',
      'type': 'ofa',
      'offerKind': 'free',
      'offerDurationValue': 3,
      'offerDurationUnit': 'hours',
      'offerEndsAt': futureEnd,
      'offerMaxClaims': 100,
      'offerClaimsCount': 100,
      'offerRemainingClaims': 0,
    });
    expect(freeHours.isFreeOffer, isTrue);
    expect(freeHours.periodLabelSw, 'masaa 3');
    expect(freeHours.isExhausted, isTrue);
    expect(freeHours.isOfferStillOpen, isFalse);

    final expiredOffer = Promotion.fromJson({
      'id': 51,
      'title': 'Ofa Iliyoisha',
      'type': 'ofa',
      'offerKind': 'free',
      'offerDurationValue': 30,
      'offerDurationUnit': 'minutes',
      'offerEndsAt': pastEnd,
      'offerMaxClaims': 200,
      'offerClaimsCount': 10,
      'offerRemainingClaims': 190,
    });
    expect(expiredOffer.periodLabelSw, 'dakika 30');
    expect(expiredOffer.isExpiredNow, isTrue);
    expect(expiredOffer.isOfferStillOpen, isFalse);

    final monthlyOffer = Promotion.fromJson({
      'id': 52,
      'title': 'Mwezi Mmoja Bure',
      'type': 'ofa',
      'offerKind': 'free',
      'offerDurationValue': 1,
      'offerDurationUnit': 'months',
      'offerEndsAt': futureEnd,
    });
    expect(monthlyOffer.periodLabelSw, 'mwezi 1');
    expect(monthlyOffer.isOfferStillOpen, isTrue);
  });
}
