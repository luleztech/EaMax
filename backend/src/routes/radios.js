const express = require('express');
const { getTanzaniaRadios } = require('../services/tanzaniaRadioService');

const router = express.Router();

/**
 * GET /api/radios
 * Free Tanzania live FM & online radio stations synced from https://radio-tanzania.com/
 * Query params:
 *   - refresh=true : bypass in-memory TTL cache
 *   - city=<name>  : filter by city (case-insensitive)
 *   - category=<k> : filter by category (habari, michezo, muziki, dini, kiislamu)
 *   - q=<query>    : search name, city, or frequency
 */
router.get('/', async (req, res, next) => {
  try {
    const forceRefresh = String(req.query.refresh || '').toLowerCase() === 'true';
    const data = await getTanzaniaRadios({ forceRefresh });

    let stations = data.stations;
    const city = String(req.query.city || '').trim().toLowerCase();
    const category = String(req.query.category || '').trim().toLowerCase();
    const q = String(req.query.q || '').trim().toLowerCase();

    if (city) {
      stations = stations.filter((s) => String(s.city || '').toLowerCase() === city);
    }
    if (category && category !== 'all') {
      stations = stations.filter(
        (s) => s.category === category || (Array.isArray(s.genres) && s.genres.includes(category)),
      );
    }
    if (q) {
      stations = stations.filter((s) =>
        `${s.name} ${s.city} ${s.frequency} ${s.meta}`.toLowerCase().includes(q),
      );
    }

    res.set('Cache-Control', 'public, max-age=300');
    return res.json({
      source: data.source,
      free: true,
      total: stations.length,
      updatedAt: data.updatedAt,
      cities: data.cities,
      stations,
    });
  } catch (err) {
    return next(err);
  }
});

module.exports = router;
