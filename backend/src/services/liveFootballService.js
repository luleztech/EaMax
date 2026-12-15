/**
 * Live & Multi-Day Football Schedule Service for EaMax Ratiba.
 *
 * Aggregates live scores, ongoing matches, and upcoming 7-day fixtures from:
 *  1. ESPN Public Scoreboard API (no API key required) — CAF, Europe, World, + global live
 *  2. Optional API-Football v3 (if API_FOOTBALL_KEY / APIFOOTBALL_KEY env is set) —
 *     adds deep coverage for Tanzania NBC Premier League (league 567) & CAF competitions.
 *
 * Uses single-flight in-memory caching with stale-while-revalidate so user traffic
 * stays fast and upstream outages never break `/api/schedule`.
 */

const EAT_OFFSET_MS = 3 * 60 * 60 * 1000;
const FETCH_TIMEOUT_MS = 5500;
const CACHE_TTL_LIVE_MS = 45 * 1000;
const CACHE_TTL_IDLE_MS = 3 * 60 * 1000;
const UPCOMING_DAYS_WINDOW = 6; // Today + next 6 days = 7 days total

/**
 * Curated leagues ordered by EaMax regional preference:
 * Tanzania / East Africa -> CAF -> Europe Elite -> World / Top Leagues.
 */
const ESPN_LEAGUES = [
  // Tanzania & East Africa (Tier 1)
  { slug: 'tza.1', name: 'NBC Premier League', group: 'tanzania', priority: 10, gradient: ['#16A34A', '#14532D'] },
  { slug: 'ken.1', name: 'FKF Premier League', group: 'tanzania', priority: 16, gradient: ['#15803D', '#052E16'] },
  { slug: 'uga.1', name: 'Uganda Premier League', group: 'tanzania', priority: 18, gradient: ['#CA8A04', '#713F12'] },

  // CAF & Africa (Tier 2)
  { slug: 'caf.champions', name: 'CAF Champions League', group: 'caf', priority: 20, gradient: ['#D97706', '#78350F'] },
  { slug: 'caf.confed', name: 'CAF Confederation Cup', group: 'caf', priority: 22, gradient: ['#EA580C', '#7C2D12'] },
  { slug: 'caf.nations', name: 'AFCON', group: 'caf', priority: 24, gradient: ['#16A34A', '#166534'] },
  { slug: 'caf.nations_qual', name: 'AFCON Qualifiers', group: 'caf', priority: 26, gradient: ['#15803D', '#14532D'] },
  { slug: 'fifa.worldq.caf', name: 'World Cup Qualifiers (CAF)', group: 'caf', priority: 28, gradient: ['#059669', '#064E3B'] },
  { slug: 'rsa.1', name: 'Betway Premiership', group: 'caf', priority: 32, gradient: ['#0D9488', '#134E4A'] },

  // Europe Top Leagues & Cups (Tier 3)
  { slug: 'uefa.champions', name: 'UEFA Champions League', group: 'europe', priority: 40, gradient: ['#2563EB', '#1E3A8A'] },
  { slug: 'eng.1', name: 'Premier League', group: 'europe', priority: 42, gradient: ['#7C3AED', '#4C1D95'] },
  { slug: 'esp.1', name: 'La Liga', group: 'europe', priority: 44, gradient: ['#E8002D', '#7F1D1D'] },
  { slug: 'ita.1', name: 'Serie A', group: 'europe', priority: 46, gradient: ['#0284C7', '#0C4A6E'] },
  { slug: 'ger.1', name: 'Bundesliga', group: 'europe', priority: 48, gradient: ['#DC2626', '#7F1D1D'] },
  { slug: 'fra.1', name: 'Ligue 1', group: 'europe', priority: 50, gradient: ['#1D4ED8', '#1E3A8A'] },
  { slug: 'uefa.europa', name: 'UEFA Europa League', group: 'europe', priority: 52, gradient: ['#F97316', '#9A3412'] },
  { slug: 'uefa.europa.conf', name: 'UEFA Conference League', group: 'europe', priority: 54, gradient: ['#10B981', '#065F46'] },
  { slug: 'eng.fa', name: 'FA Cup', group: 'europe', priority: 56, gradient: ['#B91C1C', '#450A0A'] },
  { slug: 'eng.league_cup', name: 'Carabao Cup', group: 'europe', priority: 58, gradient: ['#0F766E', '#134E4A'] },
  { slug: 'esp.copa_del_rey', name: 'Copa del Rey', group: 'europe', priority: 60, gradient: ['#C2410C', '#7C2D12'] },
  { slug: 'uefa.nations', name: 'UEFA Nations League', group: 'europe', priority: 62, gradient: ['#1D4A82', '#2C6DB5'] },
  { slug: 'por.1', name: 'Primeira Liga', group: 'europe', priority: 64, gradient: ['#059669', '#064E3B'] },
  { slug: 'ned.1', name: 'Eredivisie', group: 'europe', priority: 66, gradient: ['#EA580C', '#7C2D12'] },

  // World & Other Top Leagues (Tier 4)
  { slug: 'fifa.world', name: 'FIFA World Cup', group: 'world', priority: 70, gradient: ['#D97706', '#78350F'] },
  { slug: 'fifa.friendly', name: 'International Friendly', group: 'world', priority: 72, gradient: ['#2563EB', '#1E3A8A'] },
  { slug: 'ksa.1', name: 'Saudi Pro League', group: 'world', priority: 74, gradient: ['#16A34A', '#14532D'] },
  { slug: 'usa.1', name: 'MLS', group: 'world', priority: 76, gradient: ['#1D4A82', '#0F172A'] },
  { slug: 'bra.1', name: 'Brasileirão', group: 'world', priority: 78, gradient: ['#CA8A04', '#713F12'] },
  { slug: 'conmebol.libertadores', name: 'Copa Libertadores', group: 'world', priority: 80, gradient: ['#B45309', '#451A03'] },
];

