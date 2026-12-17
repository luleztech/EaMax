const { query, pool } = require('../db');
const { parseOfferPlanInterval } = require('./campaignOfferHelpers');
const {
  isPremiumActive,
  buildPremiumPayload,
  shouldClearStalePremiumFlag,
  shouldRestorePremiumFlag,
} = require('./premiumStatus');

/** Insert unlock rows for every channel (active or not — matches payment completion behavior). */
const unlockAllChannelsInTransaction = async (client, userId, { required = true } = {}) => {
  const ensureUnlockTable = async () => {
    await client.query(
      `CREATE TABLE IF NOT EXISTS user_unlocked_channels (
         id SERIAL PRIMARY KEY,
         user_id INTEGER NOT NULL REFERENCES users(id),
         channel_id INTEGER NOT NULL REFERENCES channels(id),
         unlocked_at TIMESTAMPTZ NOT NULL DEFAULT now(),
         UNIQUE(user_id, channel_id)
       )`,
    );
  };

  const runUnlock = async () => {
    await client.query(
      `INSERT INTO user_unlocked_channels (user_id, channel_id)
       SELECT $1, id FROM channels
       ON CONFLICT (user_id, channel_id) DO NOTHING`,
      [userId],
    );

    const result = await client.query(
      `SELECT COUNT(c.id)::int AS total_channels,
              COUNT(uuc.channel_id)::int AS unlocked_channels
         FROM channels c
         LEFT JOIN user_unlocked_channels uuc
           ON uuc.channel_id = c.id AND uuc.user_id = $1`,
      [userId],
    );
    const { total_channels, unlocked_channels } = result.rows[0] || {};
    console.log(`[Entitlements] Unlocked channels for user id=${userId}: ${unlocked_channels || 0}/${total_channels || 0}`);
    return Number(unlocked_channels) || 0;
  };

  await client.query('SAVEPOINT unlock_channels');
  try {
    const count = await runUnlock();
    await client.query('RELEASE SAVEPOINT unlock_channels');
    return count;
  } catch (err) {
    await client.query('ROLLBACK TO SAVEPOINT unlock_channels').catch(() => {});
    const msg = String(err?.message || err || '');
    if (/user_unlocked_channels|does not exist/i.test(msg)) {
      try {
        console.warn('[Entitlements] Unlock table missing — creating and retrying for user', userId);
        await client.query('SAVEPOINT unlock_channels_retry');
        await ensureUnlockTable();
        const count = await runUnlock();
        await client.query('RELEASE SAVEPOINT unlock_channels_retry');
        return count;
      } catch (retryErr) {
        await client.query('ROLLBACK TO SAVEPOINT unlock_channels_retry').catch(() => {});
        console.error(
          `[Entitlements] unlockAllChannelsInTransaction retry failed for user id=${userId}:`,
          retryErr?.message || retryErr,
        );
        if (required) throw retryErr;
        return 0;
      }
    }
    console.error(`[Entitlements] unlockAllChannelsInTransaction failed for user id=${userId}:`, msg);
    if (required) throw err;
    return 0;
  }
};

const grantPremiumWithIntervalInTransaction = async (client, userId, planInterval) => {
  // Lock the user row first so concurrent grants always stack atomically without racing.
  const beforeRes = await client.query(
    `SELECT id, external_id, is_premium, premium_expires_at, blocked
       FROM users
      WHERE id = $1
      FOR UPDATE`,
    [userId],
  );
  if (beforeRes.rowCount !== 1) {
    throw new Error(`User id=${userId} not found`);
  }
  const before = beforeRes.rows[0];
  const beforeExp = before.premium_expires_at ? new Date(before.premium_expires_at) : null;
  const now = new Date();
  const hadActiveRemaining = !!(beforeExp && !Number.isNaN(beforeExp.getTime()) && beforeExp > now);

  // Strictly additive: GREATEST(COALESCE(premium_expires_at, now()), now()) + interval.
  // Never wipes or shortens an existing active subscription.
  const userUpdate = await client.query(
    `UPDATE users
        SET is_premium = TRUE,
            blocked = FALSE,
            premium_expires_at = GREATEST(COALESCE(premium_expires_at, now()), now()) + $2::interval
      WHERE id = $1
      RETURNING id, external_id, is_premium, premium_expires_at, blocked`,
    [userId, planInterval],
  );
  if (userUpdate.rowCount !== 1) {
    throw new Error(`Failed to update user id=${userId} (rowCount=${userUpdate.rowCount})`);
  }
  const updated = userUpdate.rows[0];
  const afterExp = updated.premium_expires_at ? new Date(updated.premium_expires_at) : null;

  // Invariant guard: stacked expiry must strictly exceed any prior active expiry.
  if (hadActiveRemaining && (!afterExp || afterExp <= beforeExp)) {
    throw new Error(
      `Additive grant invariant violated for user id=${userId} (before=${beforeExp.toISOString()}, after=${afterExp ? afterExp.toISOString() : 'null'})`,
    );
  }

  // Best-effort reset of expiry reminder timestamp so future expiry reminders work cleanly.
  await client.query('SAVEPOINT reset_expiry_reminder');
  try {
    await client.query(
      'UPDATE users SET subscription_expiry_reminder_sent_at = NULL WHERE id = $1',
      [userId],
    );
    await client.query('RELEASE SAVEPOINT reset_expiry_reminder');
  } catch (_) {
    await client.query('ROLLBACK TO SAVEPOINT reset_expiry_reminder').catch(() => {});
  }

  return {
    ...updated,
    expiresBefore: before.premium_expires_at || null,
    stacked: hadActiveRemaining,
  };
};

