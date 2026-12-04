const crypto = require('crypto');
const rateLimit = require('express-rate-limit');

const ADMIN_KEY = () => String(process.env.ADMIN_API_KEY || 'super-secret-admin-key').trim();

/** Paths served only to EaAdmin — never count against mobile rate limits. */
function isAdminApiPath(req) {
  const path = apiPath(req);
  return (
    path.startsWith('/api/admin') ||
    path.startsWith('/api/dashboard') ||
    path.startsWith('/api/partner')
  );
}

/** EaAdmin may call a few public settings routes with X-Admin-Key — skip those too. */
function hasValidAdminKey(req) {
  const provided = String(req.headers['x-admin-key'] || '').trim();
  return provided.length > 0 && provided === ADMIN_KEY();
}

function apiPath(req) {
  return String(
    req.originalUrl ||
    (req.baseUrl ? `${req.baseUrl}${req.path || ''}` : req.url || ''),
  ).toLowerCase();
}

function isPlaybackMediaPath(req) {
  const path = apiPath(req).split('?')[0];
  return /\/api\/channels\/\d+\/play\.(m3u8|mpd|mp4)$/.test(path)
    || path.startsWith('/api/playback/relay') // includes /relay/license (no app-signature)
    || path.startsWith('/api/playback/dash/') // relative DASH SegmentTemplate
    || path.startsWith('/api/playback/embed/'); // hosted webplayer HTML
}

function shouldSkipRateLimit(req) {
  return isAdminApiPath(req) || hasValidAdminKey(req) || isPlaybackMediaPath(req);
}

function isPaymentStartRoute(req) {
  const path = apiPath(req);
  const method = String(req.method || 'GET').toUpperCase();
  return method === 'POST' && (path.endsWith('/start') || path.endsWith('/aurax/start'));
}

function isPromotionAnalyticsRoute(req) {
  const path = apiPath(req);
  const method = String(req.method || 'GET').toUpperCase();
  return method === 'POST' && /\/api\/promotions\/\d+\/(view|click|close)$/.test(path);
}

function isPaymentsApiPath(req) {
  return apiPath(req).startsWith('/api/payments');
}

/** Prefer the real client IP behind Railway / reverse proxies. */
function clientIp(req) {
  const xff = String(req.headers['x-forwarded-for'] || '').split(',')[0].trim();
  if (xff) return xff;
  return req.ip || 'unknown';
}

/** Stable, opaque install identity; never trust arbitrary client text as a key. */
function deviceRateLimitKey(req) {
  const deviceId = String(req.headers['x-device-id'] || '').trim().toLowerCase();
  if (!/^[a-f0-9]{32}$/.test(deviceId)) return null;
  const digest = crypto.createHash('sha256').update(deviceId).digest('hex');
  return `device:${digest}`;
}

function playbackTokenFromRequest(req) {
  const method = String(req.method || '').toUpperCase();
  const rawPath = String(req.originalUrl || req.url || '').split('?')[0];
  const path = rawPath.toLowerCase();
  const licensePost = method === 'POST' && path === '/api/playback/relay/license';
  if (method !== 'GET' && !licensePost) return null;
  const hostedPlayer = method === 'GET' && (
    path === '/api/playback/embed/player.php' ||
    path === '/api/playback/embed/player'
  );
  if (path === '/api/playback/relay' || licensePost || hostedPlayer) {
    const token = req.query?.e;
    return typeof token === 'string' && token
      ? { token, sessionToken: req.query?.sid }
      : null;
  }
  const sessionMatch = rawPath.match(/^\/api\/playback\/dash\/([^/]+)\/s\/([^/]+)\/[^/]+$/i);
  if (sessionMatch) {
    return {
      token: sessionMatch[1],
      sessionToken: sessionMatch[2],
    };
  }
  const match = rawPath.match(/^\/api\/playback\/dash\/([^/]+)\/[^/]+$/i);
  if (match) return { token: match[1], sessionToken: req.query?.sid };
  const playerMatch = rawPath.match(/^\/api\/channels\/(\d+)\/play\.(?:m3u8|mpd|mp4)$/i);
  const sessionToken = req.query?.sid;
  if (playerMatch && typeof sessionToken === 'string' && sessionToken) {
    return {
      token: sessionToken,
      sessionChannelId: playerMatch[1],
    };
  }
  const segmentMatch = rawPath.match(/^\/api\/channels\/(\d+)\/[^/]+\.(?:mp4|m4s|m4a|m4v|cmfv|cmfa|aac|ts)$/i);
  if (segmentMatch && typeof sessionToken === 'string' && sessionToken) {
    return {
      token: sessionToken,
      sessionChannelId: segmentMatch[1],
    };
  }
  return null;
}

