const express = require('express');
const crypto = require('crypto');
const { z } = require('zod');
const { query, pool } = require('../db');
const {
  enqueuePaymentGatewayRequest,
  getPaymentGatewayQueueStats,
  PaymentGatewayQueueFullError,
} = require('../services/paymentRequestQueue');
const {
  isPhoneUssdBusyMessage,
  isGatewayBusyFailure,
  gatewayBusyRetryDelayMs,
} = require('../services/paymentGatewayPressure');
const { sendPushNotification } = require('../services/firebase');
const {
  buildPremiumPayload,
  isPremiumActive,
} = require('../services/premiumStatus');
const {
  normalizeOfferKind,
  resolveOfferDuration,
  parseOfferPlanInterval,
  extractPromotionIdFromPlanKey,
  buildOfferPlanKey,
  computeOfferQuota,
  isCampaignExpired,
} = require('../services/campaignOfferHelpers');
const {
  grantUserEntitlementsInTransaction,
  repairUserEntitlements,
  repairUserEntitlementsIfNeeded,
  fetchUserPremiumSnapshotByUserId,
} = require('../services/userEntitlements');
const {
  resolveCheckoutPlan,
  resolvePremiumInterval,
  getActivePlans,
  intervalForPlan,
} = require('../services/subscriptionPlansService');
const {
  loadVotes: loadLearnedPrefixVotes,
  learnedNetworkSync,
  isKnownPrefixSync,
  normalizeNetworkKey,
  recordPrefixVote,
} = require('../services/phonePrefixService');

const PAYMENT_PROVIDER_SETTING_KEY = 'payment_provider';
const PAYMENT_PROVIDERS = {
  AURAX: 'aurax',
  SONICPESA: 'sonicpesa',
};
const AURAXPAY_API_BASE = (process.env.AURAXPAY_BASE_URL || 'https://api.auraxpay.net/v1').replace(/\/$/, '');
const AURAXPAY_API_KEY = process.env.AURAXPAY_API_KEY;
const AURAXPAY_WEBHOOK_SECRET = process.env.AURAXPAY_WEBHOOK_SECRET;

const getAuraxPayRequestHeaders = () => ({
  'Content-Type': 'application/json',
  'x-api-key': AURAXPAY_API_KEY,
  Accept: 'application/json',
});

// NOTE: Do NOT include bare `SUCCESS` / `OK` — Aurax often returns those for
// “STK/query accepted” while paymentStatus is still PENDING. Real money uses
// COMPLETED / SUCCESSFUL / COLLECTED / payment.completed events.
const AURAX_WEBHOOK_PAID_STATUSES = new Set([
  'SUCCESSFUL', 'COMPLETED', 'PAID', 'PAID_OUT', 'COMPLETE', 'SUCCEEDED',
  'APPROVED', 'CONFIRMED', 'SETTLED', 'COLLECTED', 'PAYMENT_COMPLETED',
  'TRANSACTION_SUCCESS', 'PAYMENT_SUCCESS', 'CAPTURED', 'DONE', 'PAYMENT_SUCCESSFUL',
  'TXN_SUCCESS', 'DEBITED', 'MONEY_RECEIVED', 'RECEIVED', 'FUNDED', 'CLEARED',
  'PAYMENT_RECEIVED', 'TRANSACTION_COMPLETED', 'TRX_SUCCESS', 'SUCCESSFULLY',
]);

const AURAX_EXPLICIT_UNPAID_STATUSES = new Set([
  'PENDING', 'PROCESSING', 'INITIATED', 'WAITING', 'QUEUED',
  'CREATED', 'OPEN', 'SENT', 'STK_SENT', 'PROMPT_SENT', 'IN_PROGRESS', 'UNKNOWN',
]);

const ensureAuraxPayConfigured = () => {
  if (!AURAXPAY_API_KEY) {
    throw new Error('Aurax Pay API key (AURAXPAY_API_KEY) is not configured on the server');
  }
};
const SONICPESA_API_BASE = 'https://api.sonicpesa.com/api/v1';
const SONICPESA_API_KEY = process.env.SONICPESA_API_KEY;
const SONICPESA_SECRET_KEY =
  process.env.SONICPESA_SECRET_KEY || process.env.SONICPESA_API_SECRET || process.env.SONICPESA_SECRETE_KEY;
const SONICPESA_WEBHOOK_SECRET = process.env.SONICPESA_WEBHOOK_SECRET;

const getSonicPesaRequestHeaders = () => {
  const headers = {
    'Content-Type': 'application/json',
    'X-API-KEY': SONICPESA_API_KEY,
    Accept: 'application/json',
  };
  if (SONICPESA_SECRET_KEY) {
    // Payout docs name this X-API-SECRET. Older dashboard labels are kept too.
    headers['X-API-SECRET'] = SONICPESA_SECRET_KEY;
    headers['X-SECRET-KEY'] = SONICPESA_SECRET_KEY;
    headers['X-SECRETE-KEY'] = SONICPESA_SECRET_KEY;
  }
  return headers;
};

// Wallet/debit statuses on `payment_status` (NOT the API envelope `status: success`).
const SONIC_WEBHOOK_PAID_STATUSES = new Set([
  'SUCCESS', 'SUCCESSFUL', 'COMPLETED', 'PAID', 'PAID_OUT', 'COMPLETE', 'SUCCEEDED', 'APPROVED',
  'CONFIRMED', 'SETTLED', 'COLLECTED', 'PAYMENT_COMPLETED', 'TRANSACTION_SUCCESS', 'PAYMENT_SUCCESS',
  'TXN_SUCCESS', 'DEBITED', 'MONEY_RECEIVED', 'RECEIVED', 'FUNDED', 'CLEARED',
  'PAYMENT_RECEIVED', 'TRANSACTION_COMPLETED', 'TRX_SUCCESS', 'PAYMENT_SUCCESSFUL',
]);

const SONIC_EXPLICIT_UNPAID_STATUSES = new Set([
  'PENDING', 'PROCESSING', 'INITIATED', 'WAITING', 'QUEUED',
  'CREATED', 'OPEN', 'SENT', 'STK_SENT', 'PROMPT_SENT', 'IN_PROGRESS', 'INPROGRESS', 'UNKNOWN',
]);

/** HTTP/API envelope only — create_order and order_status both return status:"success" before PIN. */
const SONIC_API_ENVELOPE_STATUSES = new Set(['SUCCESS', 'OK', 'ERROR', 'FAIL']);

const ensureSonicPesaConfigured = () => {
  if (!SONICPESA_API_KEY) {
    throw new Error('SONICPESA API key (SONICPESA_API_KEY) is not configured on the server');
  }
};

const getAppSettingValue = async (key, defaultValue = null) => {
  const result = await query('SELECT value FROM app_settings WHERE key = $1 LIMIT 1', [key]);
  if (result.rows.length === 0) return defaultValue;
  return result.rows[0].value;
};

const normalizeStoredPaymentProvider = (raw) => {
  if (typeof raw !== 'string' || !raw.trim()) return null;
  const compact = raw.toLowerCase().trim().replace(/[^a-z0-9]/g, '');
  if (compact === 'sonicpesa') return PAYMENT_PROVIDERS.SONICPESA;
  if (compact === 'aurax' || compact === 'auraxpay') return PAYMENT_PROVIDERS.AURAX;
  // Legacy admin value — treat former Zeno selection as Aurax.
  if (compact === 'zeno' || compact === 'zenopay') return PAYMENT_PROVIDERS.AURAX;
  return null;
};

/** New checkouts are SonicPesa only (M-Pesa, Airtel Money, Mixx by Yas, HaloPesa). */
const getSelectedPaymentProvider = async () => PAYMENT_PROVIDERS.SONICPESA;

/** Aurax is not used for new prompts. Older Aurax rows can still be polled by their stored provider. */
const isSonicAuraxFallbackAllowed = () => false;

const paymentRefWhereSql = 'provider_ref = $1 OR gateway_ref = $1';

const getPaymentProviderForOrder = async (orderId) => {
  const result = await query(
    `SELECT payment_provider FROM subscription_payments WHERE ${paymentRefWhereSql} LIMIT 1`,
    [orderId],
  );
  if (result.rows.length === 0) return null;
  return result.rows[0].payment_provider || null;
};

/** Resolve a payment row by client ref, gateway ref, or webhook metadata ids. */
const findPaymentRowByRefs = async (refs) => {
  const unique = [...new Set(
    (refs || []).map((r) => String(r || '').trim()).filter(Boolean),
  )];
  if (!unique.length) return null;
  const result = await query(
    `SELECT id, user_id, plan, amount_cents, currency, status, payment_provider, provider_ref, gateway_ref
       FROM subscription_payments
      WHERE provider_ref = ANY($1::text[]) OR gateway_ref = ANY($1::text[])
      ORDER BY CASE WHEN status = 'pending' THEN 0 ELSE 1 END, id DESC
      LIMIT 1`,
    [unique],
  );
  return result.rows[0] || null;
};

const rollbackPendingPaymentByRef = async (providerRef, paymentProvider) => {
  if (!providerRef) return;
  await query(
    `DELETE FROM subscription_payments
      WHERE provider_ref = $1 AND status = 'pending' AND payment_provider = $2`,
    [providerRef, paymentProvider],
  );
};

/**
 * Atomically reserve one short-lived prompt slot per account + phone. The
 * database lock is released before the gateway call, so duplicate taps cannot
 * create duplicate prompts even with more than one backend instance.
 */
const reserveSonicPaymentStart = async ({
  userId,
  buyerPhone,
  orderId,
  plan,
  amount,
  replaceRecent = false,
}) => {
  const client = await pool.connect();
  const lockKey = `payment-start:${userId}:${buyerPhone}`;
  try {
    await client.query('BEGIN');
    await client.query('SELECT pg_advisory_xact_lock(hashtext($1))', [lockKey]);
    const existing = await client.query(
      `SELECT provider_ref, gateway_ref, amount_cents, payment_provider
         FROM subscription_payments
        WHERE user_id = $1
          AND buyer_phone = $2
          AND status = 'pending'
          AND (
            created_at > NOW() - INTERVAL '45 seconds'
            OR (
              gateway_ref = '__dispatching__'
              AND created_at > NOW() - INTERVAL '90 seconds'
            )
          )
        ORDER BY created_at DESC
        LIMIT 1`,
      [userId, buyerPhone],
    );
    if (existing.rows[0]) {
      const dispatching = existing.rows[0].gateway_ref === '__dispatching__';
      // A second tap while Sonic is still being called must wait.
      // An explicit resend of a prompt that already left is a new order.
      if (!replaceRecent || dispatching) {
        await client.query('COMMIT');
        return { existing: existing.rows[0] };
      }
    }
    await client.query(
      `INSERT INTO subscription_payments
         (user_id, plan, amount_cents, currency, status, provider_ref, gateway_ref, payment_provider, buyer_phone)
       VALUES ($1,$2,$3,'TZS','pending',$4,'__dispatching__',$5,$6)`,
      [userId, plan, amount, orderId, PAYMENT_PROVIDERS.SONICPESA, buyerPhone],
    );
    await client.query('COMMIT');
    return { reserved: true };
  } catch (error) {
    await client.query('ROLLBACK').catch(() => {});
    throw error;
  } finally {
    client.release();
  }
};