/** Convert EaAdmin duration picker → PostgreSQL interval (additive grants). */
const adminDurationToPlanInterval = (duration, unit) => {
  const n = Math.floor(Number(duration));
  if (!Number.isFinite(n) || n <= 0) {
    throw new Error('Duration must be a positive number');
  }
  switch (String(unit || 'days').toLowerCase()) {
    case 'minutes':
      if (n > 43200) throw new Error('Maximum admin grant is 43200 minutes (30 days)');
      return `${n} minutes`;
    case 'hours':
      if (n > 8760) throw new Error('Maximum admin grant is 8760 hours (1 year)');
      return `${n} hours`;
    case 'days':
      if (n > 366) throw new Error('Maximum admin grant is 366 days');
      return `${n} days`;
    case 'weeks':
      if (n > 52) throw new Error('Maximum admin grant is 52 weeks');
      return `${n * 7} days`;
    case 'months':
      if (n > 24) throw new Error('Maximum admin grant is 24 months');
      return `${n} months`;
    default:
      return `${n} days`;
  }
};

/** Admin grants / extensions — never shorten an existing later expiry. */
const grantPremiumUntilInTransaction = async (client, userId, expiresAt) => {
  const userUpdate = await client.query(
    `UPDATE users
        SET is_premium = TRUE,
            blocked = FALSE,
            premium_expires_at = GREATEST(COALESCE(premium_expires_at, now()), $2::timestamptz)
      WHERE id = $1
      RETURNING id, external_id, is_premium, premium_expires_at, blocked`,
    [userId, expiresAt],
  );
  if (userUpdate.rowCount !== 1) {
    throw new Error(`Failed to update user id=${userId} (rowCount=${userUpdate.rowCount})`);
  }
  return userUpdate.rows[0];
};

/**
 * Grant premium + unlock all channels inside an open transaction.
 * Both operations are required: callers roll the payment back if either fails.
 */
const grantUserEntitlementsInTransaction = async (client, userId, { planInterval = null, expiresAt = null } = {}) => {
  if (!planInterval && !expiresAt) {
    throw new Error('grantUserEntitlementsInTransaction requires planInterval or expiresAt');
  }

  const row = planInterval
    ? await grantPremiumWithIntervalInTransaction(client, userId, planInterval)
    : await grantPremiumUntilInTransaction(client, userId, expiresAt);

  if (!isPremiumActive(row)) {
    throw new Error(
      `Premium grant did not activate user id=${userId} (expires=${row.premium_expires_at}, is_premium=${row.is_premium})`,
    );
  }

  // Premium is the account upgrade. A channel-unlock glitch must not roll the
  // payment back and leave a paid user on the free plan. Unlocks are repaired
  // after commit if this best-effort pass fails.
  const channelsUnlocked = await unlockAllChannelsInTransaction(client, userId, { required: false });
  console.log('[Entitlements] Premium granted:', {
    userId,
    premium_expires_at: row.premium_expires_at,
    channelsUnlocked,
  });

  return row;
};

