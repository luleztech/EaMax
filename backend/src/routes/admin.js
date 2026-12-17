const express = require('express');
const { z } = require('zod');
const { query, pool } = require('../db');
const { sendPushNotification } = require('../services/firebase');
const { buildPremiumPayload } = require('../services/premiumStatus');
const {
  grantUserEntitlementsInTransaction,
  adminDurationToPlanInterval,
  repairUserEntitlementsIfNeeded,
  fetchUserPremiumSnapshotByUserId,
} = require('../services/userEntitlements');

const promotionsAdminRouter = require('./promotionsAdmin');
const {
  listAllPlansAdmin,
  upsertPlanAdmin,
  createPlanAdmin,
  deletePlanAdmin,
} = require('../services/subscriptionPlansService');
const {
  getGlobalPlayerConfig,
  updateGlobalPlayerConfig,
} = require('../services/playerConfigService');
const { sanitizeChannelPlaybackEngine } = require('../constants/playerEngines');
const { sanitizeChannelAudioLanguage } = require('../constants/streamLanguages');
const {
  getChannelPlayback,
  upsertChannelStream,
  syncPrimaryChannelStreamFromChannel,
} = require('../services/channelPlaybackService');
const { notifyConfigUpdated } = require('../services/realtimeServer');
const {
  getEmergencyControlsAdmin,
  updateEmergencyControls,
} = require('../services/emergencyControlsService');
const {
  getSectionLabels,
  updateSectionLabels,
  getFeatureFlagsExtra,
  updateFeatureFlagsExtra,
  getAdRewardPoints,
  updateAdRewardPoints,
} = require('../services/platformSettingsService');
const {
  getPlaybackAnalyticsSummary,
  getTopFailureChannels,
} = require('../services/playbackAnalyticsService');
const { sanitizeStreamType, sanitizeQuality } = require('../services/playbackPolicyService');

const router = express.Router();

const pushConfigRefresh = () => {
  try {
    notifyConfigUpdated();
  } catch (_) {
    // Realtime optional during cold start
  }
};

const ensureAppSettingsTable = async () => {
  await query(`
    CREATE TABLE IF NOT EXISTS app_settings (
      id SERIAL PRIMARY KEY,
      key TEXT UNIQUE NOT NULL,
      value TEXT NOT NULL,
      updated_at TIMESTAMPTZ NOT NULL DEFAULT now()
    )
  `);
};

// Simple API-key auth for admin routes
router.use((req, res, next) => {
  const adminKey = process.env.ADMIN_API_KEY || 'super-secret-admin-key';
  const provided = req.headers['x-admin-key'];
  if (!provided || provided !== adminKey) {
    return res.status(401).json({ error: 'Unauthorized' });
  }
  return next();
});

router.use('/promotions', promotionsAdminRouter);

// Dashboard stats for EaAdmin
router.get('/dashboard', async (req, res, next) => {
  try {
    const tableCheck = await query(`
      SELECT EXISTS (SELECT 1 FROM information_schema.tables WHERE table_schema = 'public' AND table_name = 'users') AS users_exists,
             EXISTS (SELECT 1 FROM information_schema.tables WHERE table_schema = 'public' AND table_name = 'ad_events') AS ad_events_exists,
             EXISTS (SELECT 1 FROM information_schema.tables WHERE table_schema = 'public' AND table_name = 'subscription_payments') AS payments_exists
    `);
    const { users_exists, ad_events_exists, payments_exists } = tableCheck.rows[0];

    if (!users_exists || !ad_events_exists) {
      return res.json({
        totalUsers: 0,
        premiumUsers: 0,
        newUsersThisMonth: 0,
        uninstallUsersThisMonth: 0,
        adsWatchedToday: 0,
        adsWatchedThisMonth: 0,
        totalPointsCollected: 0,
        revenueTsh: 0,
        message: 'Database tables not initialized. Run schema.sql.',
      });
    }

    const [
      totalUsers,
      premiumUsers,
      newUsersThisMonth,
      uninstallUsersThisMonth,
      adsToday,
      adsThisMonth,
      totalPoints,
      revenueResult,
    ] = await Promise.all([
      query('SELECT COUNT(*)::int AS count FROM users'),
      query(
        "SELECT COUNT(*)::int AS count FROM users WHERE is_premium = TRUE AND (premium_expires_at IS NULL OR premium_expires_at > now())",
      ),
      query(
        "SELECT COUNT(*)::int AS count FROM users WHERE date_trunc('month', created_at) = date_trunc('month', now())",
      ),
      query(
        "SELECT COUNT(*)::int AS count FROM users WHERE uninstalled_at IS NOT NULL AND date_trunc('month', uninstalled_at) = date_trunc('month', now())",
      ),
      query(
        "SELECT COUNT(*)::int AS count FROM ad_events WHERE date_trunc('day', watched_at) = date_trunc('day', now())",
      ),
      query(
        "SELECT COUNT(*)::int AS count FROM ad_events WHERE date_trunc('month', watched_at) = date_trunc('month', now())",
      ),
      query('SELECT COALESCE(SUM(points), 0)::int AS total_points FROM users'),
      payments_exists
        ? query(
          "SELECT COALESCE(SUM(amount_cents), 0)::bigint AS total FROM subscription_payments WHERE status = 'completed' AND (timezone('Africa/Dar_es_Salaam', COALESCE(completed_at, created_at)))::date = timezone('Africa/Dar_es_Salaam', now())::date",
        )
        : Promise.resolve({ rows: [{ total: 0 }] }),
    ]);

    const revenueTsh = Number(revenueResult.rows[0]?.total ?? 0);

    return res.json({
      totalUsers: totalUsers.rows[0].count,
      premiumUsers: premiumUsers.rows[0].count,
      newUsersThisMonth: newUsersThisMonth.rows[0].count,
      uninstallUsersThisMonth: uninstallUsersThisMonth.rows[0].count,
      adsWatchedToday: adsToday.rows[0].count,
      adsWatchedThisMonth: adsThisMonth.rows[0].count,
      totalPointsCollected: totalPoints.rows[0].total_points,
      revenueTsh,
    });
  } catch (err) {
    console.error('Dashboard stats error:', err);
    return res.json({
      totalUsers: 0,
      premiumUsers: 0,
      newUsersThisMonth: 0,
      uninstallUsersThisMonth: 0,
      adsWatchedToday: 0,
      adsWatchedThisMonth: 0,
      totalPointsCollected: 0,
      revenueTsh: 0,
      error: err.message,
    });
  }
});

// Admin: list users (basic)
router.get('/users', async (req, res, next) => {
  try {
    const result = await query(
      `SELECT id, external_id, is_premium, premium_expires_at, points, blocked, created_at
         FROM users
        ORDER BY created_at DESC
        LIMIT 200`,
    );
    return res.json(result.rows);
  } catch (err) {
    return next(err);
  }
});

// Admin: notification history for the dashboard
router.get('/notifications', async (req, res, next) => {
  try {
    // Keep delivered/clicks aligned with per-user tracking tables.
    await query(
      `UPDATE notifications n
          SET delivered_count = COALESCE((
                SELECT COUNT(*)::int FROM notification_deliveries nd
                 WHERE nd.notification_id = n.id AND nd.delivered_at IS NOT NULL
              ), 0),
              clicks = COALESCE((
                SELECT COUNT(*)::int FROM notification_clicks nc
                 WHERE nc.notification_id = n.id
              ), 0)
        WHERE n.sent_at IS NOT NULL`,
    ).catch(() => {});

    const limit = Math.min(Math.max(parseInt(req.query.limit, 10) || 20, 1), 100);
    const result = await query(
      `SELECT id, title, message, category, type, sent_at, scheduled_for,
              COALESCE(clicks, 0) AS clicks,
              COALESCE(sent_count, 0) AS sent_count,
              COALESCE(delivered_count, 0) AS delivered_count,
              COALESCE(push_status, 'completed') AS push_status,
              push_error
         FROM notifications
        WHERE sent_at IS NOT NULL OR scheduled_for IS NOT NULL
        ORDER BY (CASE WHEN sent_at IS NOT NULL THEN 1 ELSE 0 END) ASC,
                 (CASE WHEN sent_at IS NULL THEN scheduled_for END) ASC NULLS LAST,
                 (CASE WHEN sent_at IS NOT NULL THEN sent_at END) DESC NULLS LAST
        LIMIT $1`,
      [limit],
    );
    return res.json(result.rows);
  } catch (err) {
    return next(err);
  }
});

// Admin: block / unblock user
router.patch('/users/:id/block', async (req, res, next) => {
  try {
    const paramsSchema = z.object({
      id: z.string().regex(/^\d+$/),
    });
    const bodySchema = z.object({
      blocked: z.boolean(),
    });

    const { id } = paramsSchema.parse(req.params);
    const { blocked } = bodySchema.parse(req.body);
    const uid = Number(id);

    if (blocked) {
      const updated = await query(
        `UPDATE users
            SET blocked = TRUE,
                is_premium = FALSE,
                premium_expires_at = NULL
          WHERE id = $1
          RETURNING id, external_id, blocked, is_premium, premium_expires_at`,
        [uid],
      );

      if (updated.rows.length === 0) {
        return res.status(404).json({ error: 'User not found' });
      }

      await query('DELETE FROM user_unlocked_channels WHERE user_id = $1', [uid]).catch(() => {});

      return res.json(updated.rows[0]);
    }

    const updated = await query(
      `UPDATE users
          SET blocked = FALSE
        WHERE id = $1
        RETURNING id, external_id, blocked`,
      [uid],
    );

    if (updated.rows.length === 0) {
      return res.status(404).json({ error: 'User not found' });
    }

    return res.json(updated.rows[0]);
  } catch (err) {
    return next(err);
  }
});

// Admin: bulk downgrade premium users to free (revoke is_premium + clear expiry).
// Filter options: joinedBefore (ISO date string) — only affect users who joined before that date.
// If no filter, ALL current premium users are downgraded.
router.post('/users/bulk-downgrade', async (req, res, next) => {
  try {
    const bodySchema = z.object({
      // Only downgrade users who joined BEFORE this date (ISO string).
      // Omit to affect all premium users.
      joinedBefore: z.string().datetime({ offset: true }).optional(),
      // Optionally pass an explicit list of user IDs (overrides joinedBefore when provided).
      userIds: z.array(z.number().int().positive()).optional(),
      // Dry-run: returns the count without actually updating.
      dryRun: z.boolean().optional(),
    });

    const body = bodySchema.parse(req.body || {});
    const { joinedBefore, userIds, dryRun } = body;

    let whereClause = `is_premium = TRUE AND (premium_expires_at IS NULL OR premium_expires_at > now())`;
    const params = [];

    if (Array.isArray(userIds) && userIds.length > 0) {
      // Explicit list takes priority
      params.push(userIds);
      whereClause += ` AND id = ANY($${params.length})`;
    } else if (joinedBefore) {
      params.push(new Date(joinedBefore).toISOString());
      whereClause += ` AND created_at < $${params.length}`;
    }

    if (dryRun) {
      const countRes = await query(
        `SELECT COUNT(*)::int AS count FROM users WHERE ${whereClause}`,
        params,
      );
      return res.json({ dryRun: true, affectedCount: countRes.rows[0]?.count ?? 0 });
    }

    const updated = await query(
      `UPDATE users
          SET is_premium = FALSE,
              premium_expires_at = NULL
        WHERE ${whereClause}
        RETURNING id, external_id`,
      params,
    );

    console.log(`[Admin] bulk-downgrade: revoked premium for ${updated.rows.length} users`);
    return res.json({
      ok: true,
      downgradedCount: updated.rows.length,
      users: updated.rows.slice(0, 50), // return first 50 as preview
    });
  } catch (err) {
    return next(err);
  }
});