const TANZANIA_TEAM_PATTERNS = [
  /\bsimba\b/i,
  /\byoung africans\b/i,
  /\byanga\b/i,
  /\bazam\b/i,
  /\bsingida\b/i,
  /\bcoastal union\b/i,
  /\bnamungo\b/i,
  /\btabora united\b/i,
  /\bkagera sugar\b/i,
  /\bjkt tanzania\b/i,
  /\bkmc\b/i,
  /\bdodoma jiji\b/i,
  /\bmashujaa\b/i,
  /\bfountain gate\b/i,
  /\bpamba jiji\b/i,
  /\bken gold\b/i,
  /\bmtibwa\b/i,
  /\bgeita gold\b/i,
  /\btanzania\b/i,
  /\btaifa stars\b/i,
];

const isTanzaniaRelated = (team1, team2, leagueName) => {
  const hay = `${team1 || ''} ${team2 || ''} ${leagueName || ''}`;
  if (/tanzania|ligi kuu|nbc premier/i.test(hay)) return true;
  return TANZANIA_TEAM_PATTERNS.some((rx) => rx.test(hay));
};

const pad2 = (n) => String(n).padStart(2, '0');

/** Format a UTC Date as YYYYMMDD in EAT (UTC+3). */
const toEatYmd = (date) => {
  const eat = new Date(date.getTime() + EAT_OFFSET_MS);
  return `${eat.getUTCFullYear()}${pad2(eat.getUTCMonth() + 1)}${pad2(eat.getUTCDate())}`;
};

/** Format a UTC Date as ISO wall-clock with +03:00 offset so Flutter reads exact EAT time. */
const toEatIso = (date) => {
  const eat = new Date(date.getTime() + EAT_OFFSET_MS);
  return (
    `${eat.getUTCFullYear()}-${pad2(eat.getUTCMonth() + 1)}-${pad2(eat.getUTCDate())}` +
    `T${pad2(eat.getUTCHours())}:${pad2(eat.getUTCMinutes())}:${pad2(eat.getUTCSeconds())}+03:00`
  );
};

const toEatDateString = (date) => {
  const eat = new Date(date.getTime() + EAT_OFFSET_MS);
  return `${eat.getUTCFullYear()}-${pad2(eat.getUTCMonth() + 1)}-${pad2(eat.getUTCDate())}`;
};

const normalizeTeamKey = (name) =>
  String(name || '')
    .toLowerCase()
    .replace(/\b(fc|sc|cf|ac|afc|club|sporting|united|utd|city|athletic|real|de|al)\b/g, ' ')
    .replace(/[^a-z0-9]+/g, ' ')
    .trim();