/** Aurax refs: UUID v4 or AXP-XXXXXXXX. Legacy Zeno refs `${user_id}_${epochMs}` route to Aurax. */
const isLikelyAuraxOrderRef = (orderId) => {
  const s = String(orderId || '').trim();
  if (/^AXP-[A-Z0-9]+$/i.test(s)) return true;
  if (/^\d+_\d{10,}$/.test(s)) return true;
  return /^[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i.test(s);
};

/**
 * Routing rules (EaAdmin → app_settings.payment_provider):
 * - New payments: handlePaymentStart() uses ONLY getSelectedPaymentProvider() — never the URL path name.
 * - Status polling: prefer the payment row's payment_provider (set at start) so an admin toggle mid-checkout
 *   does not move an in-flight order to the wrong gateway.
 */
const resolveGatewayForOrderId = async (orderId) => {
  const selected = await getSelectedPaymentProvider();
  const fromRow = normalizeStoredPaymentProvider(await getPaymentProviderForOrder(orderId));
  if (fromRow) return fromRow;
  if (selected === PAYMENT_PROVIDERS.SONICPESA) {
    return PAYMENT_PROVIDERS.SONICPESA;
  }
  if (isLikelyAuraxOrderRef(orderId)) {
    return PAYMENT_PROVIDERS.AURAX;
  }
  return selected;
};

const TZ_VALID_PREFIXES = [
  '061', '062', '063', '065', '066', '067', '068', '069', '070', '071', '074', '075', '076', '077', '078', '079',
];

/**
 * Normalize any accepted TZ input to canonical local 0… (9 digits after 0).
 * Rejects non-Tanzania international numbers.
 */
const normalizePhoneToLocal0 = (rawPhone, { allowUnknownPrefix = false } = {}) => {
  let normalizedPhone = String(rawPhone || '').replace(/[\s\-()]/g, '');
  if (normalizedPhone.startsWith('+') && !normalizedPhone.startsWith('+255')) {
    return {
      error:
        'Malipo yanatumwa kwa nambari za simu za Tanzania pekee. Tumia muundo wa ndani unaoanza na 0 (mfano 0712345678).',
    };
  }
  if (normalizedPhone.startsWith('00') && !normalizedPhone.startsWith('00255')) {
    return {
      error:
        'Malipo yanatumwa kwa nambari za simu za Tanzania pekee. Tumia muundo wa ndani unaoanza na 0 (mfano 0712345678).',
    };
  }
  if (normalizedPhone.startsWith('+255')) {
    normalizedPhone = `0${normalizedPhone.slice(4)}`;
  } else if (normalizedPhone.startsWith('00255')) {
    normalizedPhone = `0${normalizedPhone.slice(5)}`;
  } else if (normalizedPhone.startsWith('255') && normalizedPhone.length >= 12) {
    normalizedPhone = `0${normalizedPhone.slice(3)}`;
  }
  if (/^[1-9]\d{8}$/.test(normalizedPhone)) {
    normalizedPhone = `0${normalizedPhone}`;
  }
  if (!/^\d+$/.test(normalizedPhone)) {
    return {
      error:
        'Nambari ya simu lazima iwe nambari ya Tanzania tu: anza kwa 0 (mfano 0712345678).',
    };
  }
  const isValidFormat = /^0[0-9]{8,9}$/.test(normalizedPhone);
  const hasValidPrefix =
    TZ_VALID_PREFIXES.some((prefix) => normalizedPhone.startsWith(prefix)) ||
    isKnownPrefixSync(normalizedPhone) ||
    (allowUnknownPrefix && /^0[67]\d{8}$/.test(normalizedPhone));
  if (!isValidFormat || !hasValidPrefix) {
    return {
      error:
        'Nambari si sahihi. Tumia nambari ya Tanzania: 066/074–076/079 (M-Pesa), 068/069/078 (Airtel), 065/067/070/071/077 (Mixx), 061–063 (HaloPesa).',
    };
  }
  return { local: normalizedPhone };
};

/** Canonical storage + user-facing + ZenoPay: local 0… (e.g. 0631234567). */
const formatBuyerPhoneLocal = (local0) => {
  const norm = normalizePhoneToLocal0(local0);
  if (norm.local) return norm.local;
  const p = String(local0 || '').trim();
  return p.startsWith('0') ? p : p;
};

/**
 * SonicPesa API requires country code 255… (docs); users still type 0… in the app.
 * DB `buyer_phone` stays local — only the create_order payload uses 255….
 */
const formatPhoneForSonicPesaApi = (local0) => {
  // Official create_order: buyer_phone is 255 + 9 digits, e.g. 255746033524.
  const local = formatBuyerPhoneLocal(local0);
  if (!/^0[67]\d{8}$/.test(local)) return '';
  return `255${local.slice(1)}`;
};

const isAirtelLocalPhone = (local0) => {
  const p = String(local0 || '');
  return p.startsWith('068') || p.startsWith('069') || p.startsWith('078');
};

const isTigoLocalPhone = (local0) => {
  const p = String(local0 || '');
  return p.startsWith('065') || p.startsWith('067') || p.startsWith('070') || p.startsWith('071') || p.startsWith('077');
};

const isVodacomLocalPhone = (local0) => {
  const p = String(local0 || '');
  return p.startsWith('066') || p.startsWith('074') || p.startsWith('075') || p.startsWith('076') || p.startsWith('079');
};

const sonicPhoneCandidatesForApi = (normalizedPhone) => {
  const api255 = formatPhoneForSonicPesaApi(normalizedPhone);
  // Official SonicPesa create_order uses one 255… MSISDN for every wallet.
  // A second format on the same tap makes the phone answer "too many attempts".
  return api255 ? [api255] : [];
};

/** This SIM already has a USSD session. A crowded API is not this case. */
const isGatewayAttemptLimitMessage = (rawMessage, rawCode) =>
  isPhoneUssdBusyMessage(rawMessage, rawCode);

const sonicBuyerNameForApi = (rawName, externalId) => {
  const name = String(rawName || '').trim();
  if (name.length >= 2 && /[a-zA-Z]/.test(name) && !/^[0-9a-f-]{20,}$/i.test(name)) {
    return name.slice(0, 80);
  }
  const ext = String(externalId || '').trim();
  if (ext && /[a-zA-Z]/.test(ext) && !/^[0-9a-f-]{20,}$/i.test(ext)) return ext.slice(0, 80);
  return 'EaMax Customer';
};

const sonicBuyerEmailForApi = (rawEmail, externalId) => {
  const email = String(rawEmail || '').trim();
  if (/^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(email) && !email.toLowerCase().endsWith('@eamax.app')) {
    return email.slice(0, 120);
  }
  if (/^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(email)) return email.slice(0, 120);
  const id = String(externalId || 'customer').replace(/[^a-zA-Z0-9._-]/g, '').slice(0, 32) || 'customer';
  return `${id}@eamax.app`;
};

const sonicOrderIdFromPayload = (sonicData) => String(
  sonicData?.data?.order_id ?? sonicData?.data?.orderId ?? sonicData?.order_id ?? sonicData?.orderId ?? '',
).trim();

/** True when SonicPesa actually dispatched Push USSD (not merely created an unpaid order). */
const isSonicUssdPushSent = (sonicData) => {
  if (!sonicData || typeof sonicData !== 'object') return false;
  const msg = String(sonicData.message || sonicData.error || '');
  const code = sonicData.resultcode || sonicData.code;
  if (isSonicPaymentSendFailure(msg, code)) return false;
  if (/push ussd|ussd sent|sent to your phone|sent to the customer|prompt sent|check your phone/i.test(msg)) {
    return true;
  }
  const nest = pickSonicNestedData(sonicData);
  const msisdn = String(nest?.msisdn || nest?.phone || nest?.buyer_phone || sonicData.msisdn || '').replace(/\D/g, '');
  if (msisdn.length >= 9) return true;
  const channel = String(nest?.channel || sonicData.channel || '').trim();
  if (channel && channel.toLowerCase() !== 'null') return true;
  // Official copy is "Payment order created successfully! Push USSD sent to your phone."
  // "Order created" alone, with no msisdn and no push sentence, did not dispatch USSD.
  return false;
};

const isSonicInitiateSuccess = (sonicData, httpResponse) => {
  if (!sonicData || typeof sonicData !== 'object') return false;
  const orderId = String(
    sonicData.data?.order_id ?? sonicData.data?.orderId ?? sonicData.order_id ?? sonicData.orderId ?? '',
  ).trim();
  if (!orderId) return false;
  const st = String(sonicData.status || '').toLowerCase().trim();
  if (st === 'error' || st === 'fail' || st === 'failed') return false;
  if (httpResponse && httpResponse.ok === false && Number(httpResponse.status) >= 400) return false;
  if (st === 'success' || sonicData.success === true) return true;
  if (httpResponse?.ok) return true;
  return st !== 'error';
};

/** Sonic result codes / messages where Push USSD was not delivered. 9009/90009 are low balance, not a missed prompt. */
const SONIC_STK_FAILURE_CODES = new Set([
  '9012', '999', '103', '500', '502', '503', '504', '408', '429',
]);

const isSonicPaymentSendFailure = (rawMessage, rawCode) => {
  const msg = String(rawMessage || '').trim();
  const code = String(rawCode ?? '').trim();
  const combined = `${msg} ${code}`.toLowerCase();
  if (code && SONIC_STK_FAILURE_CODES.has(code)) return true;
  if (/^general system error/i.test(msg)) return true;
  if (/\b9012\b|\b999\b/.test(combined)) return true;
  if (/\bambiguous\b|\bfail\b|\berror\b/.test(combined) && /upstream|system|ussd|push|send|reponse|response/i.test(combined)) {
    return true;
  }
  return (
    /hayajatumika|malipo hayajatumika|hayajaweza kutumika|malipo hayajaweza kutumika|hayajaweza kutuma/i.test(
      combined,
    ) ||
    /not sent|could not send|push failed|failed to send|unable to send|cannot send|was not sent/i.test(
      combined,
    ) ||
    /no reponse from upstream|no response from upstream|upstream system|upstream/i.test(combined) ||
    /rejecting.*ussd|ongoing ussd|ussd session/i.test(combined)
  );
};

const isHalotelLocalPhone = (local0) => {
  const p = String(local0 || '');
  return p.startsWith('061') || p.startsWith('062') || p.startsWith('063');
};

const sonicNetworkKey = (local0) => {
  if (isHalotelLocalPhone(local0)) return 'halopesa';
  if (isAirtelLocalPhone(local0)) return 'airtel';
  if (isTigoLocalPhone(local0)) return 'tigo';
  if (isVodacomLocalPhone(local0)) return 'mpesa';
  return learnedNetworkSync(local0) || 'mobile';
};

const sonicNetworkLabel = (local0) => {
  const key = sonicNetworkKey(local0);
  if (key === 'halopesa') return 'HaloPesa';
  if (key === 'airtel') return 'Airtel Money';
  if (key === 'tigo') return 'Mixx by Yas';
  if (key === 'mpesa') return 'M-Pesa';
  return 'Mobile Money';
};

const sonicCheckoutPrompt = (local0, amount) => {
  const amt = Math.round(Number(amount));
  const money = Number.isFinite(amt) && amt > 0 ? `Tsh ${amt.toLocaleString('en-US')}` : '';
  const moneyBit = money ? ` la ${money}` : '';
  return `Ombi${moneyBit} la ${sonicNetworkLabel(local0)} limetumwa kwenye simu yako. Ingiza PIN ili kuthibitisha. Premium itafunguliwa pindi malipo yatakapothibitishwa.`;
};

const isSonicInvalidMsisdnRejection = (sonicData, httpStatus) => {
  const msg = String(sonicData?.message || sonicData?.error || '');
  const code = sonicData?.resultcode || sonicData?.code;
  if (isGatewayAttemptLimitMessage(msg, code)) return false;
  if (isSonicPaymentSendFailure(msg, code)) return false;
  const combined = `${msg} ${code}`.toLowerCase();
  return (
    Number(httpStatus) === 422 ||
    /invalid (phone|msisdn|mobile|buyer_phone)|buyer_phone|wrong phone|phone format|nambari ya simu/i.test(combined)
  );
};

const mapSonicInitiateUserError = (localPhone, rawMessage, rawCode) => {
  const code = String(rawCode ?? '').trim();
  const msg = String(rawMessage || '').trim();
  if (isGatewayAttemptLimitMessage(msg, code)) {
    return 'Utapokea ujumbe kukamilisha malipo kwenye namba uliyoiandika.';
  }
  const combined = `${msg} ${code}`.toLowerCase();
  if (isExplicitGatewayInsufficientReport(msg, combined, code)) {
    return swahiliInitiateInsufficientFromProvider(msg, code);
  }
  if (looksLikeInsufficientBalance(msg, code, combined)) {
    return mapPaymentGatewayUserError(rawMessage, rawCode, { context: 'initiate' });
  }
  if (code === '103' || /ongoing ussd/i.test(msg)) {
    return 'Utapokea ujumbe kukamilisha malipo kwenye namba uliyoiandika.';
  }
  if (isSonicPaymentSendFailure(rawMessage, rawCode)) {
    if (isHalotelLocalPhone(localPhone)) {
      return 'HaloPesa haikupokea ombi. Hakikisha nambari (061–063) ni sahihi, una salio, na hakuna USSD nyingine wazi, kisha jaribu tena.';
    }
    if (isAirtelLocalPhone(localPhone)) {
      return 'Airtel Money haikupokea ombi. Hakikisha nambari (068, 069, 078) ni sahihi, una salio, na hakuna USSD nyingine wazi, kisha jaribu tena.';
    }
    if (isTigoLocalPhone(localPhone)) {
      return 'Mixx by Yas haikupokea ombi. Hakikisha nambari (065, 067, 071, 077) ni sahihi, una salio, na hakuna USSD nyingine wazi, kisha jaribu tena.';
    }
    if (isVodacomLocalPhone(localPhone)) {
      return 'M-Pesa haikupokea ombi. Hakikisha nambari (066, 074–076, 079) ni sahihi, una salio, na hakuna USSD nyingine wazi, kisha jaribu tena.';
    }
    return 'Hatukuweza kutuma ombi la malipo kwenye simu yako. Hakikisha nambari ni sahihi na mtandao wa pesa unafanya kazi, kisha jaribu tena.';
  }
  return mapPaymentGatewayUserError(rawMessage, rawCode, { context: 'initiate' });
};

const router = express.Router();

const AURAX_HTTP_TIMEOUT_MS = Math.min(
  Math.max(Number(process.env.AURAX_HTTP_TIMEOUT_MS) || 9000, 5000),
  20000,
);
/** Status checks must return quickly so a paid PIN unlocks on the next poll. */
const AURAX_POLL_TIMEOUT_MS = Math.min(
  Math.max(Number(process.env.AURAX_POLL_TIMEOUT_MS) || 6000, 4000),
  12000,
);

/**
 * Aurax Pay buyerPhone: E.164 `+255XXXXXXXXX` for every channel (MPESA, TIGO_PESA, AIRTEL_MONEY, HALOPESA).
 * Local `0…` and bare `255…` (no `+`) are rejected by the API.
 * DB `buyer_phone` stays local `0…`.
 */
const formatPhoneForAuraxPayApi = (local0) => {
  const local = formatBuyerPhoneLocal(local0);
  if (local.startsWith('+255')) {
    const national = local.slice(4).replace(/\D/g, '').slice(0, 9);
    return national ? `+255${national}` : local;
  }
  let national = local.replace(/\D/g, '');
  if (national.startsWith('255') && national.length >= 12) {
    national = national.slice(3);
  }
  if (national.startsWith('0')) {
    national = national.slice(1);
  }
  national = national.slice(0, 9);
  return national ? `+255${national}` : local;
};

/** Aurax accepts only +255…; keep a single canonical candidate per MSISDN. */
const auraxPhoneCandidatesForApi = (normalizedPhone) => {
  const e164 = formatPhoneForAuraxPayApi(normalizedPhone);
  return e164.startsWith('+255') && e164.length >= 13 ? [e164] : [];
};

/** Map Tanzanian MSISDN prefix to Aurax channel enum. */
const resolveAuraxChannelFromPhone = (local0) => {
  const p = String(local0 || '');
  if (p.startsWith('061') || p.startsWith('062') || p.startsWith('063')) return 'HALOPESA';
  if (p.startsWith('066') || p.startsWith('074') || p.startsWith('075') || p.startsWith('076') || p.startsWith('079')) return 'MPESA';
  if (p.startsWith('070') || p.startsWith('071') || p.startsWith('065') || p.startsWith('067') || p.startsWith('077')) return 'TIGO_PESA';
  if (p.startsWith('068') || p.startsWith('069') || p.startsWith('078')) return 'AIRTEL_MONEY';
  return 'MPESA';
};

/** Resolve Aurax transaction object from any common envelope (null-safe, all networks). */
const coerceAuraxTransactionObject = (payload) => {
  if (!payload || typeof payload !== 'object') return null;

  const asTx = (value) => {
    if (!value) return null;
    if (typeof value === 'string' || typeof value === 'number') {
      const id = String(value).trim();
      return id ? { id } : null;
    }
    if (typeof value !== 'object' || Array.isArray(value)) return null;
    return value;
  };

  const direct = asTx(payload.transaction);
  if (direct && (direct.id || direct.reference || direct.paymentStatus || direct.payment_status || direct.status)) {
    return direct;
  }

  const data = payload.data;
  if (Array.isArray(data) && data.length) {
    const first = asTx(data[0]?.transaction) || asTx(data[0]);
    if (first) return first;
  } else if (data && typeof data === 'object') {
    const nested = asTx(data.transaction) || asTx(data);
    if (
      nested &&
      (nested.id ||
        nested.reference ||
        nested.paymentStatus ||
        nested.payment_status ||
        nested.status ||
        nested.state ||
        nested.collectionStatus ||
        nested.collection_status)
    ) {
      return nested;
    }
  }

  // Root-level paid payload with explicit null/omitted transaction (seen on some carriers).
  if (
    payload.id ||
    payload.reference ||
    payload.paymentStatus ||
    payload.payment_status ||
    payload.collectionStatus ||
    payload.collection_status
  ) {
    return {
      id: payload.id || payload.reference || undefined,
      reference: payload.reference || payload.id || undefined,
      paymentStatus: payload.paymentStatus || payload.payment_status,
      payment_status: payload.payment_status || payload.paymentStatus,
      status: payload.status,
      state: payload.state,
      collectionStatus: payload.collectionStatus || payload.collection_status,
      metadata: payload.metadata || undefined,
      buyerPhone: payload.buyerPhone || payload.buyer_phone || payload.msisdn,
      amount: payload.amount,
    };
  }

  return direct;
};

const isAuraxInitiateSuccess = (auraxData, httpResponse) => {
  if (!auraxData || typeof auraxData !== 'object') return false;
  const tx = coerceAuraxTransactionObject(auraxData);
  if (auraxData.success === true && tx && (tx.id || tx.reference)) return true;
  if (tx && (tx.id || tx.reference)) return httpResponse?.ok !== false;
  return false;
};

const isRetriableAuraxInitiateFailure = (httpOk, auraxData, httpStatus) => {
  if (httpOk && auraxData?.success === true) return false;
  const combined = `${auraxData?.message || ''} ${auraxData?.error || ''}`.toLowerCase();
  if (isPhoneUssdBusyMessage(combined, '')) return false;
  if (httpStatus === 429 || httpStatus >= 500 || httpStatus === 408) return true;
  return /timeout|temporarily|unavailable|network|upstream|rate limit|too many request/i.test(combined);
};

const initiateAuraxPayment = async ({
  normalizedPhone,
  amountToSend,
  data,
  externalId,
  callbackUrl,
  orderId,
  timeoutMs = AURAX_HTTP_TIMEOUT_MS,
  maxAttempts = 1,
}) => {
  const channel = resolveAuraxChannelFromPhone(normalizedPhone);
  const phoneCandidates = auraxPhoneCandidatesForApi(normalizedPhone);
  const candidates = phoneCandidates.length > 0 ? phoneCandidates : [formatPhoneForAuraxPayApi(normalizedPhone)];
  let last = {
    response: { ok: false, status: 500 },
    auraxData: { success: false, message: 'Failed to start payment request' },
    phoneUsed: candidates[0],
  };

  for (const phoneForAurax of candidates) {
    const payload = {
      amount: amountToSend,
      currency: 'TZS',
      channel,
      buyerPhone: phoneForAurax,
      buyerName: data.name || externalId || 'EaMax User',
      buyerEmail: data.email || 'user@eamax.app',
      description: `EaMax ${data.bundle || 'subscription'}`,
      callbackUrl,
      metadata: {
        orderId,
        externalId,
        bundle: data.bundle || null,
      },
    };

    for (let attempt = 1; attempt <= maxAttempts; attempt += 1) {
      try {
        const { response, data: auraxData } = await gatewayFetchJson(
          `${AURAXPAY_API_BASE}/payments`,
          {
            method: 'POST',
            headers: getAuraxPayRequestHeaders(),
            body: JSON.stringify(payload),
          },
          timeoutMs,
        );
        last = { response, auraxData, phoneUsed: phoneForAurax };
        if (isAuraxInitiateSuccess(auraxData, response)) return last;
        if (
          attempt < maxAttempts &&
          isRetriableAuraxInitiateFailure(response.ok, auraxData, response.status)
        ) {
          console.warn('[AuraxPay] Retrying initiate', { attempt, phone: phoneForAurax, channel });
          continue;
        }
        break;
      } catch (fetchErr) {
        last = {
          response: { ok: false, status: 502 },
          auraxData: { success: false, message: String(fetchErr?.message || fetchErr || 'network') },
          phoneUsed: phoneForAurax,
        };
        if (attempt < maxAttempts) continue;
        break;
      }
    }

    if (isAuraxInitiateSuccess(last.auraxData, last.response)) return last;

    const errText = `${last.auraxData?.message || ''} ${last.auraxData?.error || ''}`.toLowerCase();
    const looksLikePhoneReject =
      /phone|msisdn|mobile|number|invalid.*buyer|buyerphone/i.test(errText) ||
      last.response?.status === 400 ||
      last.response?.status === 422;
    if (looksLikePhoneReject && candidates.length > 1) {
      console.warn('[AuraxPay] Phone format rejected — trying next candidate', {
        tried: phoneForAurax,
        channel,
      });
      continue;
    }
    break;
  }
  return last;
};

const pollAuraxOrderStatus = async (orderId) => {
  try {
    const { response, data: statusData } = await gatewayFetchJson(
      `${AURAXPAY_API_BASE}/payments/${encodeURIComponent(orderId)}`,
      {
        method: 'GET',
        headers: getAuraxPayRequestHeaders(),
      },
      AURAX_POLL_TIMEOUT_MS,
    );
    return { statusResp: response, statusData };
  } catch (fetchErr) {
    return {
      statusResp: { ok: false, status: 502 },
      statusData: { success: false, message: String(fetchErr?.message || fetchErr || 'network') },
    };
  }
};

const extractAuraxPaymentStatus = (statusData) => {
  if (!statusData || typeof statusData !== 'object') return '';
  const tx =
    statusData.transaction && typeof statusData.transaction === 'object' && !Array.isArray(statusData.transaction)
      ? statusData.transaction
      : coerceAuraxTransactionObject(statusData);
  const nestRaw = statusData.data;
  const nest = Array.isArray(nestRaw)
    ? nestRaw[0] && typeof nestRaw[0] === 'object'
      ? nestRaw[0]
      : null
    : nestRaw && typeof nestRaw === 'object'
      ? nestRaw
      : null;
  const nestTx =
    nest?.transaction && typeof nest.transaction === 'object' && !Array.isArray(nest.transaction)
      ? nest.transaction
      : null;
  // Prefer wallet/payment fields over generic status (SUCCESS often means query OK).
  // Include nest.* — Aurax sometimes sends payment_status only under data with transaction:null.
  const paymentCandidates = [
    tx?.paymentStatus,
    tx?.payment_status,
    nestTx?.paymentStatus,
    nestTx?.payment_status,
    nest?.paymentStatus,
    nest?.payment_status,
    statusData.paymentStatus,
    statusData.payment_status,
    tx?.collectionStatus,
    tx?.collection_status,
    nestTx?.collectionStatus,
    nestTx?.collection_status,
    nest?.collectionStatus,
    nest?.collection_status,
    statusData.collectionStatus,
    statusData.collection_status,
  ];
  const genericCandidates = [
    tx?.status,
    tx?.state,
    nestTx?.status,
    nestTx?.state,
    nest?.status,
    nest?.state,
    statusData.status,
    statusData.state,
    tx?.result,
    nestTx?.result,
    nest?.result,
  ];
  const toUpperList = (list) => {
    const out = [];
    for (const c of list) {
      if (c != null && typeof c !== 'object') {
        const s = String(c).toUpperCase().trim();
        if (s) out.push(s);
      }
    }
    return out;
  };
  const paymentFound = toUpperList(paymentCandidates);
  for (const s of paymentFound) {
    // Vodacom/M-Pesa (and some Aurax MPESA settlements) put the wallet debit in
    // paymentStatus as SUCCESS. Map that to SUCCESSFUL so it is treated as paid,
    // while bare envelope status SUCCESS (STK/query ack) stays unpaid below.
    if (s === 'SUCCESS' || isAuraxPaidRaw(s)) return s === 'SUCCESS' ? 'SUCCESSFUL' : s;
  }
  // Explicit unpaid paymentStatus wins over a generic SUCCESS on the envelope.
  if (paymentFound.some((s) => AURAX_EXPLICIT_UNPAID_STATUSES.has(s))) {
    return paymentFound.find((s) => AURAX_EXPLICIT_UNPAID_STATUSES.has(s)) || paymentFound[0] || '';
  }
  const genericFound = toUpperList(genericCandidates);
  for (const s of genericFound) {
    if (isAuraxPaidRaw(s)) return s;
  }
  return paymentFound[0] || genericFound[0] || '';
};

const isAuraxPaidRaw = (rawUpper) => {
  if (!rawUpper) return false;
  const u = String(rawUpper).toUpperCase().trim();
  if (AURAX_EXPLICIT_UNPAID_STATUSES.has(u)) return false;
  // Bare SUCCESS/OK = STK or HTTP ack, not wallet debit.
  if (u === 'SUCCESS' || u === 'OK') return false;
  if (AURAX_WEBHOOK_PAID_STATUSES.has(u)) return true;
  if (/^(SUCCESSFUL|COLLECTED|PAID_OUT|PAYMENT_COMPLETED|TRANSACTION_SUCCESS|PAYMENT_SUCCESS)/.test(u)) {
    return true;
  }
  const lower = u.toLowerCase();
  return lower === 'successful' || lower === 'true' || lower === '1';
};

/** Normalize poll/webhook payloads so transaction lives at a consistent path (null-safe). */
const normalizeAuraxStatusPayload = (statusData) => {
  if (!statusData || typeof statusData !== 'object') return statusData;
  const tx = coerceAuraxTransactionObject(statusData);
  if (!tx) return statusData;
  // Preserve existing object transaction when present; otherwise synthesize from null/alt shapes.
  if (statusData.transaction && typeof statusData.transaction === 'object' && !Array.isArray(statusData.transaction)) {
    return {
      ...statusData,
      transaction: {
        ...tx,
        ...statusData.transaction,
        metadata: statusData.transaction.metadata || tx.metadata || statusData.metadata,
      },
    };
  }
  return { ...statusData, transaction: tx };
};

/** True for boolean / numeric / string "paid" flags used by some carrier payloads. */
const isTruthyPaidFlag = (value) => {
  if (value === true || value === 1) return true;
  if (typeof value === 'string') {
    const s = value.trim().toLowerCase();
    return s === 'true' || s === '1' || s === 'yes' || s === 'paid' || s === 'completed';
  }
  return false;
};

/** M-Pesa / Tigo / Airtel often return resultCode 0 (or "00") when the wallet debit succeeded. */
const isGatewaySuccessResultCode = (value) => {
  if (value == null || value === '') return false;
  const s = String(value).trim();
  return s === '0' || s === '00' || s === '000' || s === '200';
};

const evaluateAuraxOrderStatusForApply = (statusData) => {
  const normalized = normalizeAuraxStatusPayload(statusData);
  const tx =
    normalized?.transaction && typeof normalized.transaction === 'object'
      ? normalized.transaction
      : null;
  const nestRaw = normalized?.data;
  const nest = Array.isArray(nestRaw)
    ? nestRaw[0] && typeof nestRaw[0] === 'object'
      ? nestRaw[0]
      : null
    : nestRaw && typeof nestRaw === 'object'
      ? nestRaw
      : null;
  const rawStatus = extractAuraxPaymentStatus(normalized);
  let isCompleted = isAuraxPaidRaw(rawStatus);
  // Do not treat envelope success:true + status SUCCESS as paid — that is often
  // "request accepted". Only trust explicit payment fields / completion events.
  if (!isCompleted && normalized?.success === true) {
    const nested = extractAuraxPaymentStatus({ transaction: tx, data: normalized.data });
    if (isAuraxPaidRaw(nested)) isCompleted = true;
  }
  const ev = String(normalized?.event || normalized?.type || '').toLowerCase().trim();
  if (!isCompleted && ev) {
    isCompleted =
      ev === 'payment.completed' ||
      ev === 'payment.success' ||
      ev === 'payment_completed' ||
      ev === 'transaction.completed' ||
      ev === 'collection.completed' ||
      ev === 'payment.successful' ||
      ev === 'charge.succeeded' ||
      ev === 'payment.paid' ||
      ev === 'stk.success' ||
      ev.endsWith('.completed') ||
      ev.endsWith('.successful');
  }
  // Explicit paid flags (Halotel / Airtel / Tigo variants via Aurax).
  if (!isCompleted) {
    const flagSources = [normalized, tx, nest, tx?.metadata, nest?.metadata, normalized?.metadata];
    for (const obj of flagSources) {
      if (!obj || typeof obj !== 'object') continue;
      if (
        isTruthyPaidFlag(obj.paid) ||
        isTruthyPaidFlag(obj.isPaid) ||
        isTruthyPaidFlag(obj.is_paid) ||
        isTruthyPaidFlag(obj.paymentCompleted) ||
        isTruthyPaidFlag(obj.payment_completed)
      ) {
        isCompleted = true;
        break;
      }
      if (
        isGatewaySuccessResultCode(obj.resultCode) ||
        isGatewaySuccessResultCode(obj.result_code) ||
        isGatewaySuccessResultCode(obj.ResultCode) ||
        isGatewaySuccessResultCode(obj.responseCode) ||
        isGatewaySuccessResultCode(obj.response_code)
      ) {
        // Only treat success codes as paid when payment status is missing or paid.
        // Never unlock on STK-accepted envelopes that still say PENDING/PROCESSING.
        const paymentish = extractAuraxPaymentStatus(normalized);
        if (
          isAuraxPaidRaw(paymentish) ||
          paymentish === 'SUCCESS' ||
          paymentish === 'SUCCESSFUL'
        ) {
          isCompleted = true;
          break;
        }
        if (!paymentish) {
          // Some carriers only return resultCode after debit with no paymentStatus.
          // Require another paid signal (paidAt / event already handled above) or
          // a settlement timestamp so bare STK acks stay unpaid.
          if (obj.paidAt || obj.paid_at || obj.completedAt || obj.completed_at || obj.settledAt || obj.settled_at) {
            isCompleted = true;
            break;
          }
        }
      }
      if (obj.paidAt || obj.paid_at || obj.completedAt || obj.completed_at || obj.settledAt || obj.settled_at) {
        const paymentish = extractAuraxPaymentStatus(normalized);
        if (!paymentish || !AURAX_EXPLICIT_UNPAID_STATUSES.has(paymentish)) {
          isCompleted = true;
          break;
        }
      }
    }
  }
  // Hard guard: terminal failure / no-money must never unlock.
  if (isCompleted && isPaymentTerminalStatus(rawStatus)) {
    isCompleted = false;
  }
  return { isCompleted, rawStatus, transaction: tx || null };
};

const collectAuraxOrderRefs = (payload) => {
  const normalized = normalizeAuraxStatusPayload(payload || {});
  const tx =
    normalized?.transaction && typeof normalized.transaction === 'object'
      ? normalized.transaction
      : null;
  const dataRaw = payload?.data;
  const dataObj = Array.isArray(dataRaw)
    ? dataRaw[0] && typeof dataRaw[0] === 'object'
      ? dataRaw[0]
      : null
    : dataRaw && typeof dataRaw === 'object'
      ? dataRaw
      : null;
  const meta = tx?.metadata || payload?.metadata || dataObj?.metadata || {};
  const refs = new Set();
  for (const v of [
    meta?.orderId,
    meta?.order_id,
    meta?.clientOrderId,
    meta?.client_order_id,
    tx?.orderId,
    tx?.order_id,
    dataObj?.orderId,
    dataObj?.order_id,
    payload?.orderId,
    payload?.order_id,
    tx?.id,
    tx?.reference,
    payload?.id,
    payload?.reference,
    payload?.transactionId,
    payload?.transaction_id,
    dataObj?.id,
    dataObj?.reference,
    dataObj?.transactionId,
    dataObj?.transaction_id,
    meta?.reference,
    typeof payload?.transaction === 'string' ? payload.transaction : null,
  ]) {
    const s = String(v || '').trim();
    if (s && s !== 'null' && s !== 'undefined') refs.add(s);
  }
  return [...refs];
};

/** Collect local-0 / E.164 phone hints from gateway payloads for stuck-payment recovery. */
const collectPaymentPhoneHints = (payload) => {
  const normalized = normalizeAuraxStatusPayload(payload || {});
  const tx =
    normalized?.transaction && typeof normalized.transaction === 'object'
      ? normalized.transaction
      : null;
  const dataRaw = payload?.data;
  const dataObj = Array.isArray(dataRaw)
    ? dataRaw[0] && typeof dataRaw[0] === 'object'
      ? dataRaw[0]
      : null
    : dataRaw && typeof dataRaw === 'object'
      ? dataRaw
      : null;
  const rawPhones = [
    tx?.buyerPhone,
    tx?.buyer_phone,
    tx?.msisdn,
    tx?.phone,
    tx?.customerPhone,
    tx?.customer_phone,
    tx?.customer?.phone,
    tx?.customer?.msisdn,
    tx?.customer?.buyerPhone,
    payload?.buyerPhone,
    payload?.buyer_phone,
    payload?.msisdn,
    payload?.phone,
    payload?.customerPhone,
    payload?.customer?.phone,
    payload?.customer?.msisdn,
    dataObj?.buyerPhone,
    dataObj?.buyer_phone,
    dataObj?.msisdn,
    dataObj?.phone,
    dataObj?.customerPhone,
    dataObj?.customer?.phone,
    dataObj?.customer?.msisdn,
    payload?.metadata?.buyerPhone,
    payload?.metadata?.buyer_phone,
    payload?.metadata?.phone,
    payload?.metadata?.msisdn,
  ];
  const locals = new Set();
  for (const raw of rawPhones) {
    const s = String(raw || '').trim();
    if (!s) continue;
    const norm = normalizePhoneToLocal0(s);
    if (!norm.error && norm.local) locals.add(norm.local);
    const digits = s.replace(/\D/g, '');
    if (digits.length >= 9) {
      const last9 = digits.slice(-9);
      if (last9.length === 9) locals.add(`0${last9}`);
    }
  }
  return [...locals];
};

const collectPaymentAmountHint = (payload) => {
  const normalized = normalizeAuraxStatusPayload(payload || {});
  const tx =
    normalized?.transaction && typeof normalized.transaction === 'object'
      ? normalized.transaction
      : null;
  const dataRaw = payload?.data;
  const dataObj = Array.isArray(dataRaw)
    ? dataRaw[0] && typeof dataRaw[0] === 'object'
      ? dataRaw[0]
      : null
    : dataRaw && typeof dataRaw === 'object'
      ? dataRaw
      : null;
  const candidates = [
    tx?.amount,
    payload?.amount,
    dataObj?.amount,
    tx?.amount_cents,
    payload?.amount_cents,
    dataObj?.amount_cents,
    tx?.value,
    payload?.value,
  ];
  for (const c of candidates) {
    if (c == null || c === '') continue;
    if (typeof c === 'string') {
      const cleaned = c.replace(/,/g, '').replace(/[^\d.]/g, '');
      const n = Number(cleaned);
      if (Number.isFinite(n) && n > 0) return Math.round(n);
      continue;
    }
    const n = Number(c);
    if (Number.isFinite(n) && n > 0) return Math.round(n);
  }
  return null;
};

/**
 * Last-resort match when webhook/poll refs miss DB (null gateway_ref race / missing metadata).
 * Only pending rows from the last 48h — never touches completed/failed history.
 * Prefer exact amount match, then fall back to phone-only (amount mismatches must not block upgrade).
 */
const findPendingPaymentByBuyerHints = async ({ phones = [], amount = null, paymentProvider = null } = {}) => {
  const uniquePhones = [...new Set((phones || []).map((p) => String(p || '').trim()).filter(Boolean))];
  if (!uniquePhones.length) return null;
  const amountNum = Number(amount);
  const hasAmount = Number.isFinite(amountNum) && amountNum > 0;

  const runHintQuery = async (withAmount) => {
    const last9 = [...new Set(
      uniquePhones.map((p) => String(p).replace(/\D/g, '').slice(-9)).filter((d) => d.length === 9),
    )];
    const params = [uniquePhones, last9];
    let sql = `
      SELECT id, user_id, plan, amount_cents, currency, status, payment_provider, provider_ref, gateway_ref, buyer_phone
        FROM subscription_payments
       WHERE status = 'pending'
         AND created_at > NOW() - INTERVAL '7 days'
         AND (
           buyer_phone = ANY($1::text[])
           OR RIGHT(regexp_replace(COALESCE(buyer_phone, ''), '[^0-9]', '', 'g'), 9) = ANY($2::text[])
         )`;
    if (paymentProvider) {
      params.push(paymentProvider);
      sql += ` AND payment_provider = $${params.length}`;
    }
    if (withAmount && hasAmount) {
      params.push(amountNum);
      sql += ` AND amount_cents = $${params.length}`;
    }
    sql += ` ORDER BY created_at DESC LIMIT 1`;
    const result = await query(sql, params);
    return result.rows[0] || null;
  };

  if (hasAmount) {
    const exact = await runHintQuery(true);
    if (exact) return exact;
  }
  return runHintQuery(false);
};

/** Prefer client orderId (provider_ref) over gateway transaction id for completion. */
const pickPreferredAuraxOrderId = (allRefs, payload) => {
  const normalized = normalizeAuraxStatusPayload(payload || {});
  const tx =
    normalized?.transaction && typeof normalized.transaction === 'object'
      ? normalized.transaction
      : null;
  const meta = tx?.metadata || payload?.metadata || payload?.data?.metadata || {};
  const fromMeta = String(meta.orderId || meta.order_id || meta.clientOrderId || meta.client_order_id || '').trim();
  if (fromMeta) return fromMeta;
  const fromPayload = String(payload?.orderId || payload?.order_id || '').trim();
  if (fromPayload) return fromPayload;
  const fromData = String(payload?.data?.orderId || payload?.data?.order_id || '').trim();
  if (fromData) return fromData;
  const clientUuid = (allRefs || []).find((r) => isLikelyAuraxOrderRef(r) && !/^AXP-/i.test(r));
  if (clientUuid) return clientUuid;
  return (allRefs && allRefs[0]) || null;
};

const extractAuraxWebhookOrderAndPaid = (payload) => {
  const allRefs = collectAuraxOrderRefs(payload);
  const orderId = pickPreferredAuraxOrderId(allRefs, payload);
  const { isCompleted, rawStatus } = evaluateAuraxOrderStatusForApply(payload);
  return { orderId, allRefs, paid: isCompleted, raw: rawStatus };
};

/** Apply Aurax completion; poll gateway + phone hints when webhook refs do not match DB yet. */
const tryApplyAuraxCompletedPayment = async (orderId, meta, { altRefs = [] } = {}) => {
  const refs = [...new Set([orderId, ...(altRefs || [])].map((r) => String(r || '').trim()).filter(Boolean))];
  let result = await applyCompletedPayment(orderId, meta, {
    expectedPaymentProvider: PAYMENT_PROVIDERS.AURAX,
    altRefs: refs,
  });
  if (result) return result;

  for (const ref of refs) {
    try {
      const { statusResp, statusData } = await pollAuraxOrderStatus(ref);
      if (!statusResp.ok) continue;
      const { isCompleted, transaction } = evaluateAuraxOrderStatusForApply(statusData);
      if (!isCompleted) continue;
      const pollRefs = collectAuraxOrderRefs(statusData);
      const pollOrderId = pickPreferredAuraxOrderId(pollRefs, statusData) || orderId || ref;
      const pollAltRefs = [...new Set([...refs, ...pollRefs, ref])];
      const gatewayId = String(transaction?.id || transaction?.reference || ref).trim();
      if (gatewayId) {
        const linkTargets = [...new Set([pollOrderId, orderId, ...pollRefs].filter(Boolean))];
        for (const target of linkTargets) {
          await query(
            `UPDATE subscription_payments
                SET gateway_ref = $1
              WHERE (provider_ref = $2 OR gateway_ref = $2)
                AND status = 'pending'
                AND (gateway_ref IS NULL OR gateway_ref = '' OR gateway_ref = $1)`,
            [gatewayId, target],
          ).catch(() => {});
        }
      }
      result = await applyCompletedPayment(pollOrderId, transaction || statusData || meta, {
        expectedPaymentProvider: PAYMENT_PROVIDERS.AURAX,
        altRefs: pollAltRefs,
      });
      if (result) return result;
    } catch (pollErr) {
      console.warn('[AuraxPay] Gateway poll fallback failed for ref:', ref, pollErr?.message || pollErr);
    }
  }

  // Null-transaction / missing metadata: match recent pending by buyer phone + amount.
  try {
    const phones = collectPaymentPhoneHints(meta);
    const amount = collectPaymentAmountHint(meta);
    if (phones.length) {
      const hinted = await findPendingPaymentByBuyerHints({
        phones,
        amount,
        paymentProvider: PAYMENT_PROVIDERS.AURAX,
      });
      if (hinted?.provider_ref) {
        console.warn('[AuraxPay] Recovering paid order via buyer phone hint', {
          provider_ref: hinted.provider_ref,
          phones,
          amount,
        });
        const gatewayId = String(
          coerceAuraxTransactionObject(meta)?.id ||
            coerceAuraxTransactionObject(meta)?.reference ||
            refs[0] ||
            '',
        ).trim();
        if (gatewayId) {
          await query(
            `UPDATE subscription_payments
                SET gateway_ref = $1
              WHERE id = $2 AND status = 'pending'
                AND (gateway_ref IS NULL OR gateway_ref = '')`,
            [gatewayId, hinted.id],
          ).catch(() => {});
        }
        result = await applyCompletedPayment(hinted.provider_ref, meta, {
          expectedPaymentProvider: PAYMENT_PROVIDERS.AURAX,
          altRefs: [...refs, hinted.provider_ref, hinted.gateway_ref].filter(Boolean),
        });
        if (result) return result;
      }
    }
  } catch (hintErr) {
    console.warn('[AuraxPay] Phone-hint recovery failed:', hintErr?.message || hintErr);
  }

  return null;
};

/** Apply Sonic completion; recover via buyer phone when webhook/poll refs miss DB yet. */
const tryApplySonicCompletedPayment = async (orderId, meta, { altRefs = [] } = {}) => {
  const refs = [...new Set([orderId, ...(altRefs || [])].map((r) => String(r || '').trim()).filter(Boolean))];
  const metaObj = meta && typeof meta === 'object' ? meta : {};
  let result = await applyCompletedPayment(orderId, metaObj, {
    expectedPaymentProvider: PAYMENT_PROVIDERS.SONICPESA,
    altRefs: refs,
  });
  if (result) return result;

  try {
    const phones = collectPaymentPhoneHints(metaObj);
    const amount = collectPaymentAmountHint(metaObj);
    if (!phones.length) return null;
    const hinted = await findPendingPaymentByBuyerHints({
      phones,
      amount,
      paymentProvider: PAYMENT_PROVIDERS.SONICPESA,
    });
    if (!hinted?.provider_ref) return null;
    console.warn('[SonicPesa] Recovering paid order via buyer phone hint', {
      provider_ref: hinted.provider_ref,
      phones,
      amount,
    });
    result = await applyCompletedPayment(hinted.provider_ref, metaObj, {
      expectedPaymentProvider: PAYMENT_PROVIDERS.SONICPESA,
      altRefs: [...refs, hinted.provider_ref, hinted.gateway_ref].filter(Boolean),
    });
    return result || null;
  } catch (hintErr) {
    console.warn('[SonicPesa] Phone-hint recovery failed:', hintErr?.message || hintErr);
    return null;
  }
};

const SONIC_CREATE_TIMEOUT_MS = Math.min(
  Math.max(Number(process.env.SONIC_CREATE_TIMEOUT_MS) || 25000, 15000),
  30000,
);
/** order_status should not block premium unlock behind a slow gateway. */
const SONIC_POLL_TIMEOUT_MS = Math.min(
  Math.max(Number(process.env.SONIC_POLL_TIMEOUT_MS) || 6000, 3500),
  12000,
);

const isSonicPaidRaw = (rawUpper) => {
  if (!rawUpper) return false;
  const u = String(rawUpper).toUpperCase().trim();
  if (SONIC_EXPLICIT_UNPAID_STATUSES.has(u)) return false;
  // `OK` is commonly the gateway's request acknowledgement, not proof that a
  // wallet debit completed. Only explicit completed/paid statuses may grant.
  if (u === 'OK') return false;
  if (/^(NOT|UN)[\s_-]/.test(u)) return false;
  if (SONIC_WEBHOOK_PAID_STATUSES.has(u)) return true;
  if (/^(SUCCESSFUL|COLLECTED|PAID_OUT|PAYMENT_COMPLETED|TRANSACTION_SUCCESS)/.test(u)) return true;
  // "COMPLETED SUCCESSFULLY" / "PAYMENT PAID" — whole words only, so UNPAID stays unpaid.
  if (/\b(COMPLETED|SUCCESSFUL|PAID_OUT|SETTLED|COLLECTED)\b/.test(u)) return true;
  if (/\bPAID\b/.test(u)) return true;
  const lower = u.toLowerCase();
  return lower === 'successful';
};

const pickSonicNestedData = (statusData) => {
  if (!statusData || typeof statusData !== 'object') return null;
  const d = statusData.data;
  if (Array.isArray(d) && d.length) {
    return d[0] && typeof d[0] === 'object' ? d[0] : null;
  }
  if (d && typeof d === 'object') return d;
  return null;
};

const pickSonicTransactionObject = (statusData) => {
  if (!statusData || typeof statusData !== 'object') return null;
  const nest = pickSonicNestedData(statusData);
  const tx = statusData.transaction;
  if (tx && typeof tx === 'object' && !Array.isArray(tx)) return tx;
  if (nest?.transaction && typeof nest.transaction === 'object' && !Array.isArray(nest.transaction)) {
    return nest.transaction;
  }
  return null;
};

const sonicNonEmptyStatus = (value) => {
  if (value == null || typeof value === 'object') return '';
  return String(value).toUpperCase().trim();
};

const extractSonicTransid = (statusData) => {
  const nest = pickSonicNestedData(statusData);
  const tx = pickSonicTransactionObject(statusData);
  const raw = nest?.transid ?? tx?.transid ?? statusData?.transid ?? nest?.transaction_id ?? tx?.transaction_id;
  const s = String(raw || '').trim();
  if (!s || s.toLowerCase() === 'null' || s === 'undefined') return '';
  return s;
};

/**
 * Wallet status only. SonicPesa wraps every HTTP call in `{ status: "success" }`
 * (create_order / order_status) while `data.payment_status` stays PENDING until PIN.
 * Never prefer the envelope `status` over `payment_status`.
 *
 * An explicit paid `payment_status` always wins over a sibling `transaction.status`
 * that is still PENDING. That leftover field was leaving successful webhooks pending
 * and blocking the premium grant.
 */
const extractSonicPaymentStatus = (statusData) => {
  if (!statusData || typeof statusData !== 'object') return '';
  const nest = pickSonicNestedData(statusData);
  const tx = pickSonicTransactionObject(statusData);

  const orderStatusData =
    (nest?.order_status_data && typeof nest.order_status_data === 'object' && nest.order_status_data) ||
    (statusData.order_status_data && typeof statusData.order_status_data === 'object' && statusData.order_status_data) ||
    null;
  const explicitWallet = [
    nest?.payment_status,
    nest?.paymentStatus,
    tx?.payment_status,
    tx?.paymentStatus,
    statusData.payment_status,
    statusData.paymentStatus,
    // Some networks only flip the nested wallet snapshot after the PIN.
    orderStatusData?.payment_status,
    orderStatusData?.paymentStatus,
  ]
    .map(sonicNonEmptyStatus)
    .filter(Boolean);

  // A real failure (no money) beats a stale SUCCESS on another field.
  // A paid wallet status beats a sibling that is still PENDING.
  for (const s of explicitWallet) {
    if (isPaymentTerminalStatus(s)) return s;
  }
  for (const s of explicitWallet) {
    if (isSonicPaidRaw(s)) return s;
  }
  for (const s of explicitWallet) {
    if (SONIC_EXPLICIT_UNPAID_STATUSES.has(s)) return s;
  }

  // transaction.status SUCCESS is a real debit when payment_status is absent.
  // Bare SUCCESS on data.status is often a copied HTTP ack — ignore that token only.
  const txState = [tx?.status, tx?.state].map(sonicNonEmptyStatus).filter(Boolean);
  for (const s of txState) {
    if (isSonicPaidRaw(s)) return s;
  }
  const nestedState = [
    nest?.transaction_status,
    statusData.transaction_status,
    nest?.status,
    nest?.state,
    nest?.result,
    tx?.result,
    statusData.result,
  ]
    .map(sonicNonEmptyStatus)
    .filter(Boolean);
  for (const s of nestedState) {
    if (s === 'SUCCESS' || s === 'OK') continue;
    if (isSonicPaidRaw(s)) return s;
  }
  for (const s of [...txState, ...nestedState]) {
    if (isPaymentTerminalStatus(s)) return s;
  }
  if (explicitWallet[0]) return explicitWallet[0];

  // Envelope `status` is not a wallet debit. Only surface it for hard failures.
  const envelope = sonicNonEmptyStatus(statusData.status);
  if (envelope && SONIC_API_ENVELOPE_STATUSES.has(envelope)) return '';
  if (envelope === 'SUCCESS' || envelope === 'OK') return '';
  if (envelope && isPaymentTerminalStatus(envelope)) return envelope;
  return envelope || '';
};

const SONIC_COMPLETION_EVENTS = new Set([
  'payment.success',
  'payment.completed',
  'payment_completed',
  'invoice.paid',
  'charge.succeeded',
  'transaction.completed',
  'payment.successful',
]);

const isSonicCompletionEvent = (ev) => {
  const e = String(ev || '').toLowerCase().trim();
  if (!e || e === 'payment.failed' || e === 'payment.cancelled' || e === 'payment.pending') return false;
  if (SONIC_COMPLETION_EVENTS.has(e)) return true;
  return e.endsWith('.completed') || e.endsWith('.successful');
};

const evaluateSonicOrderStatusForApply = (payload) => {
  const rawStatus = extractSonicPaymentStatus(payload);
  // Failure / no-money always beats a misleading success envelope.
  if (isPaymentTerminalStatus(rawStatus)) {
    return { isCompleted: false, rawStatus };
  }
  // Explicit wallet debit — do not keep scanning sibling PENDING fields.
  if (isSonicPaidRaw(rawStatus)) {
    return { isCompleted: true, rawStatus };
  }
  if (SONIC_EXPLICIT_UNPAID_STATUSES.has(rawStatus)) {
    return { isCompleted: false, rawStatus: rawStatus || 'PENDING' };
  }
  let isCompleted = false;
  const nest = pickSonicNestedData(payload);
  const tx = pickSonicTransactionObject(payload);
  const envelope = sonicNonEmptyStatus(payload?.status);
  const txStatus = sonicNonEmptyStatus(tx?.status);
  const ev = String(payload?.event || payload?.type || '').toLowerCase().trim();

  // Thin debit webhooks: transid + envelope SUCCESS, without nested payment_status.
  // Never treat envelope SUCCESS alone (create_order / order_status ack) as paid.
  if (!isCompleted) {
    const transid = extractSonicTransid(payload);
    if (
      transid &&
      (envelope === 'SUCCESS' || envelope === 'COMPLETED' || envelope === 'PAID' || envelope === 'SUCCESSFUL')
    ) {
      isCompleted = true;
      return { isCompleted: true, rawStatus: envelope };
    }
  }

  // Official SonicPesa webhook: payment.completed + root status SUCCESS (no payment_status field).
  // Reaching this block means the wallet field is missing — not explicitly PENDING.
  // A completion event is the debit notice; do not leave it as a defaulted PENDING.
  if (!isCompleted && isSonicCompletionEvent(ev)) {
    if (isSonicPaidRaw(envelope) || isSonicPaidRaw(txStatus)) {
      return { isCompleted: true, rawStatus: envelope || txStatus || 'COMPLETED' };
    }
    const msisdn = String(payload?.msisdn || nest?.msisdn || nest?.phone || '').trim();
    const amount = Number(payload?.amount ?? nest?.amount);
    if (msisdn || (Number.isFinite(amount) && amount > 0)) {
      return { isCompleted: true, rawStatus: 'COMPLETED' };
    }
    if (
      envelope === 'ERROR' ||
      envelope === 'FAIL' ||
      envelope === 'FAILED' ||
      isPaymentTerminalStatus(envelope)
    ) {
      return { isCompleted: false, rawStatus: envelope };
    }
    return { isCompleted: true, rawStatus: 'COMPLETED' };
  }

  // Poll: wallet debit sometimes appears only on transaction.status (all TZ networks).
  if (!isCompleted && isSonicPaidRaw(txStatus)) {
    const wallet = sonicNonEmptyStatus(nest?.payment_status || nest?.paymentStatus);
    if (!wallet || !SONIC_EXPLICIT_UNPAID_STATUSES.has(wallet)) {
      return { isCompleted: true, rawStatus: txStatus };
    }
  }

  // M-Pesa / Halopesa / Airtel / Tigo: resultCode 0 with SUCCESS or transid.
  if (!isCompleted) {
    const resultCode =
      payload?.resultCode ?? payload?.result_code ?? payload?.ResultCode ?? nest?.resultCode ?? tx?.resultCode;
    if (
      isGatewaySuccessResultCode(resultCode) &&
      (isSonicPaidRaw(envelope) || isSonicPaidRaw(txStatus) || Boolean(extractSonicTransid(payload)))
    ) {
      return { isCompleted: true, rawStatus: envelope || txStatus || 'SUCCESS' };
    }
  }

  return { isCompleted, rawStatus: rawStatus || 'PENDING' };
};

/**
 * Status string the app should see. A confirmed debit is always COMPLETED.
 * Bare envelope SUCCESS/OK (STK accepted, PIN not entered) stays PENDING.
 * This remap must never run on a payload evaluate already marked paid.
 */
const clientFacingSonicPollStatus = (payload) => {
  const { isCompleted, rawStatus } = evaluateSonicOrderStatusForApply(payload);
  if (isCompleted || isSonicPaidRaw(rawStatus)) return 'COMPLETED';
  if (isPaymentTerminalStatus(rawStatus)) {
    return isPaymentCancelledStatus(rawStatus) ? 'CANCELLED' : rawStatus;
  }
  const clientStatus = String(rawStatus || 'PENDING').toUpperCase().trim();
  if (
    clientStatus === 'SUCCESS' ||
    clientStatus === 'OK' ||
    clientStatus === 'INPROGRESS' ||
    clientStatus === 'IN_PROGRESS' ||
    SONIC_EXPLICIT_UNPAID_STATUSES.has(clientStatus)
  ) {
    return 'PENDING';
  }
  return clientStatus || 'PENDING';
};

const gatewayFetchJson = async (url, options = {}, timeoutMs = 8000) => {
  const ms = Math.min(Math.max(Number(timeoutMs) || 8000, 3000), 35000);
  const ac = new AbortController();
  const timer = setTimeout(() => ac.abort(), ms);
  try {
    const response = await fetch(url, { ...options, signal: ac.signal });
    const text = await response.text();
    let data = {};
    try {
      if (text && text.trim()) data = JSON.parse(text);
    } catch (_) {
      data = { status: 'error', message: text ? text.slice(0, 500) : 'Invalid gateway response' };
    }
    return { response, data, text };
  } finally {
    clearTimeout(timer);
  }
};

const allowPaymentTestComplete = () =>
  String(process.env.PAYMENT_ALLOW_TEST_COMPLETE || '').trim() === '1';

const fetchUserPremiumSnapshotForOrder = async (orderId) => {
  const r = await query(
    `SELECT u.id AS user_id
       FROM subscription_payments sp
       JOIN users u ON u.id = sp.user_id
      WHERE sp.provider_ref = $1 OR sp.gateway_ref = $1
      LIMIT 1`,
    [orderId],
  );
  if (r.rows.length === 0) return null;
  return fetchUserPremiumSnapshotByUserId(r.rows[0].user_id);
};

const buildCompletedStatusPayload = async (orderId, rawPayload) => {
  const user = await fetchUserPremiumSnapshotForOrder(orderId);
  return {
    status: 'COMPLETED',
    raw: rawPayload || { data: [{ payment_status: 'COMPLETED' }] },
    ...(user ? { user } : {}),
  };
};

/**
 * Insufficient-balance mapping must stay strict: broad patterns like `salio.*hali` false-positive on
 * Halotel/Sonic messages such as “Salio la akaunti halipo…” (account/state), not low balance.
 * Sonic sometimes appends `90009` without a separator: `...payment90009`.
 */
const extractPoorBalanceCodes = (msg, code, combined) => {
  const bucket = `${String(code || '')} ${String(msg || '')} ${String(combined || '')}`;
  const hits = new Set();
  if (/\b90009\b|payment\s*90009/i.test(bucket)) hits.add('90009');
  if (/\b9009\b/.test(bucket) && !/\b90009\b|payment\s*90009/i.test(bucket)) hits.add('9009');
  if (String(code || '').trim() === '90009') hits.add('90009');
  if (String(code || '').trim() === '9009') hits.add('9009');
  return [...hits];
};

const looksLikeInsufficientBalance = (msg, code, combined) => {
  if (
    /\b(?:not enough|insufficient funds?|insufficient balance|low balance|balance of customer is not enough)\b/i.test(
      combined,
    )
  ) {
    return true;
  }
  if (/\bhaiatoshi\b|\bhalitoshi\b|\bhatoshi\b|\bhaatoshi\b/i.test(combined)) return true;
  if (/\bsalio\s+(?:dogo|chache)\b/i.test(combined)) return true;
  const poorCodes = extractPoorBalanceCodes(msg, code, combined);
  if (poorCodes.length === 0) return false;
  const m = String(msg || '').trim();
  const balanceHint =
    /\b(?:not enough|insufficient funds?|insufficient balance|low balance|balance of customer is not enough|haiatoshi|halitoshi|hatoshi)\b/i.test(
      combined,
    ) || /\b(?:salio|pesa)\b.*\b(?:dogo|chache|kidogo|haitoshi|halitoshi)\b/i.test(combined);
  if (balanceHint || m.length <= 2) return true;
  return false;
};

/** Gateway explicit “not enough balance” wording (initiate) — translate without sounding like a blind app guess. */
const isExplicitGatewayInsufficientReport = (msg, combined, code) => {
  if (/\bbalance of customer is not enough\b/i.test(combined)) return true;
  if (/\binsufficient (?:funds|balance)\b/i.test(combined)) return true;
  if (/\bnot enough (?:money|funds|balance)\b/i.test(combined)) return true;
  if (/\b90009\b|payment\s*90009/i.test(combined)) return true;
  const c = String(code || '').trim();
  if (c === '9009' || c === '90009') return true;
  return false;
};

const swahiliInitiateInsufficientFromProvider = (msg, code) => {
  const codes = extractPoorBalanceCodes(msg, code, `${msg} ${code}`.toLowerCase());
  const codeLabel = codes.includes('90009') ? '90009' : codes.includes('9009') ? '9009' : codes[0] || '';
  const tail = codeLabel ? ` (msimbo ${codeLabel})` : '';
  return (
    `Mtoa huduma wa malipo alikataa ombi kabla ya hatua ya PIN: alisema salio halitoshi kwa kiasi hicho${tail}. ` +
    'Ikiwa una salio la kutosha, jaribu tena baada ya dakika 1–2, au wasiliana na mtoa huduma wa malipo / kampuni ya simu yako.'
  );
};

/** User-facing Swahili text; keeps support logs in server console via raw gateway payloads.
 * @param {{ context?: 'initiate' | 'default' }} [options] — `initiate` = create/start STK (no PIN yet); never imply “salio” from heuristics alone.
 */
const mapPaymentGatewayUserError = (rawMessage, rawCode, options = {}) => {
  const context = options.context === 'initiate' ? 'initiate' : 'default';
  const msg = String(rawMessage || '').trim();
  const code = rawCode != null && rawCode !== '' ? String(rawCode).trim() : '';
  const combined = `${msg} ${code}`.toLowerCase();

  if (looksLikeInsufficientBalance(msg, code, combined)) {
    if (context === 'initiate') {
      if (isExplicitGatewayInsufficientReport(msg, combined, code)) {
        return swahiliInitiateInsufficientFromProvider(msg, code);
      }
      return (
        msg ||
        'Hatukuweza kutuma ombi la malipo kwenye mtandao wa simu. Hakikisha namba ni sahihi na mtandao unaendana na malipo, kisha jaribu tena.'
      );
    }
    return 'Salio la wallet yako si la kutosha kwa kiasi hiki. Ongeza pesa kwenye akaunti yako ya simu (M-Pesa, Halopesa, Tigopesa, Airtel Money, n.k.) kisha ujaribu tena.';
  }
  if (isGatewayAttemptLimitMessage(msg, code)) {
    return 'Utapokea ujumbe kukamilisha malipo kwenye namba uliyoiandika.';
  }
  if (
    /upstream|no response from upstream|hayajatumika|malipo hayajatumika|timeout|timed out|could not reach|temporarily unavailable|service unavailable/.test(
      combined,
    ) ||
    /exception.*upstream/i.test(msg) ||
    /\babort(ed)?\b/i.test(msg)
  ) {
    return 'Mtandao wa pesa ulikawia kuthibitisha ombi. Hakikisha una mtandao mzuri wa simu na nambari sahihi ya malipo. Jaribu tena; ikiendelea subiri dakika 2–5 kisha ujaribu.';
  }
  if (/denied|declined|rejected|invalid pin|wrong pin|incorrect pin/i.test(msg)) {
    return 'Muamala haukuidhinishwa kwenye simu. Ingiza PIN tena, au tuma ombi jipya.';
  }
  if (context === 'initiate') {
    return 'Hatukuweza kutuma ombi kwenye simu. Hakikisha nambari ni sahihi, kisha jaribu tena.';
  }
  return 'Malipo hayajaweza kuanza. Jaribu tena baada ya muda mfupi.';
};

/** Gateway ended without pay — stop app polling; only user cancel gets a soft message. */
const PAYMENT_TERMINAL_STATUSES = new Set([
  'FAILED', 'CANCELLED', 'CANCELED', 'REJECTED', 'DECLINED', 'EXPIRED', 'TIMEOUT', 'ERROR', 'VOID',
  'REVERSED', 'CANCEL', 'USERCANCELLED', 'USER_CANCELLED',
  // No-money / wallet reject — never unlock premium.
  'INSUFFICIENT_FUNDS', 'INSUFFICIENT_BALANCE', 'INSUFFICIENT', 'NO_BALANCE', 'NO_FUNDS',
  'LOW_BALANCE', 'BALANCE_TOO_LOW', 'NOT_ENOUGH_BALANCE', 'FUNDS_INSUFFICIENT',
]);

const isPaymentTerminalStatus = (raw) => {
  const u = String(raw || '').toUpperCase().trim();
  if (!u) return false;
  if (PAYMENT_TERMINAL_STATUSES.has(u)) return true;
  if (/INSUFFICIENT|NO[_ ]?BALANCE|NO[_ ]?FUNDS|LOW[_ ]?BALANCE/.test(u)) return true;
  return false;
};

const isPaymentCancelledStatus = (raw) => {
  const u = String(raw || '').toUpperCase().trim().replace(/[\s_-]+/g, '');
  return u === 'CANCELLED' || u === 'CANCELED' || u === 'CANCEL' || u === 'VOID' || u === 'USERCANCELLED';
};

const isInsufficientFundsStatus = (raw) => {
  const u = String(raw || '').toUpperCase().trim();
  return (
    u.includes('INSUFFICIENT') ||
    u.includes('NO_BALANCE') ||
    u.includes('NO_FUNDS') ||
    u.includes('LOW_BALANCE') ||
    u.includes('NOT_ENOUGH')
  );
};

const mapTerminalStatusUserMessage = (raw) => {
  if (isPaymentCancelledStatus(raw)) {
    return 'Mpendwa mteja haujamaliza hatua za malipo.';
  }
  if (isInsufficientFundsStatus(raw)) {
    return 'Hauna salio la kutosha.';
  }
  const u = String(raw || '').toUpperCase().trim();
  if (u === 'EXPIRED' || u === 'TIMEOUT') {
    return 'Muda wa malipo umeisha. Tafadhali tuma ombi jipya na ukamilishe kwenye simu haraka.';
  }
  if (u === 'REJECTED' || u === 'DECLINED') {
    return 'Malipo hayakuidhinishwa kwenye simu. Hakikisha una salio la kutosha kisha ujaribu tena.';
  }
  return 'Malipo hayajakamilika. Jaribu tena baada ya muda mfupi.';
};

const markOrderTerminalIfPending = async (orderId, rawStatus) => {
  if (!isPaymentTerminalStatus(rawStatus)) return;
  await query(
    `UPDATE subscription_payments
        SET status = 'failed'
      WHERE (provider_ref = $1 OR gateway_ref = $1) AND status = 'pending'`,
    [orderId],
  );
};

const isActivePaymentProviderConfigured = (provider) => {
  if (provider === PAYMENT_PROVIDERS.SONICPESA) return Boolean(SONICPESA_API_KEY);
  return Boolean(AURAXPAY_API_KEY);
};

/** Optional legacy escape hatch — disabled unless ALLOW_SONIC_AURAX_FALLBACK=1 on Railway. */
const shouldFallbackSonicToAurax = (rawMessage, rawCode) =>
  isSonicAuraxFallbackAllowed() &&
  !isGatewayAttemptLimitMessage(rawMessage, rawCode) &&
  isSonicPaymentSendFailure(rawMessage, rawCode) &&
  isActivePaymentProviderConfigured(PAYMENT_PROVIDERS.AURAX);

/** The prompt is already on this number. Return that order instead of another push. */
const replyRecentPendingPrompt = async (res, userId, buyerPhoneLocal, options = {}) => {
  const excludedRef = String(options.excludeRef || '').trim();
  const recent = await query(
    `SELECT provider_ref, payment_provider, amount_cents
       FROM subscription_payments
      WHERE user_id = $1
        AND status = 'pending'
        AND created_at > now() - interval '20 minutes'
        AND (
          buyer_phone = $2
          OR right(regexp_replace(COALESCE(buyer_phone, ''), '[^0-9]', '', 'g'), 9)
             = right(regexp_replace($2, '[^0-9]', '', 'g'), 9)
        )
        AND ($3 = '' OR provider_ref <> $3)
      ORDER BY created_at DESC
      LIMIT 1`,
    [userId, buyerPhoneLocal, excludedRef],
  );
  const row = recent.rows[0];
  const orderId = String(row?.provider_ref || '').trim();
  if (!orderId) return false;
  const network = sonicNetworkLabel(buyerPhoneLocal);
  res.json({
    status: 'pending',
    orderId,
    amount: row.amount_cents,
    ussdSent: true,
    message: options.outstanding
      ? 'Utapokea ujumbe kukamilisha malipo kwenye namba uliyoiandika.'
      : sonicCheckoutPrompt(buyerPhoneLocal, row.amount_cents),
    network: sonicNetworkKey(buyerPhoneLocal),
    provider: row.payment_provider || undefined,
    reusedPending: true,
  });
  return true;
};

/**
 * 429/503 mean Sonic turned the order away before touching the phone, so a fresh try is safe.
 * A 502/504 or "timeout" reply can arrive after the USSD was already pushed.
 */
const isSonicRefusedBeforeSend = (response) => {
  const status = Number(response?.status) || 0;
  return status === 429 || status === 503;
};

/**
 * Sonic may already have pushed the prompt (slow reply, or the SIM reports a USSD session that
 * is usually ours). Keep the reservation pending so the paid webhook can settle it by phone +
 * amount, and let the app wait for the PIN instead of firing a duplicate.
 */
const sonicReplyNote = (response, sonicData) => {
  const msg = String(sonicData?.message || sonicData?.error || '').trim();
  const code = String(sonicData?.resultcode || sonicData?.code || '').trim();
  return `http ${Number(response?.status) || 0}${code ? ` code ${code}` : ''}: ${msg || 'no message'}`.slice(0, 300);
};

const replyAwaitingPrompt = async (res, { orderId, amount, planKey, planName, phoneLocal, note }) => {
  console.warn('[SonicPesa] Left waiting for webhook', { orderId, note });
  await query(
    `UPDATE subscription_payments
        SET gateway_ref = '__timeout__',
            gateway_note = $3
      WHERE provider_ref = $1 AND status = 'pending' AND payment_provider = $2`,
    [orderId, PAYMENT_PROVIDERS.SONICPESA, note || null],
  );
  return res.json({
    status: 'pending',
    orderId,
    amount,
    plan: planKey,
    planName: planName || planKey,
    ussdSent: true,
    message: 'Utapokea ujumbe kukamilisha malipo kwenye namba uliyoiandika.',
    network: sonicNetworkKey(phoneLocal),
    provider: PAYMENT_PROVIDERS.SONICPESA,
    activeProvider: PAYMENT_PROVIDERS.SONICPESA,
    phoneBusy: true,
  });
};

const initiateSonicPayment = async ({ normalizedPhone, amountToSend, data, externalId }) => {
  const phoneLocal = formatBuyerPhoneLocal(normalizedPhone);
  const candidates = [...sonicPhoneCandidatesForApi(normalizedPhone)];
  let last = {
    response: { ok: false, status: 500 },
    sonicData: { status: 'error', message: 'Failed to start SonicPesa payment' },
    phoneLocal,
    phoneForSonicApi: candidates[0] || phoneLocal,
    ussdSent: false,
  };
  let lastCreated = null;

  const amount = Math.round(Number(amountToSend));
  const buyer_name = sonicBuyerNameForApi(data.name, externalId);
  const buyer_email = sonicBuyerEmailForApi(data.email, externalId);

  for (const phoneForSonicApi of candidates) {
    const sonicPayload = {
      buyer_email,
      buyer_name,
      buyer_phone: String(phoneForSonicApi),
      amount,
      currency: 'TZS',
    };

    const maxAttempts = 2;
    for (let attempt = 1; attempt <= maxAttempts; attempt += 1) {
      // Sonic can take 15–20s to answer while it pushes the USSD. Waiting longer on the
      // first call beats a second create_order, which the phone rejects as "too many attempts".
      const timeoutMs = attempt === 1 ? 25000 : 12000;
      try {
        const { response, data: sonicData } = await gatewayFetchJson(
          `${SONICPESA_API_BASE}/payment/create_order`,
          {
            method: 'POST',
            headers: getSonicPesaRequestHeaders(),
            body: JSON.stringify(sonicPayload),
          },
          timeoutMs,
        );
        noteSonicThrottle(response);
        const created = isSonicInitiateSuccess(sonicData, response);
        const ussdSent = created && isSonicUssdPushSent(sonicData);
        last = { response, sonicData, phoneLocal, phoneForSonicApi, ussdSent };
        if (ussdSent) {
          console.log('[SonicPesa] Push USSD dispatched:', {
            phoneForSonicApi,
            orderId: sonicData.data?.order_id || sonicData.order_id,
            elapsedHint: 'fast-path',
            attempt,
          });
          return last;
        }
        if (Number(response.status) === 401 || Number(response.status) === 403) {
          console.warn('[SonicPesa] Auth rejected — not retrying other phone formats');
          return last;
        }
        if (created) {
          lastCreated = last;
          // An order id means Sonic accepted this number. Do not push again.
          break;
        }
        const failMsg = sonicData?.message || sonicData?.error;
        const failCode = sonicData?.resultcode || sonicData?.code;
        console.warn('[SonicPesa] create_order attempt failed:', {
          phoneForSonicApi,
          httpStatus: response.status,
          message: failMsg,
          attempt,
        });
        // Only an explicit "not accepted" (429/503) is safe to retry; anything else may
        // already have reached the phone.
        // Sonic's 429 says "Too Many Attempts." — that is our API key being throttled,
        // not the payer's SIM, so it is retried like any other refusal.
        if (attempt < maxAttempts && isSonicRefusedBeforeSend(response)) {
          const waitMs = Math.max(gatewayBusyRetryDelayMs(attempt), Math.min(sonicThrottleRemainingMs(), 4000));
          console.warn('[SonicPesa] gateway busy — retrying this user', { attempt, waitMs });
          await new Promise((resolve) => setTimeout(resolve, waitMs));
          continue;
        }
        if (
          phoneLocal &&
          phoneLocal !== phoneForSonicApi &&
          !candidates.includes(phoneLocal) &&
          isSonicInvalidMsisdnRejection(sonicData, response.status)
        ) {
          console.warn('[SonicPesa] 255 number rejected — one local-format retry', { phoneForSonicApi });
          candidates.push(phoneLocal);
        }
        break;
      } catch (fetchErr) {
        const errText = String(fetchErr?.message || fetchErr || 'network');
        const errCode = String(fetchErr?.cause?.code || fetchErr?.code || '');
        // Connection never opened: nothing reached Sonic, one retry is safe.
        const neverSent = /ECONNREFUSED|ENOTFOUND|EAI_AGAIN/i.test(`${errCode} ${errText}`);
        last = {
          response: { ok: false, status: 502 },
          sonicData: { status: 'error', message: errText },
          phoneLocal,
          phoneForSonicApi,
          ussdSent: false,
          // Timed out / reset mid-flight: Sonic may already be pushing the USSD.
          timedOut: !neverSent,
        };
        if (attempt < maxAttempts && neverSent) {
          const waitMs = gatewayBusyRetryDelayMs(attempt);
          console.warn('[SonicPesa] create_order connect retry', { attempt, waitMs, errCode });
          await new Promise((resolve) => setTimeout(resolve, waitMs));
          continue;
        }
        if (last.timedOut) {
          console.warn('[SonicPesa] create_order timed out — not retrying (prompt may be on the phone)', {
            phoneForSonicApi,
            attempt,
            errText,
          });
          return last;
        }
      }
    }
  }
  return lastCreated || last;
};

// Several pollers (checkout, app watcher, older builds) ask about the same order every
// second or two. One Sonic order_status per order per window keeps our API key from being
// throttled, which would also slow create_order for every payer.
const SONIC_STATUS_SHARE_MS = 4000;
const sonicStatusShared = new Map();

// Sonic throttles per API key ("Too Many Attempts.", HTTP 429). Status checks stand down
// while throttled so the budget is left for create_order, which actually sends the PIN.
let sonicThrottledUntil = 0;

const noteSonicThrottle = (response) => {
  if (Number(response?.status) !== 429) return;
  const retryAfter = Number(response?.headers?.get?.('retry-after'));
  const waitMs = Number.isFinite(retryAfter) && retryAfter > 0 ? Math.min(retryAfter, 120) * 1000 : 30000;
  sonicThrottledUntil = Math.max(sonicThrottledUntil, Date.now() + waitMs);
  console.warn('[SonicPesa] API key throttled — pausing status checks', { waitMs });
};

const sonicThrottleRemainingMs = () => Math.max(0, sonicThrottledUntil - Date.now());

/**
 * Sonic only knows its own "sp_…" order ids. A timed-out checkout keeps our UUID as
 * provider_ref until a webhook links the Sonic id into gateway_ref.
 */
const sonicOrderIdsToPoll = (providerRef, gatewayRef) => {
  const ids = [...new Set([providerRef, gatewayRef].map((v) => String(v || '').trim()).filter(Boolean))];
  const sonicIds = ids.filter((id) => /^sp_/i.test(id));
  if (sonicIds.length) return sonicIds;
  return ids.filter((id) => !id.startsWith('__')).slice(0, 1);
};

const pollSonicOrderStatus = (orderId, timeoutMs = SONIC_POLL_TIMEOUT_MS) => {
  const key = String(orderId || '');
  const now = Date.now();
  if (now < sonicThrottledUntil) {
    return Promise.resolve({
      statusResp: { ok: false, status: 429 },
      statusData: { status: 'error', message: 'Too Many Attempts.' },
    });
  }
  const hit = sonicStatusShared.get(key);
  if (hit && now - hit.at < SONIC_STATUS_SHARE_MS) return hit.promise;
  const promise = fetchSonicOrderStatus(orderId, timeoutMs);
  sonicStatusShared.set(key, { at: now, promise });
  if (sonicStatusShared.size > 2000) {
    for (const [k, v] of sonicStatusShared) {
      if (now - v.at >= SONIC_STATUS_SHARE_MS) sonicStatusShared.delete(k);
    }
  }
  return promise;
};

const fetchSonicOrderStatus = async (orderId, timeoutMs) => {
  try {
    const { response, data: statusData } = await gatewayFetchJson(
      `${SONICPESA_API_BASE}/payment/order_status`,
      {
        method: 'POST',
        headers: getSonicPesaRequestHeaders(),
        body: JSON.stringify({ order_id: orderId }),
      },
      timeoutMs,
    );
    noteSonicThrottle(response);
    return { statusResp: response, statusData };
  } catch (fetchErr) {
    return {
      statusResp: { ok: false, status: 502 },
      statusData: { status: 'error', message: String(fetchErr?.message || fetchErr || 'network') },
    };
  }
};

// Mobile money start: `/start` and legacy `/aurax/start` always open a SonicPesa prompt.
// Aurax is not used for new payments. Status polls still follow the row's stored provider.
async function handlePaymentStart(req, res, next) {
  try {
    const bodySchema = z
      .object({
        externalId: z.string().min(1),
        bundle: z.string().trim().min(1).max(64).optional(),
        promotionId: z.coerce.number().int().positive().optional(),
        amount: z.preprocess((v) => {
          if (v == null || v === '') return undefined;
          const n = Number(String(v).replace(/[, ]/g, ''));
          return Number.isFinite(n) ? Math.round(n) : v;
        }, z.number().int().min(1).optional()),
        phone: z.string().min(9).max(20),
        email: z.string().max(160).optional(),
        name: z.string().max(80).optional(),
        resend: z.boolean().optional(),
        // Payer-chosen wallet; lets prefixes outside the built-in table through and teaches them.
        network: z.string().trim().max(20).optional(),
      })
      .refine((d) => d.promotionId != null || d.bundle != null, {
        message: 'bundle or promotionId required',
      });

    let data;
    try {
      data = bodySchema.parse(req.body);
    } catch (parseErr) {
      console.warn('[Payment] /start rejected body:', parseErr?.message || parseErr);
      return res.status(400).json({
        error: 'Hakiki nambari ya simu na kifurushi, kisha jaribu tena.',
      });
    }

    const networkHint = normalizeNetworkKey(data.network);
    await loadLearnedPrefixVotes();
    // Any 06x/07x mobile number is sent to the gateway (it routes by MSISDN), so brand-new
    // ranges work before we know them. A payer-chosen network only teaches the prefix.
    const phoneNorm = normalizePhoneToLocal0(data.phone, { allowUnknownPrefix: true });
    if (phoneNorm.error) {
      return res.status(400).json({ error: phoneNorm.error });
    }
    const normalizedPhone = phoneNorm.local;
    if (networkHint && !data.resend && !TZ_VALID_PREFIXES.some((p) => normalizedPhone.startsWith(p))) {
      recordPrefixVote(normalizedPhone, networkHint);
    }

    // User lookup and plan list run together so SonicPesa is called on the first round trip.
    const userLookup = query('SELECT id FROM users WHERE external_id = $1', [data.externalId]);
    const plansLookup = data.promotionId ? null : getActivePlans();
    let userRes = await userLookup;
    if (userRes.rows.length === 0) {
      await query(
        `INSERT INTO users (external_id) VALUES ($1)
         ON CONFLICT (external_id) DO NOTHING`,
        [data.externalId],
      );
      userRes = await query('SELECT id FROM users WHERE external_id = $1', [data.externalId]);
    }
    if (userRes.rows.length === 0) {
      return res.status(500).json({ error: 'Could not resolve user for payment' });
    }
    const userId = userRes.rows[0].id;

    let planKey;
    let planName;
    let amountToSend;

    if (data.promotionId) {
      const promoRes = await query(
        `SELECT id, title, type, is_active, offer_kind, offer_amount_tsh,
                offer_original_amount_tsh, offer_period_days, offer_duration_value,
                offer_duration_unit, offer_countdown_minutes, offer_ends_at,
                offer_max_claims, offer_claims_count, target_audience
           FROM promotions WHERE id = $1 LIMIT 1`,
        [data.promotionId],
      );
      if (!promoRes.rows.length) {
        return res.status(404).json({ error: 'Ofa haipatikani' });
      }
      const promo = promoRes.rows[0];
      const promoType = String(promo.type || '').toLowerCase();
      if (promoType !== 'ofa' || promo.is_active !== true) {
        return res.status(400).json({ error: 'Ofa hii imefungwa au si halali' });
      }
      if (normalizeOfferKind(promo.offer_kind) === 'free') {
        return res.status(400).json({ error: 'Hii ni ofa ya bure — bofya Daka Ofa Bure bila malipo' });
      }
      if (isCampaignExpired(promo)) {
        await query(`UPDATE promotions SET is_active = FALSE, updated_at = now() WHERE id = $1`, [promo.id]).catch(() => {});
        return res.status(410).json({ error: 'Muda wa ofa hii umekwisha' });
      }
      const quota = computeOfferQuota(promo);
      if (quota.exhausted) {
        await query(`UPDATE promotions SET is_active = FALSE, updated_at = now() WHERE id = $1`, [promo.id]).catch(() => {});
        return res.status(410).json({ error: 'Nafasi zote za ofa hii zimejaa' });
      }
      const claimedRes = await query(
        `SELECT 1 FROM promotion_claims
          WHERE promotion_id = $1 AND (external_id = $2 OR user_id = $3) LIMIT 1`,
        [promo.id, data.externalId, userId],
      ).catch(() => ({ rows: [] }));
      if (claimedRes.rows.length > 0) {
        return res.status(409).json({ error: 'Tayari umetumia ofa hii' });
      }

      if (!promo.offer_ends_at) {
        const countdownMinutes = Number(promo.offer_countdown_minutes) || 0;
        if (countdownMinutes > 0) {
          const viewRes = await query(
            `SELECT MIN(created_at) AS first_view
               FROM promotion_events
              WHERE promotion_id = $1
                AND external_id = $2
                AND event_type = 'view'`,
            [promo.id, data.externalId],
          );
          const firstView = viewRes.rows[0]?.first_view;
          if (firstView) {
            const end = new Date(new Date(firstView).getTime() + countdownMinutes * 60 * 1000);
            if (!Number.isNaN(end.getTime()) && end < new Date()) {
              return res.status(410).json({ error: 'Muda wa ofa hii umekwisha' });
            }
          }
        }
      }

      const offerAmount = Number(promo.offer_amount_tsh);
      const dur = resolveOfferDuration(promo);
      if (!offerAmount || !dur.value) {
        return res.status(400).json({ error: 'Ofa haijasanidi vizuri' });
      }
      if (data.amount != null && data.amount !== offerAmount) {
        console.warn('[Payment] Offer amount on the phone differs — charging the offer price', {
          promotionId: data.promotionId,
          clientAmount: data.amount,
          charge: offerAmount,
        });
      }
      planKey = buildOfferPlanKey(dur.value, dur.unit, promo.id);
      planName = promo.title || `Ofa (${dur.value} ${dur.unit})`;
      amountToSend = offerAmount;
    } else {
      const plans = await plansLookup;
      const resolved = resolveCheckoutPlan(plans, data.bundle, data.amount);
      if (!resolved) {
        return res.status(400).json({
          error: 'Kifurushi hiki hakipo. Chagua tena muda unaotaka kulipia.',
        });
      }
      if (data.amount != null && data.amount !== resolved.amount) {
        console.warn('[Payment] Client amount differs from plan price — charging the plan', {
          bundle: data.bundle,
          clientAmount: data.amount,
          plan: resolved.slug,
          charge: resolved.amount,
        });
      }
      planKey = resolved.slug;
      planName = resolved.name;
      amountToSend = resolved.amount;
    }

    const orderId = crypto.randomUUID();
    const buyerPhoneLocal = normalizedPhone;
    const reservation = await reserveSonicPaymentStart({
      userId,
      buyerPhone: buyerPhoneLocal,
      orderId,
      plan: planKey,
      amount: amountToSend,
      replaceRecent: data.resend === true,
    });
    if (reservation.existing) {
      return res.json({
        status: 'pending',
        orderId: String(reservation.existing.provider_ref || ''),
        amount: Number(reservation.existing.amount_cents) || amountToSend,
        ussdSent: reservation.existing.gateway_ref !== '__dispatching__',
        dispatching: reservation.existing.gateway_ref === '__dispatching__',
        message: `Ombi la ${sonicNetworkLabel(normalizedPhone)} linaandaliwa. Angalia simu yako na uingize PIN likifika.`,
        network: sonicNetworkKey(normalizedPhone),
        provider: reservation.existing.payment_provider || PAYMENT_PROVIDERS.SONICPESA,
        reusedPending: true,
      });
    }
    console.log('[Backend] Generated payment orderId:', orderId);

    const provider = PAYMENT_PROVIDERS.SONICPESA;

    let providerResponseMessage = 'Request in progress. You will receive a prompt on your phone.';

    const sonicReady = isActivePaymentProviderConfigured(PAYMENT_PROVIDERS.SONICPESA);
    if (!sonicReady) {
      await rollbackPendingPaymentByRef(orderId, PAYMENT_PROVIDERS.SONICPESA);
      return res.status(503).json({
        error: 'SonicPesa haijasanidi kwenye seva. Weka SONICPESA_API_KEY kwenye Railway.',
        activeProvider: PAYMENT_PROVIDERS.SONICPESA,
        configured: false,
      });
    }
    let paymentProviderForRow = PAYMENT_PROVIDERS.SONICPESA;
    let usedAuraxFallbackFromSonic = false;
    let sonicFailureForClient = null;

    if (paymentProviderForRow === PAYMENT_PROVIDERS.SONICPESA) {
      ensureSonicPesaConfigured();
      if (!SONICPESA_SECRET_KEY) {
        console.warn(
          '[SonicPesa] SONICPESA_SECRET_KEY not set — some accounts require X-SECRET-KEY (see SonicPesa dashboard).',
        );
      }

      // eslint-disable-next-line no-console
      console.log('[SonicPesa] Sending payment request:', {
        orderId,
        phoneLocal: normalizedPhone,
        phoneCandidates: sonicPhoneCandidatesForApi(normalizedPhone),
        amount: amountToSend,
        bundle: planKey,
        hasSecretKey: Boolean(SONICPESA_SECRET_KEY),
      });

      let sonicResult;
      try {
        sonicResult = await enqueuePaymentGatewayRequest(() => initiateSonicPayment({
          normalizedPhone,
          amountToSend,
          data,
          externalId: data.externalId,
        }));
      } catch (queueError) {
        await rollbackPendingPaymentByRef(orderId, PAYMENT_PROVIDERS.SONICPESA);
        if (queueError instanceof PaymentGatewayQueueFullError) {
          console.warn('[Payment] Gateway queue full', getPaymentGatewayQueueStats());
          return res.status(503).json({
            error: 'Ombi linatumwa kwenye simu yako. Subiri kidogo.',
            retryable: true,
          });
        }
        throw queueError;
      }
      const { response, sonicData, phoneForSonicApi, ussdSent, timedOut } = sonicResult;

      if (timedOut) {
        // Keep the pending row (buyer phone + amount) so the paid webhook can still match it,
        // and let the app wait for the PIN instead of firing a duplicate prompt.
        await query(
          `UPDATE subscription_payments
              SET gateway_ref = '__timeout__',
                  gateway_note = $3
            WHERE provider_ref = $1 AND status = 'pending' AND payment_provider = $2`,
          [orderId, PAYMENT_PROVIDERS.SONICPESA, `timeout: ${sonicData?.message || 'no reply'}`.slice(0, 300)],
        );
        return res.json({
          status: 'pending',
          orderId,
          amount: amountToSend,
          plan: planKey,
          planName: planName || planKey,
          ussdSent: true,
          message: 'Utapokea ujumbe kukamilisha malipo kwenye namba uliyoiandika.',
          network: sonicNetworkKey(normalizedPhone),
          provider: PAYMENT_PROVIDERS.SONICPESA,
          activeProvider: PAYMENT_PROVIDERS.SONICPESA,
          slowGateway: true,
        });
      }

      // eslint-disable-next-line no-console
      console.log('[SonicPesa] Response:', {
        status: response.status,
        sonicStatus: sonicData?.status,
        phoneForSonicApi,
        ussdSent: Boolean(ussdSent),
        sonicData,
      });

      if (isSonicInitiateSuccess(sonicData, response)) {
        const sonicOrderId = String(
          sonicData.data?.order_id ?? sonicData.data?.orderId ?? sonicData.order_id ?? sonicData.orderId ?? '',
        ).trim();
        const sonicReference = String(
          sonicData.data?.reference ?? sonicData.reference ?? sonicData.data?.reference_id ?? '',
        ).trim();
        const initiateMsg = sonicData.message || sonicData.error || '';
        const initiateCode = sonicData.resultcode || sonicData.code;
        const sendFailed = isSonicPaymentSendFailure(initiateMsg, initiateCode);

        // An order id means Sonic accepted the kifurushi. Always wait for PIN.
        // A nervous gateway message must not turn a created order into a rejection.
        if (sonicOrderId) {
          if (sendFailed) {
            console.warn('[SonicPesa] Order created with a send-failure message — still waiting for PIN', {
              initiateMsg,
              initiateCode,
              amount: amountToSend,
            });
          }
          const linked = await query(
            `UPDATE subscription_payments
                SET provider_ref = $1,
                    gateway_ref = $2
              WHERE provider_ref = $3
                AND status = 'pending'
                AND payment_provider = $4`,
            [
              sonicOrderId,
              sonicReference && sonicReference !== sonicOrderId ? sonicReference : null,
              orderId,
              PAYMENT_PROVIDERS.SONICPESA,
            ],
          );
          if (linked.rowCount !== 1) {
            throw new Error('Could not persist the accepted payment request');
          }
          // Like uhurumax: an accepted order is a prompt on the way, with or without Sonic's
          // "Push USSD sent" sentence. Telling the payer otherwise makes them tap again.
          const pushSent = !sendFailed;
          return res.json({
            status: 'pending',
            orderId: sonicOrderId,
            amount: amountToSend,
            plan: planKey,
            planName: planName || planKey,
            ussdSent: pushSent,
            message: pushSent
              ? sonicCheckoutPrompt(normalizedPhone, amountToSend)
              : 'PIN haijatumwa kwenye simu. Gusa Tuma ombi tena.',
            network: sonicNetworkKey(normalizedPhone),
            provider: PAYMENT_PROVIDERS.SONICPESA,
            activeProvider: PAYMENT_PROVIDERS.SONICPESA,
          });
        }

        sonicFailureForClient = {
          message:
            initiateMsg ||
            (ussdSent ? 'SonicPesa haikutuma ombi la malipo kwenye simu' : 'SonicPesa haikutuma ombi la malipo kwenye simu (hakuna uthibitisho wa USSD)'),
          code: initiateCode,
          sonicData,
        };
        if (isSonicRefusedBeforeSend(response)) {
          await rollbackPendingPaymentByRef(orderId, PAYMENT_PROVIDERS.SONICPESA);
          return res.status(503).json({
            error: 'Mtandao wa malipo una msongamano. Subiri kidogo, kisha jaribu tena.',
            retryable: true,
          });
        }
        if (isGatewayBusyFailure(initiateMsg, initiateCode, response.status) && !isSonicRefusedBeforeSend(response)) {
          return replyAwaitingPrompt(res, {
            orderId,
            amount: amountToSend,
            planKey,
            planName,
            phoneLocal: normalizedPhone,
            note: sonicReplyNote(response, sonicData),
          });
        }
        if (isGatewayBusyFailure(initiateMsg, initiateCode, response.status)) {
          await rollbackPendingPaymentByRef(orderId, PAYMENT_PROVIDERS.SONICPESA);
          return res.status(503).json({
            error: 'Ombi linatumwa kwenye simu yako. Subiri kidogo.',
            retryable: true,
          });
        }
        if (isGatewayAttemptLimitMessage(initiateMsg, initiateCode)) {
          if (await replyRecentPendingPrompt(res, userId, buyerPhoneLocal, { outstanding: true, excludeRef: orderId })) {
            await rollbackPendingPaymentByRef(orderId, PAYMENT_PROVIDERS.SONICPESA);
            return;
          }
          return replyAwaitingPrompt(res, {
            orderId,
            amount: amountToSend,
            planKey,
            planName,
            phoneLocal: normalizedPhone,
            note: sonicReplyNote(response, sonicData),
          });
        } else if (isSonicAuraxFallbackAllowed() && isActivePaymentProviderConfigured(PAYMENT_PROVIDERS.AURAX)) {
          console.warn('[Payment] SonicPesa did not dispatch USSD — falling back to Aurax Pay', {
            phonePrefix: normalizedPhone.slice(0, 3),
            phoneForSonicApi,
            resultcode: initiateCode,
            ussdSent: Boolean(ussdSent),
          });
          paymentProviderForRow = PAYMENT_PROVIDERS.AURAX;
          usedAuraxFallbackFromSonic = true;
        } else {
          await rollbackPendingPaymentByRef(orderId, PAYMENT_PROVIDERS.SONICPESA);
          return res.status(400).json({
            error: mapSonicInitiateUserError(
              normalizedPhone,
              initiateMsg || 'Hatukuweza kutuma ombi la malipo kwenye simu yako.',
              initiateCode,
            ),
          });
        }
      }

      if (!usedAuraxFallbackFromSonic) {
      const rawErr = sonicData.message || sonicData.error || 'Failed to start SonicPesa payment';
      const rawCode = sonicData.resultcode || sonicData.code;
      console.warn('[SonicPesa] Initiate failed:', {
        phoneLocal: normalizedPhone,
        phoneForSonicApi,
        status: response.status,
        message: rawErr,
        resultcode: rawCode,
      });

      sonicFailureForClient = { message: rawErr, code: rawCode, sonicData };

      if (isSonicRefusedBeforeSend(response)) {
        await rollbackPendingPaymentByRef(orderId, PAYMENT_PROVIDERS.SONICPESA);
        return res.status(503).json({
          error: 'Mtandao wa malipo una msongamano. Subiri kidogo, kisha jaribu tena.',
          retryable: true,
        });
      }
      if (isGatewayBusyFailure(rawErr, rawCode, response.status) && !isSonicRefusedBeforeSend(response)) {
        return replyAwaitingPrompt(res, {
          orderId,
          amount: amountToSend,
          planKey,
          planName,
          phoneLocal: normalizedPhone,
          note: sonicReplyNote(response, sonicData),
        });
      }
      if (isGatewayBusyFailure(rawErr, rawCode, response.status)) {
        await rollbackPendingPaymentByRef(orderId, PAYMENT_PROVIDERS.SONICPESA);
        return res.status(503).json({
          error: 'Ombi linatumwa kwenye simu yako. Subiri kidogo.',
          retryable: true,
        });
      }
      if (isGatewayAttemptLimitMessage(rawErr, rawCode)) {
        if (await replyRecentPendingPrompt(res, userId, buyerPhoneLocal, { outstanding: true, excludeRef: orderId })) {
          await rollbackPendingPaymentByRef(orderId, PAYMENT_PROVIDERS.SONICPESA);
          return;
        }
        return replyAwaitingPrompt(res, {
          orderId,
          amount: amountToSend,
          planKey,
          planName,
          phoneLocal: normalizedPhone,
          note: sonicReplyNote(response, sonicData),
        });
      } else if (shouldFallbackSonicToAurax(rawErr, rawCode)) {
        console.warn('[Payment] SonicPesa STK not sent — falling back to Aurax Pay for this payment', {
          phonePrefix: normalizedPhone.slice(0, 3),
          resultcode: rawCode,
        });
        paymentProviderForRow = PAYMENT_PROVIDERS.AURAX;
        usedAuraxFallbackFromSonic = true;
      } else {
        await rollbackPendingPaymentByRef(orderId, PAYMENT_PROVIDERS.SONICPESA);
        return res.status(400).json({
          error: mapSonicInitiateUserError(normalizedPhone, rawErr, rawCode),
        });
      }
      }
    }

    ensureAuraxPayConfigured();

    const callbackUrl =
      process.env.AURAXPAY_WEBHOOK_URL ||
      `${process.env.PUBLIC_BASE_URL || 'https://eamax-production.up.railway.app'}/api/payments/aurax/webhook`;
    console.log(`[Backend] Using Aurax webhook URL: ${callbackUrl}`);

    // Insert pending row BEFORE gateway call (Zeno pattern) — webhooks can arrive quickly.
    await query(
      `INSERT INTO subscription_payments (user_id, plan, amount_cents, currency, status, provider_ref, gateway_ref, payment_provider, buyer_phone)
       VALUES ($1,$2,$3,$4,$5,$6,$7,$8,$9)`,
      [userId, planKey, amountToSend, 'TZS', 'pending', orderId, null, paymentProviderForRow, buyerPhoneLocal],
    );

    const phoneForAurax = formatPhoneForAuraxPayApi(normalizedPhone);
    console.log('[AuraxPay] Sending payment request:', {
      orderId,
      phone: phoneForAurax,
      phoneCandidates: auraxPhoneCandidatesForApi(normalizedPhone),
      channel: resolveAuraxChannelFromPhone(normalizedPhone),
      amount: amountToSend,
      bundle: planKey,
    });

    const { response, auraxData, phoneUsed } = await initiateAuraxPayment({
      orderId,
      normalizedPhone,
      amountToSend,
      data: { ...data, bundle: planKey },
      externalId: data.externalId,
      callbackUrl,
      // One short Aurax attempt after Sonic — a second 20s try keeps the prompt off the phone.
      ...(usedAuraxFallbackFromSonic ? { timeoutMs: AURAX_HTTP_TIMEOUT_MS, maxAttempts: 1 } : {}),
    });

    console.log('[AuraxPay] Response:', {
      status: response.status,
      success: auraxData.success,
      message: auraxData.message,
      transactionId: coerceAuraxTransactionObject(auraxData)?.id || auraxData.transaction?.id || null,
      transactionRef: coerceAuraxTransactionObject(auraxData)?.reference || auraxData.transaction?.reference || null,
      phoneUsed,
    });

    if (!isAuraxInitiateSuccess(auraxData, response)) {
      await rollbackPendingPaymentByRef(orderId, paymentProviderForRow);
      const rawError =
        auraxData.message ||
        auraxData.error ||
        (auraxData.details ? JSON.stringify(auraxData.details) : '') ||
        'Failed to start payment request';
      if (isGatewayBusyFailure(rawError, '', response.status)) {
        return res.status(503).json({
          error: 'Ombi linatumwa kwenye simu yako. Subiri kidogo.',
          retryable: true,
        });
      }
      if (isGatewayAttemptLimitMessage(rawError, response.status)) {
        if (await replyRecentPendingPrompt(res, userId, buyerPhoneLocal, { outstanding: true })) return;
      }
      const auraxMapped = mapPaymentGatewayUserError(rawError, '', { context: 'initiate' });
      if (usedAuraxFallbackFromSonic && sonicFailureForClient) {
        return res.status(400).json({
          error: mapSonicInitiateUserError(
            normalizedPhone,
            sonicFailureForClient.message,
            sonicFailureForClient.code,
          ),
        });
      }
      return res.status(400).json({
        error: auraxMapped,
      });
    }

    // The provider accepted the request. Tell the client to check the phone
    // (the premium grant still waits for confirmed payment below).
    providerResponseMessage =
      String(auraxData.message || '').trim() ||
      (usedAuraxFallbackFromSonic
        ? 'Ombi la malipo limetumwa kupitia Aurax Pay. Angalia simu yako na uingize PIN.'
        : 'Ombi la malipo limetumwa. Angalia simu yako na uingize PIN ili kuthibitisha.');

    const auraxTx = coerceAuraxTransactionObject(auraxData) || {};
    const gatewayRef = String(auraxTx.id || auraxTx.reference || '').trim();
    if (!gatewayRef) {
      await rollbackPendingPaymentByRef(orderId, paymentProviderForRow);
      return res.status(400).json({
        error: 'Hatukuweza kutuma ombi kwenye simu. Jaribu tena.',
      });
    }

    const linkWithProvider = await query(
      `UPDATE subscription_payments
          SET gateway_ref = $1
        WHERE provider_ref = $2 AND status = 'pending' AND payment_provider = $3`,
      [gatewayRef, orderId, paymentProviderForRow],
    );
    // Never leave Vodacom/MPESA (or any) orders without gateway_ref — webhooks often
    // arrive with only the gateway id. Retry without provider filter if needed.
    if (linkWithProvider.rowCount !== 1) {
      const linkAny = await query(
        `UPDATE subscription_payments
            SET gateway_ref = $1
          WHERE provider_ref = $2 AND status = 'pending'
            AND (gateway_ref IS NULL OR gateway_ref = '')`,
        [gatewayRef, orderId],
      );
      if (linkAny.rowCount !== 1) {
        console.error('[AuraxPay] Failed to link gateway_ref to pending order', {
          orderId,
          gatewayRef,
          paymentProviderForRow,
          withProvider: linkWithProvider.rowCount,
          withoutProvider: linkAny.rowCount,
        });
      }
    }
    if (gatewayRef !== orderId) {
      console.log('[AuraxPay] gateway_ref linked', { clientOrderId: orderId, gatewayRef });
    }

    return res.json({
      status: 'pending',
      orderId,
      message:
        auraxData.message ||
        (usedAuraxFallbackFromSonic
          ? isHalotelLocalPhone(normalizedPhone)
            ? 'Ombi limetumwa kupitia Aurax Pay (Halopesa). Angalia simu yako na uingize PIN.'
            : isAirtelLocalPhone(normalizedPhone)
              ? 'Ombi limetumwa kupitia Aurax Pay (Airtel Money). Angalia simu yako na uingize PIN.'
              : isTigoLocalPhone(normalizedPhone)
                ? 'Ombi limetumwa kupitia Aurax Pay (Mixx by Yas). Angalia simu yako na uingize PIN.'
                : isVodacomLocalPhone(normalizedPhone)
                  ? 'Ombi limetumwa kupitia Aurax Pay (M-Pesa). Angalia simu yako na uingize PIN.'
                  : 'Ombi limetumwa kupitia Aurax Pay. Angalia simu yako na uingize PIN ya malipo.'
          : providerResponseMessage),
      provider: PAYMENT_PROVIDERS.AURAX,
      activeProvider: provider,
      ...(usedAuraxFallbackFromSonic ? { fallbackFrom: PAYMENT_PROVIDERS.SONICPESA } : {}),
    });
  } catch (err) {
    console.error('[Payment] Start error:', err?.message || err);
    const errorMessage = err.message || 'Failed to process payment request';
    const statusCode = err.statusCode || 500;
    return res.status(statusCode).json({ error: errorMessage });
  }
}

router.post('/aurax/start', handlePaymentStart);
router.post('/start', handlePaymentStart);

const LEGACY_PLAN_INTERVALS = { week: '7 days', month: '30 days', year: '90 days' };

const resolvePlanIntervalForPayment = async (plan, amountCents) => {
  const planKey = String(plan || '').toLowerCase();
  const planInterval = await resolvePremiumInterval(plan);
  if (planInterval) return planInterval;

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
      if (exactInterval) {
        console.warn('[Payment] Inferred plan interval from exact amount', { plan: planKey, amountCents, exactInterval });
        return exactInterval;
      }
      let closest = null;
      let closestDiff = Infinity;
      for (const p of plans) {
        const diff = Math.abs(Number(p.priceTzs) - amount);
        if (diff < closestDiff) {
          closestDiff = diff;
          closest = p;
        }
      }
      const closestInterval = intervalForPlan(closest);
      if (closestInterval) {
        console.warn('[Payment] Inferred plan interval from closest amount', {
          plan: planKey,
          amountCents,
          closestSlug: closest?.slug,
          closestInterval,
        });
        return closestInterval;
      }
    }
  } catch (err) {
    console.warn('[Payment] Plan inference failed:', err?.message || err);
  }

  if (LEGACY_PLAN_INTERVALS[planKey]) return LEGACY_PLAN_INTERVALS[planKey];

  console.error('[Payment] Using default 30-day interval for unknown plan:', planKey, amountCents);
  return '30 days';
};

