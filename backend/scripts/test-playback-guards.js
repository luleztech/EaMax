'use strict';

/**
 * Regression guards for the playback fixes. If someone (or a merge) undoes one of them, this
 * fails loudly instead of the channel silently breaking in production.
 *
 *   node scripts/test-playback-guards.js
 */

const assert = require('assert');
const fs = require('fs');
const path = require('path');

const root = path.resolve(__dirname, '..', '..');
const read = (rel) => fs.readFileSync(path.join(root, rel), 'utf8');

let passed = 0;
function test(name, fn) {
  try {
    fn();
    passed += 1;
  } catch (err) {
    console.error(`FAIL  ${name}\n      ${err.message}`);
    process.exitCode = 1;
  }
}

// ---------- behaviour (server) ----------
process.env.DATABASE_URL = process.env.DATABASE_URL || 'postgres://user:pass@localhost:5432/x';
const svc = require('../src/services/embedPlaybackService');
const {
  playbackRateLimitKey,
  catalogRateLimitKey,
  userRateLimitKey,
} = require('../src/middleware/rateLimiter');

test('catalog and user quotas are isolated per stable device ID', () => {
  const firstDevice = {
    originalUrl: '/api/channels',
    headers: {
      'x-app-bundle': 'com.eamax',
      'x-device-id': '0123456789abcdef0123456789abcdef',
      'x-forwarded-for': '203.0.113.8',
    },
    ip: '127.0.0.1',
  };
  const sameDeviceOtherNetwork = {
    ...firstDevice,
    headers: { ...firstDevice.headers, 'x-forwarded-for': '203.0.113.9' },
  };
  const secondDevice = {
    ...firstDevice,
    headers: { ...firstDevice.headers, 'x-device-id': 'fedcba9876543210fedcba9876543210' },
  };

  assert.strictEqual(catalogRateLimitKey(firstDevice), catalogRateLimitKey(sameDeviceOtherNetwork));
  assert.notStrictEqual(catalogRateLimitKey(firstDevice), catalogRateLimitKey(secondDevice));
  assert.notStrictEqual(
    userRateLimitKey({
      ...firstDevice,
      originalUrl: '/api/users/User-ABC123',
    }),
    userRateLimitKey({
      ...secondDevice,
      originalUrl: '/api/users/User-ABC123',
    }),
  );
  assert.strictEqual(
    catalogRateLimitKey({
      ...firstDevice,
      headers: { ...firstDevice.headers, 'x-device-id': 'not-a-device-id' },
    }),
    'catalog:com.eamax:203.0.113.8',
  );
});

test('withoutPageHeaders strips Referer/Origin/X-Requested-With (any case) only', () => {
  const out = svc.__test.withoutPageHeaders({
    Referer: 'https://a/',
    origin: 'https://a',
    'X-Requested-With': 'com.washatv',
    'User-Agent': 'ExoPlayer',
    Accept: '*/*',
  });
  assert.deepStrictEqual(Object.keys(out).sort(), ['Accept', 'User-Agent']);
});

test('token CDN headers keep the signed URL path and preserve explicit overrides', () => {
  const tokenPayload = Buffer.from(JSON.stringify({
    url: 'https://portal.example/watch/live?channel=7#player',
  })).toString('base64url');
  const tokenUrl = `https://cdn.example/tok_header.${tokenPayload}.signature/manifest.mpd`;
  const tokenHeaders = svc.__test.tokenReferer(tokenUrl);
  assert.deepStrictEqual(tokenHeaders, {
    referer: 'https://portal.example/watch/live?channel=7',
    origin: 'https://portal.example',
  });

  const enriched = svc.__test.withTokenPlaybackHeaders(
    { headers: { referer: 'https://admin.example/custom', 'User-Agent': 'ExoPlayer' } },
    tokenUrl,
  );
  assert.strictEqual(enriched.headers.referer, 'https://admin.example/custom');
  assert.strictEqual(enriched.headers.Origin, 'https://portal.example');
  assert.strictEqual(enriched.headers['User-Agent'], 'ExoPlayer');
  assert.strictEqual(enriched.stream_headers, enriched.headers);
});