// Admin: remind expired subscribers via FCM (optional single user; force skips 7-day throttle)
router.post('/subscriptions/remind-expired', async (req, res, next) => {
  try {
    const bodySchema = z.object({
      userId: z.number().int().positive().optional(),
      force: z.boolean().optional(),
    });
    const body = bodySchema.parse(req.body || {});
    const { sendExpiredSubscriptionReminders } = require('../services/expiredSubscriptionReminders');
    const result = await sendExpiredSubscriptionReminders({
      userId: body.userId,
      force: body.force === true,
    });
    // Always 200 so admin client can read ok/message without fetch throwing on 503
    return res.status(200).json(result);
  } catch (err) {
    return next(err);
  }
});

// Admin: add premium time + unlock all channels (strictly stacks on existing active expiry).
router.post('/users/:id/special-access', async (req, res, next) => {
  try {
    const paramsSchema = z.object({
      id: z.coerce.number().int().positive(),
    });
    const bodySchema = z.object({
      duration: z.coerce.number().int().positive().max(43200),
      unit: z.enum(['minutes', 'hours', 'days', 'weeks', 'months']),
    });

    const { id: userId } = paramsSchema.parse(req.params);
    const { duration, unit } = bodySchema.parse(req.body);

    let planInterval;
    try {
      planInterval = adminDurationToPlanInterval(duration, unit);
    } catch (intervalErr) {
      return res.status(400).json({ error: intervalErr.message || 'Invalid duration' });
    }

    let row;
    const client = await pool.connect();
    try {
      await client.query('BEGIN');
      row = await grantUserEntitlementsInTransaction(client, userId, { planInterval });
      await client.query('COMMIT');
    } catch (grantErr) {
      await client.query('ROLLBACK').catch(() => {});
      if (/not found/i.test(String(grantErr?.message || ''))) {
        return res.status(404).json({ error: 'User not found' });
      }
      console.error('[Admin] special-access grant failed:', grantErr?.message || grantErr);
      return res.status(500).json({
        error: 'Failed to grant premium access',
        details: grantErr?.message || String(grantErr),
      });
    } finally {
      client.release();
    }

    // Safety net: repair channel unlock rows if insert lagged (never fail the admin request).
    await repairUserEntitlementsIfNeeded(userId, planInterval).catch((repairErr) => {
      console.warn('[Admin] post-grant repair skipped:', repairErr?.message || repairErr);
    });

    const snapshot = (await fetchUserPremiumSnapshotByUserId(userId)) || row;
    const premium = buildPremiumPayload(snapshot);
    const stacked = row.stacked === true;
    const expiresBefore = row.expiresBefore ? new Date(row.expiresBefore).toISOString() : null;
    const expiresAfterRaw = snapshot.premium_expires_at || row.premium_expires_at;
    const expiresAfter = expiresAfterRaw ? new Date(expiresAfterRaw).toISOString() : null;
    const nowMs = Date.now();
    const remainingSecondsBefore = expiresBefore
      ? Math.max(0, Math.floor((new Date(expiresBefore).getTime() - nowMs) / 1000))
      : 0;
    const remainingSecondsAfter = expiresAfter
      ? Math.max(0, Math.floor((new Date(expiresAfter).getTime() - nowMs) / 1000))
      : 0;

    // Push + realtime (best-effort)
    try {
      const userResult = await query('SELECT fcm_token, external_id FROM users WHERE id = $1', [userId]);
      const fcmToken = userResult.rows[0]?.fcm_token;
      const externalId = userResult.rows[0]?.external_id || snapshot.externalId || row.external_id;

      if (fcmToken) {
        await sendPushNotification(
          fcmToken,
          stacked ? 'Muda wa Premium Umeongezwa!' : 'Access Granted!',
          stacked
            ? `Umeongezewa +${duration} ${unit} juu ya muda wako wa Premium. Furahia chaneli zote!`
            : `Admin has granted you +${duration} ${unit} premium access. Enjoy all channels!`,
          {
            type: 'admin_access_granted',
            stacked: String(stacked),
            isPremium: String(!!premium.isPremium),
            is_premium: String(!!premium.is_premium),
            premiumExpiresAt: premium.premiumExpiresAt || '',
            subscriptionEndDate: premium.subscriptionEndDate || '',
            externalId: externalId || '',
          },
        );
      }

      if (global.realtimeServer && externalId) {
        try {
          global.realtimeServer.notifyPremiumUpdate(externalId, premium);
        } catch (rtErr) {
          console.error('[Admin] Failed to send real-time update:', rtErr.message);
        }
      }
    } catch (notifErr) {
      console.error('[Admin] Failed to send notifications:', notifErr.message);
    }

    return res.json({
      id: row.id,
      external_id: row.external_id,
      is_premium: premium.is_premium,
      premium_expires_at: expiresAfter,
      ...premium,
      stacked,
      addedDuration: duration,
      addedUnit: unit,
      planInterval,
      expiresBefore,
      expiresAfter,
      remainingSecondsBefore,
      remainingSecondsAfter,
      message: stacked
        ? `Extended by +${duration} ${unit}. Premium active until ${expiresAfter}`
        : `Added ${duration} ${unit}. Premium active until ${expiresAfter}`,
    });
  } catch (err) {
    if (err.name === 'ZodError') {
      const details = err.errors?.map((e) => `${e.path?.join('.') || 'field'}: ${e.message}`).join('; ') || err.message;
      return res.status(400).json({ error: 'Validation failed', details });
    }
    return next(err);
  }
});

const CHANNEL_SECTION_KEYS = [
  'football',
  'habari',
  'tamthilia',
  'movies',
  'wanyama',
  'katuni',
  'sayansi',
];

// Ensure sort_order column exists (do not reset values on each reorder — that breaks saved order).
const ensureChannelSortOrderColumn = async () => {
  await query(
    `ALTER TABLE channels ADD COLUMN IF NOT EXISTS sort_order INTEGER NOT NULL DEFAULT 0`,
  ).catch(() => {});
};

const buildChannelSections = (rows) => {
  // sort_order 0 is a valid (first) position – only fall back to id when it is missing.
  const orderOf = (r) => {
    const v = r.sort_order;
    return v === null || v === undefined || Number.isNaN(Number(v)) ? Number(r.id) : Number(v);
  };
  const sorted = [...rows].sort((a, b) => orderOf(a) - orderOf(b) || Number(a.id) - Number(b.id));
  const free = [];
  const cats = {};
  CHANNEL_SECTION_KEYS.forEach((k) => {
    cats[k] = [];
  });
  const other = [];

  sorted.forEach((r) => {
    if (r.unlock_to_free) {
      free.push(r.id);
      return;
    }
    const k = String(r.category || 'football').toLowerCase();
    if (cats[k]) cats[k].push(r.id);
    else other.push(r.id);
  });

  return { free, cats, other };
};

const flattenChannelSections = ({ free, cats, other }) => {
  const out = [...free];
  CHANNEL_SECTION_KEYS.forEach((k) => {
    if (cats[k]?.length) out.push(...cats[k]);
  });
  if (other.length) out.push(...other);
  return out;
};

const handleChannelsReorder = async (req, res, next) => {
  try {
    const bodySchema = z.object({
      channelIds: z.array(z.coerce.number().int().positive()).min(1),
      section: z
        .enum(['bure', ...CHANNEL_SECTION_KEYS])
        .optional(),
    });
    const { channelIds, section } = bodySchema.parse(req.body);

    await ensureChannelSortOrderColumn();

    const rowsResult = await query(
      `SELECT id, category, COALESCE(unlock_to_free, false) AS unlock_to_free,
              COALESCE(sort_order, id) AS sort_order
         FROM channels`,
    );
    const rows = rowsResult.rows || [];
    const knownIds = new Set(rows.map((r) => r.id));

    let globalIds;
    if (section) {
      // Preserve global slot positions from "All" while reordering only the target section's slots
      const orderOf = (r) => {
        const v = r.sort_order;
        return v === null || v === undefined || Number.isNaN(Number(v)) ? Number(r.id) : Number(v);
      };
      const sortedRows = [...rows].sort((a, b) => orderOf(a) - orderOf(b) || Number(a.id) - Number(b.id));
      const inSection = (r) => {
        if (section === 'bure') return r.unlock_to_free === true;
        if (r.unlock_to_free === true) return false;
        return String(r.category || 'football').toLowerCase() === section;
      };
      const reorderedSectionIds = channelIds.filter((id) => knownIds.has(id));
      const slots = [];
      sortedRows.forEach((r, idx) => {
        if (inSection(r)) slots.push(idx);
      });
      // Append any section members omitted from payload at the end of the section
      const reorderedSet = new Set(reorderedSectionIds);
      sortedRows.forEach((r) => {
        if (inSection(r) && !reorderedSet.has(r.id)) {
          reorderedSectionIds.push(r.id);
        }
      });
      globalIds = sortedRows.map((r) => r.id);
      slots.forEach((slotIdx, i) => {
        if (i < reorderedSectionIds.length) {
          globalIds[slotIdx] = reorderedSectionIds[i];
        }
      });
    } else {
      globalIds = channelIds.filter((id) => knownIds.has(id));
    }

    rows.forEach((r) => {
      if (!globalIds.includes(r.id)) globalIds.push(r.id);
    });

    const client = await pool.connect();
    try {
      await client.query('BEGIN');
      for (let i = 0; i < globalIds.length; i += 1) {
        await client.query('UPDATE channels SET sort_order = $1 WHERE id = $2', [i, globalIds[i]]);
      }
      await client.query('COMMIT');
    } catch (txErr) {
      await client.query('ROLLBACK').catch(() => {});
      throw txErr;
    } finally {
      client.release();
    }

    pushConfigRefresh();
    return res.json({ ok: true, count: globalIds.length, section: section || 'all' });
  } catch (err) {
    return next(err);
  }
};

// Admin: reorder channels (drag-and-drop positions) — PATCH and POST for compatibility
router.patch('/channels/reorder', handleChannelsReorder);
router.post('/channels/reorder', handleChannelsReorder);

