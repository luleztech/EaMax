const { query, pool } = require('../db');
const { isPremiumActive } = require('./premiumStatus');
const {
  grantUserEntitlementsInTransaction,
  buildUserSummaryResponse,
} = require('./userEntitlements');

const WELCOME_OFFER_SETTING_KEY = 'welcome_offer_config';

const DEFAULT_WELCOME_OFFER = {
  enabled: false,
  badgeText: 'ZAWADI YA KARIBU',
  title: 'Karibu EaMax! 🎉',
  message: 'Umezawadiwa muda wa lisaa 1 kutazama chaneli zote bure',
  buttonText: 'Anza Kutazama Bure',
  durationMinutes: 60,
  showConfetti: true,
};

let tablesReadyPromise = null;

async function ensureWelcomeOfferTables() {
  if (!tablesReadyPromise) {
    tablesReadyPromise = (async () => {
      await query(`
        CREATE TABLE IF NOT EXISTS app_settings (
          id SERIAL PRIMARY KEY,
          key TEXT UNIQUE NOT NULL,
          value TEXT NOT NULL,
          updated_at TIMESTAMPTZ NOT NULL DEFAULT now()
        )
      `);
      await query(`
        CREATE TABLE IF NOT EXISTS welcome_offer_claims (
          id SERIAL PRIMARY KEY,
          user_id INTEGER REFERENCES users(id) ON DELETE CASCADE,
          external_id TEXT NOT NULL UNIQUE,
          device_id TEXT,
          duration_minutes INTEGER NOT NULL,
          offer_message TEXT,
          granted_at TIMESTAMPTZ NOT NULL DEFAULT now(),
          expires_at TIMESTAMPTZ NOT NULL
        )
      `);
      await query(`
        CREATE INDEX IF NOT EXISTS idx_welcome_offer_claims_device_id
          ON welcome_offer_claims (device_id)
          WHERE device_id IS NOT NULL AND device_id <> ''
      `);
      await query(`
        CREATE INDEX IF NOT EXISTS idx_welcome_offer_claims_expires_at
          ON welcome_offer_claims (expires_at)
      `);
    })().catch((err) => {
      tablesReadyPromise = null;
      throw err;
    });
  }
  return tablesReadyPromise;
}

const sanitizeConfig = (raw = {}) => {
  const minsRaw = Number(raw.durationMinutes ?? raw.duration_minutes ?? DEFAULT_WELCOME_OFFER.durationMinutes);
  const durationMinutes = Number.isFinite(minsRaw)
    ? Math.max(5, Math.min(43200, Math.round(minsRaw)))
    : DEFAULT_WELCOME_OFFER.durationMinutes;

  const str = (v, fb, maxLen = 400) => {
    const s = typeof v === 'string' ? v.trim() : '';
    return (s || fb).slice(0, maxLen);
  };

  return {
    enabled: raw.enabled === true || raw.enabled === 'true' || raw.enabled === 1,
    badgeText: str(raw.badgeText, DEFAULT_WELCOME_OFFER.badgeText, 48),
    title: str(raw.title, DEFAULT_WELCOME_OFFER.title, 80),
    message: str(raw.message, DEFAULT_WELCOME_OFFER.message, 400),
    buttonText: str(raw.buttonText, DEFAULT_WELCOME_OFFER.buttonText, 48),
    durationMinutes,
    showConfetti: raw.showConfetti !== false && raw.showConfetti !== 'false',
    updatedAt: raw.updatedAt || null,
  };
};

async function getWelcomeOfferConfig() {
  try {
    await ensureWelcomeOfferTables();
    const res = await query(
      'SELECT value, updated_at FROM app_settings WHERE key = $1 LIMIT 1',
      [WELCOME_OFFER_SETTING_KEY],
    );
    if (!res.rows.length) {
      return { ...DEFAULT_WELCOME_OFFER, updatedAt: null };
    }
    let parsed = {};
    try {
      parsed = JSON.parse(res.rows[0].value);
    } catch (_) {
      parsed = {};
    }
    return sanitizeConfig({
      ...parsed,
      updatedAt: res.rows[0].updated_at ? new Date(res.rows[0].updated_at).toISOString() : null,
    });
  } catch (err) {
    console.warn('[WelcomeOffer] getConfig fallback:', err?.message || err);
    return { ...DEFAULT_WELCOME_OFFER, updatedAt: null };
  }
}