test('signed media requests use per-token playback limits, not shared-IP buckets', () => {
  const playerUrl = new URL(svc.__test.playerUrlFor(
    'https://api.example',
    48,
    { kind: 'dash', streamUrl: 'https://cdn.example/live.mpd' },
  ));
  const sessionToken = playerUrl.searchParams.get('sid');
  const sessionKey = playbackRateLimitKey({
    method: 'GET',
    originalUrl: `${playerUrl.pathname}${playerUrl.search}`,
    query: { sid: sessionToken },
    headers: { 'x-forwarded-for': '203.0.113.8' },
    ip: '127.0.0.1',
  });
  const secondSessionToken = new URL(svc.__test.playerUrlFor(
    'https://api.example',
    48,
    { kind: 'dash', streamUrl: 'https://cdn.example/live.mpd' },
  )).searchParams.get('sid');
  const secondSessionKey = playbackRateLimitKey({
    method: 'GET',
    originalUrl: `/api/channels/48/play.mpd?sid=${encodeURIComponent(secondSessionToken)}`,
    query: { sid: secondSessionToken },
    headers: { 'x-forwarded-for': '203.0.113.8' },
    ip: '127.0.0.1',
  });
  assert.notStrictEqual(sessionKey, secondSessionKey);
  const token = svc.sealRelay({
    u: 'https://cdn.example/segment.m4s',
    exp: Date.now() + 60_000,
    channelId: 48,
  });
  const headers = { 'x-forwarded-for': '203.0.113.8' };
  const relayRequest = {
    method: 'GET',
    originalUrl: `/api/playback/relay?e=${encodeURIComponent(token)}`,
    query: { e: token },
    headers,
    ip: '127.0.0.1',
  };
  const tokenKey = playbackRateLimitKey(relayRequest);
  assert.match(tokenKey, /^playback:token:[a-f0-9]{64}$/);
  assert.ok(!tokenKey.includes(token), 'rate-limit key must not retain the signed URL');
  assert.notStrictEqual(tokenKey, sessionKey);
  assert.strictEqual(
    playbackRateLimitKey({
      method: 'GET',
      originalUrl: `/api/playback/relay?e=${encodeURIComponent(token)}&sid=${encodeURIComponent(sessionToken)}`,
      query: { e: token, sid: sessionToken },
      headers,
      ip: '127.0.0.1',
    }),
    sessionKey,
  );
  const otherChannelToken = svc.sealRelay({
    u: 'https://cdn.example/other-segment.m4s',
    exp: Date.now() + 60_000,
    channelId: 49,
  });
  assert.strictEqual(
    playbackRateLimitKey({
      method: 'GET',
      originalUrl: `/api/playback/relay?e=${encodeURIComponent(otherChannelToken)}&sid=${encodeURIComponent(sessionToken)}`,
      query: { e: otherChannelToken, sid: sessionToken },
      headers,
      ip: '127.0.0.1',
    }),
    `playback:token:${require('crypto').createHash('sha256').update(otherChannelToken).digest('hex')}`,
  );
  assert.strictEqual(
    playbackRateLimitKey({
      method: 'GET',
      originalUrl: `/api/playback/dash/${token}/s/${sessionToken}/segment.m4s`,
      headers,
      ip: '127.0.0.1',
    }),
    sessionKey,
  );
  const watchUrl = new URL(svc.watchPageUrl('https://api.example', {
    streamUrl: 'https://cdn.example/live.mpd',
    channelId: 48,
    playbackSid: sessionToken,
  }));
  assert.strictEqual(watchUrl.searchParams.get('sid'), sessionToken);
  assert.strictEqual(
    playbackRateLimitKey({
      method: 'GET',
      originalUrl: `${watchUrl.pathname}${watchUrl.search}`,
      query: Object.fromEntries(watchUrl.searchParams.entries()),
      headers,
      ip: '127.0.0.1',
    }),
    sessionKey,
  );
  assert.strictEqual(
    playbackRateLimitKey({
      method: 'GET',
      originalUrl: `/api/playback/relay?e=${encodeURIComponent(token)}`,
      query: { e: token },
      headers,
      ip: '127.0.0.1',
    }),
    tokenKey,
  );
  assert.strictEqual(
    playbackRateLimitKey({
      method: 'GET',
      originalUrl: `/api/playback/dash/${token}/segment.m4s`,
      headers,
      ip: '127.0.0.1',
    }),
    tokenKey,
  );
  assert.strictEqual(
    playbackRateLimitKey({
      method: 'GET',
      originalUrl: '/api/playback/relay?e=invalid',
      query: { e: 'invalid' },
      headers,
      ip: '127.0.0.1',
    }),
    'playback:203.0.113.8',
  );

  assert.strictEqual(svc.__test.openPlaybackSession(sessionToken).channelId, 48);
  assert.match(sessionKey, /^playback:token:[a-f0-9]{64}$/);
  assert.strictEqual(
    playbackRateLimitKey({
      method: 'GET',
      originalUrl: '/api/channels/49/play.mpd',
      query: { sid: sessionToken },
      headers,
      ip: '127.0.0.1',
    }),
    'playback:203.0.113.8',
  );

  const licenseToken = svc.sealRelay({
    u: 'https://cdn.example/license',
    exp: Date.now() + 60_000,
    channelId: 48,
    kind: 'license',
  });
  assert.strictEqual(
    playbackRateLimitKey({
      method: 'POST',
      originalUrl: `/api/playback/relay/license?e=${encodeURIComponent(licenseToken)}&sid=${encodeURIComponent(sessionToken)}`,
      query: { e: licenseToken, sid: sessionToken },
      headers,
      ip: '127.0.0.1',
    }),
    sessionKey,
  );
});