const mapEspnStatus = (statusObj) => {
  const state = String(statusObj?.type?.state || '').toLowerCase();
  const completed = statusObj?.type?.completed === true;
  const shortDetail = String(statusObj?.type?.shortDetail || '').trim();
  const detail = String(statusObj?.type?.detail || '').trim();
  const displayClock = String(statusObj?.displayClock || '').trim();
  const statusName = String(statusObj?.type?.name || '').toUpperCase();

  if (state === 'in') {
    let minute = shortDetail || displayClock || 'LIVE';
    if (statusName.includes('HALFTIME') || /^ht$/i.test(shortDetail)) {
      minute = 'HT';
    } else if (/^\d+(\+\d+)?'$/.test(shortDetail)) {
      minute = shortDetail;
    } else if (displayClock && /^\d+/.test(displayClock)) {
      const mins = parseInt(displayClock, 10);
      minute = Number.isFinite(mins) ? `${mins}'` : shortDetail || 'LIVE';
    }
    return { matchStatus: 'live', live: true, matchMinute: minute };
  }

  if (state === 'post' || completed) {
    let label = 'FT';
    if (/aet/i.test(shortDetail) || /extra/i.test(detail)) label = 'AET';
    else if (/pen/i.test(shortDetail) || /pen/i.test(detail)) label = 'PEN';
    else if (/postponed/i.test(detail)) label = 'PPD';
    else if (/canceled|cancelled/i.test(detail)) label = 'CANC';
    return { matchStatus: 'finished', live: false, matchMinute: label };
  }

  if (/postponed/i.test(detail) || statusName.includes('POSTPONED')) {
    return { matchStatus: 'postponed', live: false, matchMinute: 'PPD' };
  }

  return { matchStatus: 'upcoming', live: false, matchMinute: '' };
};

const parseScore = (val) => {
  if (val === null || val === undefined || val === '') return null;
  const n = Number(val);
  return Number.isFinite(n) ? n : null;
};

const parseEspnEvent = (event, leagueMeta, leagueLogo) => {
  const comp = Array.isArray(event?.competitions) ? event.competitions[0] : null;
  if (!comp) return null;
  const competitors = Array.isArray(comp.competitors) ? comp.competitors : [];
  const home = competitors.find((c) => c.homeAway === 'home') || competitors[0];
  const away = competitors.find((c) => c.homeAway === 'away') || competitors[1];
  if (!home || !away) return null;

  const team1 = String(home?.team?.shortDisplayName || home?.team?.displayName || home?.team?.name || '').trim();
  const team2 = String(away?.team?.shortDisplayName || away?.team?.displayName || away?.team?.name || '').trim();
  if (!team1 || !team2) return null;

  const dt = new Date(comp.date || event.date);
  if (Number.isNaN(dt.getTime())) return null;

  const statusObj = comp.status || event.status || {};
  const { matchStatus, live, matchMinute } = mapEspnStatus(statusObj);

  const showScores = matchStatus === 'live' || matchStatus === 'finished';
  const homeScore = showScores ? parseScore(home.score) : null;
  const awayScore = showScores ? parseScore(away.score) : null;

  const homeLogo = String(home?.team?.logo || home?.team?.logos?.[0]?.href || '').trim();
  const awayLogo = String(away?.team?.logo || away?.team?.logos?.[0]?.href || '').trim();
  const venue = String(comp?.venue?.fullName || '').trim();

  const tzBoost = isTanzaniaRelated(team1, team2, leagueMeta.name);
  const effectiveGroup = tzBoost && leagueMeta.group !== 'caf' ? 'tanzania' : leagueMeta.group;
  const effectivePriority = tzBoost ? Math.min(leagueMeta.priority, 12) : leagueMeta.priority;

  return {
    id: `live-espn-${event.id}`,
    externalEventId: String(event.id),
    source: 'live_feed',
    dateTime: toEatIso(dt),
    kickoffUtc: dt.toISOString(),
    title: `${team1} vs ${team2}`,
    subtitle: leagueMeta.name,
    league: leagueMeta.name,
    leagueSlug: leagueMeta.slug,
    leagueGroup: effectiveGroup,
    leaguePriority: effectivePriority,
    isTanzania: tzBoost,
    leagueLogo: leagueLogo || '',
    channel: '',
    channelId: null,
    channel_id: null,
    imageUrl: leagueLogo || homeLogo || '',
    image_url: leagueLogo || homeLogo || '',
    team1,
    team2,
    homeLogo,
    awayLogo,
    homeScore,
    awayScore,
    matchStatus,
    matchMinute,
    venue,
    icon: 'sports_soccer_rounded',
    live,
    active: true,
    gradient: leagueMeta.gradient || ['#1D4A82', '#2C6DB5'],
  };
};

