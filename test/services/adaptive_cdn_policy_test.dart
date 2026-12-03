import 'package:PiliPlus/models/common/video/cdn_type.dart';
import 'package:PiliPlus/services/cdn_relay_server.dart';
import 'package:PiliPlus/utils/adaptive_cdn.dart';
import 'package:PiliPlus/utils/video_utils.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('candidate expansion uses the reference host order and signatures', () {
    final previousService = VideoUtils.cdnService;
    final previousCustom = VideoUtils.customCDNUrl;
    addTearDown(() {
      VideoUtils.cdnService = previousService;
      VideoUtils.customCDNUrl = previousCustom;
    });
    VideoUtils.cdnService = CDNService.cosb;
    VideoUtils.customCDNUrl = 'not-from-playurl.example';
    const primary =
        'https://upos-sz-mirrorcos.bilivideo.com/upgcxcode/video.m4s?token=a%2Fb&expires=1';
    const backup =
        'https://upos-sz-mirrorhw.bilivideo.com/upgcxcode/video.m4s?token=c%2Fd&expires=2';

    final candidates = AdaptiveCdnPolicy.candidates(const [primary, backup]);

    expect(candidates.map((url) => Uri.parse(url).host), [
      'upos-sz-mirrorali.bilivideo.com',
      'upos-sz-mirrorhw.bilivideo.com',
      'upos-sz-mirrorcos.bilivideo.com',
      'upos-sz-mirroralib.bilivideo.com',
      'upos-sz-mirroralio1.bilivideo.com',
      'upos-sz-mirrorcos.bilivideo.com',
      'upos-sz-mirrorcosb.bilivideo.com',
      'upos-sz-mirrorcoso1.bilivideo.com',
      'upos-sz-mirrorhwb.bilivideo.com',
      'upos-sz-mirrorhwo1.bilivideo.com',
      'upos-sz-mirror08c.bilivideo.com',
      'upos-sz-mirror08h.bilivideo.com',
      'upos-sz-mirror08ct.bilivideo.com',
      'upos-tf-all-hw.bilivideo.com',
      'upos-tf-all-tx.bilivideo.com',
      'upos-sz-mirroraliov.bilivideo.com',
      'upos-sz-mirrorcosov.bilivideo.com',
      'upos-sz-mirrorhwov.bilivideo.com',
      'cn-hk-eq-bcache-01.bilivideo.com',
    ]);
    expect(
      candidates.any((url) => url.contains('not-from-playurl.example')),
      isFalse,
    );
    expect(candidates.toSet(), hasLength(candidates.length));
    expect(candidates[2], primary);
    for (final candidate in candidates.where((url) => url != primary)) {
      expect(Uri.parse(candidate).query, 'token=c%2Fd&expires=2');
    }
  });

  test('preferBackup is opt-in and manual selection is unchanged by default', () {
    final previousService = VideoUtils.cdnService;
    final previousCustom = VideoUtils.customCDNUrl;
    addTearDown(() {
      VideoUtils.cdnService = previousService;
      VideoUtils.customCDNUrl = previousCustom;
    });
    VideoUtils.cdnService = CDNService.backupUrl;
    VideoUtils.customCDNUrl = null;
    const primary =
        'https://upos-sz-mirrorcos.bilivideo.com/upgcxcode/video.m4s?token=primary%2Fsig';
    const backup =
        'https://upos-sz-mirrorhw.bilivideo.com/upgcxcode/video.m4s?token=backup%2Fsig';

    expect(VideoUtils.getCdnUrl(const [primary, backup]), primary);
    expect(
      VideoUtils.getCdnUrl(const [primary, backup], preferBackup: true),
      backup,
    );
  });

  test('Adaptive routing wins over BTR and exhaustion fails open', () {
    expect(
      AdaptiveCdnPolicy.playbackMode(
        adaptiveEnabled: true,
        candidateCount: 2,
        adaptiveFailedOpen: false,
        btrEnabled: true,
        btrSupported: true,
      ),
      AdaptiveCdnPlaybackMode.adaptive,
    );
    expect(
      AdaptiveCdnPolicy.playbackMode(
        adaptiveEnabled: true,
        candidateCount: 1,
        adaptiveFailedOpen: false,
        btrEnabled: true,
        btrSupported: true,
      ),
      AdaptiveCdnPlaybackMode.btr,
    );
    expect(
      AdaptiveCdnPolicy.playbackMode(
        adaptiveEnabled: true,
        candidateCount: 2,
        adaptiveFailedOpen: true,
        btrEnabled: true,
        btrSupported: true,
      ),
      AdaptiveCdnPlaybackMode.direct,
    );
  });

  test('recovery guard rejects duplicates and respects a manual pause', () {
    final guard = AdaptiveCdnRecoveryGuard();

    expect(guard.tryStart(), isTrue);
    expect(guard.tryStart(), isFalse);
    expect(
      AdaptiveCdnRecoveryGuard.shouldAutoplay(
        wasPlaying: true,
        startPauseGeneration: 4,
        currentPauseGeneration: 5,
      ),
      isFalse,
    );
    expect(
      AdaptiveCdnRecoveryGuard.shouldAutoplay(
        wasPlaying: true,
        startPauseGeneration: 4,
        currentPauseGeneration: 4,
      ),
      isTrue,
    );
    guard.finish();
    expect(guard.tryStart(), isTrue);
  });

  test('sustained low buffer switches only when refill growth fails', () {
    expect(
      AdaptiveCdnPolicy.shouldSwitchForStalledBuffer(
        forwardBuffer: const Duration(milliseconds: 750),
        observedFor: const Duration(seconds: 5),
        bufferGrowth: const Duration(seconds: -2),
      ),
      isTrue,
    );
    expect(
      AdaptiveCdnPolicy.shouldSwitchForStalledBuffer(
        forwardBuffer: const Duration(milliseconds: 750),
        observedFor: const Duration(seconds: 4),
        bufferGrowth: const Duration(seconds: -2),
      ),
      isFalse,
    );
    expect(
      AdaptiveCdnPolicy.shouldSwitchForStalledBuffer(
        forwardBuffer: const Duration(seconds: 1),
        observedFor: const Duration(seconds: 5),
        bufferGrowth: Duration.zero,
        playbackProgress: const Duration(seconds: 5),
      ),
      isFalse,
    );
  });

  test('fragmented stalls require both reference thresholds', () {
    final now = DateTime(2026, 1, 1, 12);
    final starts = [
      now.subtract(const Duration(seconds: 20)),
      now.subtract(const Duration(seconds: 10)),
      now.subtract(const Duration(seconds: 2)),
    ];
    expect(
      AdaptiveCdnPolicy.shouldSwitchForFragmentedStalls(
        stallStarts: starts,
        stallDurations: const [
          Duration(seconds: 1),
          Duration(seconds: 1),
          Duration(seconds: 1),
        ],
        now: now,
      ),
      isTrue,
    );
    expect(
      AdaptiveCdnPolicy.shouldSwitchForFragmentedStalls(
        stallStarts: starts.take(2).toList(),
        stallDurations: const [Duration(seconds: 2), Duration(seconds: 2)],
        now: now,
      ),
      isFalse,
    );
    expect(
      AdaptiveCdnPolicy.shouldSwitchForFragmentedStalls(
        stallStarts: starts,
        stallDurations: const [
          Duration(milliseconds: 800),
          Duration(milliseconds: 800),
          Duration(milliseconds: 800),
        ],
        now: now,
      ),
      isFalse,
    );
  });

  test('relay setup failure fails open to direct stream URLs', () async {
    const video = 'https://one.example/video.m4s?token=video';
    const audio = 'https://one.example/audio.m4s?token=audio';

    final route = await AdaptiveCdnPlaybackRoute.failOpen(
      directVideoUrl: video,
      directAudioUrl: audio,
      createRelay: () => Future<CdnRelaySession>.error(
        const FormatException('relay unavailable'),
      ),
    );

    expect(route.isRelayed, isFalse);
    expect(route.videoUrl, video);
    expect(route.audioUrl, audio);
  });
}
