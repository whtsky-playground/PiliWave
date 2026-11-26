import 'package:flutter/foundation.dart'
    show TargetPlatform, debugPrint, defaultTargetPlatform, kIsWeb;
import 'package:flutter_foreground_task/flutter_foreground_task.dart';
import 'package:synchronized/synchronized.dart';

// Android foreground-service pattern adapted from staoran/PiliPlus (GPL-3.0).
abstract interface class DownloadForegroundAdapter {
  Future<void> start({required String title, required String text});

  Future<void> update({
    required String title,
    required String text,
    bool force = false,
  });

  Future<void> stop();
}

final class DownloadForegroundProgress {
  const DownloadForegroundProgress({this.received = 0, this.total = 0});

  final int received;
  final int total;
}

/// Keeps Android's download-owned foreground service aligned with active work.
///
/// The service is intentionally only a process-lifetime aid. Persisted queue
/// recovery remains responsible for process death, reboot, and force-stop.
final class DownloadForegroundService {
  DownloadForegroundService._({
    required DownloadForegroundAdapter adapter,
    required bool Function() isAndroid,
  }) : _adapter = adapter,
       _isAndroid = isAndroid;

  DownloadForegroundService.forTesting({
    required DownloadForegroundAdapter adapter,
    required bool Function() isAndroid,
  }) : this._(adapter: adapter, isAndroid: isAndroid);

  static final instance = DownloadForegroundService._(
    adapter: _FlutterForegroundAdapter(),
    isAndroid: () =>
        !kIsWeb && defaultTargetPlatform == TargetPlatform.android,
  );

  final DownloadForegroundAdapter _adapter;
  final bool Function() _isAndroid;
  final Lock _lock = Lock();
  final Map<Object, DownloadForegroundProgress> _activeTasks = {};
  bool _running = false;
  bool _startFailed = false;

  Future<void> startTask(
    Object id, {
    int received = 0,
    int total = 0,
  }) => _lock.synchronized(() async {
    if (!_isAndroid()) return;
    _activeTasks[id] = DownloadForegroundProgress(
      received: received,
      total: total,
    );
    final notification = _notification;
    if (_running) {
      await _update(notification, force: true);
      return;
    }
    if (_startFailed) return;
    try {
      await _adapter.start(
        title: notification.title,
        text: notification.text,
      );
      _running = true;
    } catch (error, stackTrace) {
      _startFailed = true;
      debugPrint(
        'Download foreground service failed to start; background '
        'continuation is unavailable: $error\n$stackTrace',
      );
    }
  });

  Future<void> updateTask(
    Object id, {
    required int received,
    required int total,
  }) => _lock.synchronized(() async {
    if (!_isAndroid() || !_activeTasks.containsKey(id)) return;
    _activeTasks[id] = DownloadForegroundProgress(
      received: received,
      total: total,
    );
    if (_running) await _update(_notification);
  });

  Future<void> finishTask(Object id) => _lock.synchronized(() async {
    if (!_isAndroid()) return;
    _activeTasks.remove(id);
    if (_activeTasks.isNotEmpty) {
      if (_running) await _update(_notification, force: true);
      return;
    }
    _startFailed = false;
    if (!_running) return;
    try {
      await _adapter.stop();
    } catch (error, stackTrace) {
      debugPrint(
        'Download foreground service failed to stop: $error\n$stackTrace',
      );
    } finally {
      _running = false;
    }
  });

  Future<void> _update(
    ({String title, String text}) notification, {
    bool force = false,
  }) async {
    try {
      await _adapter.update(
        title: notification.title,
        text: notification.text,
        force: force,
      );
    } catch (error, stackTrace) {
      debugPrint(
        'Download foreground notification failed to update: '
        '$error\n$stackTrace',
      );
    }
  }