function playbackRateLimitKey(req) {
  const requestToken = playbackTokenFromRequest(req);
  if (requestToken) {
    try {
      const { openPlaybackSession, openRelay } =
        require('../services/embedPlaybackService');
      const isPlayerUrl = requestToken.sessionChannelId != null;
      const payload = isPlayerUrl
        ? openPlaybackSession(requestToken.token)
        : openRelay(requestToken.token);
      const matchesChannel = isPlayerUrl
        ? String(payload?.channelId) === requestToken.sessionChannelId
        : false;
      if (payload && isPlayerUrl && matchesChannel) {
        const digest = crypto.createHash('sha256').update(requestToken.token).digest('hex');
        return `playback:token:${digest}`;
      }
      if (payload && !isPlayerUrl) {
        const session = typeof requestToken.sessionToken === 'string'
          ? openPlaybackSession(requestToken.sessionToken)
          : null;
        const matchesChannel = session && payload.channelId != null &&
          Number(session.channelId) === Number(payload.channelId);
        const keyToken = matchesChannel ? requestToken.sessionToken : requestToken.token;
        const digest = crypto.createHash('sha256').update(keyToken).digest('hex');
        return `playback:token:${digest}`;
      }
    } catch (_) {
      // Invalid or expired tokens remain subject to the client-IP limit.
    }
  }
  return `playback:${clientIp(req)}`;
}

/** Keep catalog budgets per install so carrier NATs do not couple unrelated devices. */
function catalogRateLimitKey(req) {
  const bundle = String(req.headers['x-app-bundle'] || '').trim();
  const deviceKey = deviceRateLimitKey(req);
  if (deviceKey) return `catalog:${bundle || 'app'}:${deviceKey}`;
  if (bundle === 'com.eamax') {
    return `catalog:${bundle}:${clientIp(req)}`;
  }
  return `catalog:${clientIp(req)}`;
}

const catalogDeviceMax = Number(process.env.RATE_LIMIT_CATALOG_MAX || 800);
// Older app versions do not send X-Device-ID; leave ample headroom for carrier NATs.
const catalogLegacyMax = Number(
  process.env.RATE_LIMIT_CATALOG_LEGACY_MAX || Math.max(catalogDeviceMax, 20000),
);

/**
 * Read-heavy catalog routes (channels list, carousel, settings, matches).
 * The legacy IP-only bucket has a larger cap because many mobile devices share one public IP.
 */
const catalogLimiter = rateLimit({
  windowMs: 15 * 60 * 1000,
  max: (req) => (deviceRateLimitKey(req) ? catalogDeviceMax : catalogLegacyMax),
  standardHeaders: true,
  legacyHeaders: false,
  message: { error: 'Maombi mengi sana. Jaribu tena baadaye.' },
  skip: shouldSkipRateLimit,
  keyGenerator: catalogRateLimitKey,
});

/**
 * User API limits are scoped to the install when available, so devices sharing an account
 * do not exhaust one another's allowance.
 */
function userRateLimitKey(req) {
  const path = apiPath(req);
  const match = path.match(/\/api\/users\/([^/]+)/);
  const segment = match?.[1];
  const deviceKey = deviceRateLimitKey(req);
  if (segment && segment !== 'register' && segment !== 'resolve-by-fcm') {
    return `user:${decodeURIComponent(segment)}${deviceKey ? `:${deviceKey}` : ''}`;
  }
  const ext = req.body?.externalId;
  if (ext && String(ext).trim()) {
    return `user:${String(ext).trim()}${deviceKey ? `:${deviceKey}` : ''}`;
  }
  return `user-ip:${clientIp(req)}`;
}

