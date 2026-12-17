import 'dart:async';

import 'package:flutter/material.dart';

import '../models/channel_playback.dart';
import '../models/channel_ui.dart';
import '../player/analytics/playback_analytics.dart';
import '../player/eamax_playback_source.dart';
import '../screens/eamax_player_screen.dart';
import '../services/radio_player_controller.dart';
import '../widgets/player/eamax_web_player.dart';

/// Unified entry point for opening EaMax Player.
class PlayerPlaybackService {
  PlayerPlaybackService._();

  static Future<void> open({
    required BuildContext context,
    required String url,
    String? channelName,
    String? subtitle,
    int? channelId,
    String? imageUrl,
    Map<String, dynamic>? channelData,
    List<PlaybackStream>? fallbackStreams,
    String? playbackEngineOverride,
    List<ChannelUi> allChannels = const [],
    bool isPremium = false,
    bool channelsPremiumOnly = false,
    VoidCallback? onOpenPayments,
    EamaxChannelResolver? onResolveChannel,
  }) async {
    final source = EamaxPlaybackSource.fromRaw(
      rawUrl: url,
      channelName: channelName,
      subtitle: subtitle,
      channelId: channelId,
      imageUrl: imageUrl,
      channelData: channelData,
      fallbackStreams: fallbackStreams,
      playbackEngineOverride: playbackEngineOverride,
    );
    if (source.url.isEmpty || !context.mounted) return;

    // Pause active live radio so TV audio and radio audio never overlap.
    unawaited(RadioPlayerController.instance.pauseForExternalPlayback());

    // Start TCP + TLS handshake immediately in parallel with route transition.
    unawaited(EamaxPlayerController.preconnectNative(source.url));

    if (channelId != null && channelId > 0) {
      unawaited(PlaybackAnalytics.trackChannelOpen(
        channelId: channelId,
        channelName: source.title,
        engine: source.playerEngine,
      ));
    }

    await EamaxPlayerScreen.open(
      context,
      source: source,
      allChannels: allChannels,
      isPremium: isPremium,
      channelsPremiumOnly: channelsPremiumOnly,
      onOpenPayments: onOpenPayments,
      onResolveChannel: onResolveChannel,
    );
  }
}