async function fetchJsonSafe(url, headers = {}) {
  try {
    const res = await fetch(url, {
      headers: {
        Accept: 'application/json',
        ...headers,
      },
      signal: AbortSignal.timeout(FETCH_TIMEOUT_MS),
    });
    if (!res.ok) return null;
    return await res.json();
  } catch (_) {
    return null;
  }
}

async function fetchEspnLeague(leagueMeta, todayYmd, endYmd) {
  const baseUrl = `https://site.api.espn.com/apis/site/v2/sports/soccer/${encodeURIComponent(leagueMeta.slug)}/scoreboard`;
  const data = await fetchJsonSafe(baseUrl);
  if (!data) return { items: [], leagueIdMap: {} };

  const leagueInfo = Array.isArray(data.leagues) ? data.leagues[0] : null;
  const leagueLogo = String(leagueInfo?.logos?.[0]?.href || '').trim();
  const leagueName = leagueMeta.name || String(leagueInfo?.name || leagueMeta.slug);
  const meta = { ...leagueMeta, name: leagueName };
  const leagueIdMap = {};
  if (leagueInfo?.id) {
    leagueIdMap[String(leagueInfo.id)] = { meta, leagueLogo };
  }

  const rawEvents = Array.isArray(data.events) ? [...data.events] : [];

  // Pull upcoming matchdays in [today .. today + 7 days] directly from ESPN's league calendar
  const calendar = Array.isArray(leagueInfo?.calendar) ? leagueInfo.calendar : [];
  const targetDays = [];
  for (const entry of calendar) {
    const raw = typeof entry === 'string' ? entry : (entry?.startDate || entry?.value || '');
    if (!raw) continue;
    const ymd = String(raw).slice(0, 10).replace(/-/g, '');
    if (ymd.length === 8 && ymd >= todayYmd && ymd <= endYmd && !targetDays.includes(ymd)) {
      targetDays.push(ymd);
    }
  }

  // Always check today explicitly if not already fetched, plus up to 5 upcoming matchdays
  const datesToFetch = targetDays.slice(0, 5);
  if (!datesToFetch.includes(todayYmd)) {
    datesToFetch.unshift(todayYmd);
  }

  const dayPayloads = await Promise.all(
    datesToFetch.map((ymd) => fetchJsonSafe(`${baseUrl}?dates=${ymd}&limit=50`)),
  );
  for (const payload of dayPayloads) {
    if (payload && Array.isArray(payload.events)) {
      rawEvents.push(...payload.events);
    }
  }

  const seenEventIds = new Set();
  const out = [];
  for (const ev of rawEvents) {
    if (!ev?.id || seenEventIds.has(String(ev.id))) continue;
    seenEventIds.add(String(ev.id));
    const parsed = parseEspnEvent(ev, meta, leagueLogo);
    if (!parsed) continue;
    // Keep live matches + today + upcoming 7 days (skip old finished days before today)
    const evYmd = String(parsed.dateTime || '').slice(0, 10).replace(/-/g, '');
    if (!parsed.live && evYmd && (evYmd < todayYmd || evYmd > endYmd)) continue;
    out.push(parsed);
  }
  return { items: out, leagueIdMap };
}

/**
 * Fetch ESPN's global live scoreboard (`soccer/all/scoreboard`) for today
 * so any live cup/league match currently in-play also appears in Ratiba.
 */