// Admin: list channels (with view counts for Most Watched)
router.get('/channels', async (req, res, next) => {
  try {
    let result;
    try {
      result = await query(`
        SELECT c.id, c.name, c.category, c.stream_url, c.stream_alias, c.thumbnail_url, c.thumbnail_emoji,
               c.color, c.points_required, c.is_active, c.drm_protected, c.drm_clear_key,
               COALESCE(c.drm_type, 'NONE') AS drm_type,
               c.owner_user_id, c.created_at,
               COALESCE(c.sort_order, c.id) AS sort_order,
               COALESCE(c.unlock_to_free, false) AS unlock_to_free,
               c.playback_engine,
               COALESCE(c.audio_language, 'sw') AS audio_language,
               COALESCE(v.view_count, 0)::int AS view_count
        FROM channels c
        LEFT JOIN (
          SELECT channel_id, COUNT(*) AS view_count
          FROM channel_watch_events
          GROUP BY channel_id
        ) v ON c.id = v.channel_id
        ORDER BY COALESCE(c.sort_order, c.id) ASC, c.id ASC
        LIMIT 500
      `);
    } catch (e) {
      if (e.message && e.message.includes('channel_watch_events')) {
        result = await query(`
          SELECT id, name, category, stream_url, stream_alias, thumbnail_url, thumbnail_emoji,
                 color, points_required, is_active, drm_protected, drm_clear_key,
                 COALESCE(drm_type, 'NONE') AS drm_type,
                 owner_user_id, created_at,
                 COALESCE(sort_order, id) AS sort_order,
                 COALESCE(unlock_to_free, false) AS unlock_to_free,
                 playback_engine,
                 COALESCE(audio_language, 'sw') AS audio_language,
                 0 AS view_count
          FROM channels
          ORDER BY COALESCE(sort_order, id) ASC, id ASC
          LIMIT 500
        `);
      } else {
        throw e;
      }
    }
    return res.json(
      result.rows.map((row) => {
        const clearKey = row.drm_clear_key != null ? String(row.drm_clear_key) : (row.drmClearKey != null ? String(row.drmClearKey) : '');
        const drmType = (row.drm_type || 'NONE').toUpperCase();
        const unlockToFree = !!(row.unlock_to_free === true);
        return {
          ...row,
          drm_type: drmType,
          drmType,
          drm_clear_key: row.drm_clear_key,
          drmClearKey: clearKey,
          unlock_to_free: unlockToFree,
          unlockToFree,
          playback_engine: row.playback_engine || null,
          playbackEngine: row.playback_engine || null,
          audio_language: sanitizeChannelAudioLanguage(row.audio_language),
          audioLanguage: sanitizeChannelAudioLanguage(row.audio_language),
        };
      })
    );
  } catch (err) {
    return next(err);
  }
});

router.post('/channels', async (req, res, next) => {
  try {
    const bodySchema = z.object({
      name: z.string().min(1),
      category: z.enum(['football', 'movies', 'habari', 'tamthilia', 'wanyama', 'katuni', 'sayansi']),
      streamUrl: z.string().url().optional(),
      streamAlias: z.string().min(1).max(128).optional(),
      thumbnailUrl: z.string().url().optional(),
      thumbnailEmoji: z.string().max(8).optional(),
      color: z.string().max(16).optional(),
      isActive: z.boolean().optional().default(true),
      drmType: z.enum(['NONE', 'CLEARKEY', 'WIDEVINE', 'PLAYREADY']).optional().default('NONE'),
      drmClearKey: z.string().max(2048).optional().nullable(),
      licenseUrl: z.string().url().optional().nullable(),
      ownerUserId: z.number().int().optional(),
      pointsRequired: z.coerce.number().int().min(0).optional().default(0),
      unlockToFree: z.boolean().optional().default(false),
      playbackEngine: z.string().max(32).optional().nullable(),
      audioLanguage: z.string().max(16).optional().nullable(),
      preferredQuality: z.string().max(16).optional().nullable(),
      streamType: z.string().max(32).optional().nullable(),
      bufferMinMsOverride: z.coerce.number().int().min(500).max(60000).optional().nullable(),
      bufferMaxMsOverride: z.coerce.number().int().min(2000).max(120000).optional().nullable(),
      retryMaxOverride: z.coerce.number().int().min(1).max(12).optional().nullable(),
      retryDelayMsOverride: z.coerce.number().int().min(200).max(15000).optional().nullable(),
    }).superRefine((data, ctx) => {
      const hasUrl = !!(data.streamUrl && String(data.streamUrl).trim());
      const hasAlias = !!(data.streamAlias && String(data.streamAlias).trim());
      if (!hasUrl && !hasAlias) {
        ctx.addIssue({ code: z.ZodIssueCode.custom, message: 'streamUrl or streamAlias is required' });
      }
    });

    const data = bodySchema.parse(req.body);
    const aliasTrimmed = data.streamAlias != null ? String(data.streamAlias).trim() : '';
    const urlTrimmed = data.streamUrl != null ? String(data.streamUrl).trim() : '';
    const drmType = (data.drmType || 'NONE').toUpperCase();
    const needsDrm = drmType !== 'NONE';
    const drmKeyValue = drmType === 'CLEARKEY' && req.body.drmClearKey != null && String(req.body.drmClearKey).trim() !== ''
      ? String(req.body.drmClearKey).trim()
      : null;
    const playbackEngine = sanitizeChannelPlaybackEngine(data.playbackEngine);
    const audioLanguage = sanitizeChannelAudioLanguage(data.audioLanguage);
    const preferredQuality = data.preferredQuality
      ? sanitizeQuality(data.preferredQuality, '360p')
      : null;
    const streamType = sanitizeStreamType(data.streamType);

    // If channel is alias-only, ensure alias resolves to a real URL so playback won't break.
    if (!urlTrimmed && aliasTrimmed) {
      const aliasTarget = await query(
        `SELECT c.stream_url
         FROM stream_aliases a
         JOIN channels c ON c.id = a.channel_id
         WHERE a.alias = $1 AND a.is_active = TRUE
         LIMIT 1`,
        [aliasTrimmed],
      );
      const targetUrl = aliasTarget.rows?.[0]?.stream_url;
      if (!targetUrl) {
        return res.status(400).json({
          error: 'Alias is not configured',
          details: 'This channel has no stream URL. Configure the alias in Settings so it resolves to a channel with a valid stream URL.',
        });
      }
    }

    const result = await query(
      `INSERT INTO channels
         (name, category, stream_url, stream_alias, thumbnail_url, thumbnail_emoji, color, is_active, drm_protected, drm_type, drm_clear_key, license_url, owner_user_id, points_required, unlock_to_free, playback_engine, audio_language, preferred_quality, stream_type, buffer_min_ms_override, buffer_max_ms_override, retry_max_override, retry_delay_ms_override)
       VALUES ($1,$2,$3,$4,$5,$6,$7,$8,$9,$10,$11,$12,$13,$14,$15,$16,$17,$18,$19,$20,$21,$22,$23)
       RETURNING *`,
      [
        data.name,
        data.category,
        data.streamUrl || null,
        data.streamAlias ? String(data.streamAlias).trim() : null,
        data.thumbnailUrl || null,
        data.thumbnailEmoji || null,
        data.color || null,
        data.isActive,
        needsDrm,
        drmType,
        drmKeyValue,
        data.licenseUrl ? String(data.licenseUrl).trim() : null,
        data.ownerUserId || null,
        data.pointsRequired ?? 0,
        !!data.unlockToFree,
        playbackEngine,
        audioLanguage,
        preferredQuality,
        streamType,
        data.bufferMinMsOverride ?? null,
        data.bufferMaxMsOverride ?? null,
        data.retryMaxOverride ?? null,
        data.retryDelayMsOverride ?? null,
      ],
    );

    const row = result.rows[0];
    const aliasValue = row.stream_alias != null ? String(row.stream_alias).trim() : '';
    // Only auto-sync alias->channel mapping when the channel has a real stream_url.
    if (aliasValue && row.stream_url) {
      await query(
        `INSERT INTO stream_aliases (alias, channel_id, is_active, updated_at)
         VALUES ($1, $2, TRUE, NOW())
         ON CONFLICT (alias) DO UPDATE SET channel_id = EXCLUDED.channel_id, updated_at = NOW()`,
        [aliasValue, row.id],
      ).catch(() => {});
    }
    await syncPrimaryChannelStreamFromChannel(row).catch(() => {});
    return res.status(201).json({
      ...row,
      drm_type: drmType,
      drmType,
      drmClearKey: row.drm_clear_key ?? row.drmClearKey,
      playbackEngine: row.playback_engine || null,
      audioLanguage: sanitizeChannelAudioLanguage(row.audio_language),
    });
  } catch (err) {
    return next(err);
  }
});