const userMissingChannelUnlocks = async (userId) => {
  const r = await query(
    `SELECT COUNT(c.id)::int AS total_channels,
            COUNT(uuc.channel_id)::int AS unlocked_channels
       FROM channels c
       LEFT JOIN user_unlocked_channels uuc
         ON uuc.channel_id = c.id AND uuc.user_id = $1`,
    [userId],
  );
  if (!r.rows.length) return false;
  const { total_channels, unlocked_channels } = r.rows[0];
  return total_channels > 0 && unlocked_channels < total_channels;
};

/** Keep is_premium flag aligned with premium_expires_at (expiry date is authoritative). */
const syncUserPremiumFlags = async (userId) => {
  const r = await query(
    'SELECT id, is_premium, premium_expires_at, blocked FROM users WHERE id = $1 LIMIT 1',
    [userId],
  );
  if (!r.rows.length) return null;
  const row = r.rows[0];

  if (shouldClearStalePremiumFlag(row)) {
    await query(
      'UPDATE users SET is_premium = FALSE WHERE id = $1 AND premium_expires_at <= NOW()',
      [userId],
    );
    row.is_premium = false;
  } else if (shouldRestorePremiumFlag(row)) {
    await query('UPDATE users SET is_premium = TRUE WHERE id = $1', [userId]);
    row.is_premium = true;
  }

  return row;
};

const syncUserPremiumFlagsByExternalId = async (externalId) => {
  const r = await query(
    'SELECT id, is_premium, premium_expires_at, blocked FROM users WHERE external_id = $1 LIMIT 1',
    [externalId],
  );
  if (!r.rows.length) return null;
  return syncUserPremiumFlags(r.rows[0].id);
};

const repairUserEntitlements = async (userId, planInterval) => {
  const client = await pool.connect();
  try {
    await client.query('BEGIN');
    await grantUserEntitlementsInTransaction(client, userId, { planInterval });
    await client.query('COMMIT');
    return true;
  } catch (err) {
    await client.query('ROLLBACK').catch(() => {});
    console.error('[Entitlements] repairUserEntitlements failed:', err?.message || err);
    return false;
  } finally {
    client.release();
  }
};

/** Repair missing premium and/or channel unlocks after a completed payment. */
const repairUserEntitlementsIfNeeded = async (userId, planInterval) => {
  const userRes = await query(
    'SELECT is_premium, premium_expires_at, blocked FROM users WHERE id = $1 LIMIT 1',
    [userId],
  );
  if (!userRes.rows.length) return false;

  const needsPremium = !isPremiumActive(userRes.rows[0]);
  let needsChannels = false;
  try {
    needsChannels = await userMissingChannelUnlocks(userId);
  } catch (err) {
    console.error('[Entitlements] Channel unlock check failed:', err?.message || err);
  }

  if (!needsPremium && !needsChannels) return false;

  const client = await pool.connect();
  try {
    await client.query('BEGIN');
    if (needsPremium) {
      await grantUserEntitlementsInTransaction(client, userId, {
        planInterval: planInterval || '30 days',
      });
    } else if (needsChannels) {
      await unlockAllChannelsInTransaction(client, userId, { required: true });
    }
    await client.query('COMMIT');
    return true;
  } catch (err) {
    await client.query('ROLLBACK').catch(() => {});
    console.error('[Entitlements] repairUserEntitlementsIfNeeded failed:', err?.message || err);
    return false;
  } finally {
    client.release();
  }
};

const fetchUserPremiumSnapshotByUserId = async (userId) => {
  await syncUserPremiumFlags(userId);
  const r = await query(
    'SELECT is_premium, premium_expires_at, blocked, external_id, created_at FROM users WHERE id = $1 LIMIT 1',
    [userId],
  );
  if (!r.rows.length) return null;
  const row = r.rows[0];
  return {
    ...buildPremiumPayload(row),
    externalId: row.external_id,
    created_at: row.created_at,
  };
};

const buildUserSummaryResponse = (row) => {
  const premium = buildPremiumPayload(row);
  return {
    id: row.id,
    external_id: row.external_id,
    points: row.points,
    blocked: row.blocked,
    created_at: row.created_at,
    is_premium: row.is_premium,
    premium_expires_at: row.premium_expires_at,
    ...premium,
  };
};

/** Clear is_premium for users whose subscription period has ended (expiry date is authoritative). */
const clearAllExpiredPremiumFlags = async () => {
  const result = await query(
    `UPDATE users
        SET is_premium = FALSE
      WHERE is_premium = TRUE
        AND premium_expires_at IS NOT NULL
        AND premium_expires_at <= NOW()
      RETURNING id`,
  );
  const cleared = result.rowCount != null ? result.rowCount : (result.rows?.length ?? 0);
  if (cleared > 0) {
    console.log(`[Entitlements] Cleared expired premium for ${cleared} user(s)`);
  }
  return cleared;
};

