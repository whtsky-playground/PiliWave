import 'dart:io' show Platform;

import 'package:PiliPlus/utils/platform_utils.dart';
import 'package:PiliPlus/services/download/download_policy.dart';
import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:nm/nm.dart';

abstract final class ConnectivityUtils {
  static DownloadNetwork fromResults(List<ConnectivityResult> results) {
    // A device may report multiple active transports. Treat any cellular mix
    // conservatively so Wi-Fi/Ethernet-only downloads cannot leak onto mobile.
    if (results.contains(ConnectivityResult.mobile)) {
      return DownloadNetwork.cellular;
    }
    if (results.contains(ConnectivityResult.wifi)) return DownloadNetwork.wifi;
    if (results.contains(ConnectivityResult.ethernet)) {
      return DownloadNetwork.ethernet;
    }
    if (results.length == 1 && results.contains(ConnectivityResult.none)) {
      return DownloadNetwork.none;
    }
    return DownloadNetwork.unknown;
  }

  static Future<DownloadNetwork> get downloadNetwork async {
    try {
      if (Platform.isLinux) {
        final client = NetworkManagerClient();
        try {
          await client.connect();
          return switch (client.metered) {
            NetworkManagerMetered.no || NetworkManagerMetered.guessNo =>
              DownloadNetwork.ethernet,
            NetworkManagerMetered.yes || NetworkManagerMetered.guessYes =>
              DownloadNetwork.cellular,
            _ => DownloadNetwork.unknown,
          };
        } finally {
          await client.close();
        }
      }
      return fromResults(await Connectivity().checkConnectivity());
    } catch (_) {
      return DownloadNetwork.unknown;
    }
  }

  static Future<bool> get isWiFi async {
    try {
      if (Platform.isLinux) {
        final client = NetworkManagerClient();
        try {
          await client.connect();
          return switch (client.metered) {
            NetworkManagerMetered.yes ||
            NetworkManagerMetered.guessYes => false,
            _ => true,
          };
        } finally {
          await client.close();
        }
      }
      return PlatformUtils.isMobile &&
          (await Connectivity().checkConnectivity()).contains(
            ConnectivityResult.wifi,
          );
    } catch (_) {
      return true;
    }
  }
}