async function fetchEspnAllToday(todayYmd, leagueIdMap) {
  const data = await fetchJsonSafe(
    `https://site.api.espn.com/apis/site/v2/sports/soccer/all/scoreboard?dates=${todayYmd}&limit=100`,
  );
  if (!data || !Array.isArray(data.events)) return [];

  const out = [];
  for (const ev of data.events) {
    const state = String(ev?.status?.type?.state || ev?.competitions?.[0]?.status?.type?.state || '').toLowerCase();
    // Only pull live or today's top games from the global catch-all feed
    const uidMatch = String(ev?.uid || '').match(/~l:(\d+)~/);
    const leagueId = uidMatch ? uidMatch[1] : null;
    const mapped = leagueId ? leagueIdMap[leagueId] : null;

    if (!mapped && state !== 'in') continue;

    const seasonSlug = String(ev?.season?.slug || '')
      .replace(/-/g, ' ')
      .replace(/\b\w/g, (c) => c.toUpperCase());
    const meta = mapped
      ? mapped.meta
      : {
          slug: `espn.${leagueId || 'live'}`,
          name: seasonSlug && seasonSlug.length > 2 ? `Live · ${seasonSlug}` : 'Live Football',
          group: 'world',
          priority: 82,
          gradient: ['#1D4A82', '#2C6DB5'],
        };
    const parsed = parseEspnEvent(ev, meta, mapped?.leagueLogo || '');
    if (parsed) out.push(parsed);
  }
  return out;
}

/**
 * Optional API-Football v3 fetcher (activates automatically when API_FOOTBALL_KEY is set).
 * Gives deep live-score & multi-day fixture coverage for Tanzania NBC Premier League (567)
 * and CAF competitions (12 = CAF Champions League, 20 = CAF Confederation Cup).
 */
async function fetchApiFootballExtra(now) {
  const apiKey = (process.env.API_FOOTBALL_KEY || process.env.APIFOOTBALL_KEY || '').trim();
  if (!apiKey) return [];

  const fromStr = toEatDateString(now);
  const toDate = new Date(now.getTime() + UPCOMING_DAYS_WINDOW * 24 * 60 * 60 * 1000);
  const toStr = toEatDateString(toDate);

  // Determine current football season year (Aug-Jul seasons start in Aug of previous year)
  const eatNow = new Date(now.getTime() + EAT_OFFSET_MS);
  const season = eatNow.getUTCMonth() >= 6 ? eatNow.getUTCFullYear() : eatNow.getUTCFullYear() - 1;

  const targetLeagues = [
    { id: 567, name: 'NBC Premier League (TZ)', group: 'tanzania', priority: 5, gradient: ['#16A34A', '#14532D'] },
    { id: 12, name: 'CAF Champions League', group: 'caf', priority: 18, gradient: ['#D97706', '#78350F'] },
    { id: 20, name: 'CAF Confederation Cup', group: 'caf', priority: 20, gradient: ['#EA580C', '#7C2D12'] },
  ];

  const headers = { 'x-apisports-key': apiKey };
  const results = await Promise.all(
    targetLeagues.map(async (lg) => {
      const url = `https://v3.football.api-sports.io/fixtures?league=${lg.id}&season=${season}&from=${fromStr}&to=${toStr}`;
      const data = await fetchJsonSafe(url, headers);
      if (!data || !Array.isArray(data.response)) return [];
      const items = [];
      for (const row of data.response) {
        const fx = row?.fixture;
        const teams = row?.teams;
        const goals = row?.goals;
        const league = row?.league;
        if (!fx?.id || !teams?.home?.name || !teams?.away?.name) continue;
        const dt = new Date(fx.date);
        if (Number.isNaN(dt.getTime())) continue;

        const shortStatus = String(fx.status?.short || 'NS').toUpperCase();
        const elapsed = fx.status?.elapsed;
        const liveCodes = new Set(['1H', 'HT', '2H', 'ET', 'BT', 'P', 'LIVE', 'INT']);
        const doneCodes = new Set(['FT', 'AET', 'PEN']);

        let matchStatus = 'upcoming';
        let live = false;
        let matchMinute = '';
        if (liveCodes.has(shortStatus)) {
          matchStatus = 'live';
          live = true;
          matchMinute = shortStatus === 'HT' ? 'HT' : (elapsed ? `${elapsed}'` : 'LIVE');
        } else if (doneCodes.has(shortStatus)) {
          matchStatus = 'finished';
          matchMinute = shortStatus;
        }

        const team1 = String(teams.home.name).trim();
        const team2 = String(teams.away.name).trim();
        const showScores = matchStatus === 'live' || matchStatus === 'finished';

        items.push({
          id: `live-apifb-${fx.id}`,
          externalEventId: String(fx.id),
          source: 'live_feed',
          dateTime: toEatIso(dt),
          kickoffUtc: dt.toISOString(),
          title: `${team1} vs ${team2}`,
          subtitle: league?.name || lg.name,
          league: league?.name || lg.name,
          leagueSlug: `apifb.${lg.id}`,
          leagueGroup: lg.group,
          leaguePriority: lg.priority,
          isTanzania: lg.group === 'tanzania' || isTanzaniaRelated(team1, team2, lg.name),
          leagueLogo: String(league?.logo || ''),
          channel: '',
          channelId: null,
          channel_id: null,
          imageUrl: String(league?.logo || teams.home.logo || ''),
          image_url: String(league?.logo || teams.home.logo || ''),
          team1,
          team2,
          homeLogo: String(teams.home.logo || ''),
          awayLogo: String(teams.away.logo || ''),
          homeScore: showScores ? parseScore(goals?.home) : null,
          awayScore: showScores ? parseScore(goals?.away) : null,
          matchStatus,
          matchMinute,
          venue: String(fx.venue?.name || ''),
          icon: 'sports_soccer_rounded',
          live,
          active: true,
          gradient: lg.gradient,
        });
      }
      return items;
    }),
  );

  return results.flat();
}

