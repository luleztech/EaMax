/**
 * Shared helpers for campaign offers (`promotions` rows with `type = 'ofa'`).
 * Supports:
 *  - offer_kind: 'discount' (paid package discount) | 'free' (instant free channel claim)
 *  - flexible duration units: minutes, hours, days, weeks, months
 *  - global expiration (`offer_ends_at`) and max claim quota (`offer_max_claims`)
 *  - automatic closing when quota hits 0 or expiry passes
 */

const VALID_DURATION_UNITS = new Set(['minutes', 'hours', 'days', 'weeks', 'months']);

function normalizeOfferKind(raw) {
  const k = String(raw || 'discount').trim().toLowerCase();
  return k === 'free' ? 'free' : 'discount';
}

function normalizeDurationUnit(raw) {
  const u = String(raw || 'days').trim().toLowerCase();
  if (VALID_DURATION_UNITS.has(u)) return u;
  if (u === 'minute' || u === 'min' || u === 'mins') return 'minutes';
  if (u === 'hour' || u === 'hr' || u === 'hrs') return 'hours';
  if (u === 'day' || u === 'd') return 'days';
  if (u === 'week' || u === 'wk' || u === 'wks') return 'weeks';
  if (u === 'month' || u === 'mo' || u === 'mos') return 'months';
  return 'days';
}

function resolveOfferDuration(row) {
  const rawVal = Number(row.offer_duration_value ?? row.offerDurationValue);
  if (Number.isFinite(rawVal) && rawVal > 0) {
    return {
      value: Math.floor(rawVal),
      unit: normalizeDurationUnit(row.offer_duration_unit ?? row.offerDurationUnit),
    };
  }
  const days = Number(row.offer_period_days ?? row.offerPeriodDays);
  if (Number.isFinite(days) && days > 0) {
    return { value: Math.floor(days), unit: 'days' };
  }
  return { value: 7, unit: 'days' };
}

function durationToPostgresInterval(value, unit) {
  const v = Math.max(1, Math.floor(Number(value) || 1));
  const u = normalizeDurationUnit(unit);
  switch (u) {
    case 'minutes':
      return `${v} minutes`;
    case 'hours':
      return `${v} hours`;
    case 'weeks':
      return `${v * 7} days`;
    case 'months':
      return `${v * 30} days`;
    case 'days':
    default:
      return `${v} days`;
  }
}

function durationToMs(value, unit) {
  const v = Math.max(1, Math.floor(Number(value) || 1));
  const u = normalizeDurationUnit(unit);
  switch (u) {
    case 'minutes':
      return v * 60 * 1000;
    case 'hours':
      return v * 60 * 60 * 1000;
    case 'weeks':
      return v * 7 * 24 * 60 * 60 * 1000;
    case 'months':
      return v * 30 * 24 * 60 * 60 * 1000;
    case 'days':
    default:
      return v * 24 * 60 * 60 * 1000;
  }
}

function durationToApproxMinutes(value, unit) {
  return Math.max(1, Math.round(durationToMs(value, unit) / 60000));
}

function durationToApproxDays(value, unit) {
  const v = Math.max(1, Math.floor(Number(value) || 1));
  const u = normalizeDurationUnit(unit);
  switch (u) {
    case 'minutes':
      return Math.max(1, Math.ceil(v / 1440));
    case 'hours':
      return Math.max(1, Math.ceil(v / 24));
    case 'weeks':
      return v * 7;
    case 'months':
      return v * 30;
    case 'days':
    default:
      return v;
  }
}

/**
 * Parse `offer:<days>` or `offer:<value>:<unit>[:p<promoId>]` into a Postgres interval.
 */
function parseOfferPlanInterval(planKey) {
  const key = String(planKey || '').trim().toLowerCase();
  if (!key.startsWith('offer:')) return null;
  const parts = key.split(':');
  // Legacy: offer:7
  if (parts.length === 2) {
    const days = parseInt(parts[1], 10);
    if (Number.isFinite(days) && days > 0 && days <= 3660) return `${days} days`;
    return null;
  }
  // Extended: offer:2:hours:p15 or offer:1:months:p15
  if (parts.length >= 3) {
    const val = parseInt(parts[1], 10);
    const unit = normalizeDurationUnit(parts[2]);
    if (Number.isFinite(val) && val > 0) {
      return durationToPostgresInterval(val, unit);
    }
  }
  return null;
}

/**
 * Extract promotionId from `offer:<value>:<unit>:p<promoId>` if present.
 */
function extractPromotionIdFromPlanKey(planKey) {
  const key = String(planKey || '').trim().toLowerCase();
  const m = key.match(/:p(\d+)$/);
  if (!m) return null;
  const id = parseInt(m[1], 10);
  return Number.isFinite(id) && id > 0 ? id : null;
}

function buildOfferPlanKey(value, unit, promotionId) {
  const v = Math.max(1, Math.floor(Number(value) || 1));
  const u = normalizeDurationUnit(unit);
  return promotionId ? `offer:${v}:${u}:p${promotionId}` : `offer:${v}:${u}`;
}

function computeOfferQuota(row) {
  const maxRaw = row.offer_max_claims ?? row.offerMaxClaims;
  const maxClaims = maxRaw != null && Number(maxRaw) > 0 ? Math.floor(Number(maxRaw)) : null;
  const claimsCount = Math.max(0, Math.floor(Number(row.offer_claims_count ?? row.offerClaimsCount) || 0));
  const remainingClaims = maxClaims != null ? Math.max(0, maxClaims - claimsCount) : null;
  const exhausted = maxClaims != null && remainingClaims <= 0;
  return { maxClaims, claimsCount, remainingClaims, exhausted };
}

function isCampaignExpired(row, now = new Date()) {
  const endsRaw = row.offer_ends_at ?? row.offerEndsAt;
  if (!endsRaw) return false;
  const ends = new Date(endsRaw);
  if (Number.isNaN(ends.getTime())) return false;
  return ends <= now;
}

module.exports = {
  VALID_DURATION_UNITS,
  normalizeOfferKind,
  normalizeDurationUnit,
  resolveOfferDuration,
  durationToPostgresInterval,
  durationToMs,
  durationToApproxMinutes,
  durationToApproxDays,
  parseOfferPlanInterval,
  extractPromotionIdFromPlanKey,
  buildOfferPlanKey,
  computeOfferQuota,
  isCampaignExpired,
};
