const express = require('express');
const { z } = require('zod');
const { query } = require('../db');
const {
  normalizeOfferKind,
  normalizeDurationUnit,
  resolveOfferDuration,
  durationToMs,
  durationToApproxMinutes,
  durationToApproxDays,
  computeOfferQuota,
  isCampaignExpired,
} = require('../services/campaignOfferHelpers');

const router = express.Router();

const TYPE_ALIASES = {
  image: 'picha',
  text: 'ujumbe',
  announcement: 'tangazo',
  force_update: 'tangazo',
};

function normalizeType(type) {
  const t = String(type || 'ujumbe').toLowerCase();
  return TYPE_ALIASES[t] || t;
}

const VALID_TYPES = new Set(['picha', 'ujumbe', 'tangazo', 'ofa']);

const promotionTypeSchema = z
  .string()
  .optional()
  .default('ujumbe')
  .transform((raw) => normalizeType(raw))
  .refine((t) => VALID_TYPES.has(t), {
    message: 'Aina lazima iwe: picha, ujumbe, tangazo, au ofa',
  });

const promotionBodySchema = z
  .object({
    title: z.string().min(1),
    description: z.string().optional().default(''),
    imageUrl: z.string().optional().nullable(),
    buttonText: z.string().optional().default(''),
    buttonUrl: z.string().optional().nullable(),
    type: promotionTypeSchema,
    priority: z.number().int().min(1).max(4).default(3),
    isActive: z.boolean().optional().default(true),
    showMode: z.enum(['once', 'daily', 'every_launch']).default('every_launch'),
    targetAudience: z
      .enum(['all', 'free', 'premium', 'android', 'version'])
      .default('all'),
    targetMaxVersion: z.string().optional().nullable(),
    targetMinVersion: z.string().optional().nullable(),
    backgroundStyle: z
      .enum(['gold', 'dark_glass', 'premium_blue', 'red_alert', 'green_success'])
      .default('dark_glass'),
    offerKind: z.enum(['discount', 'free']).optional().default('discount'),
    offerOriginalAmountTsh: z.number().int().min(0).optional().nullable(),
    offerAmountTsh: z.number().int().min(0).optional().nullable(),
    offerPeriodDays: z.number().int().min(1).max(3660).optional().nullable(),
    offerDurationValue: z.number().int().min(1).max(100000).optional().nullable(),
    offerDurationUnit: z
      .enum(['minutes', 'hours', 'days', 'weeks', 'months'])
      .optional()
      .default('days'),
    offerStayValue: z.number().int().min(1).max(100000).optional().nullable(),
    offerStayUnit: z
      .enum(['minutes', 'hours', 'days', 'weeks'])
      .optional()
      .nullable(),
    offerCountdownMinutes: z.number().int().min(0).max(525600).optional().nullable(),
    offerEndsAt: z.string().optional().nullable(),
    offerMaxClaims: z.number().int().min(0).max(10000000).optional().nullable(),
  })
  .superRefine((data, ctx) => {
    const type = normalizeType(data.type);
    if (type === 'ofa') {
      const kind = normalizeOfferKind(data.offerKind);
      if (kind === 'discount') {
        if (!data.offerAmountTsh || data.offerAmountTsh < 100) {
          ctx.addIssue({ code: 'custom', message: 'Bei ya punguzo (TZS) inahitajika (angalau 100)' });
        }
        if (
          data.offerOriginalAmountTsh != null &&
          data.offerOriginalAmountTsh > 0 &&
          data.offerAmountTsh != null &&
          data.offerOriginalAmountTsh <= data.offerAmountTsh
        ) {
          ctx.addIssue({
            code: 'custom',
            message: 'Bei ya kawaida lazima iwe kubwa kuliko bei ya ofa',
          });
        }
      }
      const hasDuration =
        (data.offerDurationValue != null && data.offerDurationValue > 0) ||
        (data.offerPeriodDays != null && data.offerPeriodDays > 0);
      if (!hasDuration) {
        ctx.addIssue({ code: 'custom', message: 'Muda wa kifurushi / ofa unahitajika' });
      }
      if (data.offerEndsAt) {
        const dt = new Date(data.offerEndsAt);
        if (Number.isNaN(dt.getTime())) {
          ctx.addIssue({ code: 'custom', message: 'Tarehe ya mwisho wa ofa si sahihi' });
        }
      }
    }
    if (type === 'picha' && !data.imageUrl?.trim()) {
      ctx.addIssue({ code: 'custom', message: 'URL ya picha inahitajika' });
    }
  });

