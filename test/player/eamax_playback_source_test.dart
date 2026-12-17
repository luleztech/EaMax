import 'package:flutter_test/flutter_test.dart';
import 'package:eamax_flutter/models/channel_playback.dart';
import 'package:eamax_flutter/player/eamax_playback_source.dart';

void main() {
  test('parses inline headers and ClearKey DRM cleanly', () {
    final source = EamaxPlaybackSource.fromRaw(
      rawUrl: 'https://cdn.example/live.mpd|Referer=https://portal.example/',
      channelName: 'Sports HD',
      channelId: 42,
      channelData: {
        'drmType': 'CLEARKEY',
        'drmClearKey': '00112233445566778899aabbccddeeff:ffeeddccbbaa99887766554433221100',
        'audioLanguage': 'en',
      },
    );

    expect(source.url, 'https://cdn.example/live.mpd');
    expect(source.title, 'Sports HD');
    expect(source.isChannel, isTrue);
    expect(source.drm, EamaxChannelDrm.clearkey);
    expect(source.headers['Referer'], 'https://portal.example/');
    expect(source.defaultLanguage, 'en');
    expect(source.defaultQuality, '360p');
  });

  test('advances through fallback streams in order', () {
    final source = EamaxPlaybackSource.fromRaw(
      rawUrl: 'https://primary.example/live.m3u8',
      channelName: 'News 24',
      channelId: 7,
      fallbackStreams: const [
        PlaybackStream(
          priority: 1,
          url: 'https://backup1.example/live.m3u8',
          drmType: 'NONE',
        ),
        PlaybackStream(
          priority: 2,
          url: 'https://backup2.example/live.mpd',
          drmType: 'CLEARKEY',
          drmClearKey: 'aaaa:bbbb',
        ),
      ],
    );

    final firstFallback = source.nextFallback();
    expect(firstFallback, isNotNull);
    expect(firstFallback!.url, 'https://backup1.example/live.m3u8');
    expect(firstFallback.fallbackStreams, hasLength(1));

    final secondFallback = firstFallback.nextFallback();
    expect(secondFallback, isNotNull);
    expect(secondFallback!.url, 'https://backup2.example/live.mpd');
    expect(secondFallback.drm, EamaxChannelDrm.clearkey);
    expect(secondFallback.nextFallback(), isNull);
  });
}