router.put('/channels/:id', async (req, res, next) => {
  try {
    const paramsSchema = z.object({
      id: z.string().regex(/^\d+$/),
    });
    const bodySchema = z.object({
      name: z.string().min(1).optional(),
      category: z.enum(['football', 'movies', 'habari', 'tamthilia', 'wanyama', 'katuni', 'sayansi']).optional(),
      streamUrl: z.string().url().optional(),
      streamAlias: z.string().min(1).max(128).optional().nullable(),
      thumbnailUrl: z.string().url().optional().nullable(),
      thumbnailEmoji: z.string().max(8).optional().nullable(),
      color: z.string().max(16).optional(),
      isActive: z.boolean().optional(),
      drmType: z.enum(['NONE', 'CLEARKEY', 'WIDEVINE', 'PLAYREADY']).optional(),
      drmClearKey: z.string().max(2048).optional().nullable(),
      licenseUrl: z.string().url().optional().nullable(),
      pointsRequired: z.coerce.number().int().min(0).optional(),
      unlockToFree: z.boolean().optional(),
      sortOrder: z.coerce.number().int().min(0).optional(),
      playbackEngine: z.string().max(32).optional().nullable(),
      audioLanguage: z.string().max(16).optional().nullable(),
      preferredQuality: z.string().max(16).optional().nullable(),
      streamType: z.string().max(32).optional().nullable(),
      bufferMinMsOverride: z.coerce.number().int().min(500).max(60000).optional().nullable(),
      bufferMaxMsOverride: z.coerce.number().int().min(2000).max(120000).optional().nullable(),
      retryMaxOverride: z.coerce.number().int().min(1).max(12).optional().nullable(),
      retryDelayMsOverride: z.coerce.number().int().min(200).max(15000).optional().nullable(),
    });

    const { id } = paramsSchema.parse(req.params);
    const data = bodySchema.parse(req.body);

    const channelId = Number(id);
    const fields = [];
    const values = [];
    let idx = 1;

    const drmType = data.drmType != null ? String(data.drmType).toUpperCase() : undefined;
    const needsDrm = drmType !== undefined ? drmType !== 'NONE' : undefined;
    const drmClearKeyValue = data.drmClearKey !== undefined
      ? (data.drmClearKey != null && String(data.drmClearKey).trim() !== '' ? String(data.drmClearKey).trim() : null)
      : undefined;

    const aliasTrimmed = data.streamAlias != null ? String(data.streamAlias).trim() : '';
    const urlTrimmed = data.streamUrl != null ? String(data.streamUrl).trim() : undefined;
    // If update makes channel alias-only, ensure alias resolves to a real URL so playback won't break.
    if (data.streamAlias !== undefined) {
      const current = await query('SELECT stream_url FROM channels WHERE id = $1 LIMIT 1', [channelId]);
      const currentUrl = current.rows?.[0]?.stream_url ? String(current.rows[0].stream_url).trim() : '';
      const nextUrl = urlTrimmed !== undefined ? urlTrimmed : currentUrl;
      if (!nextUrl && aliasTrimmed) {
        const aliasTarget = await query(
          `SELECT c.stream_url
           FROM stream_aliases a
           JOIN channels c ON c.id = a.channel_id
           WHERE a.alias = $1 AND a.is_active = TRUE
           LIMIT 1`,
          [aliasTrimmed],
        );
        const targetUrl = aliasTarget.rows?.[0]?.stream_url;
        if (!targetUrl) {
          return res.status(400).json({
            error: 'Alias is not configured',
            details: 'This channel has no stream URL. Configure the alias in Settings so it resolves to a channel with a valid stream URL.',
          });
        }
      }
    }

    const updates = {
      name: data.name,
      category: data.category,
      stream_url: data.streamUrl,
      ...(data.streamAlias !== undefined && { stream_alias: data.streamAlias != null ? String(data.streamAlias).trim() : null }),
      thumbnail_url: data.thumbnailUrl,
      thumbnail_emoji: data.thumbnailEmoji,
      color: data.color,
      is_active: data.isActive,
      ...(drmType !== undefined && { drm_type: drmType }),
      ...(needsDrm !== undefined && { drm_protected: needsDrm }),
      points_required: data.pointsRequired,
      ...(drmType !== undefined && {
        drm_clear_key: drmType === 'CLEARKEY' ? (drmClearKeyValue ?? null) : null,
      }),
      ...(data.unlockToFree !== undefined && { unlock_to_free: !!data.unlockToFree }),
      ...(data.sortOrder !== undefined && { sort_order: data.sortOrder }),
      ...(data.licenseUrl !== undefined && { license_url: data.licenseUrl != null ? String(data.licenseUrl).trim() : null }),
      ...(data.playbackEngine !== undefined && {
        playback_engine: sanitizeChannelPlaybackEngine(data.playbackEngine),
      }),
      ...(data.audioLanguage !== undefined && {
        audio_language: sanitizeChannelAudioLanguage(data.audioLanguage),
      }),
      ...(data.preferredQuality !== undefined && {
        preferred_quality: data.preferredQuality
          ? sanitizeQuality(data.preferredQuality, '360p')
          : null,
      }),
      ...(data.streamType !== undefined && {
        stream_type: sanitizeStreamType(data.streamType),
      }),
      ...(data.bufferMinMsOverride !== undefined && {
        buffer_min_ms_override: data.bufferMinMsOverride,
      }),
      ...(data.bufferMaxMsOverride !== undefined && {
        buffer_max_ms_override: data.bufferMaxMsOverride,
      }),
      ...(data.retryMaxOverride !== undefined && {
        retry_max_override: data.retryMaxOverride,
      }),
      ...(data.retryDelayMsOverride !== undefined && {
        retry_delay_ms_override: data.retryDelayMsOverride,
      }),
    };

    if (data.sortOrder !== undefined) {
      await ensureChannelSortOrderColumn();
    }

    Object.entries(updates).forEach(([key, value]) => {
      if (value !== undefined) {
        fields.push(`${key} = $${idx}`);
        values.push(value);
        idx += 1;
      }
    });

    if (fields.length === 0) {
      return res.status(400).json({ error: 'No fields to update' });
    }

    values.push(channelId);

    const updated = await query(
      `UPDATE channels SET ${fields.join(', ')} WHERE id = $${idx} RETURNING *`,
      values,
    );

    if (updated.rows.length === 0) {
      return res.status(404).json({ error: 'Channel not found' });
    }

    const row = updated.rows[0];
    const newAliasValue = row.stream_alias != null ? String(row.stream_alias).trim() : '';
    if (data.streamAlias !== undefined) {
      // Keep alias mapping in sync when channel alias is edited.
      await query(
        'DELETE FROM stream_aliases WHERE channel_id = $1 AND ($2 = \'\' OR alias <> $2)',
        [channelId, newAliasValue],
      ).catch(() => {});
      // Only auto-sync alias->channel mapping when the channel has a real stream_url.
      if (newAliasValue && row.stream_url) {
        await query(
          `INSERT INTO stream_aliases (alias, channel_id, is_active, updated_at)
           VALUES ($1, $2, TRUE, NOW())
           ON CONFLICT (alias) DO UPDATE SET channel_id = EXCLUDED.channel_id, updated_at = NOW()`,
          [newAliasValue, channelId],
        ).catch(() => {});
      }
    }
    await syncPrimaryChannelStreamFromChannel(row).catch(() => {});
    return res.json({
      ...row,
      drmClearKey: row.drm_clear_key != null ? row.drm_clear_key : '',
      playbackEngine: row.playback_engine || null,
      audioLanguage: sanitizeChannelAudioLanguage(row.audio_language),
    });
  } catch (err) {
    return next(err);
  }
});

// Admin: list stream aliases
router.get('/stream-aliases', async (req, res, next) => {
  try {
    const result = await query(
      `SELECT
         a.alias, a.channel_id, a.is_active, a.created_at, a.updated_at,
         COALESCE(c.name, NULL) AS channel_name
       FROM stream_aliases a
       LEFT JOIN channels c ON c.id = a.channel_id
       ORDER BY a.updated_at DESC`,
    );
    return res.json(result.rows || []);
  } catch (err) {
    return next(err);
  }
});

// Admin: upsert stream alias
router.post('/stream-aliases', async (req, res, next) => {
  try {
    const bodySchema = z.object({
      alias: z.string().min(1).max(128),
      channelId: z.coerce.number().int().positive(),
      isActive: z.boolean().optional(),
    });
    const data = bodySchema.parse(req.body);
    const alias = String(data.alias).trim();
    const channelId = Number(data.channelId);
    const isActive = data.isActive !== undefined ? !!data.isActive : true;
    const channelExists = await query('SELECT id FROM channels WHERE id = $1 LIMIT 1', [channelId]);
    if (!channelExists.rows || channelExists.rows.length === 0) {
      return res.status(400).json({ error: 'Channel not found for alias mapping' });
    }
    const result = await query(
      `INSERT INTO stream_aliases (alias, channel_id, is_active, updated_at)
       VALUES ($1, $2, $3, NOW())
       ON CONFLICT (alias) DO UPDATE SET
         channel_id = EXCLUDED.channel_id,
         is_active = EXCLUDED.is_active,
         updated_at = NOW()
       RETURNING alias, channel_id, is_active, created_at, updated_at`,
      [alias, channelId, isActive],
    );
    return res.status(201).json(result.rows[0]);
  } catch (err) {
    return next(err);
  }
});

// Admin: toggle stream alias active state
router.patch('/stream-aliases/:alias/active', async (req, res, next) => {
  try {
    const paramsSchema = z.object({ alias: z.string().min(1) });
    const bodySchema = z.object({ isActive: z.boolean() });
    const { alias } = paramsSchema.parse(req.params);
    const { isActive } = bodySchema.parse(req.body);
    const result = await query(
      `UPDATE stream_aliases
       SET is_active = $2, updated_at = NOW()
       WHERE alias = $1
       RETURNING alias, channel_id, is_active, created_at, updated_at`,
      [String(alias).trim(), !!isActive],
    );
    if (result.rowCount === 0) return res.status(404).json({ error: 'Alias not found' });
    return res.json(result.rows[0]);
  } catch (err) {
    return next(err);
  }
});

// Admin: delete stream alias
router.delete('/stream-aliases/:alias', async (req, res, next) => {
  try {
    const paramsSchema = z.object({ alias: z.string().min(1) });
    const { alias } = paramsSchema.parse(req.params);
    const result = await query('DELETE FROM stream_aliases WHERE alias = $1', [String(alias).trim()]);
    if (result.rowCount === 0) return res.status(404).json({ error: 'Alias not found' });
    return res.status(204).send();
  } catch (err) {
    return next(err);
  }
});

router.delete('/channels/:id', async (req, res, next) => {
  try {
    const idParam = req.params.id;
    const channelId = Number(idParam);
    if (!idParam || String(channelId) !== String(idParam) || channelId < 1) {
      return res.status(400).json({ error: 'Invalid channel ID' });
    }

    const client = await pool.connect();
    try {
      // Allow up to 2 minutes for channels with many watch events (e.g. BBC News)
      await client.query('SET statement_timeout = 120000');

      let result;
      try {
        await client.query('DELETE FROM stream_aliases WHERE channel_id = $1', [channelId]).catch(() => { });
        result = await client.query(
          `WITH
            _u AS (DELETE FROM user_unlocked_channels WHERE channel_id = $1),
            _w AS (DELETE FROM channel_watch_events WHERE channel_id = $1)
           DELETE FROM channels WHERE id = $1 RETURNING id`,
          [channelId]
        );
      } catch (e) {
        const msg = e.message || '';
        const missingTable = msg.includes('does not exist') || (e.code === '42P01');
        if (!missingTable) throw e;
        // Fallback when dependent tables don't exist
        await client.query('DELETE FROM user_unlocked_channels WHERE channel_id = $1', [channelId]).catch(() => { });
        await client.query('DELETE FROM channel_watch_events WHERE channel_id = $1', [channelId]).catch(() => { });
        result = await client.query('DELETE FROM channels WHERE id = $1 RETURNING id', [channelId]);
      }

      if (!result || result.rowCount === 0) {
        return res.status(404).json({ error: 'Channel not found' });
      }
      return res.status(204).send();
    } finally {
      client.release();
    }
  } catch (err) {
    return next(err);
  }
});

// Admin: list carousel slides (optionally filter by category)
router.get('/carousel', async (req, res, next) => {
  try {
    const category = req.query.category; // football | movies | undefined (all)

    let queryStr = 'SELECT * FROM carousel_slides';
    let params = [];

    if (category) {
      queryStr += ' WHERE category = $1';
      params.push(category);
    }

    queryStr += ' ORDER BY sort_order ASC, created_at DESC';

    const result = await query(queryStr, params);
    return res.json(result.rows);
  } catch (err) {
    return next(err);
  }
});

// Admin: create carousel slide
router.post('/carousel', async (req, res, next) => {
  try {
    const bodySchema = z.object({
      title: z.union([z.string(), z.null()]).optional(),
      subtitle: z.union([z.string(), z.null()]).optional(),
      badge: z.union([z.string(), z.null()]).optional(),
      imageUrl: z.string().optional(),
      gradientStart: z.string().optional(),
      gradientMid: z.string().optional(),
      gradientEnd: z.string().optional(),
      infoIcon: z.string().optional(),
      infoText: z.string().optional(),
      category: z.enum(['football', 'movies', 'habari', 'tamthilia', 'wanyama', 'katuni', 'sayansi']).default('football'),
      videoUrl: z.string().optional(),
      isActive: z.boolean().optional().default(true),
      sortOrder: z.number().int().optional().default(0),
    });

    const data = bodySchema.parse(req.body);

    const result = await query(
      `INSERT INTO carousel_slides
         (title, subtitle, badge, image_url, video_url,
          gradient_start, gradient_mid, gradient_end,
          info_icon, info_text, category, is_active, sort_order)
       VALUES ($1,$2,$3,$4,$5,$6,$7,$8,$9,$10,$11,$12,$13)
       RETURNING *`,
      [
        data.title || null,
        data.subtitle || null,
        data.badge || null,
        data.imageUrl || null,
        data.videoUrl || null,
        data.gradientStart || '#14532d',
        data.gradientMid || null,
        data.gradientEnd || '#000000',
        data.infoIcon || null,
        data.infoText || null,
        data.category,
        data.isActive,
        data.sortOrder,
      ],
    );

    return res.status(201).json(result.rows[0]);
  } catch (err) {
    return next(err);
  }
});

