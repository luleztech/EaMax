const express = require('express');
const { z } = require('zod');
const { query, pool } = require('../db');
const { compareSemver } = require('../middleware/appVersion');
const { isPremiumActive } = require('../services/premiumStatus');
const {
  grantUserEntitlementsInTransaction,
  buildUserSummaryResponse,
} = require('../services/userEntitlements');
const {
  normalizeOfferKind,
  resolveOfferDuration,
  durationToPostgresInterval,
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

const promotionRowToJson = (row) => {
  const type = normalizeType(row.type);
  const kind = normalizeOfferKind(row.offer_kind);
  const dur = resolveOfferDuration(row);
  const quota = computeOfferQuota(row);
  const endsIso = row.offer_ends_at ? new Date(row.offer_ends_at).toISOString() : null;

  return {
    id: row.id,
    title: row.title,
    description: row.description || '',
    imageUrl: row.image_url || null,
    image_url: row.image_url || null,
    buttonText: row.button_text || '',
    button_text: row.button_text || '',
    buttonUrl: row.button_url || null,
    button_url: row.button_url || null,
    type,
    priority: Number(row.priority) || 3,
    active: row.is_active === true,
    is_active: row.is_active === true,
    showMode: row.show_mode || 'daily',
    show_mode: row.show_mode || 'daily',
    target: row.target_audience || 'all',
    target_audience: row.target_audience || 'all',
    targetMaxVersion: row.target_max_version || null,
    target_max_version: row.target_max_version || null,
    targetMinVersion: row.target_min_version || null,
    target_min_version: row.target_min_version || null,
    backgroundStyle: row.background_style || 'dark_glass',
    background_style: row.background_style || 'dark_glass',
    offerKind: kind,
    offer_kind: kind,
    offerOriginalAmountTsh:
      row.offer_original_amount_tsh != null ? Number(row.offer_original_amount_tsh) : null,
    offer_original_amount_tsh:
      row.offer_original_amount_tsh != null ? Number(row.offer_original_amount_tsh) : null,
    offerAmountTsh: row.offer_amount_tsh != null ? Number(row.offer_amount_tsh) : null,
    offer_amount_tsh: row.offer_amount_tsh != null ? Number(row.offer_amount_tsh) : null,
    offerPeriodDays: row.offer_period_days != null ? Number(row.offer_period_days) : dur.value,
    offer_period_days: row.offer_period_days != null ? Number(row.offer_period_days) : dur.value,
    offerDurationValue: dur.value,
    offer_duration_value: dur.value,
    offerDurationUnit: dur.unit,
    offer_duration_unit: dur.unit,
    offerCountdownMinutes:
      row.offer_countdown_minutes != null ? Number(row.offer_countdown_minutes) : null,
    offer_countdown_minutes:
      row.offer_countdown_minutes != null ? Number(row.offer_countdown_minutes) : null,
    offerEndsAt: endsIso,
    offer_ends_at: endsIso,
    offerMaxClaims: quota.maxClaims,
    offer_max_claims: quota.maxClaims,
    offerClaimsCount: quota.claimsCount,
    offer_claims_count: quota.claimsCount,
    offerRemainingClaims: quota.remainingClaims,
    offer_remaining_claims: quota.remainingClaims,
    viewsCount: Number(row.views_count) || 0,
    clicksCount: Number(row.clicks_count) || 0,
    closeCount: Number(row.close_count) || 0,
    lastViewedAt: row.last_viewed_at,
    createdAt: row.created_at,
    updatedAt: row.updated_at,
  };
};

async function resolveUserContext(externalId) {
  if (!externalId) {
    return { userId: null, isPremium: false, blocked: false };
  }
  const result = await query(
    `SELECT id, is_premium, blocked, premium_expires_at
       FROM users WHERE external_id = $1 LIMIT 1`,
    [externalId],
  );
  if (!result.rows.length) {
    return { userId: null, isPremium: false, blocked: false };
  }
  const row = result.rows[0];
  return {
    userId: row.id,
    isPremium: isPremiumActive(row),
    blocked: row.blocked === true,
  };
}

function matchesTargeting(row, ctx, appVersion, platform) {
  const type = normalizeType(row.type);
  const target = String(row.target_audience || 'all').toLowerCase();
  if (ctx.blocked) return false;
  // Offers (`type = 'ofa'`) are ALWAYS strictly for free & expired users only.
  if (type === 'ofa') {
    if (ctx.isPremium) return false;
  } else {
    if (target === 'premium' && !ctx.isPremium) return false;
    if (target === 'free' && ctx.isPremium) return false;
  }
  if (target === 'android' && String(platform || '').toLowerCase() !== 'android') {
    return false;
  }
  const ver = String(appVersion || '').trim();
  if (row.target_max_version && ver) {
    if (compareSemver(ver, row.target_max_version) > 0) return false;
  }
  if (row.target_min_version && ver) {
    if (compareSemver(ver, row.target_min_version) < 0) return false;
  }
  return true;
}

function isPromotionActive(row) {
  return row.is_active === true;
}

function offerCountdownMinutes(row) {
  return Number(row.offer_countdown_minutes) || 0;
}

async function getUserOfaFirstViewAt(promotionId, externalId) {
  if (!externalId) return null;
  const result = await query(
    `SELECT MIN(created_at) AS first_view
       FROM promotion_events
      WHERE promotion_id = $1
        AND external_id = $2
        AND event_type = 'view'`,
    [promotionId, externalId],
  );
  const firstView = result.rows[0]?.first_view;
  if (!firstView) return null;
  const ts = new Date(firstView);
  return Number.isNaN(ts.getTime()) ? null : ts;
}

function computeUserOfferEndsAt(firstViewAt, countdownMinutes) {
  const mins = Number(countdownMinutes) || 0;
  if (!firstViewAt || mins <= 0) return null;
  return new Date(firstViewAt.getTime() + mins * 60 * 1000);
}

async function hasUserClaimedPromotion(promotionId, externalId, userId) {
  if (!externalId && !userId) return false;
  try {
    const res = await query(
      `SELECT 1 FROM promotion_claims
        WHERE promotion_id = $1
          AND (
            ($2::text IS NOT NULL AND external_id = $2::text)
            OR ($3::int IS NOT NULL AND user_id = $3::int)
          )
        LIMIT 1`,
      [promotionId, externalId || null, userId || null],
    );
    return res.rows.length > 0;
  } catch (_) {
    return false;
  }
}

async function autoCloseOfferById(id) {
  await query(
    `UPDATE promotions SET is_active = FALSE, updated_at = now() WHERE id = $1 AND is_active = TRUE`,
    [id],
  ).catch(() => {});
}

async function resolveOfaEligibilityAndEndsAt(row, externalId, userId, now = new Date()) {
  // 1) Campaign global end time check -> auto-close when expired
  if (isCampaignExpired(row, now)) {
    await autoCloseOfferById(row.id);
    return { eligible: false, endsAtIso: null };
  }

  // 2) Quota check -> auto-close when remaining reaches 0
  const quota = computeOfferQuota(row);
  if (quota.exhausted) {
    await autoCloseOfferById(row.id);
    return { eligible: false, endsAtIso: null };
  }

  // 3) User already claimed this offer
  if (await hasUserClaimedPromotion(row.id, externalId, userId)) {
    return { eligible: false, endsAtIso: null };
  }

  // 4) Global campaign end timestamp takes precedence
  if (row.offer_ends_at) {
    const globalEnd = new Date(row.offer_ends_at);
    if (!Number.isNaN(globalEnd.getTime())) {
      return { eligible: globalEnd > now, endsAtIso: globalEnd.toISOString() };
    }
  }

  // 5) Legacy per-user countdown fallback when offer_ends_at is not set
  const mins = offerCountdownMinutes(row);
  if (mins > 0 && externalId) {
    const firstViewAt = await getUserOfaFirstViewAt(row.id, externalId);
    if (firstViewAt) {
      const endsAt = computeUserOfferEndsAt(firstViewAt, mins);
      if (endsAt && endsAt <= now) {
        return { eligible: false, endsAtIso: endsAt.toISOString() };
      }
      return { eligible: true, endsAtIso: endsAt ? endsAt.toISOString() : null };
    }
  }

  return { eligible: true, endsAtIso: null };
}

async function recordPromotionEvent(promotionId, eventType, userId, externalId) {
  await query(
    `INSERT INTO promotion_events (promotion_id, user_id, external_id, event_type)
     VALUES ($1, $2, $3, $4)`,
    [promotionId, userId || null, externalId || null, eventType],
  ).catch(() => {});

  const column =
    eventType === 'click'
      ? 'clicks_count'
      : eventType === 'close'
        ? 'close_count'
        : 'views_count';

  await query(
    `UPDATE promotions
        SET ${column} = COALESCE(${column}, 0) + 1,
            last_viewed_at = CASE WHEN $2 = 'view' THEN now() ELSE last_viewed_at END,
            updated_at = now()
      WHERE id = $1`,
    [promotionId, eventType],
  ).catch(() => {});
}

router.get('/active', async (req, res, next) => {
  try {
    const schema = z.object({
      externalId: z.string().optional(),
      appVersion: z.string().optional(),
      platform: z.string().optional(),
    });
    const parsed = schema.safeParse(req.query);
    const externalId = parsed.success ? parsed.data.externalId?.trim() : '';
    const appVersion =
      parsed.success && parsed.data.appVersion
        ? parsed.data.appVersion.trim()
        : req.headers['x-app-version'] || '';
    const platform =
      parsed.success && parsed.data.platform
        ? parsed.data.platform.trim().toLowerCase()
        : 'android';

    const ctx = await resolveUserContext(externalId);
    const result = await query(
      `SELECT * FROM promotions
        WHERE is_active = TRUE
        ORDER BY priority ASC, id DESC`,
    );

    const now = new Date();
    const rows = (result.rows || [])
      .filter((row) => isPromotionActive(row))
      .filter((row) => matchesTargeting(row, ctx, appVersion, platform));

    const eligible = [];
    for (const row of rows) {
      const type = normalizeType(row.type);
      let resolvedEndsIso = row.offer_ends_at ? new Date(row.offer_ends_at).toISOString() : null;
      if (type === 'ofa') {
        const check = await resolveOfaEligibilityAndEndsAt(row, externalId, ctx.userId, now);
        if (!check.eligible) continue;
        resolvedEndsIso = check.endsAtIso;
      }
      const json = promotionRowToJson(row);
      if (type === 'ofa') {
        json.offerEndsAt = resolvedEndsIso;
        json.offer_ends_at = resolvedEndsIso;
      }
      eligible.push(json);
    }

    return res.json({ promotions: eligible });
  } catch (err) {
    return next(err);
  }
});

/**
 * POST /api/promotions/:id/claim
 * Atomically claims a FREE channel access offer for free or expired users.
 * Enforces expiry, max claim limit, one claim per user, and auto-closes at 0 remaining.
 */
router.post('/:id/claim', async (req, res, next) => {
  try {
    const id = Number(req.params.id);
    if (!Number.isFinite(id) || id <= 0) {
      return res.status(400).json({ error: 'Kitambulisho cha ofa si sahihi' });
    }
    const bodySchema = z.object({
      externalId: z.string().min(1),
      deviceId: z.string().optional().nullable(),
    });
    const parsed = bodySchema.safeParse(req.body || {});
    if (!parsed.success) {
      return res.status(400).json({ error: 'externalId inahitajika' });
    }
    const cleanExternalId = parsed.data.externalId.trim();
    const cleanDeviceId = parsed.data.deviceId ? String(parsed.data.deviceId).trim().toLowerCase() : null;

    const client = await pool.connect();
    let updatedUserRow = null;
    let expiresAtIso = null;
    let remainingClaims = null;
    let offerClosed = false;
    let durationMeta = null;

    try {
      await client.query('BEGIN');

      // Lock promotion row so concurrent claims never exceed offer_max_claims
      const promoRes = await client.query(
        `SELECT * FROM promotions WHERE id = $1 FOR UPDATE`,
        [id],
      );
      if (!promoRes.rows.length) {
        await client.query('ROLLBACK');
        return res.status(404).json({ error: 'Ofa haipatikani', closed: true });
      }
      const promo = promoRes.rows[0];
      if (normalizeType(promo.type) !== 'ofa') {
        await client.query('ROLLBACK');
        return res.status(400).json({ error: 'Hii si ofa ya kudaka' });
      }
      if (normalizeOfferKind(promo.offer_kind) !== 'free') {
        await client.query('ROLLBACK');
        return res.status(400).json({ error: 'Ofa hii inahitaji malipo ya punguzo' });
      }
      if (promo.is_active !== true) {
        await client.query('ROLLBACK');
        return res.status(410).json({ error: 'Ofa hii imefungwa', closed: true });
      }

      const now = new Date();
      if (isCampaignExpired(promo, now)) {
        await client.query(
          `UPDATE promotions SET is_active = FALSE, updated_at = now() WHERE id = $1`,
          [id],
        );
        await client.query('COMMIT');
        return res.status(410).json({ error: 'Muda wa ofa hii umekwisha', closed: true });
      }

      const quota = computeOfferQuota(promo);
      if (quota.exhausted) {
        await client.query(
          `UPDATE promotions SET is_active = FALSE, updated_at = now() WHERE id = $1`,
          [id],
        );
        await client.query('COMMIT');
        return res.status(410).json({ error: 'Nafasi zote za ofa hii zimejaa', closed: true });
      }

      // Ensure user exists and is free or expired (never active premium / blocked)
      let userRes = await client.query(
        `SELECT * FROM users WHERE external_id = $1 LIMIT 1 FOR UPDATE`,
        [cleanExternalId],
      );
      if (!userRes.rows.length) {
        userRes = await client.query(
          `INSERT INTO users (external_id)
           VALUES ($1)
           ON CONFLICT (external_id) DO UPDATE SET external_id = EXCLUDED.external_id
           RETURNING *`,
          [cleanExternalId],
        );
      }
      const user = userRes.rows[0];
      if (user.blocked === true) {
        await client.query('ROLLBACK');
        return res.status(403).json({ error: 'Akaunti imefungiwa' });
      }
      if (isPremiumActive(user)) {
        await client.query('ROLLBACK');
        return res.status(409).json({
          error: 'Ofa hii ni kwa watumiaji wa bure na walioisha muda pekee',
          alreadyPremium: true,
        });
      }

      // One claim per user/device per offer
      const priorRes = await client.query(
        `SELECT id FROM promotion_claims
          WHERE promotion_id = $1
            AND (
              external_id = $2
              OR user_id = $3
              OR ($4::text IS NOT NULL AND device_id = $4::text)
            )
          LIMIT 1`,
        [id, cleanExternalId, user.id, cleanDeviceId],
      );
      if (priorRes.rows.length > 0) {
        await client.query('ROLLBACK');
        return res.status(409).json({
          error: 'Tayari umedaka ofa hii',
          alreadyClaimed: true,
        });
      }

      durationMeta = resolveOfferDuration(promo);
      const planInterval = durationToPostgresInterval(durationMeta.value, durationMeta.unit);

      const granted = await grantUserEntitlementsInTransaction(client, user.id, { planInterval });
      expiresAtIso = granted.premium_expires_at
        ? new Date(granted.premium_expires_at).toISOString()
        : null;

      await client.query(
        `INSERT INTO promotion_claims
           (promotion_id, user_id, external_id, device_id, claim_kind, granted_interval, expires_at)
         VALUES ($1, $2, $3, $4, 'free', $5, $6)`,
        [id, user.id, cleanExternalId, cleanDeviceId, planInterval, expiresAtIso],
      );

      const newCount = quota.claimsCount + 1;
      offerClosed = quota.maxClaims != null && newCount >= quota.maxClaims;
      remainingClaims = quota.maxClaims != null ? Math.max(0, quota.maxClaims - newCount) : null;

      await client.query(
        `UPDATE promotions
            SET offer_claims_count = $1,
                clicks_count = COALESCE(clicks_count, 0) + 1,
                is_active = CASE WHEN $2 THEN FALSE ELSE is_active END,
                updated_at = now()
          WHERE id = $3`,
        [newCount, offerClosed, id],
      );

      const fullUser = await client.query(`SELECT * FROM users WHERE id = $1 LIMIT 1`, [user.id]);
      updatedUserRow = fullUser.rows[0] || { ...user, ...granted };

      await client.query('COMMIT');
    } catch (err) {
      await client.query('ROLLBACK').catch(() => {});
      throw err;
    } finally {
      client.release();
    }

    const userSummary = buildUserSummaryResponse(updatedUserRow);
    try {
      global.realtimeServer?.notifyPremiumUpdate?.(cleanExternalId, userSummary);
    } catch (_) {}

    return res.json({
      ok: true,
      claimed: true,
      expiresAt: expiresAtIso,
      durationValue: durationMeta?.value,
      durationUnit: durationMeta?.unit,
      remainingClaims,
      offerClosed,
      user: userSummary,
    });
  } catch (err) {
    return next(err);
  }
});

const eventSchema = z.object({
  externalId: z.string().optional(),
});

router.post('/:id/view', async (req, res, next) => {
  try {
    const id = Number(req.params.id);
    if (!Number.isFinite(id)) return res.status(400).json({ error: 'Invalid id' });
    const body = eventSchema.parse(req.body || {});
    const ctx = await resolveUserContext(body.externalId?.trim());
    await recordPromotionEvent(id, 'view', ctx.userId, body.externalId?.trim());
    return res.json({ ok: true });
  } catch (err) {
    return next(err);
  }
});

router.post('/:id/click', async (req, res, next) => {
  try {
    const id = Number(req.params.id);
    if (!Number.isFinite(id)) return res.status(400).json({ error: 'Invalid id' });
    const body = eventSchema.parse(req.body || {});
    const ctx = await resolveUserContext(body.externalId?.trim());
    await recordPromotionEvent(id, 'click', ctx.userId, body.externalId?.trim());
    return res.json({ ok: true });
  } catch (err) {
    return next(err);
  }
});

router.post('/:id/close', async (req, res, next) => {
  try {
    const id = Number(req.params.id);
    if (!Number.isFinite(id)) return res.status(400).json({ error: 'Invalid id' });
    const body = eventSchema.parse(req.body || {});
    const ctx = await resolveUserContext(body.externalId?.trim());
    await recordPromotionEvent(id, 'close', ctx.userId, body.externalId?.trim());
    return res.json({ ok: true });
  } catch (err) {
    return next(err);
  }
});

module.exports = router;
