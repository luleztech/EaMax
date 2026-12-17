/**
 * Tanzania Radio catalog service backed by https://radio-tanzania.com/
 *
 * Fetches all station pages from radio-tanzania.com/stations, parses station
 * metadata (name, stream URL, logo, city, FM frequency, page URL) and genre
 * tags, and caches the full directory in memory with stale-while-revalidate.
 * Always 100% free — no auth or premium gating.
 */

const SOURCE_BASE = 'https://radio-tanzania.com';
const CACHE_TTL_MS = 6 * 60 * 60 * 1000; // 6 hours
const FETCH_TIMEOUT_MS = 12_000;
const MAX_PAGES = 10;

const USER_AGENT =
  'Mozilla/5.0 (Linux; Android 14; Pixel 8) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/125.0.0.0 Mobile Safari/537.36';

const GENRE_ENDPOINTS = [
  { slug: 'news', category: 'habari' },
  { slug: 'talk', category: 'habari' },
  { slug: 'sports', category: 'michezo' },
  { slug: 'gospel', category: 'dini' },
  { slug: 'christian', category: 'dini' },
  { slug: 'islamic', category: 'kiislamu' },
  { slug: 'hits', category: 'muziki' },
  { slug: 'african-music', category: 'muziki' },
  { slug: 'hip-hop', category: 'muziki' },
  { slug: 'afro-beat', category: 'muziki' },
];

