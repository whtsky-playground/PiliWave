enum DownloadNetwork { wifi, ethernet, cellular, none, unknown }

enum DownloadFailureKind { transient, expiredUrl, permanent, disk, cancelled }

abstract final class DownloadPolicy {
  static bool networkAllowed({
    required bool wifiEthernetOnly,
    required DownloadNetwork network,
  }) =>
      !wifiEthernetOnly ||
      network == DownloadNetwork.wifi ||
      network == DownloadNetwork.ethernet;

  static bool shouldRetry(DownloadFailureKind kind, int retries, int maxRetries) {
    return retries < maxRetries &&
        (kind == DownloadFailureKind.transient ||
            kind == DownloadFailureKind.expiredUrl);
  }

  static Duration backoff(int retry) {
    final exponent = retry < 0 ? 0 : (retry > 4 ? 4 : retry);
    return Duration(milliseconds: 400 * (1 << exponent));
  }

  static int nextRunnableIndex(List<DownloadQueueState> states) =>
      states.indexWhere(
        (state) =>
            state == DownloadQueueState.waiting ||
            state == DownloadQueueState.paused ||
            state == DownloadQueueState.waitingForNetwork,
      );

  static int resumeOffset(int existingBytes) => existingBytes < 0 ? 0 : existingBytes;
}

enum DownloadQueueState { waiting, active, paused, waitingForNetwork, failed, done }