  ({String title, String text}) get _notification {
    final count = _activeTasks.length;
    final title = count == 1 ? '正在缓存视频' : '正在缓存 $count 个任务';
    var received = 0;
    var total = 0;
    for (final progress in _activeTasks.values) {
      if (progress.total <= 0) continue;
      received += progress.received.clamp(0, progress.total).toInt();
      total += progress.total;
    }
    if (total == 0) return (title: title, text: '正在准备下载…');
    final percent = (received * 100 / total)
        .floor()
        .clamp(0, 100)
        .toInt();
    return (
      title: title,
      text: '$percent% · ${_formatBytes(received)} / ${_formatBytes(total)}',
    );
  }

  static String _formatBytes(int bytes) {
    if (bytes < 1024) return '$bytes B';
    final kib = bytes / 1024;
    if (kib < 1024) return '${kib.toStringAsFixed(1)} KiB';
    return '${(kib / 1024).toStringAsFixed(1)} MiB';
  }
}

final class _FlutterForegroundAdapter implements DownloadForegroundAdapter {
  static const _updateThrottle = Duration(milliseconds: 500);

  bool _initialized = false;
  DateTime? _lastUpdate;

  void _init() {
    if (_initialized) return;
    FlutterForegroundTask.init(
      androidNotificationOptions: AndroidNotificationOptions(
        channelId: 'piliwave_download_channel',
        channelName: '离线缓存',
        channelDescription: '保持离线视频缓存任务在后台运行',
        channelImportance: NotificationChannelImportance.LOW,
        priority: NotificationPriority.LOW,
        visibility: NotificationVisibility.VISIBILITY_PUBLIC,
        enableVibration: false,
        playSound: false,
        showWhen: true,
        onlyAlertOnce: true,
      ),
      iosNotificationOptions: const IOSNotificationOptions(
        showNotification: false,
        playSound: false,
      ),
      foregroundTaskOptions: ForegroundTaskOptions(
        eventAction: ForegroundTaskEventAction.nothing(),
        autoRunOnBoot: false,
        autoRunOnMyPackageReplaced: false,
        allowWakeLock: true,
        allowWifiLock: true,
        allowAutoRestart: false,
      ),
    );
    _initialized = true;
  }

  @override
  Future<void> start({required String title, required String text}) async {
    _init();
    final permission = await FlutterForegroundTask.checkNotificationPermission();
    if (permission != NotificationPermission.granted) {
      await FlutterForegroundTask.requestNotificationPermission();
    }
    _throwIfFailed(
      await FlutterForegroundTask.startService(
        notificationTitle: title,
        notificationText: text,
        notificationInitialRoute: '/',
        callback: _downloadTaskCallback,
      ),
    );
  }

  @override
  Future<void> update({
    required String title,
    required String text,
    bool force = false,
  }) async {
    final now = DateTime.now();
    if (!force &&
        _lastUpdate != null &&
        now.difference(_lastUpdate!) < _updateThrottle) {
      return;
    }
    _lastUpdate = now;
    _throwIfFailed(
      await FlutterForegroundTask.updateService(
        notificationTitle: title,
        notificationText: text,
      ),
    );
  }

  @override
  Future<void> stop() async {
    _lastUpdate = null;
    _throwIfFailed(await FlutterForegroundTask.stopService());
  }

  static void _throwIfFailed(ServiceRequestResult result) {
    if (result case ServiceRequestFailure(:final error)) throw error;
  }
}

@pragma('vm:entry-point')
void _downloadTaskCallback() {
  FlutterForegroundTask.setTaskHandler(_DownloadTaskHandler());
}

final class _DownloadTaskHandler extends TaskHandler {
  @override
  Future<void> onStart(DateTime timestamp, TaskStarter starter) async {}

  @override
  void onRepeatEvent(DateTime timestamp) {}

  @override
  Future<void> onDestroy(DateTime timestamp, bool isTimeout) async {}

  @override
  void onNotificationButtonPressed(String id) {}

  @override
  void onNotificationPressed() {}
}