const mapRow = (row) => {
  const type = normalizeType(row.type);
  const kind = normalizeOfferKind(row.offer_kind);
  const dur = resolveOfferDuration(row);
  const quota = computeOfferQuota(row);
  const expired = type === 'ofa' && isCampaignExpired(row);
  return {
    id: row.id,
    title: row.title,
    description: row.description || '',
    imageUrl: row.image_url,
    buttonText: row.button_text || '',
    buttonUrl: row.button_url,
    type,
    priority: Number(row.priority),
    isActive: row.is_active === true,
    showMode: row.show_mode,
    targetAudience: row.target_audience,
    targetMaxVersion: row.target_max_version,
    targetMinVersion: row.target_min_version,
    backgroundStyle: row.background_style,
    offerKind: kind,
    offerOriginalAmountTsh:
      row.offer_original_amount_tsh != null ? Number(row.offer_original_amount_tsh) : null,
    offerAmountTsh: row.offer_amount_tsh != null ? Number(row.offer_amount_tsh) : null,
    offerPeriodDays: row.offer_period_days != null ? Number(row.offer_period_days) : dur.value,
    offerDurationValue: dur.value,
    offerDurationUnit: dur.unit,
    offerCountdownMinutes:
      row.offer_countdown_minutes != null ? Number(row.offer_countdown_minutes) : null,
    offerEndsAt: row.offer_ends_at ? new Date(row.offer_ends_at).toISOString() : null,
    offerMaxClaims: quota.maxClaims,
    offerClaimsCount: quota.claimsCount,
    offerRemainingClaims: quota.remainingClaims,
    isExpired: expired,
    isExhausted: quota.exhausted,
    viewsCount: Number(row.views_count) || 0,
    clicksCount: Number(row.clicks_count) || 0,
    closeCount: Number(row.close_count) || 0,
    lastViewedAt: row.last_viewed_at,
    createdAt: row.created_at,
    updatedAt: row.updated_at,
  };
};

function buildInsertValues(data) {
  const type = normalizeType(data.type);
  const targetAudience = type === 'ofa' ? 'free' : data.targetAudience;
  const offerKind = type === 'ofa' ? normalizeOfferKind(data.offerKind) : 'discount';
  const durationUnit = normalizeDurationUnit(data.offerDurationUnit || 'days');
  const durationValue =
    type === 'ofa'
      ? Math.max(1, Number(data.offerDurationValue || data.offerPeriodDays || 7))
      : null;
  const approxDays =
    type === 'ofa' && durationValue ? durationToApproxDays(durationValue, durationUnit) : null;

  let offerEndsAt = null;
  let countdownMins = null;
  if (type === 'ofa') {
    if (data.offerStayValue != null && data.offerStayValue > 0 && data.offerStayUnit) {
      const ms = durationToMs(data.offerStayValue, data.offerStayUnit);
      offerEndsAt = new Date(Date.now() + ms).toISOString();
      countdownMins = durationToApproxMinutes(data.offerStayValue, data.offerStayUnit);
    } else if (data.offerEndsAt && String(data.offerEndsAt).trim()) {
      const dt = new Date(data.offerEndsAt);
      if (!Number.isNaN(dt.getTime())) {
        offerEndsAt = dt.toISOString();
      }
    } else if (data.offerCountdownMinutes && data.offerCountdownMinutes > 0) {
      const mins = Math.floor(Number(data.offerCountdownMinutes));
      offerEndsAt = new Date(Date.now() + mins * 60 * 1000).toISOString();
      countdownMins = mins;
    }
  }

  const maxClaims =
    type === 'ofa' && data.offerMaxClaims != null && Number(data.offerMaxClaims) > 0
      ? Math.floor(Number(data.offerMaxClaims))
      : null;

  return {
    type,
    targetAudience,
    offerKind,
    offerOriginalAmountTsh:
      type === 'ofa' && offerKind === 'discount' && data.offerOriginalAmountTsh > 0
        ? Math.floor(Number(data.offerOriginalAmountTsh))
        : null,
    offerAmountTsh:
      type === 'ofa'
        ? offerKind === 'free'
          ? 0
          : Math.floor(Number(data.offerAmountTsh || 0))
        : null,
    offerPeriodDays: approxDays,
    offerDurationValue: durationValue,
    offerDurationUnit: durationUnit,
    offerCountdownMinutes: countdownMins,
    offerEndsAt,
    offerMaxClaims: maxClaims,
    buttonText:
      type === 'ofa'
        ? data.buttonText?.trim() || (offerKind === 'free' ? 'Daka Ofa Bure' : 'Daka Ofa Sasa')
        : type === 'tangazo'
          ? data.buttonText?.trim() || 'Fungua'
          : data.buttonText?.trim() || '',
  };
}