// Admin: update carousel slide
router.put('/carousel/:id', async (req, res, next) => {
  try {
    const paramsSchema = z.object({
      id: z.string().regex(/^\d+$/),
    });
    const bodySchema = z.object({
      title: z.union([z.string(), z.null()]).optional(),
      subtitle: z.union([z.string(), z.null()]).optional(),
      badge: z.union([z.string(), z.null()]).optional(),
      imageUrl: z.string().optional(),
      gradientStart: z.string().optional(),
      gradientMid: z.string().optional(),
      gradientEnd: z.string().optional(),
      infoIcon: z.string().optional(),
      infoText: z.string().optional(),
      category: z.enum(['football', 'movies', 'habari', 'tamthilia', 'wanyama', 'katuni', 'sayansi']).optional(),
      videoUrl: z.string().optional(),
      isActive: z.boolean().optional(),
      sortOrder: z.number().int().optional(),
    });

    const { id } = paramsSchema.parse(req.params);
    const data = bodySchema.parse(req.body);

    const fields = [];
    const values = [];
    let idx = 1;

    const mapping = {
      title: 'title',
      subtitle: 'subtitle',
      badge: 'badge',
      imageUrl: 'image_url',
      videoUrl: 'video_url',
      gradientStart: 'gradient_start',
      gradientMid: 'gradient_mid',
      gradientEnd: 'gradient_end',
      infoIcon: 'info_icon',
      infoText: 'info_text',
      category: 'category',
      isActive: 'is_active',
      sortOrder: 'sort_order',
    };

    Object.entries(mapping).forEach(([key, column]) => {
      const value = data[key];
      if (value !== undefined) {
        fields.push(`${column} = $${idx}`);
        values.push(value);
        idx += 1;
      }
    });

    if (fields.length === 0) {
      return res.status(400).json({ error: 'No fields to update' });
    }

    values.push(Number(id));

    const updated = await query(
      `UPDATE carousel_slides
          SET ${fields.join(', ')}
        WHERE id = $${idx}
        RETURNING *`,
      values,
    );

    if (updated.rows.length === 0) {
      return res.status(404).json({ error: 'Slide not found' });
    }

    return res.json(updated.rows[0]);
  } catch (err) {
    return next(err);
  }
});

// Admin: delete carousel slide
router.delete('/carousel/:id', async (req, res, next) => {
  try {
    const paramsSchema = z.object({
      id: z.string().regex(/^\d+$/),
    });
    const { id } = paramsSchema.parse(req.params);

    const result = await query('DELETE FROM carousel_slides WHERE id = $1', [
      Number(id),
    ]);

    if (result.rowCount === 0) {
      return res.status(404).json({ error: 'Slide not found' });
    }

    return res.status(204).send();
  } catch (err) {
    return next(err);
  }
});

// Admin: list upcoming matches
router.get('/matches', async (req, res, next) => {
  try {
    const result = await query(
      `SELECT * FROM upcoming_matches ORDER BY match_time ASC`,
    );
    return res.json(result.rows);
  } catch (err) {
    return next(err);
  }
});

// Admin: create upcoming match
router.post('/matches', async (req, res, next) => {
  try {
    const bodySchema = z.object({
      league: z.string().min(1),
      team1: z.string().min(1),
      team2: z.string().min(1),
      matchTime: z.string().datetime(), // ISO 8601 string
      pointsRequired: z.number().int().optional().default(15),
      isActive: z.boolean().optional().default(true),
    });

    const data = bodySchema.parse(req.body);

    const result = await query(
      `INSERT INTO upcoming_matches
         (league, team1, team2, match_time, points_required, is_active)
       VALUES ($1, $2, $3, $4, $5, $6)
       RETURNING *`,
      [
        data.league,
        data.team1,
        data.team2,
        data.matchTime,
        data.pointsRequired,
        data.isActive,
      ],
    );

    return res.status(201).json(result.rows[0]);
  } catch (err) {
    return next(err);
  }
});

// Admin: update upcoming match
router.put('/matches/:id', async (req, res, next) => {
  try {
    const paramsSchema = z.object({
      id: z.string().regex(/^\d+$/),
    });
    const bodySchema = z.object({
      league: z.string().optional(),
      team1: z.string().optional(),
      team2: z.string().optional(),
      matchTime: z.string().datetime().optional(),
      pointsRequired: z.number().int().optional(),
      isActive: z.boolean().optional(),
    });

    const { id } = paramsSchema.parse(req.params);
    const data = bodySchema.parse(req.body);

    const fields = [];
    const values = [];
    let idx = 1;

    const mapping = {
      league: 'league',
      team1: 'team1',
      team2: 'team2',
      matchTime: 'match_time',
      pointsRequired: 'points_required',
      isActive: 'is_active',
    };

    Object.entries(mapping).forEach(([key, column]) => {
      const value = data[key];
      if (value !== undefined) {
        fields.push(`${column} = $${idx}`);
        values.push(value);
        idx += 1;
      }
    });

    if (fields.length === 0) {
      return res.status(400).json({ error: 'No fields to update' });
    }

    values.push(Number(id));

    const updated = await query(
      `UPDATE upcoming_matches
          SET ${fields.join(', ')}
        WHERE id = $${idx}
        RETURNING *`,
      values,
    );

    if (updated.rows.length === 0) {
      return res.status(404).json({ error: 'Match not found' });
    }

    return res.json(updated.rows[0]);
  } catch (err) {
    return next(err);
  }
});

// Admin: delete upcoming match
router.delete('/matches/:id', async (req, res, next) => {
  try {
    const paramsSchema = z.object({
      id: z.string().regex(/^\d+$/),
    });
    const { id } = paramsSchema.parse(req.params);

    const result = await query('DELETE FROM upcoming_matches WHERE id = $1', [
      Number(id),
    ]);

    if (result.rowCount === 0) {
      return res.status(404).json({ error: 'Match not found' });
    }

    return res.status(204).send();
  } catch (err) {
    return next(err);
  }
});

const scheduleHex = z
  .string()
  .regex(/^[0-9A-Fa-f]{6}$/)
  .optional();