/** Push + realtime after premium is already committed. Never throws to the caller. */
const notifyPaymentActivated = async (userId, payment, orderId) => {
  const userResult = await query('SELECT fcm_token, external_id FROM users WHERE id = $1', [userId]);
  const fcmToken = userResult.rows[0]?.fcm_token;
  const externalId = userResult.rows[0]?.external_id;

  if (fcmToken) {
    const updatedUser = await query(
      'SELECT is_premium, premium_expires_at, blocked FROM users WHERE id = $1',
      [userId],
    );
    const premium = updatedUser.rows[0]
      ? buildPremiumPayload(updatedUser.rows[0])
      : { isPremium: true, is_premium: true, premiumExpiresAt: '', subscriptionEndDate: '' };
    await sendPushNotification(
      fcmToken,
      'Malipo Yamefaulu!',
      'Umebadilisha kuwa Premium. Sasa una access kwenye chaneli zote.',
      {
        type: 'payment_success',
        orderId: String(payment.provider_ref || orderId || ''),
        isPremium: String(!!premium.isPremium),
        is_premium: String(!!premium.is_premium),
        premiumExpiresAt: premium.premiumExpiresAt || '',
        subscriptionEndDate: premium.subscriptionEndDate || '',
        externalId: externalId || '',
      },
    );
    console.log('[Payment] Push notification sent to user:', userId);
  }

  if (global.realtimeServer && externalId) {
    const updatedUser = await query(
      'SELECT is_premium, premium_expires_at, blocked FROM users WHERE id = $1',
      [userId],
    );
    if (updatedUser.rows[0]) {
      const premiumPayload = buildPremiumPayload(updatedUser.rows[0]);
      global.realtimeServer.notifyPremiumUpdate(externalId, premiumPayload);
      if (typeof global.realtimeServer.notifyPaymentReceived === 'function') {
        global.realtimeServer.notifyPaymentReceived(externalId, {
          provider_ref: payment.provider_ref,
          amount_cents: payment.amount_cents,
          status: 'completed',
        });
      }
    }
  }
};

