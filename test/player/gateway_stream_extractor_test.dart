import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:eamax_flutter/player/gateway_stream_extractor.dart';

const _v2Key = 'C9aK2t8wS5m1vTvN3uR7hD4tV8s6c2b1x0y9z8w7v6u5t4s3r2q1';

String _xorEncode(String value, String key) {
  final bytes = utf8.encode(value);
  return base64.encode([
    for (var i = 0; i < bytes.length; i++)
      bytes[i] ^ key.codeUnitAt(i % key.length),
  ]);
}

void main() {
  test('extracts stream and ClearKey from encrypted v2 player config', () {
    const keyPart = 'gateway-key';
    const streamUrl = 'https://cdn.example/live.m3u8';
    const clearKey = '{"kid":"key"}';
    final config = jsonEncode({
      'keyPart': keyPart,
      'payload': _xorEncode(streamUrl, keyPart),
      'keys': _xorEncode(clearKey, keyPart),
    });
    final encodedConfig = _xorEncode(config, _v2Key);

    final extracted = GatewayStreamExtractor.extract(
      '<script>window.__PLAYER_CONFIG__ = "$encodedConfig";</script>',
    );

    expect(extracted?.streamUrl, streamUrl);
    expect(extracted?.isHls, isTrue);
    expect(extracted?.clearKeyRaw, clearKey);
  });

  test('challenge detection still ignores soft recaptcha scripts', () {
    expect(
      GatewayStreamExtractor.looksLikeHardBotChallenge(
        '<script src="recaptcha.js"></script><div>Player</div>',
      ),
      isFalse,
    );
  });
}