const dedupeMatches = (items) => {
  const seen = new Map();
  for (const item of items) {
    const dayKey = String(item.dateTime || '').slice(0, 10);
    const pairKey = `${dayKey}|${normalizeTeamKey(item.team1)}|${normalizeTeamKey(item.team2)}`;
    const existing = seen.get(pairKey);
    if (!existing) {
      seen.set(pairKey, item);
    } else if (item.leaguePriority < existing.leaguePriority || (item.live && !existing.live)) {
      seen.set(pairKey, item);
    }
  }
  return Array.from(seen.values());
};

const sortMatches = (items) => {
  const statusRank = (m) => {
    if (m.matchStatus === 'live' || m.live) return 0;
    if (m.matchStatus === 'upcoming') return 1;
    if (m.matchStatus === 'finished') return 2;
    return 3;
  };
  return [...items].sort((a, b) => {
    const dayA = String(a.dateTime || '').slice(0, 10);
    const dayB = String(b.dateTime || '').slice(0, 10);
    if (dayA !== dayB) return dayA.localeCompare(dayB);

    const sr = statusRank(a) - statusRank(b);
    if (sr !== 0) return sr;

    const pr = (a.leaguePriority ?? 50) - (b.leaguePriority ?? 50);
    if (pr !== 0) return pr;

    return String(a.dateTime || '').localeCompare(String(b.dateTime || ''));
  });
};

let cache = {
  items: [],
  fetchedAt: 0,
  hasLive: false,
};
let inFlightPromise = null;

async function refreshLiveFixtures() {
  const now = new Date();
  const startYmd = toEatYmd(now);
  const endDate = new Date(now.getTime() + UPCOMING_DAYS_WINDOW * 24 * 60 * 60 * 1000);
  const endYmd = toEatYmd(endDate);

  const [espnBatches, apiFbItems] = await Promise.all([
    Promise.all(ESPN_LEAGUES.map((lg) => fetchEspnLeague(lg, startYmd, endYmd))),
    fetchApiFootballExtra(now),
  ]);

  const leagueIdMap = {};
  const espnItems = [];
  for (const batch of espnBatches) {
    if (batch?.items?.length) espnItems.push(...batch.items);
    if (batch?.leagueIdMap) Object.assign(leagueIdMap, batch.leagueIdMap);
  }

  const allTodayLive = await fetchEspnAllToday(startYmd, leagueIdMap).catch(() => []);

  const combined = [...apiFbItems, ...espnItems, ...allTodayLive];
  const deduped = sortMatches(dedupeMatches(combined));
  const hasLive = deduped.some((m) => m.live === true || m.matchStatus === 'live');

  cache = {
    items: deduped,
    fetchedAt: Date.now(),
    hasLive,
  };
  return cache;
}