// Internal helper: apply completed payment to user (uses single DB client so transaction works)
// On success: unlocks all channels, starts remaining time, marks payment completed (revenue + premium count in admin)
// [expectedPaymentProvider] when set (e.g. from webhooks), must match DB row payment_provider — prevents cross-gateway completion.
const applyCompletedPayment = async (orderId, meta, options = {}) => {
  const { expectedPaymentProvider = null, altRefs = [] } = options;
  const lookupRefs = [...new Set([orderId, ...(altRefs || [])].map((r) => String(r || '').trim()).filter(Boolean))];
  console.log('[Payment] Applying completed payment for refs:', lookupRefs, 'meta:', meta, 'expectedProvider:', expectedPaymentProvider || '(any)');
  let payment = await findPaymentRowByRefs(lookupRefs);
  if (!payment) {
    const phones = collectPaymentPhoneHints(meta);
    const amount = collectPaymentAmountHint(meta);
    if (phones.length) {
      payment = await findPendingPaymentByBuyerHints({
        phones,
        amount,
        paymentProvider: expectedPaymentProvider || null,
      });
      if (payment) {
        console.warn('[Payment] Matched pending payment via buyer phone hint', {
          provider_ref: payment.provider_ref,
          phones,
          amount,
        });
      }
    }
  }
  if (!payment) {
    console.log('[Payment] No payment found for refs:', lookupRefs);
    return null;
  }

  const dbProvider = (payment.payment_provider || PAYMENT_PROVIDERS.AURAX).toLowerCase().trim();
  if (expectedPaymentProvider && dbProvider !== expectedPaymentProvider) {
    console.warn('[Payment] Notice: payment_provider mismatch, proceeding with completion', {
      orderId: payment.provider_ref,
      expected: expectedPaymentProvider,
      actual: dbProvider,
    });
  }

  // Validate real data from DB
  const userId = Number(payment.user_id);
  const paymentId = Number(payment.id);
  const plan = payment.plan && String(payment.plan).toLowerCase();

  if (!userId || !paymentId || Number.isNaN(userId) || Number.isNaN(paymentId)) {
    console.error('[Payment] Invalid payment row:', { user_id: payment.user_id, id: payment.id });
    return null;
  }

  const planInterval = await resolvePlanIntervalForPayment(plan, payment.amount_cents);
  if (!planInterval) {
    console.error('[Payment] Invalid or missing plan:', plan);
    return null;
  }

  // Backfill gateway_ref when we finally learn it (null-transaction recovery).
  try {
    const gatewayHint = String(
      coerceAuraxTransactionObject(meta)?.id ||
        coerceAuraxTransactionObject(meta)?.reference ||
        (typeof meta?.transaction === 'string' ? meta.transaction : '') ||
        '',
    ).trim();
    if (gatewayHint && (!payment.gateway_ref || payment.gateway_ref === '')) {
      await query(
        `UPDATE subscription_payments
            SET gateway_ref = $1
          WHERE id = $2
            AND (gateway_ref IS NULL OR gateway_ref = '')`,
        [gatewayHint, paymentId],
      );
      payment.gateway_ref = gatewayHint;
    }
  } catch (_) {
    /* non-fatal */
  }

  if (payment.status === 'completed') {
    console.log('[Payment] Payment already completed:', payment.provider_ref);
    await repairUserEntitlementsIfNeeded(userId, planInterval);
    const user = await fetchUserPremiumSnapshotByUserId(userId);
    return { ...payment, user };
  }

  console.log('[Payment] Found payment:', {
    id: paymentId,
    user_id: userId,
    plan,
    amount_cents: payment.amount_cents,
    interval: planInterval,
  });

  const client = await pool.connect();
  try {
    await client.query('BEGIN');

    // 1) Mark payment completed (idempotent — only one worker wins pending → completed)
    const payUpdate = await client.query(
      `UPDATE subscription_payments
          SET status = 'completed',
              completed_at = COALESCE(completed_at, NOW())
        WHERE id = $1 AND status = 'pending'
        RETURNING id, status, completed_at`,
      [paymentId],
    );
    if (payUpdate.rowCount !== 1) {
      const cur = await client.query('SELECT status FROM subscription_payments WHERE id = $1', [paymentId]);
      if (cur.rows[0]?.status === 'completed') {
        await client.query('COMMIT');
        await repairUserEntitlementsIfNeeded(userId, planInterval);
        const user = await fetchUserPremiumSnapshotByUserId(userId);
        return { ...payment, user };
      }
      throw new Error(`Failed to update payment id=${paymentId} (rowCount=${payUpdate.rowCount})`);
    }
    console.log('[Payment] Payment status set to completed, id:', paymentId);

    await grantUserEntitlementsInTransaction(client, userId, { planInterval });

    // Re-read inside the same transaction so we never commit a "completed" payment
    // without a live premium row for this user.
    const verify = await client.query(
      `SELECT is_premium, premium_expires_at, blocked, external_id
         FROM users WHERE id = $1 FOR UPDATE`,
      [userId],
    );
    const verified = verify.rows[0];
    if (!verified || !isPremiumActive(verified)) {
      throw new Error(
        `Post-grant premium inactive for user id=${userId} order=${payment.provider_ref}`,
      );
    }

    // If this payment redeemed a discount campaign offer, count the claim atomically
    // and auto-close the offer if max claims reached 0 remaining.
    const redeemedPromoId = extractPromotionIdFromPlanKey(plan);
    if (redeemedPromoId) {
      const claimIns = await client.query(
        `INSERT INTO promotion_claims
           (promotion_id, user_id, external_id, claim_kind, payment_id, granted_interval, expires_at)
         VALUES ($1, $2, $3, 'discount', $4, $5, $6)
         ON CONFLICT (promotion_id, external_id) DO NOTHING
         RETURNING id`,
        [
          redeemedPromoId,
          userId,
          verified.external_id || String(userId),
          paymentId,
          planInterval,
          verified.premium_expires_at || null,
        ],
      );
      if (claimIns.rowCount === 1) {
        await client.query(
          `UPDATE promotions
              SET offer_claims_count = COALESCE(offer_claims_count, 0) + 1,
                  is_active = CASE
                    WHEN offer_max_claims IS NOT NULL
                     AND offer_max_claims > 0
                     AND COALESCE(offer_claims_count, 0) + 1 >= offer_max_claims
                    THEN FALSE
                    ELSE is_active
                  END,
                  updated_at = now()
            WHERE id = $1`,
          [redeemedPromoId],
        );
      }
    }

    await client.query('COMMIT');
    console.log('[Payment] Transaction committed for order:', payment.provider_ref, '- revenue and premium users will reflect in admin.');

    // Push and websocket must not hold the HTTP response. SonicPesa drops
    // webhooks that take longer than 5 seconds, which left paid users on free.
    setImmediate(() => {
      notifyPaymentActivated(userId, payment, orderId).catch((notifErr) => {
        console.error('[Payment] Failed to send notifications:', notifErr?.message || notifErr);
      });
    });

    // Return success result immediately after commit - MUST be inside try block
    let user = await fetchUserPremiumSnapshotByUserId(userId);
    // Hard guarantee: completed payment must leave an active premium account.
    if (!user || !isPremiumActive({
      is_premium: user.is_premium ?? user.isPremium,
      premium_expires_at: user.premium_expires_at || user.premiumExpiresAt,
      blocked: user.blocked,
    })) {
      console.warn('[Payment] Post-commit premium inactive — force repairing entitlements', {
        orderId: payment.provider_ref,
        userId,
        planInterval,
      });
      await repairUserEntitlements(userId, planInterval);
      user = await fetchUserPremiumSnapshotByUserId(userId);
    }
    return { ...payment, user };
  } catch (err) {
    console.error('[Payment] Transaction failed, rolling back:', err);
    await client.query('ROLLBACK').catch((rollbackErr) => {
      console.error('[Payment] Rollback error:', rollbackErr);
    });
    throw err;
  } finally {
    client.release();
  }
};