test('rewritten DASH and absolute segment URLs retain the signed playback session', () => {
  const playerUrl = new URL(svc.__test.playerUrlFor(
    'https://api.example',
    48,
    { kind: 'dash', streamUrl: 'https://cdn.example/live.mpd' },
  ));
  const sessionToken = playerUrl.searchParams.get('sid');
  const mpd = svc.rewriteMpdXml(
    '<MPD><Period><SegmentURL media="https://cdn.example/live/chunk.m4s"/></Period></MPD>',
    'https://cdn.example/live/manifest.mpd',
    'https://api.example',
    { channelId: 48, playbackSid: '__EAMAX_PLAYBACK_SESSION__' },
  );
  const dashBase = mpd.match(/<BaseURL>([^<]+)<\/BaseURL>/)[1];
  assert.ok(dashBase.includes('/s/__EAMAX_PLAYBACK_SESSION__/'));
  const dashToken = dashBase.match(/\/api\/playback\/dash\/([^/]+)\//)[1];
  assert.strictEqual(svc.openRelay(dashToken).channelId, 48);
  const materialized = svc.__test.materializePlaybackSession(mpd, sessionToken);
  assert.ok(materialized.includes(`/s/${sessionToken}/`));
  assert.ok(!materialized.includes('__EAMAX_PLAYBACK_SESSION__'));
  const segmentUrl = new URL(mpd.match(/media="([^"]+)"/)[1]);
  assert.strictEqual(segmentUrl.searchParams.get('sid'), '__EAMAX_PLAYBACK_SESSION__');
  assert.strictEqual(svc.openRelay(segmentUrl.searchParams.get('e')).channelId, 48);
});

test('bare-host memory: remembered after markBare, unknown host is not', () => {
  const t = svc.__test;
  t.bareHosts.clear();
  assert.strictEqual(t.prefersBare('https://cdn.example.net/live/a.mpd'), false);
  t.markBare('https://cdn.example.net/live/a.mpd');
  assert.strictEqual(t.prefersBare('https://cdn.example.net/other/b.mpd'), true);
  assert.strictEqual(t.prefersBare('https://another.example.net/x.mpd'), false);
  t.bareHosts.clear();
});

test('watchdog + health API are exported', () => {
  for (const fn of ['healChannel', 'refreshEmbedPlayback', 'getChannelHealth', 'touchChannel']) {
    assert.strictEqual(typeof svc[fn], 'function', `${fn} missing`);
  }
  assert.deepStrictEqual(svc.getChannelHealth().failing, []);
});

// ---------- invariants (source) ----------
const server = read('backend/src/services/embedPlaybackService.js');

test('upstream MPD fetch keeps the bare (no Referer/Origin) attempts', () => {
  assert.match(server, /withoutPageHeaders\(exoFull\)/);
  assert.match(server, /withoutPageHeaders\(browserFull\)/);
});

test('segment relay keeps the bare attempt plan', () => {
  assert.match(server, /\['ExoPlayer', true\]/);
});

test('MPD body cache + shared in-flight job present', () => {
  assert.match(server, /const mpdBodyJobs = new Map\(\)/);
  assert.match(server, /MPD_BODY_TTL_MS/);
});

test('failed re-resolve keeps the last good result', () => {
  assert.match(server, /LAST_GOOD_GRACE_MS/);
  assert.match(server, /serving last good result/);
});

test('Azam failover to nur ClearKey is wired in play + watchdog', () => {
  assert.ok((server.match(/fetchNurClearKeyForAzam\(/g) || []).length >= 3);
});

test('server starts the watchdog', () => {
  assert.match(read('backend/src/server.js'), /startChannelWatchdog\(\)/);
});

test('admin config can never set the package marker to this app id (server)', () => {
  const cfg = read('backend/src/services/playerConfigService.js');
  assert.match(cfg, /appPackageHeader: 'com\.washatv'/);
  assert.match(cfg, /out\.appPackageHeader = 'com\.washatv'/);
});

test('Kotlin: package marker is sanitised and used by every header builder', () => {
  const cfg = read('android/app/src/main/kotlin/com/eamax/player/PlayerRuntimeConfig.kt');
  assert.match(cfg, /PINNED_PACKAGE = "com\.washatv"/);
  assert.match(cfg, /fun packageMarker\(\)/);
  for (const f of ['PlaybackHttpHeaders', 'PlaybackBrowserHeaders', 'GatewayPlaybackResolver']) {
    const src = read(`android/app/src/main/kotlin/com/eamax/player/${f}.kt`);
    assert.match(src, /packageMarker\(\)/, `${f} must use packageMarker()`);
    assert.doesNotMatch(src, /appPackageHeader\.ifBlank/, `${f} must not read the raw admin value`);
  }
});

test('Kotlin: gateway API call rotates header variants', () => {
  const src = read('android/app/src/main/kotlin/com/eamax/player/GatewayPlaybackResolver.kt');
  assert.match(src, /apiHeaderVariants\(/);
  assert.match(src, /variants\[attempt % variants\.size\]/);
});

test('Kotlin: direct media uses signature detection, not only extensions', () => {
  const src = read('android/app/src/main/kotlin/com/eamax/player/PlaybackHttpHeaders.kt');
  assert.match(src, /StreamUrlClassifier\.hasMediaSignature/);
});

test('Dart header builder mirrors native rules', () => {
  const src = read('lib/player/playback_http_headers.dart');
  assert.match(src, /hasMediaSignature\(u\)/);
  assert.match(src, /contains\('eamax'\)/);
});

test('player controls stay touch-only', () => {
  const act = read('android/app/src/main/kotlin/com/eamax/OrizonPlayerActivity.kt');
  assert.match(act, /controllerAutoShow = false/);
  assert.match(act, /override fun dispatchTouchEvent/);
  assert.match(read('android/app/src/main/res/layout/activity_orizon_player.xml'), /android:visibility="gone"/);
});

test('fast-open hooks present', () => {
  assert.match(read('android/app/src/main/kotlin/com/eamax/MainActivity.kt'), /OrizonStreamClient\.preconnect/);
  assert.match(read('lib/player/core/playback_orchestrator.dart'), /_prewarmManifest\(url\)/);
});

console.log(process.exitCode ? 'playback guard tests FAILED' : `playback guard tests passed (${passed})`);
