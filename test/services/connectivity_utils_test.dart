import 'package:PiliPlus/services/download/download_policy.dart';
import 'package:PiliPlus/utils/connectivity_utils.dart';
import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('mixed Wi-Fi and mobile fails closed as cellular', () {
    expect(
      ConnectivityUtils.fromResults([
        ConnectivityResult.wifi,
        ConnectivityResult.mobile,
      ]),
      DownloadNetwork.cellular,
    );
  });

  test('mixed Ethernet and mobile fails closed as cellular', () {
    expect(
      ConnectivityUtils.fromResults([
        ConnectivityResult.ethernet,
        ConnectivityResult.mobile,
      ]),
      DownloadNetwork.cellular,
    );
  });
}