/**
 * Gateway reported a wallet debit but the local row may still be pending (ref race,
 * phone-hint miss, webhook lag). Retry apply before telling the app to keep polling.
 */
const ensurePaymentAppliedAfterGatewayPaid = async (orderId, rawPayload, gatewayHint = null) => {
  const lookup = await query(
    `SELECT status, user_id, plan, amount_cents, payment_provider
       FROM subscription_payments
      WHERE provider_ref = $1 OR gateway_ref = $1
      LIMIT 1`,
    [orderId],
  );
  let payRow = lookup.rows[0] || null;
  if (payRow?.status === 'completed') return payRow;

  const resolvedGateway =
    normalizeStoredPaymentProvider(payRow?.payment_provider) ||
    normalizeStoredPaymentProvider(gatewayHint) ||
    (await resolveGatewayForOrderId(orderId));

  try {
    if (resolvedGateway === PAYMENT_PROVIDERS.SONICPESA) {
      const meta = rawPayload?.data || rawPayload || {};
      await tryApplySonicCompletedPayment(orderId, meta, {
        altRefs: [
          rawPayload?.data?.order_id,
          rawPayload?.data?.orderId,
          rawPayload?.data?.reference,
          rawPayload?.reference,
          rawPayload?.transid,
          rawPayload?.transaction?.order_id,
        ].filter(Boolean),
      });
    } else {
      await tryApplyAuraxCompletedPayment(orderId, rawPayload || {}, {
        altRefs: [...collectAuraxOrderRefs(rawPayload || {}), orderId].filter(Boolean),
      });
    }
  } catch (err) {
    console.warn('[Payment] ensurePaymentAppliedAfterGatewayPaid failed:', orderId, err?.message || err);
  }

  const refreshed = await query(
    `SELECT status, user_id, plan, amount_cents, payment_provider
       FROM subscription_payments
      WHERE provider_ref = $1 OR gateway_ref = $1
      LIMIT 1`,
    [orderId],
  );
  return refreshed.rows[0] || payRow;
};