/** Auto-deactivate offers that have expired or hit their claim limit so stats stay accurate. */
async function autoCloseStaleOffers() {
  await query(`
    UPDATE promotions
       SET is_active = FALSE, updated_at = now()
     WHERE type = 'ofa'
       AND is_active = TRUE
       AND (
         (offer_ends_at IS NOT NULL AND offer_ends_at <= now())
         OR (offer_max_claims IS NOT NULL AND offer_max_claims > 0 AND COALESCE(offer_claims_count, 0) >= offer_max_claims)
       )
  `).catch(() => {});
}

router.get('/stats', async (req, res, next) => {
  try {
    await autoCloseStaleOffers();
    const [totals, active, expiredOffers] = await Promise.all([
      query(
        `SELECT
           COALESCE(SUM(views_count), 0)::bigint AS views,
           COALESCE(SUM(clicks_count), 0)::bigint AS clicks,
           COALESCE(SUM(offer_claims_count), 0)::bigint AS claims,
           COUNT(*)::int AS total
         FROM promotions`,
      ),
      query(`SELECT COUNT(*)::int AS n FROM promotions WHERE is_active = TRUE`),
      query(
        `SELECT COUNT(*)::int AS n FROM promotions
          WHERE type = 'ofa' AND is_active = FALSE`,
      ),
    ]);
    const row = totals.rows[0] || {};
    const views = Number(row.views) || 0;
    const clicks = Number(row.clicks) || 0;
    return res.json({
      totalPromotions: Number(row.total) || 0,
      totalViews: views,
      totalClicks: clicks,
      totalClaims: Number(row.claims) || 0,
      ctrPercent: views > 0 ? Number(((clicks / views) * 100).toFixed(1)) : 0,
      activePromotions: Number(active.rows[0]?.n) || 0,
      expiredPromotions: Number(expiredOffers.rows[0]?.n) || 0,
    });
  } catch (err) {
    return next(err);
  }
});

router.get('/', async (req, res, next) => {
  try {
    await autoCloseStaleOffers();
    const result = await query(
      `SELECT * FROM promotions ORDER BY is_active DESC, priority ASC, updated_at DESC`,
    );
    return res.json(result.rows.map(mapRow));
  } catch (err) {
    return next(err);
  }
});

