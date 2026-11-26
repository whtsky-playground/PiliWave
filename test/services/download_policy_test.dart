import 'package:PiliPlus/services/download/download_policy.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('Wi-Fi-only mode conservatively blocks cellular, none, and unknown', () {
    for (final network in [
      DownloadNetwork.cellular,
      DownloadNetwork.none,
      DownloadNetwork.unknown,
    ]) {
      expect(
        DownloadPolicy.networkAllowed(wifiEthernetOnly: true, network: network),
        isFalse,
      );
    }
    expect(
      DownloadPolicy.networkAllowed(
        wifiEthernetOnly: true,
        network: DownloadNetwork.wifi,
      ),
      isTrue,
    );
    final transitions = [
      DownloadNetwork.wifi,
      DownloadNetwork.cellular,
      DownloadNetwork.none,
      DownloadNetwork.ethernet,
    ].map(
      (network) => DownloadPolicy.networkAllowed(
        wifiEthernetOnly: true,
        network: network,
      ),
    );
    expect(transitions, [true, false, false, true]);
    expect(
      DownloadPolicy.networkAllowed(
        wifiEthernetOnly: true,
        network: DownloadNetwork.ethernet,
      ),
      isTrue,
    );
  });

  test('transient retry exhausts its bounded budget', () {
    expect(DownloadPolicy.shouldRetry(DownloadFailureKind.transient, 0, 3), isTrue);
    expect(DownloadPolicy.shouldRetry(DownloadFailureKind.expiredUrl, 2, 3), isTrue);
    expect(DownloadPolicy.shouldRetry(DownloadFailureKind.transient, 3, 3), isFalse);
  });

  test('permanent and disk errors are not retried', () {
    expect(DownloadPolicy.shouldRetry(DownloadFailureKind.permanent, 0, 3), isFalse);
    expect(DownloadPolicy.shouldRetry(DownloadFailureKind.disk, 0, 3), isFalse);
  });

  test('user cancellation is never retried', () {
    expect(DownloadPolicy.shouldRetry(DownloadFailureKind.cancelled, 0, 3), isFalse);
  });

  test('queue advances past failed items', () {
    expect(
      DownloadPolicy.nextRunnableIndex([
        DownloadQueueState.failed,
        DownloadQueueState.waiting,
      ]),
      1,
    );
  });

  test('backoff stops growing and a retained partial resumes at its length', () {
    expect(DownloadPolicy.backoff(0), const Duration(milliseconds: 400));
    expect(DownloadPolicy.backoff(10), const Duration(milliseconds: 6400));
    const retainedPartialBytes = 8192;
    expect(DownloadPolicy.resumeOffset(retainedPartialBytes), retainedPartialBytes);
  });
}