/** Only tell the app COMPLETED once premium is actually active on the user row. */
const respondPaymentCompletion = async (orderId, rawPayload, res, options = {}) => {
  const { gatewayConfirmedPaid = false, gatewayHint = null } = options;
  let payRow = null;

  if (gatewayConfirmedPaid) {
    payRow = await ensurePaymentAppliedAfterGatewayPaid(orderId, rawPayload, gatewayHint);
  }
  if (!payRow) {
    const payRowRes = await query(
      `SELECT status, user_id, plan, amount_cents
         FROM subscription_payments
        WHERE provider_ref = $1 OR gateway_ref = $1
        LIMIT 1`,
      [orderId],
    );
    payRow = payRowRes.rows[0] || null;
  }

  if (payRow?.status === 'completed' && payRow.user_id) {
    const planInterval = await resolvePlanIntervalForPayment(payRow.plan, payRow.amount_cents);
    await repairUserEntitlementsIfNeeded(Number(payRow.user_id), planInterval || '30 days');
  }

  const userIsPremiumActive = (user) => {
    if (!user) return false;
    return isPremiumActive({
      blocked: user.blocked === true,
      is_premium: user.is_premium ?? user.isPremium,
      premium_expires_at: user.premium_expires_at || user.premiumExpiresAt || user.subscriptionEndDate,
    });
  };

  let user = await fetchUserPremiumSnapshotForOrder(orderId);
  let premiumActive = userIsPremiumActive(user);

  // Last-resort grant: payment row is completed but premium still inactive.
  if (!premiumActive && payRow?.status === 'completed' && payRow.user_id) {
    const planInterval = await resolvePlanIntervalForPayment(payRow.plan, payRow.amount_cents);
    console.warn('[Payment] Force-granting premium after completed payment without active entitlements', {
      orderId,
      userId: payRow.user_id,
      plan: payRow.plan,
      planInterval,
    });
    const repaired = await repairUserEntitlements(Number(payRow.user_id), planInterval || '30 days');
    user = await fetchUserPremiumSnapshotForOrder(orderId);
    premiumActive = userIsPremiumActive(user);
    if (!premiumActive) {
      console.error('[Payment] Force-grant failed to activate premium', {
        orderId,
        userId: payRow.user_id,
        repaired,
      });
    }
  }

  const paymentCompleted = payRow?.status === 'completed';
  // Channels open only after this order is completed AND premium is live.
  // A PIN prompt, a pending row, or an already-free account must not unlock.
  if (!paymentCompleted || !premiumActive) {
    const gatewayPaid = gatewayConfirmedPaid || paymentCompleted;
    return res.json({
      status: gatewayPaid ? 'COMPLETED' : 'PENDING',
      applying: gatewayPaid,
      premiumGranted: false,
      paymentVerified: false,
      message: gatewayPaid
        ? 'Malipo yamethibitishwa — tunasasisha akaunti yako…'
        : 'Ingiza PIN kwenye simu yako.',
      userMessage: gatewayPaid
        ? 'Malipo yamepokelewa — tunafungua channel zote…'
        : 'Ingiza PIN kwenye simu yako.',
      raw: rawPayload || { data: [{ payment_status: gatewayPaid ? 'COMPLETED' : 'PENDING' }] },
      ...(user && paymentCompleted ? { user } : {}),
    });
  }

  return res.json({
    status: 'COMPLETED',
    premiumGranted: true,
    paymentVerified: true,
    userMessage: 'Malipo yamepokelewa.',
    raw: rawPayload || { data: [{ payment_status: 'COMPLETED' }] },
    user: {
      ...user,
      isPremium: true,
      is_premium: true,
      externalId: user.externalId || user.external_id || null,
      external_id: user.external_id || user.externalId || null,
    },
  });
};

/**
 * After STK resend the app often polls the *new* order while the user paid the
 * *previous* prompt. If that sibling already completed and premium is live,
 * surface COMPLETED so the client unlocks instead of waiting forever.
 */
const findRecentSiblingCompletedPayment = async (userId, excludeOrderId) => {
  if (!userId) return null;
  const r = await query(
    `SELECT provider_ref, gateway_ref, status, user_id, plan, amount_cents, completed_at
       FROM subscription_payments
      WHERE user_id = $1
        AND status = 'completed'
        AND completed_at IS NOT NULL
        AND completed_at > NOW() - INTERVAL '45 minutes'
        AND provider_ref IS DISTINCT FROM $2
        AND (gateway_ref IS NULL OR gateway_ref IS DISTINCT FROM $2)
      ORDER BY completed_at DESC
      LIMIT 1`,
    [userId, excludeOrderId],
  );
  return r.rows[0] || null;
};