router.post('/', async (req, res, next) => {
  try {
    const data = promotionBodySchema.parse(req.body);
    const built = buildInsertValues(data);
    const result = await query(
      `INSERT INTO promotions (
         title, description, image_url, button_text, button_url,
         type, priority, is_active, show_mode,
         target_audience, target_max_version, target_min_version,
         background_style, force_update, min_required_version,
         offer_kind, offer_original_amount_tsh, offer_amount_tsh,
         offer_period_days, offer_duration_value, offer_duration_unit,
         offer_countdown_minutes, offer_ends_at, offer_max_claims, offer_claims_count
       ) VALUES (
         $1,$2,$3,$4,$5,$6,$7,$8,$9,$10,$11,$12,$13,FALSE,NULL,
         $14,$15,$16,$17,$18,$19,$20,$21,$22,0
       )
       RETURNING *`,
      [
        data.title,
        data.description || '',
        built.type === 'picha' ? data.imageUrl || null : null,
        built.buttonText,
        data.buttonUrl || null,
        built.type,
        data.priority,
        data.isActive,
        data.showMode,
        built.targetAudience,
        data.targetAudience === 'version' ? data.targetMaxVersion || null : null,
        data.targetMinVersion || null,
        data.backgroundStyle,
        built.offerKind,
        built.offerOriginalAmountTsh,
        built.offerAmountTsh,
        built.offerPeriodDays,
        built.offerDurationValue,
        built.offerDurationUnit,
        built.offerCountdownMinutes,
        built.offerEndsAt,
        built.offerMaxClaims,
      ],
    );
    return res.status(201).json(mapRow(result.rows[0]));
  } catch (err) {
    if (err.name === 'ZodError') {
      return res.status(400).json({ error: 'Validation failed', details: err.message });
    }
    return next(err);
  }
});

router.put('/:id', async (req, res, next) => {
  try {
    const id = Number(req.params.id);
    if (!Number.isFinite(id)) return res.status(400).json({ error: 'Invalid id' });
    const data = promotionBodySchema.parse(req.body);
    const built = buildInsertValues(data);
    const result = await query(
      `UPDATE promotions SET
         title = $1, description = $2, image_url = $3, button_text = $4, button_url = $5,
         type = $6, priority = $7, is_active = $8, show_mode = $9,
         target_audience = $10, target_max_version = $11, target_min_version = $12,
         background_style = $13, force_update = FALSE, min_required_version = NULL,
         offer_kind = $14, offer_original_amount_tsh = $15, offer_amount_tsh = $16,
         offer_period_days = $17, offer_duration_value = $18, offer_duration_unit = $19,
         offer_countdown_minutes = $20, offer_ends_at = $21, offer_max_claims = $22,
         updated_at = now()
       WHERE id = $23 RETURNING *`,
      [
        data.title,
        data.description || '',
        built.type === 'picha' ? data.imageUrl || null : null,
        built.buttonText,
        data.buttonUrl || null,
        built.type,
        data.priority,
        data.isActive,
        data.showMode,
        built.targetAudience,
        data.targetAudience === 'version' ? data.targetMaxVersion || null : null,
        data.targetMinVersion || null,
        data.backgroundStyle,
        built.offerKind,
        built.offerOriginalAmountTsh,
        built.offerAmountTsh,
        built.offerPeriodDays,
        built.offerDurationValue,
        built.offerDurationUnit,
        built.offerCountdownMinutes,
        built.offerEndsAt,
        built.offerMaxClaims,
        id,
      ],
    );
    if (!result.rows.length) return res.status(404).json({ error: 'Not found' });
    return res.json(mapRow(result.rows[0]));
  } catch (err) {
    if (err.name === 'ZodError') {
      return res.status(400).json({ error: 'Validation failed', details: err.message });
    }
    return next(err);
  }
});

router.patch('/:id/toggle', async (req, res, next) => {
  try {
    const id = Number(req.params.id);
    const body = z.object({ isActive: z.boolean() }).parse(req.body);
    const result = await query(
      `UPDATE promotions SET is_active = $1, updated_at = now() WHERE id = $2 RETURNING *`,
      [body.isActive, id],
    );
    if (!result.rows.length) return res.status(404).json({ error: 'Not found' });
    return res.json(mapRow(result.rows[0]));
  } catch (err) {
    return next(err);
  }
});

router.delete('/:id', async (req, res, next) => {
  try {
    const id = Number(req.params.id);
    const result = await query('DELETE FROM promotions WHERE id = $1 RETURNING id', [id]);
    if (!result.rows.length) return res.status(404).json({ error: 'Not found' });
    return res.json({ ok: true, id });
  } catch (err) {
    return next(err);
  }
});

module.exports = router;