const normalizeScheduleHex = (value, fallback) => {
  const raw = String(value || fallback || '1D4A82').replace(/^#/, '').toUpperCase();
  return /^[0-9A-F]{6}$/.test(raw) ? raw : fallback;
};

const serializeAdminSchedule = (row) => {
  const start = normalizeScheduleHex(row.gradient_start, '1D4A82');
  const end = normalizeScheduleHex(row.gradient_end, '2C6DB5');
  const dt = row.date_time instanceof Date ? row.date_time : new Date(row.date_time);
  const channelId = row.channel_id != null ? Number(row.channel_id) : null;
  return {
    id: row.id,
    dateTime: dt.toISOString(),
    title: row.title || '',
    subtitle: row.subtitle || '',
    channel: row.channel || '',
    channelId: Number.isFinite(channelId) ? channelId : null,
    channel_id: Number.isFinite(channelId) ? channelId : null,
    imageUrl: row.image_url || '',
    image_url: row.image_url || '',
    team1: row.team1 || '',
    team2: row.team2 || '',
    icon: row.icon || 'live_tv_rounded',
    live: row.live === true,
    active: row.active !== false,
    gradient: [`#${start}`, `#${end}`],
    gradientStart: start,
    gradientEnd: end,
    createdAt: row.created_at,
    updatedAt: row.updated_at,
  };
};

// Admin: list schedule items (Ratiba)
router.get('/schedule', async (req, res, next) => {
  try {
    const result = await query(
      `SELECT * FROM schedule_items ORDER BY date_time ASC NULLS LAST, id ASC`,
    );
    return res.json(result.rows.map(serializeAdminSchedule));
  } catch (err) {
    return next(err);
  }
});

// Admin: create schedule item
router.post('/schedule', async (req, res, next) => {
  try {
    const bodySchema = z.object({
      dateTime: z.string().min(1),
      title: z.string().min(1),
      subtitle: z.string().optional().default(''),
      channel: z.string().optional().default(''),
      channelId: z.number().int().positive().nullable().optional(),
      channel_id: z.number().int().positive().nullable().optional(),
      imageUrl: z.string().optional().default(''),
      image_url: z.string().optional().default(''),
      team1: z.string().optional().default(''),
      team2: z.string().optional().default(''),
      icon: z.string().optional().default('live_tv_rounded'),
      live: z.boolean().optional().default(false),
      active: z.boolean().optional().default(true),
      gradientStart: scheduleHex,
      gradientEnd: scheduleHex,
      gradient: z.array(z.string()).optional(),
    });

    const data = bodySchema.parse(req.body);
    let start = data.gradientStart;
    let end = data.gradientEnd;
    if ((!start || !end) && Array.isArray(data.gradient) && data.gradient.length >= 2) {
      start = String(data.gradient[0] || '').replace(/^#/, '');
      end = String(data.gradient[1] || '').replace(/^#/, '');
    }
    start = normalizeScheduleHex(start, '1D4A82');
    end = normalizeScheduleHex(end, '2C6DB5');

    const isMatch = Boolean(data.team1?.trim() && data.team2?.trim());
    const title = data.title.trim() || (isMatch ? `${data.team1.trim()} vs ${data.team2.trim()}` : '');
    if (!title) {
      return res.status(400).json({ error: 'title is required' });
    }

    const icon =
      data.icon ||
      (isMatch ? 'sports_soccer_rounded' : 'live_tv_rounded');
    const channelId = data.channelId ?? data.channel_id ?? null;
    const imageUrl = String(data.imageUrl || data.image_url || '').trim();

    const result = await query(
      `INSERT INTO schedule_items
         (date_time, title, subtitle, channel, channel_id, image_url, team1, team2, icon, live, active,
          gradient_start, gradient_end)
       VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9, $10, $11, $12, $13)
       RETURNING *`,
      [
        data.dateTime,
        title,
        data.subtitle || '',
        data.channel || '',
        channelId,
        imageUrl,
        data.team1 || '',
        data.team2 || '',
        icon,
        data.live,
        data.active,
        start,
        end,
      ],
    );

    return res.status(201).json(serializeAdminSchedule(result.rows[0]));
  } catch (err) {
    return next(err);
  }
});

// Admin: update schedule item
router.put('/schedule/:id', async (req, res, next) => {
  try {
    const paramsSchema = z.object({ id: z.string().regex(/^\d+$/) });
    const bodySchema = z.object({
      dateTime: z.string().optional(),
      title: z.string().optional(),
      subtitle: z.string().optional(),
      channel: z.string().optional(),
      channelId: z.number().int().positive().nullable().optional(),
      channel_id: z.number().int().positive().nullable().optional(),
      imageUrl: z.string().optional(),
      image_url: z.string().optional(),
      team1: z.string().optional(),
      team2: z.string().optional(),
      icon: z.string().optional(),
      live: z.boolean().optional(),
      active: z.boolean().optional(),
      gradientStart: scheduleHex,
      gradientEnd: scheduleHex,
      gradient: z.array(z.string()).optional(),
    });

    const { id } = paramsSchema.parse(req.params);
    const data = bodySchema.parse(req.body || {});

    const existing = await query('SELECT * FROM schedule_items WHERE id = $1', [Number(id)]);
    if (existing.rows.length === 0) {
      return res.status(404).json({ error: 'Schedule item not found' });
    }

    const row = existing.rows[0];
    let start = data.gradientStart;
    let end = data.gradientEnd;
    if ((!start || !end) && Array.isArray(data.gradient) && data.gradient.length >= 2) {
      start = String(data.gradient[0] || '').replace(/^#/, '');
      end = String(data.gradient[1] || '').replace(/^#/, '');
    }

    const channelId =
      data.channelId !== undefined || data.channel_id !== undefined
        ? (data.channelId ?? data.channel_id)
        : row.channel_id;
    const imageUrl =
      data.imageUrl !== undefined || data.image_url !== undefined
        ? String(data.imageUrl ?? data.image_url ?? '').trim()
        : (row.image_url || '');

    const next = {
      date_time: data.dateTime ?? row.date_time,
      title: data.title !== undefined ? data.title : row.title,
      subtitle: data.subtitle !== undefined ? data.subtitle : row.subtitle,
      channel: data.channel !== undefined ? data.channel : row.channel,
      channel_id: channelId,
      image_url: imageUrl,
      team1: data.team1 !== undefined ? data.team1 : row.team1,
      team2: data.team2 !== undefined ? data.team2 : row.team2,
      icon: data.icon !== undefined ? data.icon : row.icon,
      live: data.live !== undefined ? data.live : row.live,
      active: data.active !== undefined ? data.active : row.active,
      gradient_start: normalizeScheduleHex(start, row.gradient_start || '1D4A82'),
      gradient_end: normalizeScheduleHex(end, row.gradient_end || '2C6DB5'),
    };

    const updated = await query(
      `UPDATE schedule_items
          SET date_time = $1,
              title = $2,
              subtitle = $3,
              channel = $4,
              channel_id = $5,
              image_url = $6,
              team1 = $7,
              team2 = $8,
              icon = $9,
              live = $10,
              active = $11,
              gradient_start = $12,
              gradient_end = $13,
              updated_at = now()
        WHERE id = $14
        RETURNING *`,
      [
        next.date_time,
        next.title,
        next.subtitle,
        next.channel,
        next.channel_id,
        next.image_url,
        next.team1,
        next.team2,
        next.icon,
        next.live,
        next.active,
        next.gradient_start,
        next.gradient_end,
        Number(id),
      ],
    );

    return res.json(serializeAdminSchedule(updated.rows[0]));
  } catch (err) {
    return next(err);
  }
});

// Admin: toggle live
router.patch('/schedule/:id/live', async (req, res, next) => {
  try {
    const { id } = z.object({ id: z.string().regex(/^\d+$/) }).parse(req.params);
    const updated = await query(
      `UPDATE schedule_items
          SET live = NOT live, updated_at = now()
        WHERE id = $1
        RETURNING *`,
      [Number(id)],
    );
    if (updated.rows.length === 0) {
      return res.status(404).json({ error: 'Schedule item not found' });
    }
    return res.json(serializeAdminSchedule(updated.rows[0]));
  } catch (err) {
    return next(err);
  }
});

// Admin: toggle active
router.patch('/schedule/:id/active', async (req, res, next) => {
  try {
    const { id } = z.object({ id: z.string().regex(/^\d+$/) }).parse(req.params);
    const updated = await query(
      `UPDATE schedule_items
          SET active = NOT active, updated_at = now()
        WHERE id = $1
        RETURNING *`,
      [Number(id)],
    );
    if (updated.rows.length === 0) {
      return res.status(404).json({ error: 'Schedule item not found' });
    }
    return res.json(serializeAdminSchedule(updated.rows[0]));
  } catch (err) {
    return next(err);
  }
});

// Admin: delete schedule item
router.delete('/schedule/:id', async (req, res, next) => {
  try {
    const { id } = z.object({ id: z.string().regex(/^\d+$/) }).parse(req.params);
    const result = await query('DELETE FROM schedule_items WHERE id = $1', [Number(id)]);
    if (result.rowCount === 0) {
      return res.status(404).json({ error: 'Schedule item not found' });
    }
    return res.status(204).send();
  } catch (err) {
    return next(err);
  }
});

// Admin: create notification
router.post('/notifications', async (req, res, next) => {
  try {
    const bodySchema = z.object({
      title: z.string().min(1, 'Title is required'),
      message: z.string().min(1, 'Message is required'),
      category: z
        .string()
        .min(1, 'Category is required')
        .transform((s) => s.toLowerCase().trim())
        .refine((s) => ['kabumbu', 'movies', 'habari'].includes(s), {
          message: 'Category must be kabumbu, movies, or habari',
        }),
      type: z.enum(['normal', 'scheduled']).default('normal'),
      scheduledFor: z
        .string()
        .optional()
        .nullable()
        .transform((v) => (v && String(v).trim() !== '' ? String(v).trim() : null)),
    });

    const data = bodySchema.parse(req.body);

    const sentAt = data.type === 'normal' ? new Date() : null;
    let result;
    try {
      result = await query(
        `INSERT INTO notifications
           (title, message, category, type, scheduled_for, sent_at)
         VALUES ($1, $2, $3, $4, $5, $6)
         RETURNING *`,
        [
          data.title,
          data.message,
          data.category,
          data.type,
          data.scheduledFor,
          sentAt,
        ],
      );
    } catch (dbErr) {
      console.error('Notifications INSERT failed:', dbErr);
      return res.status(500).json({
        error: 'Failed to save notification',
        details: process.env.NODE_ENV === 'development' ? dbErr.message : undefined,
      });
    }

    const notification = result.rows[0];
    if (!notification) {
      console.error('Notifications INSERT returned no row');
      return res.status(500).json({ error: 'Failed to save notification' });
    }

    // Queue FCM in background — admin UI returns in ~1s (no multi-minute wait).
    if (data.type === 'normal') {
      const {
        scheduleNotificationBroadcast,
        countUsersWithFcmToken,
      } = require('../services/notificationBroadcast');
      const firebase = require('../services/firebase');

      if (!firebase.isInitialized()) {
        console.error('[FCM] Firebase not initialized - FIREBASE_SERVICE_ACCOUNT_KEY missing or invalid');
        return res.status(201).json({
          ...notification,
          pushError: 'Firebase not initialized. Set FIREBASE_SERVICE_ACCOUNT_KEY on Railway.',
          sent_count: 0,
          push_status: 'failed',
        });
      }

      const pushData = {
        notificationId: String(notification.id),
        category: data.category,
        type: 'notification',
      };

      // Never let a slow COUNT delay the admin response (broadcast runs in background anyway).
      const usersWithToken = await Promise.race([
        countUsersWithFcmToken().catch(() => 0),
        new Promise((resolve) => setTimeout(() => resolve(0), 800)),
      ]);

      await query(
        `UPDATE notifications
            SET sent_count = 0,
                delivered_count = 0,
                clicks = 0,
                push_status = 'sending',
                push_error = NULL
          WHERE id = $1`,
        [notification.id],
      ).catch(() => {});

      scheduleNotificationBroadcast(
        notification.id,
        data.title,
        data.message,
        pushData,
      );

      return res.status(201).json({
        ...notification,
        push_status: 'sending',
        sent_count: 0,
        users_with_token: usersWithToken,
        sent_via_topic: true,
        topic: 'all_users',
        message:
          usersWithToken >= 800
            ? 'Broadcast started via topic all_users (large audience). Stats update in History.'
            : 'Broadcast started in background. Stats update in History shortly.',
      });
    }

    return res.status(201).json(notification);
  } catch (err) {
    if (err.name === 'ZodError') {
      const message = err.errors?.map((e) => e.message).join('; ') || err.message;
      return res.status(400).json({ error: 'Validation failed', details: message });
    }
    console.error('POST /notifications error:', err);
    return res.status(500).json({
      error: 'Internal server error',
      details: process.env.NODE_ENV === 'development' ? err.message : undefined,
    });
  }
});

// Admin: clear notification history
// Deletes notification deliveries first, then notification history records.
router.post('/notifications/history/clear', async (req, res, next) => {
  const client = await pool.connect();
  try {
    await client.query('BEGIN');

    let deliveriesDeleted = 0;
    let notificationsDeleted = 0;

    // delivery table may not exist on older schemas; keep endpoint resilient
    try {
      const deliveryResult = await client.query('DELETE FROM notification_deliveries');
      deliveriesDeleted = deliveryResult.rowCount || 0;
    } catch (err) {
      const msg = String(err?.message || '');
      const isMissingTable = err?.code === '42P01' || msg.includes('does not exist');
      if (!isMissingTable) throw err;
    }

    const notificationsResult = await client.query('DELETE FROM notifications');
    notificationsDeleted = notificationsResult.rowCount || 0;

    await client.query('COMMIT');
    return res.json({
      ok: true,
      notificationsDeleted,
      deliveriesDeleted,
      message: 'Notification history cleared',
    });
  } catch (err) {
    await client.query('ROLLBACK').catch(() => {});
    return next(err);
  } finally {
    client.release();
  }
});

// Admin: notification analytics (real sent/delivered/click metrics)
router.get('/notifications/metrics', async (req, res, next) => {
  try {
    const daysRaw = parseInt(String(req.query.days || '30'), 10);
    const days = Number.isFinite(daysRaw) ? Math.min(Math.max(daysRaw, 1), 90) : 30;

    const aggregateResult = await query(
      `SELECT
         COUNT(*)::int AS total_notifications,
         COALESCE(SUM(sent_count), 0)::bigint AS total_sent,
         COALESCE(SUM(delivered_count), 0)::bigint AS total_delivered,
         COALESCE(SUM(clicks), 0)::bigint AS total_clicks
       FROM notifications
       WHERE sent_at IS NOT NULL
         AND sent_at >= NOW() - ($1::text || ' days')::interval`,
      [String(days)],
    );

    const tokensResult = await query(
      `SELECT
         COUNT(*)::int AS installed_users,
         COUNT(*) FILTER (
           WHERE fcm_token IS NOT NULL
             AND TRIM(fcm_token) <> ''
             AND blocked = FALSE
             AND uninstalled_at IS NULL
         )::int AS users_with_token,
         COUNT(*) FILTER (
           WHERE fcm_token IS NOT NULL
             AND TRIM(fcm_token) <> ''
             AND blocked = FALSE
             AND uninstalled_at IS NULL
             AND fcm_token_updated_at >= NOW() - INTERVAL '7 days'
         )::int AS active_tokens_7d,
         COUNT(*) FILTER (
           WHERE fcm_token IS NOT NULL
             AND TRIM(fcm_token) <> ''
             AND blocked = FALSE
             AND uninstalled_at IS NULL
             AND fcm_token_updated_at >= NOW() - INTERVAL '30 days'
         )::int AS active_tokens_30d
       FROM users`,
    );

    const row = aggregateResult.rows?.[0] || {};
    const tok = tokensResult.rows?.[0] || {};
    const totalSent = Number(row.total_sent || 0);
    const totalDelivered = Number(row.total_delivered || 0);
    const totalClicks = Number(row.total_clicks || 0);
    const ctrFromDelivered = totalDelivered > 0 ? (totalClicks / totalDelivered) * 100 : 0;
    const ctrFromSent = totalSent > 0 ? (totalClicks / totalSent) * 100 : 0;
    const deliveryRate = totalSent > 0 ? (totalDelivered / totalSent) * 100 : 0;

    return res.json({
      windowDays: days,
      totals: {
        notifications: Number(row.total_notifications || 0),
        sent: totalSent,
        delivered: totalDelivered,
        clicks: totalClicks,
      },
      rates: {
        deliveryRate: Number(deliveryRate.toFixed(1)),
        ctrFromDelivered: Number(ctrFromDelivered.toFixed(1)),
        ctrFromSent: Number(ctrFromSent.toFixed(1)),
      },
      audience: {
        installedUsers: Number(tok.installed_users || 0),
        usersWithToken: Number(tok.users_with_token || 0),
        activeTokens7d: Number(tok.active_tokens_7d || 0),
        activeTokens30d: Number(tok.active_tokens_30d || 0),
      },
    });
  } catch (err) {
    return next(err);
  }
});

// Admin: Ads statistics – real data from ad_events and users tables
router.get('/ads/stats', async (req, res, next) => {
  try {
    // Check if required tables exist before querying
    const tableCheck = await query(`
      SELECT
        EXISTS (SELECT 1 FROM information_schema.tables WHERE table_schema = 'public' AND table_name = 'ad_events') AS ad_events_exists,
        EXISTS (SELECT 1 FROM information_schema.tables WHERE table_schema = 'public' AND table_name = 'users') AS users_exists
    `);
    const { ad_events_exists, users_exists } = tableCheck.rows[0];

    // Base user stats (always available if users table exists)
    let totalPointsResult = { rows: [{ total_points: 0, users_with_points: 0 }] };
    if (users_exists) {
      try {
        totalPointsResult = await query(
          `SELECT COALESCE(SUM(points), 0)::int AS total_points,
                  COUNT(CASE WHEN points > 0 THEN 1 END)::int AS users_with_points
           FROM users`
        );
      } catch (e) {
        console.warn('Failed to query users points:', e.message);
      }
    }

    // If ad_events table does not exist, return zero stats with user points data
    if (!ad_events_exists) {
      const pointsInfo = totalPointsResult.rows[0];
      return res.json({
        adsWatchedToday: 0,
        pointsEarnedToday: 0,
        adsWatchedYesterday: 0,
        todayChange: '+0%',
        adsWatchedThisMonth: 0,
        pointsEarnedThisMonth: 0,
        adsWatchedLastMonth: 0,
        monthChange: '+0%',
        adsWatchedAllTime: 0,
        pointsEarnedAllTime: 0,
        totalPointsCollected: pointsInfo.total_points,
        usersWithPoints: pointsInfo.users_with_points,
        topUsers: [],
        dailyBreakdown: [],
      });
    }

    // Check if points_earned column exists in ad_events
    const colCheck = await query(`
      SELECT EXISTS (
        SELECT 1 FROM information_schema.columns
        WHERE table_schema = 'public' AND table_name = 'ad_events' AND column_name = 'points_earned'
      ) AS has_points_earned
    `);
    const hasPointsEarned = colCheck.rows[0].has_points_earned;

    const pointsExpr = hasPointsEarned
      ? 'COALESCE(SUM(points_earned), 0)::int'
      : '0::int';

    const [
      todayResult,
      yesterdayResult,
      thisMonthResult,
      lastMonthResult,
      allTimeResult,
      topUsersResult,
      dailyBreakdownResult,
    ] = await Promise.all([
      // Ads watched today
      query(
        `SELECT COUNT(*)::int AS count, ${pointsExpr} AS points
         FROM ad_events
         WHERE DATE(watched_at AT TIME ZONE 'UTC') = CURRENT_DATE`
      ),
      // Ads watched yesterday
      query(
        `SELECT COUNT(*)::int AS count, ${pointsExpr} AS points
         FROM ad_events
         WHERE DATE(watched_at AT TIME ZONE 'UTC') = CURRENT_DATE - INTERVAL '1 day'`
      ),
      // Ads watched this month
      query(
        `SELECT COUNT(*)::int AS count, ${pointsExpr} AS points
         FROM ad_events
         WHERE DATE_TRUNC('month', watched_at) = DATE_TRUNC('month', CURRENT_DATE)`
      ),
      // Ads watched last month
      query(
        `SELECT COUNT(*)::int AS count, ${pointsExpr} AS points
         FROM ad_events
         WHERE DATE_TRUNC('month', watched_at) = DATE_TRUNC('month', CURRENT_DATE - INTERVAL '1 month')`
      ),
      // All-time ads watched
      query(
        `SELECT COUNT(*)::int AS count, ${pointsExpr} AS points
         FROM ad_events`
      ),
      // Top 5 users by points earned from ads (or by ads watched if no points_earned)
      hasPointsEarned
        ? query(
            `SELECT u.external_id, COALESCE(SUM(ae.points_earned), 0)::int AS points_from_ads,
                    COUNT(ae.id)::int AS ads_watched
             FROM users u
             JOIN ad_events ae ON ae.user_id = u.id
             GROUP BY u.id, u.external_id
             ORDER BY points_from_ads DESC
             LIMIT 5`
          )
        : query(
            `SELECT u.external_id, 0::int AS points_from_ads,
                    COUNT(ae.id)::int AS ads_watched
             FROM users u
             JOIN ad_events ae ON ae.user_id = u.id
             GROUP BY u.id, u.external_id
             ORDER BY ads_watched DESC
             LIMIT 5`
          ),
      // Daily breakdown for last 7 days
      query(
        `SELECT DATE(watched_at AT TIME ZONE 'UTC') AS day,
                COUNT(*)::int AS ads_count,
                ${pointsExpr} AS points
         FROM ad_events
         WHERE watched_at >= CURRENT_DATE - INTERVAL '6 days'
         GROUP BY DATE(watched_at AT TIME ZONE 'UTC')
         ORDER BY day ASC`
      ),
    ]);

    const today = todayResult.rows[0];
    const yesterday = yesterdayResult.rows[0];
    const thisMonth = thisMonthResult.rows[0];
    const lastMonth = lastMonthResult.rows[0];
    const allTime = allTimeResult.rows[0];
    const pointsInfo = totalPointsResult.rows[0];

    // Calculate change percentages
    const pct = (current, previous) => {
      if (previous > 0) return (((current - previous) / previous) * 100).toFixed(1);
      return current > 0 ? '100' : '0';
    };

    const fmtChange = (val) => {
      const n = parseFloat(val);
      if (isNaN(n)) return '+0%';
      return n >= 0 ? `+${n.toFixed(1)}%` : `${n.toFixed(1)}%`;
    };

    return res.json({
      adsWatchedToday: today.count,
      pointsEarnedToday: today.points,
      adsWatchedYesterday: yesterday.count,
      todayChange: fmtChange(pct(today.count, yesterday.count)),
      adsWatchedThisMonth: thisMonth.count,
      pointsEarnedThisMonth: thisMonth.points,
      adsWatchedLastMonth: lastMonth.count,
      monthChange: fmtChange(pct(thisMonth.count, lastMonth.count)),
      adsWatchedAllTime: allTime.count,
      pointsEarnedAllTime: allTime.points,
      totalPointsCollected: pointsInfo.total_points,
      usersWithPoints: pointsInfo.users_with_points,
      topUsers: topUsersResult.rows.map(row => ({
        userId: row.external_id,
        adsWatched: row.ads_watched,
        pointsFromAds: row.points_from_ads,
      })),
      dailyBreakdown: dailyBreakdownResult.rows.map(row => ({
        day: row.day,
        adsCount: row.ads_count,
        points: row.points,
      })),
    });
  } catch (err) {
    console.error('Ads stats error:', err);
    // Return zero-state instead of crashing, so admin app never gets an error
    return res.json({
      adsWatchedToday: 0,
      pointsEarnedToday: 0,
      adsWatchedYesterday: 0,
      todayChange: '+0%',
      adsWatchedThisMonth: 0,
      pointsEarnedThisMonth: 0,
      adsWatchedLastMonth: 0,
      monthChange: '+0%',
      adsWatchedAllTime: 0,
      pointsEarnedAllTime: 0,
      totalPointsCollected: 0,
      usersWithPoints: 0,
      topUsers: [],
      dailyBreakdown: [],
      _error: process.env.NODE_ENV === 'development' ? err.message : undefined,
    });
  }
});

const {
  getWelcomeOfferConfig,
  updateWelcomeOfferConfig,
  getWelcomeOfferStats,
} = require('../services/welcomeOfferService');

// Admin: get channels premium-only setting (same as public, for admin UI consistency)
router.get('/settings/channels-premium-only', async (req, res, next) => {
  try {
    await ensureAppSettingsTable();
    const result = await query(
      "SELECT value FROM app_settings WHERE key = 'channels_premium_only' LIMIT 1",
    );
    if (result.rows.length === 0) {
      return res.json({ channelsPremiumOnly: false });
    }
    const value = result.rows[0].value;
    return res.json({ channelsPremiumOnly: value === 'true' || value === '1' });
  } catch (err) {
    return next(err);
  }
});

// Admin: update channels premium-only (ON = pay only, no ads/points; OFF = points or 0 for free)
router.put('/settings/channels-premium-only', async (req, res, next) => {
  try {
    await ensureAppSettingsTable();
    const body = req.body && typeof req.body === 'object' ? req.body : {};
    const channelsPremiumOnly = body.channelsPremiumOnly === true ||
      body.channelsPremiumOnly === 'true' || body.channelsPremiumOnly === 1;
    const value = channelsPremiumOnly ? 'true' : 'false';

    await query(
      `INSERT INTO app_settings (key, value)
       VALUES ('channels_premium_only', $1)
       ON CONFLICT (key)
       DO UPDATE SET value = EXCLUDED.value, updated_at = now()`,
      [value],
    );

    pushConfigRefresh();
    return res.json({ channelsPremiumOnly: !!channelsPremiumOnly });
  } catch (err) {
    console.error('[Admin] channels-premium-only update error:', err?.message || err);
    return next(err);
  }
});

// Admin: get welcome offer configuration + live conversion stats
router.get('/settings/welcome-offer', async (req, res, next) => {
  try {
    res.set('Cache-Control', 'private, no-store, max-age=0');
    const [config, stats] = await Promise.all([
      getWelcomeOfferConfig(),
      getWelcomeOfferStats(),
    ]);
    return res.json({ config, stats });
  } catch (err) {
    console.error('[Admin] get welcome-offer error:', err?.message || err);
    return next(err);
  }
});

// Admin: update welcome offer configuration (toggle ON/OFF, message, duration, copy, confetti)
router.put('/settings/welcome-offer', async (req, res, next) => {
  try {
    const bodySchema = z.object({
      enabled: z.boolean().optional(),
      badgeText: z.string().trim().min(1).max(48).optional(),
      title: z.string().trim().min(1).max(80).optional(),
      message: z.string().trim().min(1).max(400).optional(),
      buttonText: z.string().trim().min(1).max(48).optional(),
      durationMinutes: z.coerce.number().int().min(5).max(43200).optional(),
      showConfetti: z.boolean().optional(),
    });
    const parsed = bodySchema.parse(req.body || {});
    const config = await updateWelcomeOfferConfig(parsed);
    const stats = await getWelcomeOfferStats();
    pushConfigRefresh();
    return res.json({ config, stats });
  } catch (err) {
    console.error('[Admin] update welcome-offer error:', err?.message || err);
    return next(err);
  }
});

// Admin: get active payment provider selection
router.get('/settings/payment-provider', async (req, res, next) => {
  try {
    res.set('Cache-Control', 'private, no-store, max-age=0');
    const configured = Boolean(process.env.SONICPESA_API_KEY);
    console.log('[Admin] Payment provider locked to SonicPesa. configured:', configured);
    return res.json({
      paymentProvider: 'sonicpesa',
      configured,
      networks: ['mpesa', 'airtel', 'tigo', 'halopesa'],
    });
  } catch (err) {
    console.error('[Admin] get payment-provider error:', err?.message);
    return next(err);
  }
});

router.put('/settings/payment-provider', async (req, res, next) => {
  try {
    console.log('[Admin] Payment provider update request:', req.body);
    await ensureAppSettingsTable();
    const bodySchema = z.object({
      paymentProvider: z.enum(['aurax', 'sonicpesa']),
    });
    const { paymentProvider } = bodySchema.parse(req.body);
    console.log('[Admin] Validated payment provider:', paymentProvider);

    if (paymentProvider !== 'sonicpesa') {
      return res.status(400).json({
        error:
          'EaMax inatumia SonicPesa pekee kwa M-Pesa, Airtel Money, Mixx by Yas, na HaloPesa.',
        paymentProvider: 'sonicpesa',
        configured: Boolean(process.env.SONICPESA_API_KEY),
      });
    }
    if (!process.env.SONICPESA_API_KEY) {
      return res.status(400).json({
        error:
          'SonicPesa haijasanidi: weka SONICPESA_API_KEY kwenye seva kabla ya kuwezesha mtoa huduma huyu.',
        paymentProvider,
        configured: false,
      });
    }

    const result = await query(
      `INSERT INTO app_settings (key, value)
       VALUES ('payment_provider', $1)
       ON CONFLICT (key)
       DO UPDATE SET value = EXCLUDED.value, updated_at = now()
       RETURNING key, value`,
      [paymentProvider],
    );
    
    console.log('[Admin] Database update result:', result.rows);
    
    if (!result.rows || result.rows.length === 0) {
      throw new Error('Failed to update payment provider in database');
    }

    console.log('[Admin] Payment provider updated successfully to:', paymentProvider);
    pushConfigRefresh();
    return res.json({ paymentProvider, configured: true });
  } catch (err) {
    console.error('[Admin] payment-provider update error:', err?.message || err);
    console.error('[Admin] Error stack:', err?.stack);
    return next(err);
  }
});

// ── Subscription plans (server-driven pricing) ───────────────────────────
router.get('/subscription-plans', async (req, res, next) => {
  try {
    const plans = await listAllPlansAdmin();
    return res.json({ plans });
  } catch (err) {
    return next(err);
  }
});

router.post('/subscription-plans', async (req, res, next) => {
  try {
    const body = req.body && typeof req.body === 'object' ? req.body : {};
    const schema = z.object({
      slug: z.string().min(2).max(32).regex(/^[a-z0-9_]+$/).optional(),
      nameSw: z.string().min(1).max(128),
      priceTzs: z.coerce.number().int().positive(),
      durationDays: z.coerce.number().int().positive(),
      isActive: z.boolean().optional(),
      isPopular: z.boolean().optional(),
    });
    const data = schema.parse(body);
    const plan = await createPlanAdmin(data);
    pushConfigRefresh();
    return res.status(201).json({ plan });
  } catch (err) {
    if (err.statusCode === 400) {
      return res.status(400).json({ error: err.message });
    }
    if (err.name === 'ZodError') {
      return res.status(400).json({ error: 'Validation failed', details: err.errors });
    }
    return next(err);
  }
});

router.put('/subscription-plans/:slug', async (req, res, next) => {
  try {
    const slug = String(req.params.slug || '').toLowerCase().trim();
    if (!slug) return res.status(400).json({ error: 'Missing plan slug' });
    const body = req.body && typeof req.body === 'object' ? req.body : {};
    const schema = z.object({
      priceTzs: z.coerce.number().int().positive(),
      durationDays: z.coerce.number().int().positive(),
      nameSw: z.string().min(1).max(128).optional(),
      isActive: z.boolean().optional(),
      isPopular: z.boolean().optional(),
    });
    const data = schema.parse(body);
    const plan = await upsertPlanAdmin(slug, { ...data, nameSw: data.nameSw || slug });
    pushConfigRefresh();
    return res.json({ plan });
  } catch (err) {
    if (err.statusCode === 404) {
      return res.status(404).json({ error: err.message || 'Plan not found' });
    }
    if (err.name === 'ZodError') {
      return res.status(400).json({ error: 'Validation failed', details: err.errors });
    }
    return next(err);
  }
});

router.delete('/subscription-plans/:slug', async (req, res, next) => {
  try {
    const slug = String(req.params.slug || '').toLowerCase().trim();
    if (!slug) return res.status(400).json({ error: 'Missing plan slug' });
    const result = await deletePlanAdmin(slug);
    pushConfigRefresh();
    return res.json(result);
  } catch (err) {
    if (err.statusCode === 400) {
      return res.status(400).json({ error: err.message });
    }
    if (err.statusCode === 404) {
      return res.status(404).json({ error: err.message || 'Plan not found' });
    }
    return next(err);
  }
});

// ── Global player config ───────────────────────────────────────────────────
router.get('/player-config', async (req, res, next) => {
  try {
    const config = await getGlobalPlayerConfig();
    return res.json({ config });
  } catch (err) {
    return next(err);
  }
});

router.put('/player-config', async (req, res, next) => {
  try {
    const body = req.body && typeof req.body === 'object' ? req.body : {};
    const patch = body.config && typeof body.config === 'object' ? body.config : body;
    const config = await updateGlobalPlayerConfig(patch);
    pushConfigRefresh();
    return res.json({ config });
  } catch (err) {
    return next(err);
  }
});

// ── Emergency controls (maintenance, kill switches) ────────────────────────
router.get('/emergency-controls', async (req, res, next) => {
  try {
    const controls = await getEmergencyControlsAdmin();
    return res.json({ controls });
  } catch (err) {
    return next(err);
  }
});

router.put('/emergency-controls', async (req, res, next) => {
  try {
    const body = req.body && typeof req.body === 'object' ? req.body : {};
    const patch = body.controls && typeof body.controls === 'object' ? body.controls : body;
    const schema = z.object({
      maintenanceMode: z.boolean().optional(),
      maintenanceMessageSw: z.string().optional(),
      disablePayments: z.boolean().optional(),
      disableChannels: z.boolean().optional(),
      disabledChannelIds: z.array(z.number().int().positive()).optional(),
      disabledFeatures: z.array(z.string()).optional(),
    });
    const data = schema.parse(patch);
    const controls = await updateEmergencyControls(data);
    pushConfigRefresh();
    return res.json({ controls });
  } catch (err) {
    if (err.name === 'ZodError') {
      return res.status(400).json({ error: 'Validation failed', details: err.errors });
    }
    return next(err);
  }
});

// ── Feature flags & ad reward (server-driven app behavior) ─────────────────
router.get('/settings/feature-flags', async (req, res, next) => {
  try {
    const flags = await getFeatureFlagsExtra();
    return res.json(flags);
  } catch (err) {
    return next(err);
  }
});

router.put('/settings/feature-flags', async (req, res, next) => {
  try {
    const body = req.body && typeof req.body === 'object' ? req.body : {};
    const schema = z.object({
      adsEnabled: z.boolean().optional(),
      ratibaTab: z.boolean().optional(),
    });
    const data = schema.parse(body);
    const flags = await updateFeatureFlagsExtra(data);
    pushConfigRefresh();
    return res.json(flags);
  } catch (err) {
    if (err.name === 'ZodError') {
      return res.status(400).json({ error: 'Validation failed', details: err.errors });
    }
    return next(err);
  }
});

router.get('/settings/ad-reward-points', async (req, res, next) => {
  try {
    const rewardPoints = await getAdRewardPoints();
    return res.json({ rewardPoints });
  } catch (err) {
    return next(err);
  }
});

router.put('/settings/ad-reward-points', async (req, res, next) => {
  try {
    const body = req.body && typeof req.body === 'object' ? req.body : {};
    const points = Number(body.rewardPoints);
    const rewardPoints = await updateAdRewardPoints(points);
    pushConfigRefresh();
    return res.json({ rewardPoints });
  } catch (err) {
    if (err.message && err.message.includes('Ad reward points')) {
      return res.status(400).json({ error: err.message });
    }
    return next(err);
  }
});

router.get('/settings/section-labels', async (req, res, next) => {
  try {
    const labels = await getSectionLabels();
    return res.json(labels);
  } catch (err) {
    return next(err);
  }
});

router.put('/settings/section-labels', async (req, res, next) => {
  try {
    const body = req.body && typeof req.body === 'object' ? req.body : {};
    const labels = await updateSectionLabels(body);
    pushConfigRefresh();
    return res.json(labels);
  } catch (err) {
    return next(err);
  }
});

// ── Channel streams (multi-stream failover) ────────────────────────────────
router.get('/channels/:id/streams', async (req, res, next) => {
  try {
    const channelId = parseInt(req.params.id, 10);
    if (!Number.isFinite(channelId) || channelId <= 0) {
      return res.status(400).json({ error: 'Invalid channel id' });
    }
    const playback = await getChannelPlayback(channelId);
    if (!playback) return res.status(404).json({ error: 'Channel not found' });
    return res.json(playback);
  } catch (err) {
    return next(err);
  }
});

router.put('/channels/:id/streams/:priority', async (req, res, next) => {
  try {
    const channelId = parseInt(req.params.id, 10);
    const priority = parseInt(req.params.priority, 10);
    if (!Number.isFinite(channelId) || channelId <= 0) {
      return res.status(400).json({ error: 'Invalid channel id' });
    }
    if (!Number.isFinite(priority) || priority < 0) {
      return res.status(400).json({ error: 'Invalid stream priority' });
    }
    const body = req.body && typeof req.body === 'object' ? req.body : {};
    await upsertChannelStream(channelId, priority, {
      streamUrl: body.streamUrl || null,
      streamAlias: body.streamAlias || null,
      drmType: body.drmType || 'NONE',
      drmClearKey: body.drmClearKey || null,
      licenseUrl: body.licenseUrl || null,
      headers: body.headers || {},
      isActive: body.isActive !== false,
    });
    const playback = await getChannelPlayback(channelId);
    pushConfigRefresh();
    return res.json(playback);
  } catch (err) {
    return next(err);
  }
});

// ── Playback analytics (admin dashboard) ───────────────────────────────────
router.get('/analytics/playback', async (req, res, next) => {
  try {
    const days = parseInt(req.query.days, 10) || 7;
    const [summary, topFailures] = await Promise.all([
      getPlaybackAnalyticsSummary({ days }),
      getTopFailureChannels({ days, limit: 10 }),
    ]);
    return res.json({ summary, topFailures });
  } catch (err) {
    return next(err);
  }
});

module.exports = router;