async function updateWelcomeOfferConfig(patch) {
  await ensureWelcomeOfferTables();
  const current = await getWelcomeOfferConfig();
  const next = sanitizeConfig({
    ...current,
    ...(patch || {}),
    updatedAt: new Date().toISOString(),
  });

  await query(
    `INSERT INTO app_settings (key, value, updated_at)
     VALUES ($1, $2, NOW())
     ON CONFLICT (key) DO UPDATE SET value = EXCLUDED.value, updated_at = NOW()`,
    [WELCOME_OFFER_SETTING_KEY, JSON.stringify(next)],
  );
  return next;
}

async function getWelcomeOfferStats() {
  try {
    await ensureWelcomeOfferTables();
    const [totalsRes, convertedRes] = await Promise.all([
      query(`
        SELECT
          COUNT(*)::int AS total_claimed,
          COUNT(*) FILTER (
            WHERE (granted_at AT TIME ZONE 'Africa/Dar_es_Salaam')::date =
                  (NOW() AT TIME ZONE 'Africa/Dar_es_Salaam')::date
          )::int AS claimed_today,
          COUNT(*) FILTER (WHERE expires_at > NOW())::int AS active_now
        FROM welcome_offer_claims
      `),
      query(`
        SELECT COUNT(DISTINCT w.user_id)::int AS converted
          FROM welcome_offer_claims w
          JOIN subscription_payments sp
            ON sp.user_id = w.user_id
           AND sp.status = 'completed'
           AND COALESCE(sp.completed_at, sp.created_at) >= w.granted_at
      `).catch(() => ({ rows: [{ converted: 0 }] })),
    ]);

    const t = totalsRes.rows[0] || {};
    const c = convertedRes.rows[0] || {};
    return {
      totalClaimed: Number(t.total_claimed) || 0,
      claimedToday: Number(t.claimed_today) || 0,
      activeNow: Number(t.active_now) || 0,
      convertedToPaid: Number(c.converted) || 0,
    };
  } catch (err) {
    console.warn('[WelcomeOffer] stats failed:', err?.message || err);
    return { totalClaimed: 0, claimedToday: 0, activeNow: 0, convertedToPaid: 0 };
  }
}

/**
 * Atomically claim the first-time user welcome offer.
 * Enforces:
 *  - Admin switch must be enabled
 *  - One claim per externalId AND per deviceId (anti-abuse)
 *  - Skips blocked users and existing/past paid subscribers
 *  - Grants server-backed premium access + unlocks all channels for durationMinutes
 */