const FALLBACK_STATIONS = [
  {
    id: '35938',
    name: 'Clouds FM',
    streamUrl: 'http://eu6.fastcast4u.com:5306/;',
    streamId: '15067',
    logoUrl: 'https://cdn.radoxo.com/images/tanzania/clouds-fm.webp',
    city: 'Dar es Salaam',
    frequency: '88.5 FM',
    meta: 'Dar es Salaam · 88.5 FM',
    pageUrl: 'https://radio-tanzania.com/311-clouds-fm.html',
    category: 'muziki',
    genres: ['muziki', 'habari'],
    rank: 1,
    featured: true,
  },
  {
    id: '35936',
    name: 'East Africa Radio',
    streamUrl: 'https://eatv.radioca.st/stream',
    streamId: '8441',
    logoUrl: 'https://cdn.radoxo.com/images/tanzania/east-africa-radio.webp',
    city: 'Dar es Salaam',
    frequency: '88.1 FM',
    meta: 'Dar es Salaam · 88.1 FM',
    pageUrl: 'https://radio-tanzania.com/307-east-africa-radio.html',
    category: 'muziki',
    genres: ['muziki', 'habari'],
    rank: 2,
    featured: true,
  },
  {
    id: '36062',
    name: 'Radio Free Africa',
    streamUrl: 'https://s3.radio.co/s8df0149e0/listen',
    streamId: '5676',
    logoUrl: 'https://cdn.radoxo.com/images/tanzania/radio-free-africa.webp',
    city: 'Dar es Salaam',
    frequency: '89.3 FM',
    meta: 'Dar es Salaam · 89.3 FM',
    pageUrl: 'https://radio-tanzania.com/566-radio-free-africa.html',
    category: 'habari',
    genres: ['habari', 'muziki'],
    rank: 3,
    featured: true,
  },
  {
    id: '35943',
    name: 'RadioOne',
    streamUrl: 'https://radioonetanzania.radioca.st/stream',
    streamId: '14127',
    logoUrl: 'https://cdn.radoxo.com/images/tanzania/radio-one.webp',
    city: 'Dar es Salaam',
    frequency: '89.7 FM',
    meta: 'Dar es Salaam · 89.7 FM',
    pageUrl: 'https://radio-tanzania.com/317-radioone.html',
    category: 'habari',
    genres: ['habari', 'michezo'],
    rank: 4,
    featured: true,
  },
  {
    id: '35953',
    name: 'Wasafi FM',
    streamUrl: 'https://radio.wasafimedia.co.tz/wasafi',
    streamId: '160418',
    logoUrl: 'https://cdn.radoxo.com/images/tanzania/wasafi-fm.webp',
    city: 'Dar es Salaam',
    frequency: '88.9 FM',
    meta: 'Dar es Salaam · 88.9 FM',
    pageUrl: 'https://radio-tanzania.com/336-wasafi-fm.html',
    category: 'muziki',
    genres: ['muziki', 'michezo'],
    rank: 5,
    featured: true,
  },
  {
    id: '61018',
    name: 'TBC Taifa',
    streamUrl: 'https://a7.asurahosting.com/listen/tbc_taifa/radio.mp3',
    streamId: '204648',
    logoUrl: 'https://cdn.radoxo.com/images/tanzania/tbc-taifa.webp',
    city: 'Dar es Salaam',
    frequency: '94.6 FM',
    meta: 'Dar es Salaam · 94.6 FM',
    pageUrl: 'https://radio-tanzania.com/61018-tbc-taifa.html',
    category: 'habari',
    genres: ['habari', 'michezo'],
    rank: 6,
    featured: true,
  },
  {
    id: '36037',
    name: 'Bongo FM',
    streamUrl: 'https://a7.asurahosting.com/listen/bongo_fm/radio.mp3',
    streamId: '204651',
    logoUrl: 'https://cdn.radoxo.com/images/tanzania/tbc-bongo-fm.webp',
    city: 'Dar es Salaam',
    frequency: '90.0 FM',
    meta: 'Dar es Salaam · 90.0 FM',
    pageUrl: 'https://radio-tanzania.com/519-bongo-fm.html',
    category: 'muziki',
    genres: ['muziki'],
    rank: 7,
    featured: true,
  },
  {
    id: '35935',
    name: 'Radio Maria Tanzania',
    streamUrl: 'https://dreamsiteradiocp2.com/proxy/rmtanzania2?mp=/stream',
    streamId: '160043',
    logoUrl: 'https://cdn.radoxo.com/images/tanzania/radio-maria.webp',
    city: 'Dar es Salaam',
    frequency: '89.1 FM',
    meta: 'Dar es Salaam · 89.1 FM',
    pageUrl: 'https://radio-tanzania.com/306-radio-maria.html',
    category: 'dini',
    genres: ['dini'],
    rank: 8,
    featured: true,
  },
  {
    id: '36065',
    name: 'UFM Radio',
    streamUrl: 'https://stream.zeno.fm/6n5d3a3un0hvv',
    streamId: '121330',
    logoUrl: 'https://cdn.radoxo.com/images/tanzania/ufm-radio.webp',
    city: 'Dar es Salaam',
    frequency: '107.3 FM',
    meta: 'Dar es Salaam · 107.3 FM',
    pageUrl: 'https://radio-tanzania.com/572-ufm-radio.html',
    category: 'habari',
    genres: ['habari', 'muziki'],
    rank: 9,
    featured: true,
  },
  {
    id: '35955',
    name: 'Jembe FM',
    streamUrl: 'https://cast3.asurahosting.com/proxy/jembemed/stream',
    streamId: '40869',
    logoUrl: 'https://cdn.radoxo.com/images/tanzania/jembe-fm.webp',
    city: 'Mwanza',
    frequency: '93.7 FM',
    meta: 'Mwanza · 93.7 FM',
    pageUrl: 'https://radio-tanzania.com/344-jembe-fm.html',
    category: 'muziki',
    genres: ['muziki', 'michezo'],
    rank: 10,
    featured: true,
  },
];

let cache = {
  stations: [],
  cities: [],
  updatedAt: null,
  fetchedAtMs: 0,
};
let inFlight = null;