const repairCompletedPaymentsMissingPremium = async () => {
  const { resolvePremiumInterval, getActivePlans, intervalForPlan } = require('./subscriptionPlansService');

  // Only repair FRESH completed payments that never activated premium.
  // Proof of missed grant: expiry missing OR still before the payment completed_at.
  // Do NOT re-grant users whose subscription simply expired — that would give free premium.
  const rows = await query(
    `SELECT DISTINCT ON (sp.user_id) sp.user_id, sp.plan, sp.amount_cents, sp.completed_at
       FROM subscription_payments sp
       JOIN users u ON u.id = sp.user_id
      WHERE sp.status = 'completed'
        AND sp.completed_at IS NOT NULL
        AND sp.completed_at > NOW() - INTERVAL '14 days'
        AND u.blocked IS NOT TRUE
        AND (
          u.premium_expires_at IS NULL
          OR u.premium_expires_at < sp.completed_at
        )
      ORDER BY sp.user_id, sp.completed_at DESC NULLS LAST
      LIMIT 200`,
  );

  // 2) Premium users still missing channel unlock rows (table lag / prior non-fatal unlock).
  const missingUnlocks = await query(
    `SELECT DISTINCT ON (sp.user_id) sp.user_id, sp.plan, sp.amount_cents
       FROM subscription_payments sp
       JOIN users u ON u.id = sp.user_id
      WHERE sp.status = 'completed'
        AND u.blocked IS NOT TRUE
        AND u.premium_expires_at IS NOT NULL
        AND u.premium_expires_at > NOW()
        AND EXISTS (SELECT 1 FROM channels)
        AND EXISTS (
          SELECT 1
            FROM channels c
           WHERE NOT EXISTS (
             SELECT 1 FROM user_unlocked_channels uuc
              WHERE uuc.user_id = u.id AND uuc.channel_id = c.id
           )
        )
      ORDER BY sp.user_id, sp.completed_at DESC NULLS LAST
      LIMIT 200`,
  ).catch((err) => {
    console.warn('[Entitlements] Missing-unlock scan skipped:', err?.message || err);
    return { rows: [] };
  });

  const byUser = new Map();
  for (const row of [...rows.rows, ...missingUnlocks.rows]) {
    if (!byUser.has(Number(row.user_id))) byUser.set(Number(row.user_id), row);
  }

  const resolveInterval = async (plan, amountCents) => {
    const fromPlan = await resolvePremiumInterval(plan);
    if (fromPlan) return fromPlan;
    const planKey = String(plan || '').toLowerCase();
    if (planKey.startsWith('offer:')) {
      const parsed = parseOfferPlanInterval(planKey);
      if (parsed) return parsed;
    }
    try {
      const plans = await getActivePlans();
      const amount = Number(amountCents);
      if (Number.isFinite(amount) && amount > 0) {
        const exact = plans.find((p) => Number(p.priceTzs) === amount);
        const exactInterval = intervalForPlan(exact);
        if (exactInterval) return exactInterval;
      }
    } catch (_) {
      /* fall through */
    }
    if (planKey === 'week') return '7 days';
    if (planKey === 'month') return '30 days';
    if (planKey === 'year') return '90 days';
    return '30 days';
  };

  let repaired = 0;
  for (const row of byUser.values()) {
    const interval = await resolveInterval(row.plan, row.amount_cents);
    if (!interval) continue;
    const ok = await repairUserEntitlementsIfNeeded(Number(row.user_id), interval);
    if (ok) repaired += 1;
  }
  if (repaired > 0) {
    console.log(`[Entitlements] Boot repair: restored premium/unlocks for ${repaired} user(s)`);
  }
};

module.exports = {
  adminDurationToPlanInterval,
  unlockAllChannelsInTransaction,
  grantUserEntitlementsInTransaction,
  userMissingChannelUnlocks,
  syncUserPremiumFlags,
  syncUserPremiumFlagsByExternalId,
  repairUserEntitlements,
  repairUserEntitlementsIfNeeded,
  fetchUserPremiumSnapshotByUserId,
  buildUserSummaryResponse,
  repairCompletedPaymentsMissingPremium,
  clearAllExpiredPremiumFlags,
};
