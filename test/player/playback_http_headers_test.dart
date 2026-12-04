import 'package:flutter_test/flutter_test.dart';
import 'package:eamax_flutter/models/channel_playback.dart';
import 'package:eamax_flutter/models/remote_config_bundle.dart';
import 'package:eamax_flutter/player/playback_http_headers.dart';

void main() {
  test('direct media keeps API auth but drops page-only headers', () {
    final headers = mergePlaybackHeaders('https://cdn.example/live.m3u8', {
      'User-agent': 'first',
      'user-AGENT': 'custom-player',
      'Authorization': 'Bearer token',
      'Sec-Fetch-Mode': 'navigate',
      'X-Requested-With': 'wrong.package',
    });

    expect(headers['User-Agent'], 'custom-player');
    expect(headers['Authorization'], 'Bearer token');
    expect(headers['Accept'], '*/*');
    expect(
      headers.keys.where((key) => key.toLowerCase() == 'user-agent'),
      hasLength(1),
    );
    expect(
      headers.keys.any((key) => key.toLowerCase().startsWith('sec-fetch-')),
      isFalse,
    );
    expect(
      headers.keys.any((key) => key.toLowerCase() == 'x-requested-with'),
      isFalse,
    );
  });

  test('gateway pages use the configured application marker consistently', () {
    final headers = mergePlaybackHeaders(
      'https://gateway.example/embed.php?key=abc',
      {'X-Requested-With': 'untrusted.package'},
    );

    expect(headers['X-Requested-With'], 'com.washatv');
    expect(headers['x-package-id'], 'com.washatv');
    expect(headers['x-app-package'], 'com.washatv');
    expect(headers['X-Package-Name'], 'com.washatv');
  });

  test('plain HTTP IPTV endpoints are classified as direct media', () {
    expect(
      isDirectMediaUrl('http://iptv.example/live/user/password/123'),
      isTrue,
    );
    expect(isDirectMediaUrl('http://iptv.example/channel/123'), isTrue);
    expect(isDirectMediaUrl('http://iptv.example/watch.html'), isFalse);
    expect(isDirectMediaUrl('https://embed.example/watch.html'), isFalse);
  });

  test('direct media does not inherit gateway-wide page headers', () {
    final headers = playbackHttpHeaders(
      'https://cdn.example/live.m3u8',
      gatewayPolicy: const RemoteGatewayPolicy(
        referer: 'https://portal.example/watch',
        origin: 'https://portal.example',
      ),
    );

    expect(headers.containsKey('Referer'), isFalse);
    expect(headers.containsKey('Origin'), isFalse);
  });

  test('bare-IP IPTV starts without page headers', () {
    final headers = playbackHttpHeaders('http://10.0.0.8:8080/live/user/pass/1');

    expect(headers.containsKey('Referer'), isFalse);
    expect(headers.containsKey('Origin'), isFalse);
  });

  test('explicit Referer and Origin survive direct-media header cleanup', () {
    final headers = mergePlaybackHeaders('https://cdn.example/live.m3u8', {
      'referer': 'https://portal.example/',
      'origin': 'https://portal.example',
    });

    expect(headers['Referer'], 'https://portal.example/');
    expect(headers['Origin'], 'https://portal.example');
  });

  test('inline stream headers are separated from the media URL', () {
    final parsed = parseInlineHeaders(
      'https://cdn.example/live.m3u8|Referer=https://portal.example/&Origin=https://portal.example',
    );

    expect(parsed.url, 'https://cdn.example/live.m3u8');
    expect(parsed.inlineHeaders, {
      'Referer': 'https://portal.example/',
      'Origin': 'https://portal.example',
    });
  });

  test('playback stream model retains inline headers with normalized URL', () {
    final stream = PlaybackStream.fromJson({
      'url': 'https://cdn.example/live.m3u8|Referer=https://portal.example/',
      'headers': {'Authorization': 'Bearer token'},
    });

    expect(stream.url, 'https://cdn.example/live.m3u8');
    expect(stream.headers, {
      'Authorization': 'Bearer token',
      'Referer': 'https://portal.example/',
    });
  });

  test('gateway policy reads admin Referer and Origin', () {
    final policy = RemoteGatewayPolicy.fromJson({
      'referer': 'https://portal.example/watch',
      'origin': 'https://portal.example',
    });

    expect(policy.toJson()['referer'], 'https://portal.example/watch');
    expect(policy.toJson()['origin'], 'https://portal.example');
  });
}