/** Shared GET /status and GET /aurax/status handler. */
const handlePaymentStatusPoll = async (orderId, res, next) => {
  try {
    const dbCheck = await query(
      `SELECT status, gateway_ref, user_id, plan, amount_cents
         FROM subscription_payments
        WHERE provider_ref = $1 OR gateway_ref = $1
        LIMIT 1`,
      [orderId],
    );

    if (dbCheck.rows.length > 0 && dbCheck.rows[0].status === 'completed') {
      const payRow = dbCheck.rows[0];
      const planKey = String(payRow.plan || '').toLowerCase();
      const planInterval = await resolvePlanIntervalForPayment(planKey, payRow.amount_cents);
      await repairUserEntitlementsIfNeeded(Number(payRow.user_id), planInterval);
      return respondPaymentCompletion(orderId, { data: [{ payment_status: 'COMPLETED' }] }, res);
    }

    // The request has a durable local reservation but is still waiting for a
    // bounded gateway worker. Do not turn client polling into extra gateway
    // traffic while a burst is being drained.
    if (dbCheck.rows.length > 0 && dbCheck.rows[0].gateway_ref === '__dispatching__') {
      return res.json({ status: 'PENDING', dispatching: true });
    }
    // Sonic answered too slowly to give us its order id. The PIN may still be on the
    // phone; the paid webhook settles this row by buyer phone + amount.
    if (dbCheck.rows.length > 0 && dbCheck.rows[0].gateway_ref === '__timeout__') {
      const note = await query(
        `SELECT gateway_note FROM subscription_payments WHERE provider_ref = $1 LIMIT 1`,
        [orderId],
      ).then((r) => r.rows[0]?.gateway_note || null, () => null);
      return res.json({ status: 'PENDING', awaitingWebhook: true, gatewayNote: note });
    }

    // Resend-STK orphan: this order is still pending, but a sibling payment already
    // upgraded the same user. Unlock against the completed sibling ref.
    if (dbCheck.rows.length > 0 && dbCheck.rows[0].status === 'pending' && dbCheck.rows[0].user_id) {
      const sibling = await findRecentSiblingCompletedPayment(
        Number(dbCheck.rows[0].user_id),
        orderId,
      );
      if (sibling?.provider_ref) {
        const siblingUser = await fetchUserPremiumSnapshotByUserId(Number(sibling.user_id));
        if (siblingUser && (siblingUser.isPremium === true || siblingUser.is_premium === true)) {
          console.log('[Payment] Status poll: sibling completed payment unlocks pending order', {
            polledOrderId: orderId,
            siblingRef: sibling.provider_ref,
            userId: sibling.user_id,
          });
          return respondPaymentCompletion(
            sibling.provider_ref,
            { data: [{ payment_status: 'COMPLETED' }] },
            res,
          );
        }
      }
    }

    const gateway = await resolveGatewayForOrderId(orderId);

    if (gateway === PAYMENT_PROVIDERS.SONICPESA) {
      ensureSonicPesaConfigured();
      const sonicPollIds = sonicOrderIdsToPoll(orderId, dbCheck.rows[0]?.gateway_ref);
      let pendingHit = null;
      let terminalHit = null;
      let httpError = null;

      for (const pollId of sonicPollIds) {
        const { statusResp, statusData } = await pollSonicOrderStatus(pollId);
        const sonicMessage = String(statusData.message || statusData.error || '').toLowerCase();
        const isOrderNotFound =
          !statusResp.ok &&
          (sonicMessage.includes('no order found') ||
            sonicMessage.includes('order not found') ||
            statusResp.status === 404);
        if (!statusResp.ok) {
          if (!isOrderNotFound && !httpError) {
            httpError = { pollId, statusResp, statusData };
          }
          continue;
        }

        const { isCompleted, rawStatus } = evaluateSonicOrderStatusForApply(statusData);
        if (isCompleted) {
          try {
            const meta = statusData.data || statusData || {};
            await tryApplySonicCompletedPayment(orderId, meta, {
              altRefs: [
                pollId,
                statusData.data?.order_id,
                statusData.data?.orderId,
                statusData.data?.reference,
                statusData.reference,
                statusData.transid,
                statusData.transaction?.order_id,
                dbCheck.rows[0]?.gateway_ref,
              ].filter(Boolean),
            });
          } catch (applyErr) {
            console.error('[Payment] Sonic applyCompletedPayment failed during poll:', applyErr?.message || applyErr);
            return res.json({
              status: 'COMPLETED',
              applying: true,
              premiumGranted: false,
              userMessage: 'Malipo yamepokelewa — tunafungua channel zote…',
              raw: statusData,
            });
          }
          return respondPaymentCompletion(orderId, statusData, res, {
            gatewayConfirmedPaid: true,
            gatewayHint: PAYMENT_PROVIDERS.SONICPESA,
          });
        }

        if (isPaymentTerminalStatus(rawStatus)) {
          if (!terminalHit) terminalHit = { rawStatus, statusData };
          continue;
        }
        if (!pendingHit) pendingHit = { rawStatus, statusData };
      }

      if (terminalHit && !pendingHit) {
        await markOrderTerminalIfPending(orderId, terminalHit.rawStatus);
        const clientStatus = isPaymentCancelledStatus(terminalHit.rawStatus)
          ? 'CANCELLED'
          : terminalHit.rawStatus;
        return res.json({
          status: clientStatus,
          terminal: true,
          userMessage: mapTerminalStatusUserMessage(terminalHit.rawStatus),
          raw: terminalHit.statusData,
        });
      }

      if (httpError && !pendingHit) {
        console.warn('[SonicPesa] order_status HTTP error — keeping payment pending', {
          orderId,
          pollId: httpError.pollId,
          httpStatus: httpError.statusResp.status,
          message: httpError.statusData.message || httpError.statusData.error,
        });
      }

      const statusData = pendingHit?.statusData || httpError?.statusData || {};
      // Unpaid only. clientFacingSonicPollStatus returns COMPLETED for any
      // wallet debit, so a successful payment cannot be rewritten to PENDING.
      const clientStatus = clientFacingSonicPollStatus(statusData);

      return res.json({
        status: clientStatus,
        raw: statusData,
      });
    }

    ensureAuraxPayConfigured();
    const auraxPollId = String(dbCheck.rows[0]?.gateway_ref || orderId).trim();
    const { statusResp, statusData } = await pollAuraxOrderStatus(auraxPollId);

    const auraxMessage = String(statusData.message || statusData.error || '').toLowerCase();
    const isOrderNotFound =
      !statusResp.ok &&
      (auraxMessage.includes('not found') ||
        auraxMessage.includes('transaction not found') ||
        statusResp.status === 404);
    if (isOrderNotFound) {
      return res.json({ status: 'PENDING', raw: statusData });
    }

    if (!statusResp.ok) {
      console.warn('[AuraxPay] order_status HTTP error — keeping payment pending', {
        orderId,
        httpStatus: statusResp.status,
        message: statusData.message || statusData.error,
      });
      return res.json({ status: 'PENDING', raw: statusData });
    }

    const { isCompleted, rawStatus, transaction } = evaluateAuraxOrderStatusForApply(statusData);
    const gatewayRef = String(dbCheck.rows[0]?.gateway_ref || '').trim();
    const auraxAltRefs = [
      ...new Set(
        [gatewayRef, auraxPollId, ...collectAuraxOrderRefs(statusData)].filter(
          (r) => r && r !== orderId,
        ),
      ),
    ];

    if (isCompleted) {
      try {
        // Prefer full Aurax apply path (gateway poll + phone/amount recovery) so
        // Vodacom/MPESA thin payloads still upgrade the paying user.
        await tryApplyAuraxCompletedPayment(orderId, statusData || transaction || {}, {
          altRefs: [orderId, ...auraxAltRefs],
        });
      } catch (applyErr) {
        console.error('[Payment] Aurax applyCompletedPayment failed during poll:', applyErr?.message || applyErr);
        return res.json({
          status: 'COMPLETED',
          applying: true,
          premiumGranted: false,
          userMessage: 'Malipo yamepokelewa — tunafungua channel zote…',
          raw: statusData,
        });
      }
      return respondPaymentCompletion(orderId, statusData, res, {
        gatewayConfirmedPaid: true,
        gatewayHint: PAYMENT_PROVIDERS.AURAX,
      });
    }

    let clientStatus = rawStatus || 'PENDING';
    if (!isCompleted && (clientStatus === 'SUCCESS' || clientStatus === 'OK')) {
      clientStatus = 'PENDING';
    }
    if (isPaymentTerminalStatus(clientStatus) || isPaymentTerminalStatus(rawStatus)) {
      const term = isPaymentTerminalStatus(rawStatus) ? rawStatus : clientStatus;
      await markOrderTerminalIfPending(orderId, term);
      return res.json({
        status: isPaymentCancelledStatus(term) ? 'CANCELLED' : term,
        terminal: true,
        userMessage: mapTerminalStatusUserMessage(term),
        raw: statusData,
      });
    }

    return res.json({
      status: clientStatus,
      raw: statusData,
    });
  } catch (err) {
    return next(err);
  }
};

router.get('/aurax/status', async (req, res, next) => {
  try {
    const paramsSchema = z.object({ orderId: z.string().min(1) });
    const { orderId } = paramsSchema.parse(req.query);
    console.log(`[Backend] Checking status for orderId: ${orderId}`);
    return handlePaymentStatusPoll(orderId, res, next);
  } catch (err) {
    return next(err);
  }
});

// Aurax Pay and SonicPesa each have their own webhook path — tied to payment_provider rows.

const timingSafeEqualHexOrString = (a, b) => {
  if (typeof a !== 'string' || typeof b !== 'string') return false;
  const x = a.trim().toLowerCase();
  const y = b.trim().toLowerCase();
  const xa = x.includes('=') ? x.split('=').pop().trim() : x;
  const yb = y.includes('=') ? y.split('=').pop().trim() : y;
  if (xa.length !== yb.length) return false;
  try {
    const bx = Buffer.from(xa, 'hex');
    const by = Buffer.from(yb, 'hex');
    if (bx.length > 0 && bx.length === by.length && bx.length === xa.length / 2) {
      return crypto.timingSafeEqual(bx, by);
    }
  } catch (_) {
    /* fall through */
  }
  const bufA = Buffer.from(xa, 'utf8');
  const bufB = Buffer.from(yb, 'utf8');
  if (bufA.length !== bufB.length) return false;
  return crypto.timingSafeEqual(bufA, bufB);
};

/** Sonic dashboard signs webhooks with the API secret; WEBHOOK_SECRET is an optional override. */
const getSonicPesaWebhookSecrets = () => {
  const secrets = [];
  for (const raw of [SONICPESA_WEBHOOK_SECRET, SONICPESA_SECRET_KEY]) {
    const s = String(raw || '').trim();
    if (s && !secrets.includes(s)) secrets.push(s);
  }
  return secrets;
};

const isSonicWebhookVerificationConfigured = () => getSonicPesaWebhookSecrets().length > 0;

const verifySonicPesaWebhookHmac = (rawBodyString, headerValue) => {
  if (typeof headerValue !== 'string' || !headerValue.trim()) return false;
  if (typeof rawBodyString !== 'string' || !rawBodyString.length) return false;
  for (const secret of getSonicPesaWebhookSecrets()) {
    const expected = crypto.createHmac('sha256', secret).update(rawBodyString, 'utf8').digest('hex');
    if (
      timingSafeEqualHexOrString(headerValue, expected) ||
      timingSafeEqualHexOrString(headerValue, `sha256=${expected}`)
    ) {
      return true;
    }
  }
  return false;
};

const verifyAuraxPayWebhookHmac = (rawBodyString, headerValue) => {
  if (!AURAXPAY_WEBHOOK_SECRET || typeof headerValue !== 'string' || !headerValue.trim()) return false;
  if (typeof rawBodyString !== 'string' || !rawBodyString.length) return false;
  const secret = AURAXPAY_WEBHOOK_SECRET.startsWith('whsec_')
    ? AURAXPAY_WEBHOOK_SECRET.slice(6)
    : AURAXPAY_WEBHOOK_SECRET;
  const expected = crypto.createHmac('sha256', secret).update(rawBodyString, 'utf8').digest('hex');
  const expectedFull = crypto.createHmac('sha256', AURAXPAY_WEBHOOK_SECRET).update(rawBodyString, 'utf8').digest('hex');
  return (
    timingSafeEqualHexOrString(headerValue, expected) ||
    timingSafeEqualHexOrString(headerValue, expectedFull) ||
    timingSafeEqualHexOrString(headerValue, `sha256=${expected}`) ||
    timingSafeEqualHexOrString(headerValue, `sha256=${expectedFull}`)
  );
};

const extractSonicWebhookOrderAndPaid = (payload) => {
  const nest = pickSonicNestedData(payload);
  const orderId = String(
    payload.order_id ??
      payload.orderId ??
      nest?.order_id ??
      nest?.orderId ??
      payload.reference ??
      payload.reference_id ??
      payload.invoice_id ??
      nest?.reference ??
      payload.transid ??
      nest?.transid ??
      '',
  ).trim();

  const walletStatus = extractSonicPaymentStatus(payload);
  const { isCompleted, rawStatus } = evaluateSonicOrderStatusForApply(payload);
  const ev = String(payload.event || payload.type || '').toLowerCase().trim();
  let paid = isCompleted || isSonicPaidRaw(walletStatus);
  // Missing wallet status defaults to PENDING inside evaluate. That default must
  // not cancel a completion event — only an explicit unpaid payment_status can.
  if (
    !paid &&
    isSonicCompletionEvent(ev) &&
    !SONIC_EXPLICIT_UNPAID_STATUSES.has(walletStatus) &&
    !isPaymentTerminalStatus(walletStatus)
  ) {
    paid = true;
  }
  if (!paid) {
    const flagSources = [payload, nest, payload.metadata, nest?.metadata];
    for (const obj of flagSources) {
      if (!obj || typeof obj !== 'object') continue;
      if (
        isTruthyPaidFlag(obj.paid) ||
        isTruthyPaidFlag(obj.isPaid) ||
        isTruthyPaidFlag(obj.is_paid) ||
        isTruthyPaidFlag(obj.paymentCompleted) ||
        isTruthyPaidFlag(obj.payment_completed)
      ) {
        paid = true;
        break;
      }
    }
  }
  const hasExplicitPaidFlag = [payload, nest].some(
    (obj) =>
      obj &&
      (isTruthyPaidFlag(obj.paid) ||
        isTruthyPaidFlag(obj.isPaid) ||
        isTruthyPaidFlag(obj.is_paid) ||
        isTruthyPaidFlag(obj.paymentCompleted) ||
        isTruthyPaidFlag(obj.payment_completed)),
  );
  // Never treat terminal failure / no-money as paid.
  // Do not use a defaulted rawStatus of PENDING — that is not an explicit wallet field.
  if (paid && (isPaymentTerminalStatus(walletStatus) || isPaymentTerminalStatus(rawStatus))) {
    paid = false;
  } else if (
    paid &&
    !hasExplicitPaidFlag &&
    SONIC_EXPLICIT_UNPAID_STATUSES.has(walletStatus)
  ) {
    paid = false;
  }
  const reported = isSonicPaidRaw(walletStatus) ? walletStatus : (rawStatus || ev);
  return { orderId: orderId || null, paid, raw: reported || ev };
};

// Webhook endpoint for Aurax Pay (configure in Aurax dashboard: /api/payments/aurax/webhook)
router.post('/aurax/webhook', async (req, res, next) => {
  try {
    ensureAuraxPayConfigured();

    const rawBodyString =
      typeof req.rawBody === 'string' && req.rawBody.length > 0
        ? req.rawBody
        : JSON.stringify(req.body || {});

    const sigHeader =
      req.headers['x-aurax-signature'] ||
      req.headers['x-webhook-signature'] ||
      req.headers['x-signature'];

    const signatureValid = verifyAuraxPayWebhookHmac(rawBodyString, sigHeader);

    const bodySchema = z.object({
      event: z.string().optional(),
      type: z.string().optional(),
      status: z.string().optional(),
      id: z.string().optional(),
      reference: z.string().optional(),
      transaction: z.any().optional(),
      data: z.any().optional(),
      metadata: z.any().optional(),
    }).passthrough();

    let payload;
    try {
      payload = bodySchema.parse(req.body || {});
    } catch (e) {
      console.error('[AuraxPay] Webhook payload validation failed:', e?.errors || e.message);
      return res.status(400).json({ error: 'Invalid payload' });
    }

    const { orderId, allRefs, paid, raw } = extractAuraxWebhookOrderAndPaid(payload);
    console.log('[AuraxPay] Webhook:', {
      orderId,
      allRefs,
      paid,
      raw,
      signatureValid,
      secretConfigured: Boolean(AURAXPAY_WEBHOOK_SECRET),
    });

    if (!orderId && (!allRefs || !allRefs.length)) {
      if (paid) {
        try {
          const result = await tryApplyAuraxCompletedPayment(null, payload, { altRefs: [] });
          if (result) {
            return res.status(200).json({
              received: true,
              processed: true,
              recoveredBy: 'buyer_phone',
              userId: result.user?.external_id,
            });
          }
        } catch (e) {
          console.error('[AuraxPay] Null-ref phone recovery failed:', e?.message || e);
        }
      }
      return res.status(400).json({ error: 'Missing transaction reference' });
    }

    if (AURAXPAY_WEBHOOK_SECRET) {
      if (!signatureValid) {
        console.warn('[AuraxPay] Webhook rejected: invalid HMAC (AURAXPAY_WEBHOOK_SECRET is set).');
        return res.status(401).json({ error: 'Invalid webhook signature' });
      }
    } else {
      // A reference alone is public/client-visible and cannot prove a debit.
      // Do not let an unsigned caller turn a pending order into Premium.
      console.warn('[AuraxPay] Webhook rejected: AURAXPAY_WEBHOOK_SECRET is required to verify payment completion.');
      return res.status(503).json({ error: 'Webhook verification is not configured' });
    }

    if (!paid) {
      if (orderId && isPaymentTerminalStatus(raw)) {
        await markOrderTerminalIfPending(orderId, raw);
        console.log('[AuraxPay] Webhook terminal (unpaid):', { orderId, raw });
      }
      return res.status(200).json({
        received: true,
        processed: false,
        terminal: isPaymentTerminalStatus(raw),
        status: raw || undefined,
      });
    }

    try {
      const result = await tryApplyAuraxCompletedPayment(orderId, payload, { altRefs: allRefs });
      if (!result) {
        // Paid at gateway but local row not matched yet (gateway_ref race). Use 503 so
        // Aurax retries — returning 200/processed:false permanently drops the webhook.
        console.warn('[AuraxPay] Payment processing returned null for paid webhook:', orderId);
        return res.status(503).json({
          received: true,
          processed: false,
          reason: 'payment_not_found_or_still_linking',
          retry: true,
        });
      }
      const premiumOk = isPremiumActive({
        blocked: result.user?.blocked === true,
        is_premium: result.user?.is_premium ?? result.user?.isPremium,
        premium_expires_at:
          result.user?.premium_expires_at ||
          result.user?.premiumExpiresAt ||
          result.user?.subscriptionEndDate,
      });
      if (!premiumOk && result.user_id) {
        const planInterval = await resolvePlanIntervalForPayment(result.plan, result.amount_cents);
        await repairUserEntitlements(Number(result.user_id), planInterval || '30 days');
      }
      console.log('[AuraxPay] Payment processing completed for:', orderId, 'user:', result.user?.external_id);
      return res.status(200).json({ received: true, processed: true, userId: result.user?.external_id });
    } catch (e) {
      console.error('[AuraxPay] Webhook applyCompletedPayment failed:', e?.message || e);
      return res.status(500).json({ error: 'Processing failed' });
    }
  } catch (err) {
    console.error('[AuraxPay] Webhook error:', err);
    return next(err);
  }
});

const unwrapSonicPayload = (payload) => {
  const out = payload && typeof payload === 'object' && !Array.isArray(payload) ? { ...payload } : {};
  if (typeof out.data === 'string') {
    const trimmed = out.data.trim();
    if (trimmed.startsWith('{') || trimmed.startsWith('[')) {
      try {
        const parsed = JSON.parse(trimmed);
        if (parsed && typeof parsed === 'object') out.data = parsed;
      } catch (_) {
        /* keep the original string */
      }
    }
  }
  return out;
};

/** Accept JSON even when amount/transid/msisdn arrive as numbers or strings. */
const readSonicWebhookPayload = (req) => {
  const body = req.body;
  if (body && typeof body === 'object' && !Array.isArray(body) && Object.keys(body).length > 0) {
    return unwrapSonicPayload(body);
  }
  const raw = typeof req.rawBody === 'string' ? req.rawBody.trim() : '';
  if (raw) {
    try {
      const parsed = JSON.parse(raw);
      if (parsed && typeof parsed === 'object') {
        return unwrapSonicPayload(Array.isArray(parsed) ? { data: parsed } : parsed);
      }
    } catch (_) {
      /* not JSON */
    }
  }
  return unwrapSonicPayload(body && typeof body === 'object' ? body : {});
};

const collectSonicOrderRefs = (payload) => {
  const nest = pickSonicNestedData(payload);
  const tx = pickSonicTransactionObject(payload);
  const osd = (nest && nest.order_status_data) || payload?.order_status_data || null;
  return [...new Set(
    [
      payload?.order_id,
      payload?.orderId,
      nest?.order_id,
      nest?.orderId,
      osd?.order_id,
      osd?.orderId,
      tx?.order_id,
      tx?.orderId,
      payload?.reference,
      payload?.reference_id,
      payload?.invoice_id,
      nest?.reference,
      nest?.reference_id,
      payload?.transid,
      nest?.transid,
      osd?.transid,
      tx?.transid,
    ].map((r) => String(r ?? '').trim()).filter((r) => r && r.toLowerCase() !== 'null' && r !== 'undefined'),
  )];
};

/**
 * Ask Sonic whether this order was actually debited.
 * Used when the webhook signature is missing or does not match, so a paid
 * M-Pesa / Airtel / Mixx / Halopesa callback still upgrades the account.
 */