async function claimWelcomeOffer({ externalId, deviceId = null }) {
  const cleanExternalId = String(externalId || '').trim();
  const cleanDeviceId = String(deviceId || '').trim().toLowerCase() || null;

  if (!cleanExternalId) {
    return { eligible: false, claimed: false, reason: 'missing_external_id' };
  }

  await ensureWelcomeOfferTables();
  const config = await getWelcomeOfferConfig();
  if (!config.enabled) {
    return { eligible: false, claimed: false, reason: 'disabled' };
  }

  // Ensure user row exists
  let userRes = await query('SELECT * FROM users WHERE external_id = $1 LIMIT 1', [cleanExternalId]);
  if (userRes.rows.length === 0) {
    userRes = await query(
      `INSERT INTO users (external_id)
       VALUES ($1)
       ON CONFLICT (external_id) DO UPDATE SET external_id = EXCLUDED.external_id
       RETURNING *`,
      [cleanExternalId],
    );
  }
  const user = userRes.rows[0];
  if (!user) {
    return { eligible: false, claimed: false, reason: 'user_not_found' };
  }
  if (user.blocked === true) {
    return { eligible: false, claimed: false, reason: 'blocked' };
  }

  // Already has active premium or previously completed a paid subscription
  if (isPremiumActive(user)) {
    return { eligible: false, claimed: false, reason: 'already_premium' };
  }
  try {
    const paidRes = await query(
      `SELECT 1 FROM subscription_payments WHERE user_id = $1 AND status = 'completed' LIMIT 1`,
      [user.id],
    );
    if (paidRes.rows.length > 0) {
      return { eligible: false, claimed: false, reason: 'existing_subscriber' };
    }
  } catch (_) {}

  // Check prior claim by external_id or device_id
  const existingClaim = await query(
    `SELECT id, expires_at FROM welcome_offer_claims
      WHERE external_id = $1
         OR ($2::text IS NOT NULL AND device_id = $2::text)
      LIMIT 1`,
    [cleanExternalId, cleanDeviceId],
  );
  if (existingClaim.rows.length > 0) {
    return {
      eligible: false,
      claimed: false,
      alreadyClaimed: true,
      reason: 'already_claimed',
    };
  }

  const durationMinutes = config.durationMinutes;
  const planInterval = `${durationMinutes} minutes`;
  const client = await pool.connect();
  let updatedRow = null;
  let expiresAtIso = null;

  try {
    await client.query('BEGIN');

    // Re-check device claim inside transaction to prevent parallel races
    if (cleanDeviceId) {
      const devCheck = await client.query(
        `SELECT id FROM welcome_offer_claims WHERE device_id = $1 LIMIT 1 FOR UPDATE`,
        [cleanDeviceId],
      );
      if (devCheck.rows.length > 0) {
        await client.query('ROLLBACK');
        return { eligible: false, claimed: false, alreadyClaimed: true, reason: 'already_claimed' };
      }
    }

    const expectedExpiry = new Date(Date.now() + durationMinutes * 60 * 1000);
    const claimInsert = await client.query(
      `INSERT INTO welcome_offer_claims (user_id, external_id, device_id, duration_minutes, offer_message, expires_at)
       VALUES ($1, $2, $3, $4, $5, $6)
       ON CONFLICT (external_id) DO NOTHING
       RETURNING id`,
      [user.id, cleanExternalId, cleanDeviceId, durationMinutes, config.message, expectedExpiry],
    );

    if (claimInsert.rowCount === 0) {
      await client.query('ROLLBACK');
      return { eligible: false, claimed: false, alreadyClaimed: true, reason: 'already_claimed' };
    }

    const granted = await grantUserEntitlementsInTransaction(client, user.id, { planInterval });
    expiresAtIso = granted.premium_expires_at
      ? new Date(granted.premium_expires_at).toISOString()
      : expectedExpiry.toISOString();

    await client.query(
      `UPDATE welcome_offer_claims SET expires_at = $1 WHERE id = $2`,
      [expiresAtIso, claimInsert.rows[0].id],
    );

    const fullUser = await client.query('SELECT * FROM users WHERE id = $1 LIMIT 1', [user.id]);
    updatedRow = fullUser.rows[0] || { ...user, ...granted };

    await client.query('COMMIT');
  } catch (err) {
    await client.query('ROLLBACK').catch(() => {});
    throw err;
  } finally {
    client.release();
  }

  const userSummary = buildUserSummaryResponse(updatedRow);
  try {
    global.realtimeServer?.notifyPremiumUpdate?.(cleanExternalId, userSummary);
  } catch (_) {}

  return {
    eligible: true,
    claimed: true,
    offer: {
      badgeText: config.badgeText,
      title: config.title,
      message: config.message,
      buttonText: config.buttonText,
      durationMinutes,
      showConfetti: config.showConfetti,
      expiresAt: expiresAtIso,
    },
    user: userSummary,
  };
}

module.exports = {
  DEFAULT_WELCOME_OFFER,
  ensureWelcomeOfferTables,
  getWelcomeOfferConfig,
  updateWelcomeOfferConfig,
  getWelcomeOfferStats,
  claimWelcomeOffer,
};
