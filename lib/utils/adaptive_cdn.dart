// Adaptive CDN policy derived from amountnothing/PiliPlus-Adaptive-CDN
// commit 7e417210e26507ad2d2533e7a75db90e8ecd0613 (GPL-3.0).

import 'package:PiliPlus/models/common/video/cdn_type.dart';
import 'package:PiliPlus/services/cdn_relay_server.dart';
import 'package:PiliPlus/utils/video_utils.dart';

enum AdaptiveCdnPlaybackMode { adaptive, btr, direct }

abstract final class AdaptiveCdnPolicy {
  static const refillThreshold = Duration(seconds: 2);
  static const observationWindow = Duration(seconds: 5);
  static const minBufferGrowth = Duration(seconds: 1);
  static const fragmentedStallWindow = Duration(seconds: 30);
  static const fragmentedStallCount = 3;
  static const fragmentedStallTotal = Duration(seconds: 3);
  static const failedHostCooldown = Duration(seconds: 60);

  static List<String> candidates(
    Iterable<String> playUrls, {
    bool isAudio = false,
  }) => VideoUtils.getCdnCandidates(
    playUrls,
    isAudio: isAudio,
    preferredService: CDNService.ali,
  );

  static AdaptiveCdnPlaybackMode playbackMode({
    required bool adaptiveEnabled,
    required int candidateCount,
    required bool adaptiveFailedOpen,
    required bool btrEnabled,
    required bool btrSupported,
  }) {
    if (adaptiveEnabled) {
      if (adaptiveFailedOpen) return AdaptiveCdnPlaybackMode.direct;
      if (candidateCount >= 2) return AdaptiveCdnPlaybackMode.adaptive;
    }
    if (btrEnabled && btrSupported) return AdaptiveCdnPlaybackMode.btr;
    return AdaptiveCdnPlaybackMode.direct;
  }

  static bool shouldSwitchForStalledBuffer({
    required Duration forwardBuffer,
    required Duration observedFor,
    required Duration bufferGrowth,
    Duration playbackProgress = Duration.zero,
  }) =>
      forwardBuffer <= refillThreshold &&
      observedFor >= observationWindow &&
      bufferGrowth < minBufferGrowth &&
      !(forwardBuffer > Duration.zero &&
          playbackProgress >= const Duration(seconds: 1) &&
          bufferGrowth >= const Duration(milliseconds: -250));

  static bool shouldSwitchForFragmentedStalls({
    required List<DateTime> stallStarts,
    required List<Duration> stallDurations,
    required DateTime now,
  }) {
    final windowStart = now.subtract(fragmentedStallWindow);
    var count = 0;
    var total = Duration.zero;
    for (var i = 0; i < stallStarts.length; i++) {
      if (stallStarts[i].isBefore(windowStart)) continue;
      count += 1;
      if (i < stallDurations.length) total += stallDurations[i];
    }
    return count >= fragmentedStallCount && total >= fragmentedStallTotal;
  }
}

class AdaptiveCdnRecoveryGuard {
  bool _active = false;

  bool tryStart() {
    if (_active) return false;
    _active = true;
    return true;
  }

  void finish() => _active = false;

  static bool shouldAutoplay({
    required bool wasPlaying,
    required int startPauseGeneration,
    required int currentPauseGeneration,
  }) => wasPlaying && startPauseGeneration == currentPauseGeneration;
}

class AdaptiveCdnPlaybackRoute {
  const AdaptiveCdnPlaybackRoute({
    required this.videoUrl,
    required this.audioUrl,
    this.relay,
  });

  final String videoUrl;
  final String? audioUrl;
  final CdnRelaySession? relay;

  bool get isRelayed => relay != null;

  /// Relay startup must never make an otherwise playable VOD fail to open.
  static Future<AdaptiveCdnPlaybackRoute> failOpen({
    required String directVideoUrl,
    required String? directAudioUrl,
    required Future<CdnRelaySession> Function() createRelay,
  }) async {
    try {
      final relay = await createRelay();
      return AdaptiveCdnPlaybackRoute(
        videoUrl: relay.videoUrl,
        audioUrl: relay.audioUrl,
        relay: relay,
      );
    } catch (_) {
      return AdaptiveCdnPlaybackRoute(
        videoUrl: directVideoUrl,
        audioUrl: directAudioUrl,
      );
    }
  }
}