const confirmSonicOrderWithGateway = async (orderId, payload) => {
  if (!SONICPESA_API_KEY) return null;
  const refs = [...new Set([orderId, ...collectSonicOrderRefs(payload)].filter(Boolean))].slice(0, 3);
  if (!refs.length) return null;
  for (const ref of refs) {
    // A paid callback must not be refused by our own status-check pause.
    const { statusResp, statusData } = await fetchSonicOrderStatus(ref, 3500);
    if (!statusResp.ok) continue;
    const { isCompleted, rawStatus } = evaluateSonicOrderStatusForApply(statusData);
    const nest = pickSonicNestedData(statusData);
    const resolvedId = String(
      nest?.order_id || nest?.orderId || statusData?.order_id || statusData?.orderId || ref,
    ).trim();
    return {
      paid: isCompleted === true,
      rawStatus,
      statusData,
      orderId: resolvedId || ref,
    };
  }
  return null;
};

/**
 * A callback we could not confirm yet still tells us which Sonic order belongs to
 * a timed-out checkout. Store it so status polls and reconcile can confirm it later.
 * Linking never grants anything; completion still needs Sonic to report the order paid.
 */
const linkUnconfirmedSonicOrder = async (orderId, payload) => {
  const sonicId = String(orderId || '').trim();
  if (!/^sp_/i.test(sonicId)) return;
  try {
    const known = await query(
      `SELECT 1 FROM subscription_payments WHERE provider_ref = $1 OR gateway_ref = $1 LIMIT 1`,
      [sonicId],
    );
    if (known.rows.length) return;
    const phones = collectPaymentPhoneHints(payload);
    if (!phones.length) return;
    const hinted = await findPendingPaymentByBuyerHints({
      phones,
      amount: collectPaymentAmountHint(payload),
      paymentProvider: PAYMENT_PROVIDERS.SONICPESA,
    });
    if (!hinted?.id) return;
    const linked = await query(
      `UPDATE subscription_payments
          SET gateway_ref = $1
        WHERE id = $2 AND status = 'pending'
          AND (gateway_ref IS NULL OR gateway_ref IN ('', '__timeout__'))`,
      [sonicId, hinted.id],
    );
    if (linked.rowCount === 1) {
      console.warn('[SonicPesa] Linked unconfirmed webhook order to pending checkout', {
        sonicId,
        provider_ref: hinted.provider_ref,
      });
    }
  } catch (err) {
    console.warn('[SonicPesa] Could not link unconfirmed webhook order:', err?.message || err);
  }
};

// Webhook: https://eamax-production.up.railway.app/api/payments/sonicpesa/webhook
router.post('/sonicpesa/webhook', async (req, res, next) => {
  try {
    ensureSonicPesaConfigured();

    const rawBodyString =
      typeof req.rawBody === 'string' && req.rawBody.length > 0
        ? req.rawBody
        : JSON.stringify(req.body || {});

    const sigHeader =
      req.headers['x-sonicpesa-signature'] ||
      req.headers['x-webhook-signature'] ||
      req.headers['x-signature'] ||
      req.headers['x-sonic-signature'];

    const signatureValid = verifySonicPesaWebhookHmac(rawBodyString, sigHeader);
    const secretConfigured = isSonicWebhookVerificationConfigured();
    const signatureOk = secretConfigured && signatureValid;

    const payload = readSonicWebhookPayload(req);
    let { orderId, paid, raw } = extractSonicWebhookOrderAndPaid(payload);
    let applyPayload = payload;
    let decidedBy = signatureOk ? 'webhook_signature' : 'pending_gateway_check';

    console.log('[SonicPesa] Webhook:', {
      orderId,
      paid,
      raw,
      channel: payload.channel || payload.data?.channel || null,
      event: payload.event || payload.type || null,
      signatureValid,
      secretConfigured,
    });

    // Signed callbacks grant immediately. Unsigned or mismatched callbacks are
    // not trusted on their own — Sonic order_status is the source of truth.
    if (!signatureOk) {
      console.warn(
        secretConfigured
          ? '[SonicPesa] Webhook signature mismatch — confirming with order_status before any upgrade'
          : '[SonicPesa] Webhook secret is not set — confirming with order_status before any upgrade',
      );
      const confirmed = await confirmSonicOrderWithGateway(orderId, payload);
      if (!confirmed) {
        await linkUnconfirmedSonicOrder(orderId, payload);
        return res.status(401).json({
          error: secretConfigured ? 'Invalid webhook signature' : 'Webhook verification is not configured',
          retry: true,
        });
      }
      paid = confirmed.paid;
      raw = confirmed.rawStatus || raw;
      if (confirmed.orderId) orderId = confirmed.orderId;
      applyPayload = confirmed.statusData || payload;
      decidedBy = 'sonic_order_status';
    }

    if (!orderId) {
      if (paid && signatureOk) {
        const phones = collectPaymentPhoneHints(payload);
        const amount = collectPaymentAmountHint(payload);
        if (phones.length) {
          const hinted = await findPendingPaymentByBuyerHints({
            phones,
            amount,
            paymentProvider: PAYMENT_PROVIDERS.SONICPESA,
          });
          if (hinted?.provider_ref) {
            try {
              const result = await tryApplySonicCompletedPayment(hinted.provider_ref, applyPayload, {
                altRefs: collectSonicOrderRefs(payload),
              });
              if (result) {
                return res.status(200).json({
                  received: true,
                  processed: true,
                  recoveredBy: 'buyer_phone',
                  decidedBy,
                  userId: result.user?.external_id || result.user?.externalId,
                });
              }
            } catch (e) {
              console.error('[SonicPesa] Phone-hint apply failed:', e?.message || e);
              return res.status(500).json({ error: 'Processing failed' });
            }
          }
        }
      }
      return res.status(400).json({ error: 'Missing order reference' });
    }

    if (!paid) {
      if (isPaymentTerminalStatus(raw)) {
        await markOrderTerminalIfPending(orderId, raw);
        console.log('[SonicPesa] Webhook terminal (unpaid):', { orderId, raw, decidedBy });
      }
      return res.status(200).json({
        received: true,
        processed: false,
        terminal: isPaymentTerminalStatus(raw),
        status: raw || undefined,
        decidedBy,
      });
    }

    try {
      const result = await tryApplySonicCompletedPayment(orderId, applyPayload, {
        altRefs: collectSonicOrderRefs({ ...payload, ...(applyPayload || {}) }),
      });
      if (!result) {
        console.warn('[SonicPesa] Payment processing returned null for paid webhook:', orderId);
        return res.status(503).json({
          received: true,
          processed: false,
          reason: 'payment_not_found_or_still_linking',
          retry: true,
          decidedBy,
        });
      }
      const premiumOk = isPremiumActive({
        blocked: result.user?.blocked === true,
        is_premium: result.user?.is_premium ?? result.user?.isPremium,
        premium_expires_at:
          result.user?.premium_expires_at ||
          result.user?.premiumExpiresAt ||
          result.user?.subscriptionEndDate,
      });
      if (!premiumOk && result.user_id) {
        const planInterval = await resolvePlanIntervalForPayment(result.plan, result.amount_cents);
        await repairUserEntitlements(Number(result.user_id), planInterval || '30 days');
      }
      console.log('[SonicPesa] Premium activated for:', orderId, 'user:', result.user?.external_id || result.user?.externalId, 'via', decidedBy);
      return res.status(200).json({
        received: true,
        processed: true,
        decidedBy,
        userId: result.user?.external_id || result.user?.externalId,
      });
    } catch (e) {
      console.error('[SonicPesa] Webhook applyCompletedPayment failed:', e?.message || e);
      return res.status(500).json({ error: 'Processing failed' });
    }
  } catch (err) {
    console.error('[SonicPesa] Webhook error:', err);
    return next(err);
  }
});

// Manual completion is intentionally disabled unless explicitly enabled. It is
// only for a local/test gateway and must never become a production backdoor.
const manualCompleteHandler = async (req, res, next) => {
  try {
    if (!allowPaymentTestComplete()) {
      return res.status(403).json({ error: 'Manual payment completion is disabled in production.' });
    }
    const { orderId } = req.params;
    console.log('[Payment] Manual completion requested for order:', orderId);
    const result = await applyCompletedPayment(orderId, { manual: true });
    if (!result) return res.status(404).json({ error: 'Payment not found' });
    return res.json({ success: true, message: 'Payment completed manually', user: result.user || null });
  } catch (err) {
    console.error('[Payment] Manual completion error:', err);
    return next(err);
  }
};
router.post('/complete/:orderId', manualCompleteHandler);
router.post('/aurax/complete/:orderId', manualCompleteHandler);

// Unified payment status endpoint - routes to active provider
router.get('/status', async (req, res, next) => {
  const orderId = req.query.orderId;
  if (!orderId) return res.status(400).json({ error: 'orderId parameter required' });
  console.log(`[Backend] Checking status for orderId: ${orderId}`);
  return handlePaymentStatusPoll(orderId, res, next);
});

/** Poll gateways for stale pending rows — catches paid orders when app/webhook missed completion. */
const tryCompletePendingPaymentFromGateway = async (payRow) => {
  const orderId = String(payRow.provider_ref || '').trim();
  if (!orderId) return false;

  const gateway = normalizeStoredPaymentProvider(payRow.payment_provider) || PAYMENT_PROVIDERS.AURAX;

  if (gateway === PAYMENT_PROVIDERS.SONICPESA) {
    if (!SONICPESA_API_KEY) return false;
    const pollIds = sonicOrderIdsToPoll(orderId, payRow.gateway_ref);
    for (const pollId of pollIds) {
      const { statusResp, statusData } = await pollSonicOrderStatus(pollId, 4000);
      if (!statusResp.ok) continue;
      const { isCompleted } = evaluateSonicOrderStatusForApply(statusData);
      if (!isCompleted) continue;
      const meta = statusData.data || statusData || {};
      const result = await tryApplySonicCompletedPayment(orderId, meta, {
        altRefs: [
          pollId,
          statusData.data?.order_id,
          statusData.data?.orderId,
          statusData.data?.reference,
          statusData.reference,
          statusData.transid,
          payRow.gateway_ref,
          statusData.transaction?.order_id,
        ].filter(Boolean),
      });
      if (result) return true;
    }
    return false;
  }

  if (!AURAXPAY_API_KEY) return false;
  const pollIds = [
    ...new Set(
      [payRow.gateway_ref, orderId]
        .map((v) => String(v || '').trim())
        .filter(Boolean),
    ),
  ];
  for (const auraxPollId of pollIds) {
    const { statusResp, statusData } = await pollAuraxOrderStatus(auraxPollId);
    if (!statusResp.ok) continue;
    const { isCompleted } = evaluateAuraxOrderStatusForApply(statusData);
    if (!isCompleted) continue;
    const altRefs = [...new Set([auraxPollId, String(payRow.gateway_ref || '').trim(), orderId].filter(Boolean))];
    const result = await tryApplyAuraxCompletedPayment(orderId, statusData, { altRefs });
    if (result) return true;
  }
  return false;
};

const reconcileRecentPendingWithGateway = async () => {
  // Newest checkouts first. An old backlog of abandoned prompts must not
  // delay the order the user just paid on M-Pesa, Airtel, Mixx, or Halopesa.
  const result = await query(
    `SELECT id, provider_ref, gateway_ref, payment_provider, plan, amount_cents, user_id, buyer_phone
       FROM subscription_payments
      WHERE status = 'pending'
        AND COALESCE(gateway_ref, '') NOT IN ('__dispatching__', '__timeout__')
        AND created_at > NOW() - INTERVAL '20 minutes'
        AND created_at < NOW() - INTERVAL '10 seconds'
      ORDER BY created_at DESC
      LIMIT 6`,
  );
  if (!result.rows.length) return 0;

  let upgraded = 0;
  const concurrency = 4;
  for (let i = 0; i < result.rows.length; i += concurrency) {
    const batch = result.rows.slice(i, i + concurrency);
    const settled = await Promise.all(batch.map(async (row) => {
      try {
        return await tryCompletePendingPaymentFromGateway(row);
      } catch (err) {
        console.warn('[Payment] Reconcile failed for', row.provider_ref, err?.message || err);
        return false;
      }
    }));
    upgraded += settled.filter(Boolean).length;
  }
  if (upgraded > 0) {
    console.log(`[Payment] Background reconcile completed ${upgraded} pending payment(s)`);
  }
  return upgraded;
};

const reconcilePendingSubscriptionPayments = async () => {
  // Older abandoned prompts are left to the webhook. Polling them used up the Sonic
  // API key's request budget and got create_order throttled ("Too Many Attempts.").
  const upgraded = sonicThrottleRemainingMs() > 0 ? 0 : await reconcileRecentPendingWithGateway();

  // Runs even while Sonic is throttling us: it only touches our own database.
  try {
    const { repairCompletedPaymentsMissingPremium } = require('../services/userEntitlements');
    await repairCompletedPaymentsMissingPremium();
  } catch (repairErr) {
    console.warn('[Payment] Post-reconcile entitlement repair failed:', repairErr?.message || repairErr);
  }

  return upgraded;
};

/**
 * One-time / manual backfill for SonicPesa payments that debited but never unlocked premium.
 * Safe by design:
 * - Pending rows: gateway MUST return a paid wallet status before applyCompletedPayment runs.
 * - Completed rows missing entitlements: gateway must confirm paid, OR order is gone (404) with a local completed_at.
 * - Never touches failed/cancelled rows or users whose premium already covers the payment date.
 */
const backfillSonicPesaMissingEntitlements = async ({
  days = 14,
  dryRun = true,
  limit = 100,
  pollDelayMs = 500,
  skipPending = false,
} = {}) => {
  const dayCount = Math.min(Math.max(Number(days) || 14, 1), 90);
  const rowLimit = Math.min(Math.max(Number(limit) || 100, 1), 2000);
  const delayMs = Math.min(Math.max(Number(pollDelayMs) || 500, 200), 5000);
  const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));
  const stats = {
    dryRun,
    days: dayCount,
    skipPending,
    pendingChecked: 0,
    pendingGatewayPaid: 0,
    pendingUpgraded: 0,
    completedChecked: 0,
    completedRepaired: 0,
    unlocksRepaired: 0,
    skipped: 0,
    errors: 0,
  };

  const gatewayPaidOrTrustCompleted = async (providerRef, localCompleted) => {
    if (!SONICPESA_API_KEY) {
      return { allow: false, reason: 'SONICPESA_API_KEY not configured' };
    }
    let last = { statusResp: { ok: false, status: 0 }, statusData: {} };
    for (let attempt = 1; attempt <= 4; attempt += 1) {
      last = await pollSonicOrderStatus(providerRef);
      if (last.statusResp.status !== 429) break;
      const wait = Math.min(delayMs * attempt * 2, 8000);
      console.warn('[Backfill] Sonic rate-limited — retrying', providerRef, `in ${wait}ms`);
      await sleep(wait);
    }
    const { statusResp, statusData } = last;
    const msg = String(statusData.message || statusData.error || '').toLowerCase();
    const notFound =
      !statusResp.ok &&
      (msg.includes('no order found') || msg.includes('order not found') || statusResp.status === 404);
    if (notFound) {
      return localCompleted
        ? { allow: true, reason: 'gateway_order_not_found_trust_local_completed' }
        : { allow: false, reason: 'gateway_order_not_found' };
    }
    if (!statusResp.ok) {
      return { allow: false, reason: `gateway_http_${statusResp.status}` };
    }
    const { isCompleted, rawStatus } = evaluateSonicOrderStatusForApply(statusData);
    if (isPaymentTerminalStatus(rawStatus) || SONIC_EXPLICIT_UNPAID_STATUSES.has(rawStatus)) {
      return { allow: false, reason: `gateway_unpaid_${rawStatus}` };
    }
    return isCompleted
      ? { allow: true, reason: 'gateway_confirmed_paid', statusData }
      : { allow: false, reason: `gateway_not_paid_${rawStatus || 'unknown'}` };
  };

  const pending = skipPending
    ? { rows: [] }
    : await query(
        `SELECT id, provider_ref, gateway_ref, user_id, plan, amount_cents, buyer_phone, created_at
           FROM subscription_payments
          WHERE status = 'pending'
            AND payment_provider = 'sonicpesa'
            AND created_at > NOW() - ($1::int * INTERVAL '1 day')
          ORDER BY created_at DESC
          LIMIT $2`,
        [dayCount, rowLimit],
      );

  for (const row of pending.rows) {
    stats.pendingChecked += 1;
    try {
      const gate = await gatewayPaidOrTrustCompleted(row.provider_ref, false);
      await sleep(delayMs);
      if (!gate.allow) {
        stats.skipped += 1;
        if (gate.reason !== 'gateway_unpaid_PENDING') {
          console.log('[Backfill] skip pending', row.provider_ref, gate.reason);
        }
        continue;
      }
      stats.pendingGatewayPaid += 1;
      if (dryRun) {
        console.log('[Backfill] would upgrade pending', row.provider_ref, 'user_id=', row.user_id);
        continue;
      }
      const meta = gate.statusData?.data || gate.statusData || {};
      const result = await tryApplySonicCompletedPayment(row.provider_ref, meta, {
        altRefs: [
          gate.statusData?.data?.order_id,
          gate.statusData?.data?.reference,
          gate.statusData?.reference,
          gate.statusData?.transid,
          row.gateway_ref,
        ].filter(Boolean),
      });
      if (result) {
        stats.pendingUpgraded += 1;
        console.log('[Backfill] upgraded pending', row.provider_ref, 'user=', result.user?.externalId || row.user_id);
      } else {
        stats.skipped += 1;
        console.warn('[Backfill] pending paid at gateway but apply returned null', row.provider_ref);
      }
    } catch (err) {
      stats.errors += 1;
      console.error('[Backfill] pending error', row.provider_ref, err?.message || err);
    }
  }

  const completedMissing = await query(
    `SELECT sp.id, sp.provider_ref, sp.user_id, sp.plan, sp.amount_cents, sp.completed_at,
            u.external_id, u.premium_expires_at
       FROM subscription_payments sp
       JOIN users u ON u.id = sp.user_id
      WHERE sp.status = 'completed'
        AND sp.payment_provider = 'sonicpesa'
        AND sp.completed_at IS NOT NULL
        AND sp.completed_at > NOW() - ($1::int * INTERVAL '1 day')
        AND u.blocked IS NOT TRUE
        AND (
          u.premium_expires_at IS NULL
          OR u.premium_expires_at < sp.completed_at
        )
      ORDER BY sp.completed_at DESC
      LIMIT $2`,
    [dayCount, rowLimit],
  );

  for (const row of completedMissing.rows) {
    stats.completedChecked += 1;
    try {
      const gate = await gatewayPaidOrTrustCompleted(row.provider_ref, true);
      await sleep(delayMs);
      if (!gate.allow) {
        stats.skipped += 1;
        console.log('[Backfill] skip completed-missing-premium', row.provider_ref, gate.reason);
        continue;
      }
      if (dryRun) {
        stats.completedRepaired += 1;
        console.log('[Backfill] would repair completed', row.provider_ref, 'user=', row.external_id);
        continue;
      }
      const interval = await resolvePlanIntervalForPayment(row.plan, row.amount_cents);
      const ok = await repairUserEntitlementsIfNeeded(Number(row.user_id), interval || '30 days');
      if (ok) {
        stats.completedRepaired += 1;
        console.log('[Backfill] repaired completed', row.provider_ref, 'user=', row.external_id);
      } else {
        stats.skipped += 1;
      }
    } catch (err) {
      stats.errors += 1;
      console.error('[Backfill] completed error', row.provider_ref, err?.message || err);
    }
  }

  const missingUnlocks = await query(
    `SELECT DISTINCT ON (sp.user_id)
            sp.user_id, sp.plan, sp.amount_cents, sp.provider_ref, u.external_id
       FROM subscription_payments sp
       JOIN users u ON u.id = sp.user_id
      WHERE sp.status = 'completed'
        AND sp.payment_provider = 'sonicpesa'
        AND sp.completed_at > NOW() - ($1::int * INTERVAL '1 day')
        AND u.blocked IS NOT TRUE
        AND u.premium_expires_at IS NOT NULL
        AND u.premium_expires_at > NOW()
        AND EXISTS (SELECT 1 FROM channels)
        AND EXISTS (
          SELECT 1 FROM channels c
           WHERE NOT EXISTS (
             SELECT 1 FROM user_unlocked_channels uuc
              WHERE uuc.user_id = u.id AND uuc.channel_id = c.id
           )
        )
      ORDER BY sp.user_id, sp.completed_at DESC NULLS LAST
      LIMIT $2`,
    [dayCount, rowLimit],
  ).catch(() => ({ rows: [] }));

  for (const row of missingUnlocks.rows) {
    try {
      if (dryRun) {
        stats.unlocksRepaired += 1;
        console.log('[Backfill] would repair channel unlocks', row.provider_ref, 'user=', row.external_id);
        continue;
      }
      const interval = await resolvePlanIntervalForPayment(row.plan, row.amount_cents);
      const ok = await repairUserEntitlementsIfNeeded(Number(row.user_id), interval || '30 days');
      if (ok) {
        stats.unlocksRepaired += 1;
        console.log('[Backfill] repaired channel unlocks', row.provider_ref, 'user=', row.external_id);
      }
    } catch (err) {
      stats.errors += 1;
      console.error('[Backfill] unlock error', row.provider_ref, err?.message || err);
    }
  }

  return stats;
};

module.exports = router;
module.exports.reconcilePendingSubscriptionPayments = reconcilePendingSubscriptionPayments;
module.exports.backfillSonicPesaMissingEntitlements = backfillSonicPesaMissingEntitlements;
module.exports.__paymentTestHelpers = {
  normalizeAuraxStatusPayload,
  evaluateAuraxOrderStatusForApply,
  extractAuraxWebhookOrderAndPaid,
  extractAuraxPaymentStatus,
  extractSonicWebhookOrderAndPaid,
  extractSonicPaymentStatus,
  evaluateSonicOrderStatusForApply,
  clientFacingSonicPollStatus,
  isSonicUssdPushSent,
  sonicPhoneCandidatesForApi,
  sonicBuyerNameForApi,
  isAuraxPaidRaw,
  isSonicPaidRaw,
  isPaymentTerminalStatus,
  isInsufficientFundsStatus,
  mapTerminalStatusUserMessage,
  resolveAuraxChannelFromPhone,
  isHalotelLocalPhone,
  isAirtelLocalPhone,
  isTigoLocalPhone,
  isVodacomLocalPhone,
  pickPreferredAuraxOrderId,
  collectAuraxOrderRefs,
  coerceAuraxTransactionObject,
  collectPaymentPhoneHints,
  collectPaymentAmountHint,
};