function decodeHtmlEntities(raw) {
  return String(raw || '')
    .replace(/&amp;/g, '&')
    .replace(/&#039;|&apos;/g, "'")
    .replace(/&quot;/g, '"')
    .replace(/&lt;/g, '<')
    .replace(/&gt;/g, '>')
    .replace(/&middot;|&#183;/g, '·')
    .trim();
}

function parseMeta(meta) {
  const cleaned = decodeHtmlEntities(meta);
  if (!cleaned) return { city: 'Tanzania', frequency: '' };
  const parts = cleaned
    .split(/[·•|]/)
    .map((p) => p.trim())
    .filter(Boolean);
  let city = '';
  let frequency = '';
  for (const part of parts) {
    if (/\b(fm|am|khz|mhz)\b/i.test(part) || /^\d+(\.\d+)?$/.test(part)) {
      frequency = part;
    } else if (!city) {
      city = part;
    }
  }
  return {
    city: city || 'Tanzania',
    frequency,
  };
}

function inferCategory(name, genreSet) {
  const n = String(name || '').toLowerCase();
  if (genreSet && genreSet.size > 0) {
    if (genreSet.has('kiislamu')) return 'kiislamu';
    if (genreSet.has('dini')) return 'dini';
    if (genreSet.has('michezo')) return 'michezo';
    if (genreSet.has('habari')) return 'habari';
    if (genreSet.has('muziki')) return 'muziki';
  }
  if (/\b(quran|qur'an|islam|imaan|al-huda|alhuda|kheri|nuru|iqra|qiblaten|baraka fm|sauti ya quran|mufti)\b/i.test(n)) {
    return 'kiislamu';
  }
  if (/\b(maria|injili|gospel|christ|bible|shalom|upendo|wapo|adventist|morning star|neema|tumaini|baraka|mungu|kanisa|praise|worship|bethel|elshadai|hosanna|safina|catholic|lutheran|faraja|habari njema|sauti ya matumaini|kweli)\b/i.test(n)) {
    return 'dini';
  }
  if (/\b(sport|michezo|soka|goal|efm|e-fm|wasafi|clouds|crown)\b/i.test(n)) {
    return 'michezo';
  }
  if (/\b(tbc|habari|news|radio one|radioone|radio free africa|capital|times|ufm|bbc|dw|voa|zbc|dodoma|parliament|bunge)\b/i.test(n)) {
    return 'habari';
  }
  return 'muziki';
}

function extractStationsFromHtml(html) {
  const results = [];
  const tagRegex = /<[^>]+data-stream-url="([^"]*)"[^>]*>/gi;
  let match;
  while ((match = tagRegex.exec(html)) !== null) {
    const tag = match[0];
    const readAttr = (attr) => {
      const m = tag.match(new RegExp(`${attr}="([^"]*)"`, 'i'));
      return decodeHtmlEntities(m ? m[1] : '');
    };
    const streamUrl = readAttr('data-stream-url');
    const id = readAttr('data-id') || readAttr('data-station-id');
    const name = readAttr('data-title');
    if (!id || !name || !streamUrl) continue;
    const logoUrl = readAttr('data-logo');
    const meta = readAttr('data-meta');
    const pageUrl = readAttr('data-href');
    const streamId = readAttr('data-stream-id');
    const { city, frequency } = parseMeta(meta);
    results.push({
      id,
      name,
      streamUrl,
      streamId,
      logoUrl,
      city,
      frequency,
      meta: meta || [city, frequency].filter(Boolean).join(' · '),
      pageUrl,
    });
  }
  return results;
}

function extractStationIdsFromHtml(html) {
  const ids = new Set();
  const re = /data-(?:station-)?id="(\d+)"/gi;
  let m;
  while ((m = re.exec(html)) !== null) {
    ids.add(m[1]);
  }
  return ids;
}

async function fetchHtml(url) {
  const ctrl = new AbortController();
  const timer = setTimeout(() => ctrl.abort(), FETCH_TIMEOUT_MS);
  try {
    const res = await fetch(url, {
      headers: {
        'User-Agent': USER_AGENT,
        Accept: 'text/html,application/xhtml+xml',
      },
      signal: ctrl.signal,
    });
    if (!res.ok) return '';
    return await res.text();
  } catch (_) {
    return '';
  } finally {
    clearTimeout(timer);
  }
}

async function fetchGenreMap() {
  const byId = new Map();
  const results = await Promise.all(
    GENRE_ENDPOINTS.map(async (g) => {
      const html = await fetchHtml(`${SOURCE_BASE}/genre/${g.slug}`);
      return { category: g.category, ids: html ? extractStationIdsFromHtml(html) : new Set() };
    }),
  );
  for (const { category, ids } of results) {
    for (const id of ids) {
      if (!byId.has(id)) byId.set(id, new Set());
      byId.get(id).add(category);
    }
  }
  return byId;
}

async function scrapeAllTanzaniaRadios() {
  const pageUrls = [];
  for (let p = 1; p <= MAX_PAGES; p += 1) {
    pageUrls.push(p === 1 ? `${SOURCE_BASE}/stations` : `${SOURCE_BASE}/stations?page=${p}`);
  }

  // Fetch pages 1..6 in parallel first (radio-tanzania.com currently has 5 pages = ~223 stations)
  const [firstBatch, genreMap] = await Promise.all([
    Promise.all(pageUrls.slice(0, 6).map(fetchHtml)),
    fetchGenreMap().catch(() => new Map()),
  ]);

  const seen = new Set();
  const stations = [];

  const absorb = (html) => {
    if (!html) return 0;
    const parsed = extractStationsFromHtml(html);
    let added = 0;
    for (const s of parsed) {
      if (seen.has(s.id)) continue;
      seen.add(s.id);
      added += 1;
      const gSet = genreMap.get(s.id);
      const category = inferCategory(s.name, gSet);
      const genres = gSet && gSet.size > 0 ? Array.from(gSet) : [category];
      const rank = stations.length + 1;
      stations.push({
        ...s,
        category,
        genres,
        rank,
        featured: rank <= 16,
      });
    }
    return added;
  };

  let lastCount = 0;
  for (const html of firstBatch) {
    lastCount = absorb(html);
  }

  // If page 6 still had stations, continue fetching remaining pages up to MAX_PAGES
  if (lastCount > 0) {
    for (const url of pageUrls.slice(6)) {
      const html = await fetchHtml(url);
      if (absorb(html) === 0) break;
    }
  }

  if (stations.length === 0) {
    return null;
  }

  const cityCounts = new Map();
  for (const s of stations) {
    if (s.city && s.city !== 'Tanzania') {
      cityCounts.set(s.city, (cityCounts.get(s.city) || 0) + 1);
    }
  }
  const cities = Array.from(cityCounts.entries())
    .sort((a, b) => b[1] - a[1])
    .map(([name, count]) => ({ name, count }));

  return {
    stations,
    cities,
    updatedAt: new Date().toISOString(),
    fetchedAtMs: Date.now(),
  };
}

async function getTanzaniaRadios({ forceRefresh = false } = {}) {
  const now = Date.now();
  const isFresh = cache.stations.length > 0 && now - cache.fetchedAtMs < CACHE_TTL_MS;

  if (!forceRefresh && isFresh) {
    return {
      source: 'radio-tanzania.com',
      total: cache.stations.length,
      updatedAt: cache.updatedAt,
      cities: cache.cities,
      stations: cache.stations,
    };
  }

  // Stale-while-revalidate when cache exists and not forced
  if (!forceRefresh && cache.stations.length > 0) {
    if (!inFlight) {
      inFlight = scrapeAllTanzaniaRadios()
        .then((next) => {
          if (next) cache = next;
        })
        .catch(() => {})
        .finally(() => {
          inFlight = null;
        });
    }
    return {
      source: 'radio-tanzania.com',
      total: cache.stations.length,
      updatedAt: cache.updatedAt,
      cities: cache.cities,
      stations: cache.stations,
    };
  }

  if (!inFlight) {
    inFlight = scrapeAllTanzaniaRadios()
      .then((next) => {
        if (next) cache = next;
        return next;
      })
      .finally(() => {
        inFlight = null;
      });
  }

  try {
    await inFlight;
  } catch (_) {
    // Fall through to cached or fallback list
  }

  const stations = cache.stations.length > 0 ? cache.stations : FALLBACK_STATIONS;
  const cities = cache.cities.length > 0
    ? cache.cities
    : [{ name: 'Dar es Salaam', count: 9 }, { name: 'Mwanza', count: 1 }];

  return {
    source: 'radio-tanzania.com',
    total: stations.length,
    updatedAt: cache.updatedAt || new Date().toISOString(),
    cities,
    stations,
  };
}

module.exports = {
  getTanzaniaRadios,
  extractStationsFromHtml,
};