const userLimiter = rateLimit({
  windowMs: 15 * 60 * 1000,
  max: Number(process.env.RATE_LIMIT_USER_MAX || 400),
  standardHeaders: true,
  legacyHeaders: false,
  message: { error: 'Maombi mengi sana. Jaribu tena baadaye.' },
  skip: shouldSkipRateLimit,
  keyGenerator: userRateLimitKey,
});

/**
 * General API rate limiter — protects write-heavy / user routes.
 * Payment routes and promotion analytics are excluded (separate limiters below).
 */
const generalLimiter = rateLimit({
  windowMs: 15 * 60 * 1000,
  max: Number(process.env.RATE_LIMIT_MAX || 300),
  standardHeaders: true,
  legacyHeaders: false,
  message: { error: 'Maombi mengi sana. Jaribu tena baadaye.' },
  skip: (req) => {
    if (shouldSkipRateLimit(req)) return true;
    if (isPaymentsApiPath(req) || isPromotionAnalyticsRoute(req)) return true;
    const path = apiPath(req);
    if (path.startsWith('/api/users')) return true;
    const method = String(req.method || 'GET').toUpperCase();
    if (method === 'GET' && (
      path.startsWith('/api/channels') ||
      path.startsWith('/api/carousel') ||
      path.startsWith('/api/settings') ||
      path.startsWith('/api/matches') ||
      path.startsWith('/api/schedule') ||
      path.startsWith('/api/promotions')
    )) {
      return true;
    }
    return false;
  },
});

/**
 * Only limits POST /start (STK / offer payment creation) — NOT status polling.
 * Keyed per user externalId when present so shared IPs are not punished.
 */
const paymentStartLimiter = rateLimit({
  windowMs: 60 * 60 * 1000,
  max: Number(process.env.RATE_LIMIT_PAYMENT_START_MAX || 40),
  standardHeaders: true,
  legacyHeaders: false,
  message: { error: 'Maombi mengi ya malipo. Subiri kidogo kisha jaribu tena.' },
  keyGenerator: (req) => {
    const ext = req.body?.externalId;
    if (ext && String(ext).trim()) return `pay-start:${String(ext).trim()}`;
    return `pay-start-ip:${req.ip}`;
  },
  skip: (req) => shouldSkipRateLimit(req) || !isPaymentStartRoute(req),
});

/**
 * Registration limiter — keyed by externalId so carrier NAT does not block
 * legitimate new installs (shared IP used to exhaust the old IP-only cap).
 */
const authLimiter = rateLimit({
  windowMs: 15 * 60 * 1000,
  max: Number(process.env.RATE_LIMIT_REGISTER_MAX || 300),
  standardHeaders: true,
  legacyHeaders: false,
  message: { error: 'Maombi mengi ya usajili. Subiri kidogo.' },
  skip: shouldSkipRateLimit,
  keyGenerator: (req) => {
    const ext = req.body?.externalId;
    if (ext && String(ext).trim()) return `register:${String(ext).trim()}`;
    return `register-ip:${clientIp(req)}`;
  },
});

/**
 * Segments use signed per-playback keys so carrier NATs do not share one bucket.
 * Unauthenticated playback requests remain limited per client IP.
 */
const playbackLimiter = rateLimit({
  windowMs: 15 * 60 * 1000,
  max: Number(process.env.RATE_LIMIT_PLAYBACK_MAX || 20000),
  standardHeaders: true,
  legacyHeaders: false,
  message: { error: 'Maombi mengi ya playback. Jaribu tena baadaye.' },
  keyGenerator: playbackRateLimitKey,
  skip: (req) => hasValidAdminKey(req),
});

module.exports = {
  generalLimiter,
  catalogLimiter,
  paymentStartLimiter,
  authLimiter,
  userLimiter,
  playbackLimiter,
  playbackRateLimitKey,
  catalogRateLimitKey,
  userRateLimitKey,
  shouldSkipRateLimit,
};