/**
 * Get live & upcoming multi-day football fixtures with stale-while-revalidate caching.
 */
async function getLiveFootballFixtures({ forceRefresh = false } = {}) {
  const age = Date.now() - cache.fetchedAt;
  const ttl = cache.hasLive ? CACHE_TTL_LIVE_MS : CACHE_TTL_IDLE_MS;

  if (!forceRefresh && cache.items.length > 0 && age < ttl) {
    return cache;
  }

  // If we have stale cache (less than 15 minutes old), serve immediately & refresh in background
  if (!forceRefresh && cache.items.length > 0 && age < 15 * 60 * 1000) {
    if (!inFlightPromise) {
      inFlightPromise = refreshLiveFixtures()
        .catch(() => cache)
        .finally(() => {
          inFlightPromise = null;
        });
    }
    return cache;
  }

  if (!inFlightPromise) {
    inFlightPromise = refreshLiveFixtures()
      .catch(() => cache)
      .finally(() => {
        inFlightPromise = null;
      });
  }

  try {
    return await inFlightPromise;
  } catch (_) {
    return cache;
  }
}

/**
 * Merge manual admin schedule items with live football fixtures.
 * - If an admin schedule item matches a live fixture on the same day, enrich the admin
 *   item with live score, minute, team logos, and league metadata while preserving its
 *   linked EaMax channel!
 * - Append all other live & upcoming fixtures so Ratiba is always rich and up-to-date.
 */
function mergeScheduleWithLiveFixtures(manualItems, liveItems) {
  const usedLiveIds = new Set();
  const enrichedManual = (manualItems || []).map((item) => {
    const manualT1 = normalizeTeamKey(item.team1 || (item.title || '').split(/\s+vs\.?\s+/i)[0]);
    const manualT2 = normalizeTeamKey(item.team2 || (item.title || '').split(/\s+vs\.?\s+/i)[1]);
    const manualDay = String(item.dateTime || '').slice(0, 10);

    let matched = null;
    if (manualT1 && manualT2) {
      matched = (liveItems || []).find((lv) => {
        if (usedLiveIds.has(lv.id)) return false;
        const lvDay = String(lv.dateTime || '').slice(0, 10);
        if (manualDay && lvDay && manualDay !== lvDay) return false;
        const l1 = normalizeTeamKey(lv.team1);
        const l2 = normalizeTeamKey(lv.team2);
        return (
          (l1.includes(manualT1) || manualT1.includes(l1)) &&
          (l2.includes(manualT2) || manualT2.includes(l2))
        );
      });
    }

    const tzFlag = isTanzaniaRelated(item.team1 || item.title, item.team2, item.subtitle);

    if (matched) {
      usedLiveIds.add(matched.id);
      return {
        ...item,
        source: 'admin_enriched',
        league: matched.league || item.subtitle || '',
        leagueGroup: matched.leagueGroup || (tzFlag ? 'tanzania' : 'caf'),
        leaguePriority: Math.min(matched.leaguePriority ?? 15, 5), // Admin-picked matches float high
        leagueLogo: matched.leagueLogo || '',
        homeLogo: matched.homeLogo || '',
        awayLogo: matched.awayLogo || '',
        homeScore: matched.homeScore,
        awayScore: matched.awayScore,
        matchStatus: matched.matchStatus,
        matchMinute: matched.matchMinute,
        venue: matched.venue || '',
        isTanzania: matched.isTanzania || tzFlag,
        live: item.live === true || matched.live === true,
      };
    }

    return {
      ...item,
      source: 'admin',
      league: item.subtitle || '',
      leagueGroup: tzFlag ? 'tanzania' : 'featured',
      leaguePriority: 1,
      isTanzania: tzFlag,
      matchStatus: item.live === true ? 'live' : 'upcoming',
      matchMinute: item.live === true ? 'LIVE' : '',
      homeScore: null,
      awayScore: null,
      homeLogo: '',
      awayLogo: '',
      leagueLogo: '',
    };
  });

  const extraLive = (liveItems || []).filter((lv) => !usedLiveIds.has(lv.id));
  return [...enrichedManual, ...extraLive];
}

module.exports = {
  getLiveFootballFixtures,
  mergeScheduleWithLiveFixtures,
  ESPN_LEAGUES,
};
